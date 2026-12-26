# Live end-to-end tests for the molnos GitHub Action.
#
# Boots a real, isolated MolnOS Core on 127.0.0.1, serves a real SMTP sink to
# capture the magic link, creates a throwaway service account with the
# documented deploy-agent role, and runs the full install + deploy matrix
# against it — the same way the composite action runs in GitHub Actions.
#
# Prerequisites: node, curl, jq, a POSIX sh, and network access to
# releases.molnos.cloud and schemas.molnos.cloud. ~50 MB of temp space.
# Everything runs in a mktemp dir that is deleted on success (kept on failure).
#
# Usage: ./tests/e2e-live.sh [--keep]
#   --keep    keep the scratch directory (and the running instance) for debugging
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
KEEP=no
[ "${1-}" = '--keep' ] && KEEP=yes

SMTP_PORT="${E2E_SMTP_PORT:-2540}"
HTTP_PORT="${E2E_HTTP_PORT:-3450}"

command -v node >/dev/null 2>&1 || { echo "::error::node is required"; exit 2; }
command -v curl >/dev/null 2>&1 || { echo "::error::curl is required"; exit 2; }
command -v jq   >/dev/null 2>&1 || { echo "::error::jq is required"; exit 2; }
command -v molnos >/dev/null 2>&1 || { echo "::error::molnos CLI is required (curl -fsSL https://releases.molnos.cloud/install.sh | bash)"; exit 2; }
if lsof -ti TCP:"$HTTP_PORT" >/dev/null 2>&1; then echo "::error::port $HTTP_PORT is in use (set E2E_HTTP_PORT)"; exit 2; fi
if lsof -ti TCP:"$SMTP_PORT" >/dev/null 2>&1; then echo "::error::port $SMTP_PORT is in use (set E2E_SMTP_PORT)"; exit 2; fi

FAILURES=0
fail() { printf 'FAIL - %s\n' "$1"; FAILURES=$((FAILURES + 1)); }
pass() { printf 'ok   - %s\n' "$1"; }

SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/molnos-action-e2e.XXXXXX")"
printf 'Scratch: %s\n' "$SCRATCH"

cleanup() {
  rc=$?
  [ -n "${SERVER_PID:-}" ] && kill "$SERVER_PID" 2>/dev/null
  [ -n "${SINK_PID:-}" ] && kill "$SINK_PID" 2>/dev/null
  # 'molnos start' detaches the Core as a child process; kill by scratch path
  # so re-runs never collide on the capability ports (3001-3005).
  command -v pkill >/dev/null 2>&1 && pkill -f "$SCRATCH" 2>/dev/null || true
  if [ "$KEEP" != 'yes' ]; then
    rm -rf "$SCRATCH"
  else
    printf 'Scratch kept at %s (instance may still be running)\n' "$SCRATCH"
  fi
  exit "$rc"
}
trap cleanup EXIT INT TERM HUP

mkdir -p "$SCRATCH/app/site" "$SCRATCH/cli-config" "$SCRATCH/e2e-config"

# ── SMTP sink ────────────────────────────────────────────────────────────────
cat > "$SCRATCH/sink.mjs" <<'EOF'
import { createServer } from 'node:net';
import { appendFileSync } from 'node:fs';
const port = Number(process.argv[2]);
const logFile = process.argv[3];
const server = createServer((socket) => {
  let buffer = '', dataMode = false, data = '';
  const send = (l) => socket.write(`${l}\r\n`);
  const log = (s) => appendFileSync(logFile, s);
  send('220 molnos-e2e ESMTP sink');
  socket.on('data', (chunk) => {
    log('\n--- CHUNK ---\n' + JSON.stringify(chunk.toString('utf8')));
    buffer += chunk.toString('utf8');
    for (;;) {
      if (dataMode) {
        const idx = buffer.indexOf('\r\n.\r\n');
        if (idx === -1) return;
        data += buffer.slice(0, idx); buffer = buffer.slice(idx + 5);
        dataMode = false;
        log('\n=== MESSAGE ===\n' + data + '\n=== END ===\n');
        data = '';
        send('250 Ok, message accepted');
        continue;
      }
      const idx = buffer.indexOf('\r\n'); if (idx === -1) return;
      const line = buffer.slice(0, idx); buffer = buffer.slice(idx + 2);
      const verb = line.split(' ')[0].toUpperCase();
      if (verb === 'EHLO') send('250 molnos-e2e');
      else if (verb === 'HELO') send('250 molnos-e2e');
      else if (verb === 'MAIL') send('250 Ok');
      else if (verb === 'RCPT') send('250 Ok');
      else if (verb === 'DATA') { dataMode = true; data = ''; send('354 Start mail input; end with <CRLF>.<CRLF>'); }
      else if (verb === 'QUIT') { send('221 Bye'); socket.end(); }
      else send('250 Ok');
    }
  });
  socket.on('error', () => {});
});
server.listen(port, '127.0.0.1', () => console.log(`sink listening on ${port}`));
EOF

