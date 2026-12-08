#!/usr/bin/env bash
# Warns about a test that builds its scratch directory from
# ::testing::TempDir() without a per-process component. Two concurrent runs
# of the suite (separate build trees, or separate checkouts) then share the
# path and delete each other's files mid-test. The fix is
# homedeck::testing::UniqueTestDir() from tests/test_temp_dir.h. Only
# tests/*.cpp is checked. Non-blocking - see pre-commit.
set -uo pipefail

status=0

for f in "$@"; do
    [ -f "$f" ] || continue
    case "$f" in tests/*.cpp) ;; *) continue ;; esac
    hits=$(grep -nE 'TempDir\(\)' "$f")
    [ -n "$hits" ] || continue
    if ! grep -qE 'getpid|mkdtemp' "$f"; then
        echo "[test-temp-dir] $f: ::testing::TempDir() with no process id in the path - concurrent suite runs collide; use homedeck::testing::UniqueTestDir():"
        echo "$hits" | sed 's/^/    /'
        status=1
    fi
done

exit $status
