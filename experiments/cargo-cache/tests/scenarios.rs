//! Named scenarios: the cases that made the design, and the ways a store can be wrong. Each runs real
//! cargo on a generated workspace (see `common`).

mod common;

use std::collections::HashMap;
use std::fs;

use common::*;
use ucache::engine::{self, Opts};
use ucache::index::{self, Scope};
use ucache::inputs::{Leave, hex};

fn opts() -> Opts {
    Opts { threads: 4, level: 1, job: "job".into() }
}

fn no_env() -> HashMap<String, String> {
    HashMap::new()
}

/// A store with one saved build of `w` (what a run of main leaves).
fn saved(h: &Harness, w: &World) {
    h.checkout(w);
    h.cached_build(&w.env(), "job").unwrap();
}

fn units_compiled(h: &Harness, env: &HashMap<String, String>) -> usize {
    units_compiled_with(h, env, &["build", "--offline", "-v"])
}

fn units_compiled_with(h: &Harness, env: &HashMap<String, String>, args: &[&str]) -> usize {
    let (ok, _, err) = h.cargo(env, args);
    assert!(ok, "{err}");
    err.lines().filter(|l| l.contains("Running `") && l.contains("rustc")).count()
}

/// The headline: a new runner whose files are all newer than what was saved restores every unit and
/// cargo builds nothing, with no help from modification times.
#[test]
fn a_restored_build_is_fresh_to_cargo() {
    for tc in toolchains() {
        let h = Harness::new(&tc, Leave::Nothing);
        let w = World::new(3);
        saved(&h, &w);
        h.checkout(&w);
        h.wipe_target();
        let ctx = h.ctx(&no_env());
        let r = engine::restore(&ctx, &h.store(), &Scope::named("main"), &h.trust(), &opts()).unwrap();
        assert_eq!(r.rejected_changed + r.rejected_no_entry + r.damaged, 0, "{tc}: {r:?}");
        assert!(r.restored >= 4, "{tc}: {r:?}");
        let n = units_compiled(&h, &no_env());
        // The one unit kept out is c2's run of a build script that declares nothing it reads.
        assert_eq!(n, 0, "{tc}: cargo ran rustc {n} times after a full restore");
    }
}

/// The hazard in stock cargo that the tool closes for a kept target directory: an edited file whose
/// time is older than the build is taken as fresh.
#[test]
fn a_backdated_edit_in_a_kept_target_is_stale_to_cargo_and_found_by_verify() {
    for tc in toolchains() {
        let h = Harness::new(&tc, Leave::Nothing);
        let mut w = World::new(2);
        h.checkout(&w);
        h.wipe_target();
        let before = h.observe(&no_env()).unwrap();
        let ctx = h.ctx(&no_env());
        engine::save(&ctx, &h.store(), &Scope::named("main"), &h.trust(), Some(h.signer()), None, &opts()).unwrap();
        w.consts[1] = 9;
        // The same bytes of file, written in place, then dated long ago.
        let lib = h.ws().join("c1/src/lib.rs");
        fs::write(&lib, w.files()["c1/src/lib.rs"].clone()).unwrap();
        set_mtime(&lib, ancient());
        let stale = h.observe(&no_env()).unwrap();
        assert_eq!(stale.run, before.run, "{tc}: cargo should have missed the edit (it compares times)");
        // A context holds the content hashes it has read: one per run of the tool, as the CLI has.
        let r = engine::verify(&h.ctx(&no_env()), &opts(), false).unwrap();
        assert!(r.invalidated.iter().any(|u| u.contains("/c1/")), "{tc}: {r:?}");
        let fixed = h.observe(&no_env()).unwrap();
        assert!(fixed.run.contains("c1:9"), "{tc}: {}", fixed.run);
        let clean = h.clean_build(&no_env()).unwrap();
        assert_eq!(fixed.run, clean.run);
    }
}

