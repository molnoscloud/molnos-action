#!/bin/sh
# Offline tests for scripts/install-cli.sh (network paths are not exercised).
# Run: ./tests/test-install.sh
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
FAILURES=0

pass() { printf 'ok   - %s\n' "$1"; }
fail() { printf 'FAIL - %s\n' "$1"; FAILURES=$((FAILURES + 1)); }

check() { # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected [$2], got [$3])"; fi
}

expect_grep() { # expect_grep <name> <pattern> <file>
  if grep -q "$2" "$3"; then pass "$1"; else fail "$1"; fi
}

# Unknown install method fails with an error, before any network access.
# (stubbed network/tools — no real installs happen)
setup_stub() {
  CASE_DIR="$(mktemp -d)"
  STUB_PREFIX="$CASE_DIR/global"          # stub npm prefix; molnos lands in $STUB_PREFIX/bin
  STUB_BIN="$CASE_DIR/bin"
  mkdir -p "$STUB_BIN"
  cat > "$STUB_BIN/npm" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$STUB_LOG.npm-args"
if [ "$1" = 'prefix' ]; then printf '%s\n' "$STUB_PREFIX"; exit 0; fi
# npm install -g: "install" molnos into the global bin dir
if [ "$1" = 'install' ]; then
  mkdir -p "$STUB_PREFIX/bin"
  printf '#!/bin/sh\n[ "$1" = version ] && printf "MolnOS CLI v9.9.9-test\\n"\n' > "$STUB_PREFIX/bin/molnos"
  chmod 755 "$STUB_PREFIX/bin/molnos"
  exit 0
fi
exit 1
STUB
  chmod 755 "$STUB_BIN/npm"
  cat > "$STUB_BIN/curl" <<'STUB'
#!/bin/sh
# curl ... -o DEST URL — write a fake CLI to DEST
out=''
prev=''
for a in "$@"; do [ "$prev" = '-o' ] && out="$a"; prev="$a"; done
printf '#!/bin/sh\n[ "$1" = version ] && printf "MolnOS CLI v9.9.9-test\\n"\n' > "$out"
exit 0
STUB
  chmod 755 "$STUB_BIN/curl"
  LOG="$CASE_DIR/log"
  GITHUB_OUTPUT="$CASE_DIR/github_output"
  GITHUB_PATH="$CASE_DIR/github_path"
  : > "$GITHUB_OUTPUT"
  : > "$GITHUB_PATH"
}

teardown_stub() { rm -rf "$CASE_DIR"; }

# npm method: installs the requested version and puts the global bin on PATH.
setup_stub
env PATH="$STUB_BIN:/usr/bin:/bin" STUB_LOG="$LOG" STUB_PREFIX="$STUB_PREFIX" \
    INSTALL_METHOD=npm CLI_VERSION=2.8.1 GITHUB_PATH="$GITHUB_PATH" \
    sh "$ROOT/scripts/install-cli.sh" >"$LOG.out" 2>&1
check_npm=$?
check 'npm install succeeds (stubbed)' 0 "$check_npm"
expect_grep 'npm called with pinned version' 'install -g molnos@2.8.1' "$LOG.npm-args"
expect_grep 'global bin added to GITHUB_PATH' "$STUB_PREFIX/bin" "$GITHUB_PATH"
expect_grep 'molnos version ran after install' '9.9.9-test' "$LOG.out"
teardown_stub

# script method: downloads to a temp bin dir, exposes it on PATH for this and later steps.
setup_stub
env PATH="$STUB_BIN:/usr/bin:/bin" RUNNER_TEMP="$CASE_DIR" GITHUB_PATH="$GITHUB_PATH" \
    INSTALL_METHOD=script sh "$ROOT/scripts/install-cli.sh" >"$LOG.out" 2>&1
check_script=$?
check 'script install succeeds (stubbed)' 0 "$check_script"
expect_grep 'script bin dir added to GITHUB_PATH' "$CASE_DIR/molnos-action-bin" "$GITHUB_PATH"
expect_grep 'stub molnos ran after script install' '9.9.9-test' "$LOG.out"
teardown_stub

out="$(INSTALL_METHOD=bogus sh "$ROOT/scripts/install-cli.sh" 2>&1)"
case "$out" in
  *"Unknown install-method: 'bogus'"*) pass 'unknown install-method rejected' ;;
  *) fail "unknown install-method rejected (got: $out)" ;;
esac

# npm method fails cleanly (no network) when npm is not on PATH.
EMPTY_BIN="$(mktemp -d)"
out="$(env -i PATH="$EMPTY_BIN" INSTALL_METHOD=npm /bin/sh "$ROOT/scripts/install-cli.sh" 2>&1)"
rmdir "$EMPTY_BIN"
case "$out" in
  *"npm not found"*) pass 'npm path fails early without npm' ;;
  *) fail "npm path fails early without npm (got: $out)" ;;
esac

if [ "$FAILURES" -gt 0 ]; then
  printf '\n%d test(s) failed\n' "$FAILURES"
  exit 1
fi
printf '\nAll tests passed\n'