node "$SCRATCH/sink.mjs" "$SMTP_PORT" "$SCRATCH/smtp.log" > "$SCRATCH/sink.log" 2>&1 &
SINK_PID=$!
sleep 0.5

# ── Install an isolated Core ─────────────────────────────────────────────────
echo "Installing MolnOS Core into the isolated config dir..."
if ! MOLNOS_CONFIG_DIR="$SCRATCH/cli-config" molnos install; then
  echo "::error::molnos install failed"; exit 1
fi

if ! (cd "$SCRATCH/app" && MOLNOS_CONFIG_DIR="$SCRATCH/cli-config" MOLNOS_CONFIG_FILE="$SCRATCH/app/molnos.config.json" \
  molnos init --yes --force --lane=node --port="$HTTP_PORT" --host=127.0.0.1 \
  --email=e2e-admin@example.com --name='Action E2E' \
  --smtp-host=127.0.0.1 --smtp-port="$SMTP_PORT" --smtp-user=scratch --smtp-pass=scratch-test-password > /dev/null); then
  echo "::error::molnos init failed"; exit 1
fi

# Mount all capabilities in one process so this e2e never collides on ports 3001-3005.
(cd "$SCRATCH/app" && node -e '
  const fs = require("fs");
  const cfg = JSON.parse(fs.readFileSync("molnos.config.json", "utf8"));
  cfg.molnos = { ...(cfg.molnos || {}), singleProcess: true };
  fs.writeFileSync("molnos.config.json", JSON.stringify(cfg, null, 2));
') || { echo "::error::could not patch molnos.config.json for single-process mode"; exit 1; }

(cd "$SCRATCH/app" && MOLNOS_CONFIG_DIR="$SCRATCH/cli-config" molnos start --lane=node > "$SCRATCH/server.log" 2>&1 & echo $! > "$SCRATCH/server.pid")
SERVER_PID=$(cat "$SCRATCH/server.pid")

code='000'
retries=60
while [ "$retries" -gt 0 ]; do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$HTTP_PORT/health" || true)
  if [ "$code" = 200 ]; then break; fi
  sleep 0.5
  retries=$((retries - 1))
done
if [ "$code" != 200 ]; then
  echo "::error::scratch Core did not become healthy (see $SCRATCH/server.log)"; exit 1
fi
echo "Scratch Core healthy on :$HTTP_PORT"

# ── Sign in via the magic link ────────────────────────────────────────────────
curl -fsS -X POST "http://127.0.0.1:$HTTP_PORT/auth/login" -H 'Content-Type: application/json' \
  -d '{"email":"e2e-admin@example.com"}' > /dev/null
sleep 1
TOKEN=$(SINK_LOG="$SCRATCH/smtp.log" node -e '
  const fs = require("fs");
  const raw = fs.readFileSync(process.env.SINK_LOG, "utf8");
  const chunks = [];
  const re = /"((?:[^"\\]|\\.)*)"/g;
  let m;
  while ((m = re.exec(raw)) !== null) { try { chunks.push(JSON.parse("\"" + m[1] + "\"")); } catch {} }
  const quopri = (s) => s.replace(/=\r?\n/g, "").replace(/=([0-9A-Fa-f]{2})/g, (_, h) => String.fromCharCode(parseInt(h, 16)));
  const text = quopri(chunks.join(""));
  const matches = [...text.matchAll(/molnos auth verify ([0-9a-fA-F]{64})/g)];
  if (matches.length === 0) { console.error("no token found in sink log"); process.exit(1); }
  console.log(matches[matches.length - 1][1]);
')
VERIFY=$(curl -fsS "http://127.0.0.1:$HTTP_PORT/auth/verify?token=$TOKEN&email=e2e-admin%40example.com")
ACCESS_TOKEN=$(printf '%s' "$VERIFY" | jq -r '.accessToken // empty')
if [ -z "$ACCESS_TOKEN" ]; then
  echo "::error::could not verify magic link (response: $VERIFY)"; exit 1
