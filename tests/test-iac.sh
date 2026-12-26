#!/bin/sh
# Offline tests for scripts/iac.sh using a stubbed `molnos` binary.
# Run: ./tests/test-iac.sh
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
FAILURES=0

pass() { printf 'ok   - %s\n' "$1"; }
fail() { printf 'FAIL - %s\n' "$1"; FAILURES=$((FAILURES + 1)); }

check() { # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected [$2], got [$3])"; fi
}

setup() {
  CASE_DIR="$(mktemp -d)"
  STUB_BIN="$CASE_DIR/bin"
  mkdir -p "$STUB_BIN"
  cat > "$STUB_BIN/molnos" <<'STUB'
#!/bin/sh
# Records invocation; emits canned output.
printf '%s\n' "$*" > "$STUB_LOG.args"
{
  printf 'MOLNOS_API_URL=%s\n' "${MOLNOS_API_URL:-}"
  printf 'MOLNOS_SERVICE_ACCOUNT_KEY=%s\n' "${MOLNOS_SERVICE_ACCOUNT_KEY:-}"
  printf 'MOLNOS_TOKEN=%s\n' "${MOLNOS_TOKEN:-}"
  printf 'MOLNOS_LANE=%s\n' "${MOLNOS_LANE:-}"
} > "$STUB_LOG.env"
if [ -n "$STUB_STDOUT" ]; then printf '%s\n' "$STUB_STDOUT"; fi
printf '%s' "$STUB_STDERR" >&2
exit "${STUB_EXIT:-0}"
STUB
  chmod 755 "$STUB_BIN/molnos"
  LOG="$CASE_DIR/log"
  GITHUB_OUTPUT="$CASE_DIR/github_output"
  : > "$GITHUB_OUTPUT"
  printf '{"version":"1","resources":{"sites":{"site":{"source":"site"}}}}\n' > "$CASE_DIR/molnos.json"
  mkdir -p "$CASE_DIR/site"
}

teardown() { rm -rf "$CASE_DIR"; }


expect_grep() { # expect_grep <name> <pattern> <file>
  if grep -q "$2" "$3"; then pass "$1"; else fail "$1"; fi
}

expect_no_file() { # expect_no_file <name> <path>
  if [ ! -f "$2" ]; then pass "$1"; else fail "$1"; fi
}

run_iac() { # run_iac <env assignments...> -- extra env for iac.sh
  # env -i: hermetic — never inherit credentials or MOLNOS_* from the caller's shell
  env -i PATH="$STUB_BIN:/usr/bin:/bin" \
      STUB_LOG="$LOG" \
      GITHUB_OUTPUT="$GITHUB_OUTPUT" \
      RUNNER_TEMP="$CASE_DIR" \
      "$@" \
      /bin/sh "$ROOT/scripts/iac.sh"
}

# ── 1. apply success ─────────────────────────────────────────────────────────
setup
run_iac COMMAND=apply FILE=molnos.json WORKING_DIR="$CASE_DIR" \
        SERVICE_ACCOUNT_KEY=sa.test.secret \
        STUB_STDOUT='{"success":true,"results":[{"resource":"site","id":"s1","status":"ok"}]}' \
        STUB_STDERR='' STUB_EXIT=0 >/dev/null 2>&1
check 'apply exits 0 on success:true' 0 "$?"
expect_grep 'output success=true' 'success=true' "$GITHUB_OUTPUT"
expect_grep 'output result carries payload' '^result=.*"success":true' "$GITHUB_OUTPUT"
expect_grep 'apply args (incl. --json)' 'iac apply molnos.json --json' "$LOG.args"
expect_grep 'service account key exported' 'MOLNOS_SERVICE_ACCOUNT_KEY=sa.test.secret' "$LOG.env"
check 'no token leaked' '' "$(grep -o 'MOLNOS_TOKEN=.*' "$LOG.env" | cut -d= -f2)"
teardown

# ── 2. apply with success:false (207 partial failure) ────────────────────────
setup
run_iac COMMAND=apply FILE=molnos.json WORKING_DIR="$CASE_DIR" \
        SERVICE_ACCOUNT_KEY=sa.test.secret \
        STUB_STDOUT='{"success":false,"results":[{"resource":"site","status":"error","error":"boom"}]}' \
        STUB_STDERR='' STUB_EXIT=0 >/dev/null 2>&1
check 'apply exits 1 on success:false' 1 "$?"
expect_grep 'output success=false' 'success=false' "$GITHUB_OUTPUT"
teardown

# ── 3. apply failure (CLI exit non-zero) ─────────────────────────────────────
setup
run_iac COMMAND=apply FILE=molnos.json WORKING_DIR="$CASE_DIR" \
        SERVICE_ACCOUNT_KEY=sa.test.secret \
        STUB_STDOUT='' STUB_STDERR='{"error":{"code":"FORBIDDEN"}}' STUB_EXIT=1 >/dev/null 2>&1
check 'apply exits non-zero when CLI fails' 1 "$?"
expect_grep 'failure sets output success=false' 'success=false' "$GITHUB_OUTPUT"
teardown

# ── 4. diff and validate argument wiring ─────────────────────────────────────
setup
run_iac COMMAND=diff FILE=molnos.json WORKING_DIR="$CASE_DIR" \
        SERVICE_ACCOUNT_KEY=sa.test.secret \
        STUB_STDOUT='{"diff":[]}' STUB_STDERR='' STUB_EXIT=0 >/dev/null 2>&1
check 'diff exits 0' 0 "$?"
expect_grep 'diff args' 'iac diff molnos.json --json' "$LOG.args"
teardown
setup
run_iac COMMAND=validate FILE=molnos.json WORKING_DIR="$CASE_DIR" \
        TOKEN=tok123 \
        STUB_STDOUT='{"valid":true}' STUB_STDERR='' STUB_EXIT=0 >/dev/null 2>&1