/// A source dated after the restore began is "newer" than anything the restore writes; cargo builds
/// such a unit, and so does this tool: it is left out, and the build is right.
#[test]
fn a_unit_with_a_future_dated_source_is_built_not_restored() {
    for tc in toolchains() {
        let h = Harness::new(&tc, Leave::Nothing);
        let w = World::new(2);
        saved(&h, &w);
        h.checkout(&w);
        set_mtime(&h.ws().join("c0/src/lib.rs"), far_future());
        h.wipe_target();
        let ctx = h.ctx(&no_env());
        let r = engine::restore(&ctx, &h.store(), &Scope::named("main"), &h.trust(), &opts()).unwrap();
        assert!(r.rejected_changed >= 2, "{tc}: c0 and what is built on it: {r:?}");
        let seen = h.observe(&no_env()).unwrap();
        assert_eq!(seen, h.clean_build(&no_env()).unwrap());
    }
}

fn blobs(h: &Harness) -> Vec<std::path::PathBuf> {
    let mut v: Vec<_> = fs::read_dir(h.store_dir().join("blobs")).unwrap().flatten().map(|e| e.path()).collect();
    v.sort();
    v
}

/// A missing, short, garbled or hostile entry is a miss: no error, the right answer, and nothing
/// written outside the target directory.
#[test]
fn a_missing_or_damaged_entry_is_a_rebuild_never_an_error() {
    use ucache::pack::{self, Record};
    for tc in toolchains() {
        let w = World::new(3);
        for damage in ["delete", "garbage", "truncate", "escape"] {
            let h = Harness::new(&tc, Leave::Nothing);
            saved(&h, &w);
            let canary = h.dir.0.join("canary");
            fs::write(&canary, b"untouched").unwrap();
            for (i, b) in blobs(&h).iter().enumerate() {
                match damage {
                    "delete" => fs::remove_file(b).unwrap(),
                    "garbage" => fs::write(b, vec![0xAB; 64]).unwrap(),
                    "truncate" => {
                        let bytes = fs::read(b).unwrap();
                        fs::write(b, &bytes[..bytes.len() / 2]).unwrap();
                    }
                    _ => {
                        // A well-formed container naming a path outside the unit, stored under the
                        // address of the real one so only the contents say it is wrong.
                        let records = vec![Record::File { path: format!("../../canary{i}").into(), exec: false, data: b"evil".to_vec() }];
                        let raw = pack::encode(&records);
                        fs::write(b, pack::compress(&raw, 1).unwrap()).unwrap();
                    }
                }
            }
            h.checkout(&w);
            h.wipe_target();
            let ctx = h.ctx(&no_env());
            let r = engine::restore(&ctx, &h.store(), &Scope::named("main"), &h.trust(), &opts()).expect("a damaged store is not an error");
            assert_eq!(r.restored, 0, "{tc} {damage}: {r:?}");
            if damage != "delete" {
                assert!(r.damaged > 0, "{tc} {damage}: {r:?}");
            }
            assert_eq!(fs::read(&canary).unwrap(), b"untouched");
            assert!(!h.dir.0.join("canary0").exists() && !h.dir.0.parent().unwrap().join("canary0").exists());
            let seen = h.observe(&no_env()).unwrap();
            assert_eq!(seen, h.clean_build(&no_env()).unwrap(), "{tc} {damage}");
        }
    }
}

