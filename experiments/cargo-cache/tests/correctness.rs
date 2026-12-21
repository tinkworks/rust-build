//! Correctness first: a build that starts from a restore must give what a clean build gives.
//!
//! The property tests (tear-pbt) draw a workspace and a few edits: constants, the data file a build
//! script and `include_str!` read, features, environment variables that `option_env!` and a build
//! script read, RUSTFLAGS, and file times (a file set to a time long past or in the future, an edit
//! whose file is set back to an old time). Each step builds as a new runner would, restoring what the
//! earlier steps saved, and again from nothing, and compares what the program prints, what the tests
//! print and every unit's fingerprint files. A damaged store is part of the draw.
//!
//! The mutation tests then take an input out of the key on purpose and expect these same tests to
//! fail, so the tests are known to be able to see what they are guarding.

mod common;

use std::fs;
use std::panic::{AssertUnwindSafe, catch_unwind};

use common::*;
use tear_pbt::prelude::*;
use tear_pbt::property;
use ucache::inputs::Leave;

#[derive(Clone, Copy, Debug)]
enum Op {
    Nop,
    SetConst(usize, u32),
    SetData(u8),
    CompileEnv(Option<u8>),
    ScriptEnv(Option<u8>),
    ToggleExtra,
    ToggleFlag,
    /// A file's time set far back or far ahead, its content as it was.
    TouchPast(usize),
    TouchFuture(usize),
    /// An edit to a crate whose file is then dated long ago (a checkout that keeps old times).
    BackdatedEdit(usize, u32),
    /// c2's build script declares nothing: cargo's own fingerprint then holds the package's newest time.
    ToggleNoRerun,
}

#[derive(Clone, Copy, Debug)]
enum Damage {
    None,
    DeleteBlob(u8),
    CorruptBlob(u8),
    DropIndex,
}

#[derive(Clone, Debug)]
struct Case {
    n: usize,
    ops: Vec<Op>,
    damage: Damage,
}

fn op_gen() -> Gen<Op> {
    gens::frequency([
        (1, gens::constant(Op::Nop)),
        (3, gens::tuple((gens::u32_range(0..=3), gens::u32_range(1..=9))).map(|(c, v)| Op::SetConst(c as usize, v))),
        (2, gens::u8_range(1..=3).map(Op::SetData)),
        (2, gens::option(gens::u8_range(1..=3)).map(Op::CompileEnv)),
        (2, gens::option(gens::u8_range(1..=3)).map(Op::ScriptEnv)),
        (1, gens::constant(Op::ToggleExtra)),
        (1, gens::constant(Op::ToggleFlag)),
        (1, gens::constant(Op::ToggleNoRerun)),
        (2, gens::u32_range(0..=3).map(|c| Op::TouchPast(c as usize))),
        (1, gens::u32_range(0..=3).map(|c| Op::TouchFuture(c as usize))),
        (4, gens::tuple((gens::u32_range(0..=3), gens::u32_range(10..=19))).map(|(c, v)| Op::BackdatedEdit(c as usize, v))),
    ])
}

fn case_gen() -> Gen<Case> {
    let damage = gens::frequency([
        (6, gens::constant(Damage::None)),
        (1, gens::u8_range(0..=255).map(Damage::DeleteBlob)),
        (1, gens::u8_range(0..=255).map(Damage::CorruptBlob)),
        (1, gens::constant(Damage::DropIndex)),
    ]);
    gens::tuple((gens::u32_range(2..=3), gens::vec(op_gen(), 1..=4), damage)).map(|(n, ops, damage)| Case { n: n as usize, ops, damage })
}

/// Applies an op to the world and to the files of the checkout (their times after the checkout).
fn apply(h: &Harness, w: &mut World, op: Op) -> Vec<Box<dyn Fn()>> {
    let ws = h.ws();
    let mut after: Vec<Box<dyn Fn()>> = Vec::new();
    let lib = move |c: usize| ws.join(format!("c{c}/src/lib.rs"));
    match op {
        Op::Nop => {}
        Op::SetConst(c, v) => w.consts[c % w.n] = v,
        Op::SetData(v) => w.data = v,
        Op::CompileEnv(v) => w.compile_env = v,
        Op::ScriptEnv(v) => w.script_env = v,
        Op::ToggleExtra => w.extra_feature = !w.extra_feature,
        Op::ToggleFlag => w.flag = !w.flag,
        Op::ToggleNoRerun => w.c2_no_rerun = !w.c2_no_rerun,
        Op::TouchPast(c) => {
            let n = w.n;
            after.push(Box::new(move || set_mtime(&lib(c % n), ancient())));
        }
        Op::TouchFuture(c) => {
            let n = w.n;
            after.push(Box::new(move || set_mtime(&lib(c % n), far_future())));
        }
        Op::BackdatedEdit(c, v) => {
            let c = c % w.n;
            w.consts[c] = v;
            after.push(Box::new(move || set_mtime(&lib(c), ancient())));
        }
    }
    after
}

