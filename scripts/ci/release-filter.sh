#!/usr/bin/env bash
# Prints the nextest filterset that leaves out the e2e release-script tests (the slowest e2e
# tests), which CI's `test` job and `one-unit prepush` skip on a pull request whose change touches
# none of their inputs (`release` in ci-verdict.toml). A new release-script test takes one of these
# name prefixes (apps/rb/tests/e2e.rs, RELEASE_TEST_PREFIXES).
echo 'not (binary(e2e) & test(/^(changelog_|publish_|release_|set_version_)/))'
