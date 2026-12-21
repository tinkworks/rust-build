# Benchmarks of the cargo cache spike

Stdlib Python 3, `zstd` and `tar` on the PATH, `sccache`, `cargo-nextest`, and `ci-setup` (for simee's
`prune`). One project and one CI job at a time; every record is a JSON line in `results/<project>-<job>.jsonl`
with the machine, the date and the commands. Paths come from `$BENCH_ROOT` (default `~/ucache-bench`),
`$UCACHE` (the release binary of this folder) and `$CI_SETUP`. A mirror of each repository goes in
`$BENCH_ROOT/git/<name>.git` (`git clone --bare --depth 80`); `projects.json` pins the commits and holds
each job's commands as its workflow runs them.

```bash
cargo build --release                       # ../  (the tool)
./run_project.sh mek rust                    # cold, keep, sccache-cold, why x2, matrix of 4 edits
./run_extras.sh mek rust bump:rustls=0.23.49,bump:libc=0.2.192   # restore times, full archive, bumps
python3 bench.py history mek rust --commits=10 --cmds=clippy,test-build --strategies=archive,ucache,sccache
python3 bench.py history mek rust --commits=10 --cmds=clippy,test-build --strategies=kept   # its own checkout
python3 tables.py mek rust                   # the tables of RESULTS.md
```

`kept` needs a checkout and target of its own at the same absolute path, so its history runs alone. The
disk needs 30 GB. The host's speed changes over hours: run the strategies of one cell back to back (the
matrix does) and look at `steal_pct` in the records.