/// What a pull request writes is read only by that pull request. Main, and another pull request,
/// restore nothing from it, though the store holds a complete and (here) poisoned set of entries.
#[test]
fn entries_written_by_a_pull_request_are_never_read_by_main_or_another_pull_request() {
    for tc in toolchains() {
        let h = Harness::new(&tc, Leave::Nothing);
        let w = World::new(3);
        h.checkout(&w);
        h.wipe_target();
        // A pull request's run: it builds the real workspace and saves under its own scope, unsigned.
        let ctx = h.ctx(&no_env());
        h.observe(&no_env()).unwrap();
        let pr7 = Scope::named("pr-7");
        engine::save(&ctx, &h.store(), &pr7, &h.trust(), None, None, &opts()).unwrap();
        // Poison every blob: whatever restores them would build from the pull request's objects.
        for b in blobs(&h) {
            let mut bytes = fs::read(&b).unwrap();
            let last = bytes.len() - 1;
            bytes[last] ^= 0xFF;
            fs::write(b, bytes).unwrap();
        }
        // Main sees an empty store, whatever is in `pr-7`.
        for scope in [Scope::named("main"), Scope::named("pr-8")] {
            h.checkout(&w);
            h.wipe_target();
            let ctx = h.ctx(&no_env());
            let r = engine::restore(&ctx, &h.store(), &scope, &h.trust(), &opts()).unwrap();
            assert_eq!(r.restored + r.candidates, 0, "{tc} {}: {r:?}", scope.write);
            assert_eq!(h.observe(&no_env()).unwrap(), h.clean_build(&no_env()).unwrap());
        }
        // The pull request itself may read its own: that is its own build, nobody else's.
        h.checkout(&w);
        h.wipe_target();
        let ctx = h.ctx(&no_env());
        let r = engine::restore(&ctx, &h.store(), &pr7, &h.trust(), &opts()).unwrap();
        assert!(r.candidates > 0, "{tc}: {r:?}");
    }
}

/// Main believes only an index signed by a key it trusts. A pull request that can write into the
/// store (a credential that is too wide) can't make main run its objects: its index is unsigned, or
/// signed by a key main doesn't trust, or has been changed after signing.
#[test]
fn main_refuses_an_index_that_is_unsigned_forged_or_altered() {
    for tc in toolchains() {
        let h = Harness::new(&tc, Leave::Nothing);
        let w = World::new(2);
        h.checkout(&w);
        h.wipe_target();
        let ctx = h.ctx(&no_env());
        h.observe(&no_env()).unwrap();
        // The attacker's index: a complete one, saved as their own scope, then moved to main's place.
        engine::save(&ctx, &h.store(), &Scope::named("pr-9"), &h.trust(), None, None, &opts()).unwrap();
        let pr_idx = fs::read_dir(h.store_dir().join("idx/pr-9")).unwrap().flatten().next().unwrap().path();
        fs::create_dir_all(h.store_dir().join("idx/main")).unwrap();
        let planted = h.store_dir().join("idx/main/99999999999999999999-evil.json");
        fs::copy(&pr_idx, &planted).unwrap();
        let try_restore = |why: &str| {
            h.checkout(&w);
            h.wipe_target();
            let ctx = h.ctx(&no_env());
            let r = engine::restore(&ctx, &h.store(), &Scope::named("main"), &h.trust(), &opts()).unwrap();
            assert_eq!(r.restored + r.candidates, 0, "{tc} {why}: {r:?}");
            assert!(r.refused_indexes > 0, "{tc} {why}: the index was not refused: {r:?}");
        };
        try_restore("unsigned");
        // Signed by a key of the attacker's.
        let evil = ucache::index::Signer::from_seed_hex(&"11".repeat(32)).unwrap();
        let mut idx = index::read_latest(&h.store(), "pr-9", &h.trust()).unwrap().0.unwrap();
        idx.plans.insert("x".into(), vec![]);
        fs::remove_file(&planted).unwrap();
        let name = index::write_index(&h.store(), "main", &idx, Some(&evil)).unwrap();
        try_restore("unknown signer");
        // Signed by the trusted key, then a byte of the body changed.
        fs::remove_file(h.store_dir().join(&name)).unwrap();
        let name = index::write_index(&h.store(), "main", &idx, Some(h.signer())).unwrap();
        let path = h.store_dir().join(&name);
        let text = fs::read_to_string(&path).unwrap();
        let at = text.find("\"body\":\"").unwrap() + 8 + 40;
        let flipped = if &text[at..at + 1] == "a" { "b" } else { "a" };
        fs::write(&path, format!("{}{}{}", &text[..at], flipped, &text[at + 1..])).unwrap();
        try_restore("altered body");
        // And with no trusted key at all, a correctly signed index is no use either.
        fs::remove_file(&path).unwrap();
        index::write_index(&h.store(), "main", &idx, Some(h.signer())).unwrap();
        h.checkout(&w);
        h.wipe_target();
        let ctx = h.ctx(&no_env());
        let r = engine::restore(&ctx, &h.store(), &Scope::named("main"), &index::Trust(vec![]), &opts()).unwrap();
        assert_eq!(r.restored + r.candidates, 0, "{tc}: {r:?}");
    }
}