fi
echo "Signed in, access token issued"

# ── Deploy-agent role + service account (the README path) ────────────────────
export MOLNOS_CONFIG_DIR="$SCRATCH/cli-config" MOLNOS_API_URL="http://127.0.0.1:$HTTP_PORT"
MOLNOS_TOKEN="$ACCESS_TOKEN" molnos roles create '{
  "roleId": "deploy-agent",
  "name": "Deploy Agent",
  "description": "IaC apply",
  "permissions": [
    "iac.config.get", "iac.config.create",
    "contexts.context.create", "contexts.context.get", "contexts.context.update",
    "contexts.context.delete", "contexts.context.delete-resources",
    "sites.project.create", "sites.project.update",
    "sites.project.list", "sites.project.delete",
    "functions.function.get", "applications.application.list"
  ]
}' > /dev/null
SA_JSON=$(MOLNOS_TOKEN="$ACCESS_TOKEN" molnos service-accounts create ci-e2e "Action end-to-end test" deploy-agent)
SA_KEY=$(printf '%s' "$SA_JSON" | jq -r .apiKey)
if [ -z "$SA_KEY" ]; then echo "::error::service account key not returned"; exit 1; fi
echo "Service account ci-e2e ready"

# ── Test app ──────────────────────────────────────────────────────────────────
cat > "$SCRATCH/app/site/index.html" <<'EOF'
<!doctype html><html lang="en"><head><meta charset="utf-8"><title>molnos-action e2e</title></head>
<body><h1>Deployed by molnos-action</h1><p>e2e-live.sh</p></body></html>
EOF
printf 'molnos-action e2e asset\n' > "$SCRATCH/app/site/asset.txt"
cat > "$SCRATCH/app/molnos.json" <<'EOF'
{
  "$schema": "https://schemas.molnos.cloud/schema-iac-v2.json",
  "version": "1",
  "context": {
    "name": "action-e2e-test",
    "intent": "Live end-to-end test of the molnos GitHub Action"
  },
  "resources": {
    "sites": {
      "action-e2e-site": {
        "source": "site"
      }
    }
  },
  "identities": {
    "users": {},
    "serviceAccounts": {}
  }
}
EOF
printf '{"version":"1","resources":{"sites":{"broken-site":{"source":"no-such-dir"}}},"identities":{"users":{},"serviceAccounts":{}}}\n' > "$SCRATCH/app/broken.json"

# Fetch the CLI once so we can pin its SHA in the install test.
curl -fsSL -m 30 -o "$SCRATCH/molnos-cli" https://releases.molnos.cloud/molnos
CLI_SHA256=$(sha256sum "$SCRATCH/molnos-cli" | awk '{print $1}')

# ── Runner simulation ─────────────────────────────────────────────────────────
run_action() {
  _name="$1"; _expect="$2"; shift 2
  _case_dir="$(mktemp -d "$SCRATCH/case.XXXXXX")"
  mkdir -p "$_case_dir/config"
  _gpath="$_case_dir/github_path"
  _gout="$_case_dir/github_output"
  : > "$_gpath"

  if ! env -i GITHUB_PATH="$_gpath" GITHUB_OUTPUT="$_gout" RUNNER_TEMP="$_case_dir" "$@" \
      /bin/sh "$ROOT/scripts/install-cli.sh" > "$_case_dir/install.log" 2>&1; then
    if [ "$_expect" = fail ]; then
      pass "$_name"
    else
      fail "$_name (install failed: $(grep -m1 -o '::error::.*' "$_case_dir/install.log"))"
    fi
    return
  fi

  _newpath="$(paste -sd: "$_gpath"):$PATH"
  : > "$_gout"
  env -i PATH="$_newpath" GITHUB_OUTPUT="$_gout" RUNNER_TEMP="$_case_dir" \
      MOLNOS_CONFIG_DIR="$_case_dir/config" "$@" \
      /bin/sh "$ROOT/scripts/iac.sh" > "$_case_dir/iac.log" 2>&1
  _rc=$?
  _success=$(grep '^success=' "$_gout" | tail -1 | cut -d= -f2)
  _result=$(grep '^result=' "$_gout" | tail -1 | cut -d= -f2-)
  case "$_expect:$_rc:$_success" in
    pass:0:true) pass "$_name" ;;
    fail:*:false) pass "$_name" ;;
    *) fail "$_name (rc=$_rc success=$_success — see $_case_dir/iac.log)" ;;
  esac
  if [ "$_expect" = pass ]; then
    if ! printf '%s' "$_result" | jq -e . > /dev/null 2>&1; then
      fail "$_name (result output is not JSON)"
    fi
  fi
}

