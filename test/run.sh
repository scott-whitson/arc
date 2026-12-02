#!/usr/bin/env bash
# Run every ERT suite in this directory. Exits non-zero if any suite fails.
set -uo pipefail
cd "$(dirname "$0")/.."
# No hardcoded machine-specific fallback here: each suite locates its own
# vec0 extension via test/arc-test-vec0.el (ARC_VEC0_PATH first, then a
# handful of common install locations) and skips itself cleanly, with a
# clear message, if it finds none. Only a user-supplied ARC_VEC0_PATH that
# points nowhere is treated as a hard error -- that is a real mistake worth
# failing loudly on, not something to fall back away from; arc-test-vec0.el
# also enforces this itself now, for a suite run directly rather than
# through this script.
if [ -n "${ARC_VEC0_PATH:-}" ] && [ ! -f "$ARC_VEC0_PATH" ]; then
  echo "ARC_VEC0_PATH does not exist: $ARC_VEC0_PATH" >&2
  exit 2
fi
fail=0

# `-Q' skips the init file, which is where `package-initialize' normally
# runs, so a suite's dependencies have to be reachable without it.  Locally
# they are (Nix puts them on the default load-path); on a bare runner they
# are installed into `package-user-dir', so initialise it explicitly -- a
# no-op where no elpa directory exists, and what makes CI work where one
# does.
emacs_args=(-Q -batch -L . --eval "(progn (require 'package) (package-initialize))")

# No suite may reach the operator's real database. `arc-db-directory'
# defaults to ~/.config/emacs/arc, and a test that calls `arc-db' without
# `arc-test-with-temp-db' opens THAT file: a schema init and a DELETE
# against the live index, and -- while a reindex holds the write lock --
# an intermittent `database is locked' failure, which is how this was
# found. Every suite starts with the directory pointed at a scratch one
# instead (a defcustom keeps a value already bound when it loads), and
# the run fails if anything was created there, so the test that did it
# is named rather than silently tolerated.
scratch_db="$(mktemp -d)"
emacs_args+=(--eval "(setq arc-db-directory \"$scratch_db\")")

# The crew's queue files get the same treatment.  `arc-crew-directory'
# defaults to ~/.config/emacs/arc-crew/, and a suite that creates an item
# without binding it writes crew-root*.org there.
scratch_crew="$(mktemp -d)"
emacs_args+=(--eval "(setq arc-crew-directory \"$scratch_crew/\")")

# A chat buffer keeps its input ring under `arc-shell-root-path', which
# defaults to `user-emacs-directory'.  Suites that open one write there.
scratch_shell="$(mktemp -d)"
emacs_args+=(--eval "(setq arc-shell-root-path \"$scratch_shell/\")")

# Likewise no suite may read the operator's configuration file
# (~/.config/arc/config.eld, see `arc-config-file'): it would replace the
# index plan, collections, scopes and embedder the suites assume with
# whatever this machine uses. A path that cannot exist makes every
# `arc-config-load' a no-op; a suite that wants a file passes its own.
export ARC_CONFIG=/nonexistent/arc-test-config.eld

# Byte-compile gate. A missing `require' can leave every ERT suite green
# -- phase 4's header line shipped broken exactly that way, because
# nothing in the package required `arc-index' and six suites did not
# care. Warnings are errors here: this gate exists to catch the class,
# not to be negotiated with.
echo "== byte-compile"
bclog="$(mktemp)"
emacs "${emacs_args[@]}" -f batch-byte-compile arc*.el >"$bclog" 2>&1
bcstatus=$?
rm -f ./*.elc
if grep -q 'Warning:' "$bclog" || [ "$bcstatus" -ne 0 ]; then
  cat "$bclog" >&2
  echo "byte-compile gate FAILED" >&2
  fail=1
fi
rm -f "$bclog"
total_tests=0
unisolated=()
skipped=0
log="$(mktemp)"
trap 'rm -f "$log"; rm -rf "$scratch_db" "$scratch_crew" "$scratch_shell"' EXIT
for f in test/test-*.el; do
  echo "== $f"
  emacs "${emacs_args[@]}" -l test/stub-embedder.el -l "$f" -f ert-run-tests-batch-and-exit 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  [ "$status" -eq 0 ] || fail=1
  if [ -n "$(ls -A "$scratch_db")" ]; then
    echo "$f opened the default arc database (use arc-test-with-temp-db)" >&2
    unisolated+=("$f")
    fail=1
    rm -rf "${scratch_db:?}"/*
  fi
  if [ -n "$(ls -A "$scratch_crew")" ]; then
    echo "$f wrote to the default crew directory (bind arc-crew-directory)" >&2
    unisolated+=("$f")
    fail=1
    rm -rf "${scratch_crew:?}"/*
  fi
  if grep -q '^SKIP:' "$log"; then
    skipped=$((skipped + 1))
  else
    # last "Ran N tests" line in this suite's own output, not a stray
    # match from an earlier suite -- each suite gets a fresh $log.
    n=$(grep -oP 'Ran \K[0-9]+(?= tests)' "$log" | tail -1)
    total_tests=$((total_tests + ${n:-0}))
  fi
done
# A suite skipped for want of a vec0 extension still exits 0 -- on
# purpose, that is not a failure -- so without this line, running 83 of
# 149 tests and running all 149 print exactly the same "exit 0" and are
# not otherwise distinguishable from the shell's own exit status alone.
echo "---"
for f in "${unisolated[@]}"; do echo "unisolated suite: $f"; done
# Locally a skip is a choice (no vec0 installed); in CI it means the suites
# that cover the index, search and tool surfaces did not run while the job
# went green. ARC_REQUIRE_VEC0=1, which CI sets, turns any skip into a
# failure.
if [ "${ARC_REQUIRE_VEC0:-}" = 1 ] && [ "$skipped" -gt 0 ]; then
  echo "ARC_REQUIRE_VEC0=1 and ${skipped} suite(s) skipped" >&2
  fail=1
fi
echo "arc test summary: ${total_tests} test(s) run across $(( $(ls test/test-*.el | wc -l) - skipped )) suite(s), ${skipped} suite(s) skipped (no vec0 extension found), exit ${fail}"
exit "$fail"