fn damage(h: &Harness, d: Damage) {
    let store = h.store_dir();
    let blobs: Vec<_> = fs::read_dir(store.join("blobs")).map(|rd| rd.flatten().map(|e| e.path()).collect()).unwrap_or_default();
    let mut blobs: Vec<std::path::PathBuf> = blobs;
    blobs.sort();
    match d {
        Damage::None => {}
        Damage::DeleteBlob(k) => {
            for (i, b) in blobs.iter().enumerate() {
                if (i + k as usize) % 3 == 0 {
                    let _ = fs::remove_file(b);
                }
            }
        }
        Damage::CorruptBlob(k) => {
            for (i, b) in blobs.iter().enumerate() {
                if (i + k as usize) % 3 == 0 {
                    let _ = fs::write(b, b"not a blob");
                }
            }
        }
        Damage::DropIndex => {
            if let Ok(rd) = fs::read_dir(store.join("idx/main")) {
                for e in rd.flatten() {
                    let _ = fs::write(e.path(), b"{");
                }
            }
        }
    }
}

/// One case: step 0 builds and saves; every op after it builds as a new runner (restore, build, save)
/// and again from nothing, and the two must agree. Returns what differed, if anything.
fn run_case(case: &Case, toolchain: &str, leave: Leave) -> Result<(), String> {
    let h = Harness::new(toolchain, leave);
    let mut w = World::new(case.n);
    h.checkout(&w);
    h.cached_build(&w.env(), "job")?;
    for (step, op) in case.ops.iter().enumerate() {
        let after = apply(&h, &mut w, *op);
        h.checkout(&w);
        for f in &after {
            f();
        }
        if step == 0 {
            damage(&h, case.damage);
        }
        let (cached, _) = h.cached_build(&w.env(), "job")?;
        // Dating is a property of the checkout, not of the clean reference: both see the same files.
        let clean = h.clean_build(&w.env())?;
        if cached.run != clean.run || cached.test != clean.test {
            return Err(format!(
                "step {step} {op:?}: cached printed {:?} / {:?}, clean {:?} / {:?}",
                cached.run, cached.test, clean.run, clean.test
            ));
        }
        // Every unit the clean build made, the cached one has with the same fingerprint files. It may
        // have more: units restored for an earlier shape of the workspace that this build doesn't use.
        let diff: Vec<_> =
            clean.fingerprints.iter().filter(|(k, v)| cached.fingerprints.get(*k) != Some(v)).map(|(k, _)| k.clone()).collect();
        if !diff.is_empty() {
            return Err(format!("step {step} {op:?}: fingerprints differ in {diff:?}"));
        }
    }
    Ok(())
}

fn check_all(leave: Leave) {
    for tc in toolchains() {
        property(case_gen(), move |_cx, case: Case| {
            if let Err(e) = run_case(&case, &tc, leave) {
                prop_assert!(false, "{tc}: {e}\ncase: {case:?}");
            }
        })
        .runs(runs() as usize)
        .slow_case_ms(None)
        .total_generation_timeout_ms(None)
        .failure_dir("none")
        .check();
    }
}

/// The main property: random workspaces, edits, environments, file times and store damage.
#[test]
fn a_cached_build_equals_a_clean_one() {
    check_all(Leave::Nothing);
}

/// The key without the content of the files: cargo's modification times are then all that says a
/// restored unit is current, and an edit whose file is dated long ago is taken as fresh.
#[test]
fn a_key_without_file_contents_is_caught() {
    let caught = catch_unwind(AssertUnwindSafe(|| check_all(Leave::FileContents)));
    assert!(caught.is_err(), "the property must fail when the key leaves file contents out");
}

/// The keys of the units a unit was built against are not what correctness rests on: cargo's own
/// comparison of a unit with its dependencies' times also marks it stale, because the dependency is
/// rebuilt after the restore. They keep a unit from being restored only to be built again.
#[test]
fn dependency_keys_save_work_but_cargo_is_the_second_line() {
    for tc in toolchains() {
        let case = Case { n: 3, ops: vec![Op::SetConst(0, 7)], damage: Damage::None };
        assert_eq!(run_case(&case, &tc, Leave::DepKeys), Ok(()), "{tc}");
        assert_eq!(run_case(&case, &tc, Leave::Nothing), Ok(()), "{tc}");
    }
}