/// A blob swapped for another well-formed one under the same name is refused: the index says what
/// the address is the hash of.
#[test]
fn a_blob_swapped_for_another_is_refused() {
    use ucache::pack::{self, Record};
    for tc in toolchains() {
        let h = Harness::new(&tc, Leave::Nothing);
        let w = World::new(2);
        saved(&h, &w);
        for b in blobs(&h) {
            let raw = pack::encode(&[Record::Dir { path: "elsewhere".into() }]);
            fs::write(b, pack::compress(&raw, 1).unwrap()).unwrap();
        }
        h.checkout(&w);
        h.wipe_target();
        let ctx = h.ctx(&no_env());
        let r = engine::restore(&ctx, &h.store(), &Scope::named("main"), &h.trust(), &opts()).unwrap();
        assert_eq!(r.restored, 0, "{tc}: {r:?}");
        assert!(r.damaged > 0);
        assert_eq!(h.observe(&no_env()).unwrap(), h.clean_build(&no_env()).unwrap());
    }
}

/// An environment variable a build script reads and says nothing about is outside what cargo, and
/// so this tool, can see: the restored unit keeps the old value. Naming the variable in the salt puts
/// it in every key.
#[test]
fn an_undeclared_environment_read_is_a_known_gap_and_the_salt_closes_it() {
    for tc in toolchains() {
        let mut w = World::new(3);
        w.undeclared_env = Some(1);
        let h = Harness::new(&tc, Leave::Nothing);
        saved(&h, &w);
        w.undeclared_env = Some(2);
        h.checkout(&w);
        let (cached, _) = h.cached_build(&w.env(), "job").unwrap();
        let clean = h.clean_build(&w.env()).unwrap();
        assert_ne!(cached.run, clean.run, "{tc}: the gap is documented, and here it is");
        let mut h = Harness::new(&tc, Leave::Nothing);
        h.salt_extra = vec!["UC_UNDECLARED".into()];
        let mut w = World::new(3);
        w.undeclared_env = Some(1);
        saved(&h, &w);
        w.undeclared_env = Some(2);
        h.checkout(&w);
        let (cached, _) = h.cached_build(&w.env(), "job").unwrap();
        let clean = h.clean_build(&w.env()).unwrap();
        assert_eq!(cached.run, clean.run, "{tc}: with the variable in the salt");
        // And a key that leaves the salt out is the gap again: the salt is what closes it.
        let mut h = Harness::new(&tc, Leave::Salt);
        h.salt_extra = vec!["UC_UNDECLARED".into()];
        let mut w = World::new(3);
        w.undeclared_env = Some(1);
        saved(&h, &w);
        w.undeclared_env = Some(2);
        h.checkout(&w);
        let (cached, _) = h.cached_build(&w.env(), "job").unwrap();
        assert_ne!(cached.run, h.clean_build(&w.env()).unwrap().run, "{tc}: leaving the salt out of the key");
    }
}