check 'validate exits 0' 0 "$?"
expect_grep 'validate args' 'iac validate molnos.json --json' "$LOG.args"
expect_grep 'token exported' 'MOLNOS_TOKEN=tok123' "$LOG.env"
teardown

# ── 5. validate-local needs no credentials ───────────────────────────────────
setup
run_iac COMMAND=validate-local FILE=molnos.json WORKING_DIR="$CASE_DIR" \
        STUB_STDOUT='{"valid":true}' STUB_STDERR='' STUB_EXIT=0 >/dev/null 2>&1
check 'validate-local works without credentials' 0 "$?"
expect_grep 'validate-local args' 'iac validate --local molnos.json --json' "$LOG.args"
teardown

# ── 6. apply without credentials fails early ─────────────────────────────────
setup
run_iac COMMAND=apply FILE=molnos.json WORKING_DIR="$CASE_DIR" \
        STUB_STDOUT='' STUB_STDERR='' STUB_EXIT=0 >/dev/null 2>&1
check 'apply without credentials exits 1' 1 "$?"
expect_no_file 'CLI not invoked without credentials' "$LOG.args"
expect_grep 'missing credentials set output success=false' 'success=false' "$GITHUB_OUTPUT"
teardown

# ── 7. missing IaC file ───────────────────────────────────────────────────────
setup
run_iac COMMAND=apply FILE=nope.json WORKING_DIR="$CASE_DIR" \
        SERVICE_ACCOUNT_KEY=sa.test.secret >/dev/null 2>&1
check 'missing IaC file exits 1' 1 "$?"
teardown

# ── 8. unknown command / bad prune ───────────────────────────────────────────
setup
run_iac COMMAND=bogus FILE=molnos.json WORKING_DIR="$CASE_DIR" \
        SERVICE_ACCOUNT_KEY=sa.test.secret >/dev/null 2>&1
check 'unknown command exits 1' 1 "$?"
teardown
setup
run_iac COMMAND=diff FILE=molnos.json WORKING_DIR="$CASE_DIR" \
        SERVICE_ACCOUNT_KEY=sa.test.secret PRUNE=true >/dev/null 2>&1
check 'prune with non-apply command exits 1' 1 "$?"
teardown

# ── 9. prune is wired through for apply ──────────────────────────────────────
setup
run_iac COMMAND=apply FILE=molnos.json WORKING_DIR="$CASE_DIR" PRUNE=true \
        SERVICE_ACCOUNT_KEY=sa.test.secret \
        STUB_STDOUT='{"success":true}' STUB_STDERR='' STUB_EXIT=0 >/dev/null 2>&1
check 'apply --prune exits 0' 0 "$?"
expect_grep 'prune flag wired' 'iac apply molnos.json --prune --json' "$LOG.args"
teardown

# ── 10. api-url is exported ───────────────────────────────────────────────────
setup
run_iac COMMAND=validate FILE=molnos.json WORKING_DIR="$CASE_DIR" \
        API_URL=https://core.example.com TOKEN=tok123 \
        STUB_STDOUT='{"valid":true}' STUB_STDERR='' STUB_EXIT=0 >/dev/null 2>&1
check 'validate with api-url exits 0' 0 "$?"
expect_grep 'api-url exported' 'MOLNOS_API_URL=https://core.example.com' "$LOG.env"
teardown

# ── 11. lane defaults to mikro and is exported as MOLNOS_LANE ─────────────────
setup
env -i PATH="$STUB_BIN:/usr/bin:/bin" STUB_LOG="$LOG" \
    GITHUB_OUTPUT="$GITHUB_OUTPUT" RUNNER_TEMP="$CASE_DIR" \
    COMMAND=validate-local FILE=molnos.json WORKING_DIR="$CASE_DIR" \
    STUB_STDOUT='{"valid":true}' STUB_STDERR='' STUB_EXIT=0 \
    /bin/sh "$ROOT/scripts/iac.sh" >/dev/null 2>&1
check 'default lane exits 0' 0 "$?"
expect_grep 'default lane is mikro' 'MOLNOS_LANE=mikro' "$LOG.env"
expect_grep 'lane output written' 'lane=mikro' "$GITHUB_OUTPUT"
teardown

# ── 12. node lane is accepted and exported ────────────────────────────────────
setup
run_iac COMMAND=validate-local FILE=molnos.json WORKING_DIR="$CASE_DIR" LANE=node \
        STUB_STDOUT='{"valid":true}' STUB_STDERR='' STUB_EXIT=0 >/dev/null 2>&1
check 'node lane exits 0' 0 "$?"
expect_grep 'node lane exported' 'MOLNOS_LANE=node' "$LOG.env"
expect_grep 'node lane output' 'lane=node' "$GITHUB_OUTPUT"
teardown

# ── 13. unknown lane rejected ─────────────────────────────────────────────────
setup
run_iac COMMAND=validate-local FILE=molnos.json WORKING_DIR="$CASE_DIR" LANE=bogus \
        STUB_STDOUT='' STUB_STDERR='' STUB_EXIT=0 >/dev/null 2>&1
check 'unknown lane exits 1' 1 "$?"
[ ! -f "$LOG.args" ] && expect_no_file 'CLI not invoked for unknown lane' "$LOG.args"
expect_grep 'unknown lane sets success=false' 'success=false' "$GITHUB_OUTPUT"
teardown

if [ "$FAILURES" -gt 0 ]; then
  printf '\n%d test(s) failed\n' "$FAILURES"
  exit 1
fi
printf '\nAll tests passed\n'