SA="$SA_KEY"; TOKEN="$ACCESS_TOKEN"

run_action 'validate-local needs no credentials'                    pass \
  INSTALL_METHOD=script COMMAND=validate-local FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'validate-local with lane=node'                          pass \
  INSTALL_METHOD=script LANE=node COMMAND=validate-local FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'validate-local with unknown lane fails'                 fail \
  INSTALL_METHOD=script LANE=bogus COMMAND=validate-local FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'diff with service-account-key'                          pass \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" SERVICE_ACCOUNT_KEY="$SA" \
  COMMAND=diff FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'validate (server-side) with service-account-key'        pass \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" SERVICE_ACCOUNT_KEY="$SA" \
  COMMAND=validate FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'apply with service-account-key'                         pass \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" SERVICE_ACCOUNT_KEY="$SA" \
  COMMAND=apply FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'apply with prune=true'                                  pass \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" SERVICE_ACCOUNT_KEY="$SA" \
  PRUNE=true COMMAND=apply FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'apply with admin token instead of service account'      pass \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" TOKEN="$TOKEN" \
  COMMAND=apply FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'apply with both SA and token (token wins per CLI)'      pass \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" SERVICE_ACCOUNT_KEY="$SA" TOKEN="$TOKEN" \
  COMMAND=apply FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'prune on non-apply command fails'                       fail \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" SERVICE_ACCOUNT_KEY="$SA" \
  PRUNE=true COMMAND=diff FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'working-directory missing fails'                         fail \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" SERVICE_ACCOUNT_KEY="$SA" \
  COMMAND=apply FILE=molnos.json WORKING_DIR=/does/not/exist
run_action 'missing IaC file fails'                                  fail \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" SERVICE_ACCOUNT_KEY="$SA" \
  COMMAND=apply FILE=nope.json WORKING_DIR="$SCRATCH/app"
run_action 'invalid molnos.json fails'                               fail \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" SERVICE_ACCOUNT_KEY="$SA" \
  COMMAND=apply FILE=broken.json WORKING_DIR="$SCRATCH/app"
run_action 'apply without credentials fails'                         fail \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" \
  COMMAND=apply FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'bad service-account-key fails'                           fail \
  INSTALL_METHOD=script API_URL="http://127.0.0.1:$HTTP_PORT" SERVICE_ACCOUNT_KEY="sa.badkey.00000000000000000000000000000000000000000000000000000000000000000000000000" \
  COMMAND=validate FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'script install with correct cli-sha256'                  pass \
  INSTALL_METHOD=script CLI_SHA256="$CLI_SHA256" \
  COMMAND=validate-local FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'script install with wrong cli-sha256 fails'              fail \
  INSTALL_METHOD=script CLI_SHA256="0000000000000000000000000000000000000000000000000000000000000000" \
  COMMAND=validate-local FILE=molnos.json WORKING_DIR="$SCRATCH/app"
run_action 'unknown install-method fails'                            fail \
  INSTALL_METHOD=bogus \
  COMMAND=validate-local FILE=molnos.json WORKING_DIR="$SCRATCH/app"

SITE_HELP=$(curl -s "http://127.0.0.1:$HTTP_PORT/sites/projects/action-e2e-site/" || true)
case "$SITE_HELP" in
  *Deployed\ by\ molnos-action*) pass 'site is served' ;;
  *) fail 'site is served (unexpected content)' ;;
esac

# ── Teardown: remove what this test made ──────────────────────────────────────
SA_ID=$(printf '%s' "$SA_JSON" | jq -r .id)
MOLNOS_TOKEN="$ACCESS_TOKEN" molnos service-accounts delete "$SA_ID" --force > /dev/null 2>&1 || true
MOLNOS_TOKEN="$ACCESS_TOKEN" molnos roles delete deploy-agent --force > /dev/null 2>&1 || true

echo
if [ "$FAILURES" -gt 0 ]; then
  printf '%d check(s) failed. Scratch kept at %s\n' "$FAILURES" "$SCRATCH"
  KEEP=yes
  exit 1
fi
printf 'All live checks passed\n'