/// A build script that declares no input has, in cargo's own fingerprint, the newest file time of its
/// package. A restore dates the package's files back to the saved time (their content is what was
/// saved), so cargo computes the same string and builds nothing; one changed file, and it builds.
#[test]
fn a_build_script_with_no_inputs_declared_is_restored_by_dating_the_package_back() {
    for tc in toolchains() {
        let mut w = World::new(3);
        w.c2_no_rerun = true;
        let h = Harness::new(&tc, Leave::Nothing);
        saved(&h, &w);
        h.checkout(&w);
        h.wipe_target();
        let ctx = h.ctx(&no_env());
        let r = engine::restore(&ctx, &h.store(), &Scope::named("main"), &h.trust(), &opts()).unwrap();
        assert_eq!(r.rejected_changed + r.rejected_no_entry + r.damaged, 0, "{tc}: {r:?}");
        let n = units_compiled(&h, &no_env());
        assert_eq!(n, 0, "{tc}: cargo ran rustc {n} times after a full restore");
        // One file of c2 changes: its script runs again, and what is built on it.
        w.consts[2] = 8;
        h.checkout(&w);
        let (cached, _) = h.cached_build(&w.env(), "job").unwrap();
        assert_eq!(cached, h.clean_build(&w.env()).unwrap(), "{tc}");
        assert!(cached.run.contains("c2:8"));
    }
}

/// The key is a function of content: the same files give the same key whatever their times.
#[test]
fn a_key_does_not_depend_on_file_times() {
    for tc in toolchains() {
        let h = Harness::new(&tc, Leave::Nothing);
        let w = World::new(2);
        h.checkout(&w);
        h.wipe_target();
        h.observe(&no_env()).unwrap();
        let ctx = h.ctx(&no_env());
        let keys = |ctx: &ucache::inputs::Ctx| {
            let g = engine::Graph::load(ctx, 2).unwrap();
            g.keys(ctx).into_iter().map(|k| k.map(|k| hex(&k)).unwrap_or_default()).collect::<Vec<_>>()
        };
        let a = keys(&ctx);
        for e in ["c0/src/lib.rs", "c1/src/lib.rs", "c1/data.txt", "Cargo.toml"] {
            let p = h.ws().join(e);
            if p.exists() {
                set_mtime(&p, far_future());
            }
        }
        let ctx = h.ctx(&no_env());
        assert_eq!(a, keys(&ctx), "{tc}");
    }
}

/// Things a real workspace has that the generated one doesn't: an example (its output sits beside the
/// units' in the old layout), and a file of a package that is a symlink (cargo reads the time of what it
/// points at). Both must come back fresh, in a package whose build script declares nothing.
#[test]
fn examples_and_symlinked_files_are_restored() {
    for tc in toolchains() {
        let mut w = World::new(3);
        w.c2_no_rerun = true;
        let h = Harness::new(&tc, Leave::Nothing);
        let extra = |h: &Harness| {
            let ws = h.ws();
            fs::create_dir_all(ws.join("c2/examples")).unwrap();
            fs::write(ws.join("c2/examples/e.rs"), "fn main() { println!(\"{}\", c2::value()); }\n").unwrap();
            fs::write(ws.join("LICENSE"), "a license\n").unwrap();
            std::os::unix::fs::symlink("../LICENSE", ws.join("c2/LICENSE")).unwrap();
        };
        let check = ["check", "--all-targets", "--offline", "-v"];
        h.checkout(&w);
        extra(&h);
        h.wipe_target();
        assert!(units_compiled_with(&h, &no_env(), &check) > 0);
        let ctx = h.ctx(&no_env());
        engine::save(&ctx, &h.store(), &Scope::named("main"), &h.trust(), Some(h.signer()), None, &opts()).unwrap();
        h.checkout(&w);
        extra(&h);
        h.wipe_target();
        let ctx = h.ctx(&no_env());
        let r = engine::restore(&ctx, &h.store(), &Scope::named("main"), &h.trust(), &opts()).unwrap();
        assert_eq!(r.rejected_changed + r.rejected_no_entry + r.damaged, 0, "{tc}: {r:?}");
        let n = units_compiled_with(&h, &no_env(), &check);
        assert_eq!(n, 0, "{tc}: cargo ran rustc {n} times after a full restore");
    }
}
