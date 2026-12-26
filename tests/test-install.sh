#!/bin/sh
# Offline tests for scripts/install-cli.sh (network paths are not exercised).
# Run: ./tests/test-install.sh
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
FAILURES=0

pass() { printf 'ok   - %s\n' "$1"; }
fail() { printf 'FAIL - %s\n' "$1"; FAILURES=$((FAILURES + 1)); }

# Unknown install method fails with an error, before any network access.
out="$(INSTALL_METHOD=bogus sh "$ROOT/scripts/install-cli.sh" 2>&1)"
case "$out" in
  *"Unknown install-method: 'bogus'"*) pass 'unknown install-method rejected' ;;
  *) fail "unknown install-method rejected (got: $out)" ;;
esac

# npm method fails cleanly (no network) when npm is not on PATH.
EMPTY_BIN="$(mktemp -d)"
out="$(env -i PATH="$EMPTY_BIN" /bin/sh "$ROOT/scripts/install-cli.sh" 2>&1)"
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
