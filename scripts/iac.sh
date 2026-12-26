#!/bin/sh
# Runs molnos iac (apply|diff|validate|validate-local) and reports a machine-readable
# result to $GITHUB_OUTPUT.
# Inputs (environment):
#   COMMAND             apply (default) | diff | validate | validate-local
#   FILE                IaC file path, relative to WORKING_DIR (default molnos.json)
#   WORKING_DIR         directory to run in (default .)
#   PRUNE               'true' to add --prune (apply only)
#   API_URL             optional; exported as MOLNOS_API_URL
#   SERVICE_ACCOUNT_KEY optional; exported as MOLNOS_SERVICE_ACCOUNT_KEY
#   TOKEN               optional; exported as MOLNOS_TOKEN
#   LANE                mikro (default) | node — which lane your instance runs on;
#                       exported as MOLNOS_LANE
# Outputs (GITHUB_OUTPUT): success (true|false), result (compact JSON payload), lane
set -u

fail_early() {
  printf '::error::%s\n' "$1"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf 'success=false\nresult=\nlane=%s\n' "${lane:-}" >> "$GITHUB_OUTPUT"
  fi
  exit 1
}

command="${COMMAND:-apply}"
file="${FILE:-molnos.json}"
workdir="${WORKING_DIR:-.}"
prune="${PRUNE:-false}"

case "$command" in
  apply|diff|validate|validate-local) ;;
  *) fail_early "Unknown command: '$command' (expected apply|diff|validate|validate-local)" ;;
esac

lane="${LANE:-mikro}"
case "$lane" in
  mikro|node) ;;
  *) fail_early "Unknown lane: '$lane' (expected mikro|node)" ;;
esac
export MOLNOS_LANE="$lane"
printf 'Target lane: %s (mikro = minimal runtime, node = full Node.js compatibility; the deploy is the same either way)\n' "$lane"

if [ "$prune" = 'true' ] && [ "$command" != 'apply' ]; then
  fail_early "prune: 'true' is only valid with command: apply"
fi
case "$prune" in true|false) ;; *) fail_early "prune must be 'true' or 'false', got: '$prune'" ;; esac

if [ ! -d "$workdir" ]; then
  fail_early "working-directory does not exist: '$workdir'"
fi
cd "$workdir" || fail_early "could not cd into working-directory: '$workdir'"
printf 'Working directory: %s\n' "$PWD"

if [ ! -f "$file" ]; then
  fail_early "IaC file not found: '$file' (relative to $PWD)"
fi

if [ -n "${API_URL:-}" ]; then
  export MOLNOS_API_URL="$API_URL"
  printf 'Using MolnOS Core API (from the api-url input): %s\n' "$MOLNOS_API_URL"
elif [ -n "${MOLNOS_API_URL:-}" ]; then
  printf 'Using MolnOS Core API (from the environment): %s\n' "$MOLNOS_API_URL"
else
  printf 'No api-url set — the CLI default (http://localhost:3000) or configured api_url will be used.\n'
fi
[ -n "${SERVICE_ACCOUNT_KEY:-}" ] && export MOLNOS_SERVICE_ACCOUNT_KEY="$SERVICE_ACCOUNT_KEY"
[ -n "${TOKEN:-}" ] && export MOLNOS_TOKEN="$TOKEN"

if [ "$command" != 'validate-local' ] \
  && [ -z "${MOLNOS_TOKEN:-}" ] \
  && [ -z "${MOLNOS_SERVICE_ACCOUNT_KEY:-}" ]; then
  fail_early "No credentials for '$command'. Set the service-account-key input (MOLNOS_SERVICE_ACCOUNT_KEY) or token (MOLNOS_TOKEN), or use command: validate-local."
fi

command -v jq >/dev/null 2>&1 || fail_early "jq is required but was not found on PATH"
command -v molnos >/dev/null 2>&1 || fail_early "molnos CLI not found on PATH (install step failed?)"

case "$command" in
  apply)          set -- iac apply "$file" ;;
  diff)           set -- iac diff "$file" ;;
  validate)       set -- iac validate "$file" ;;
  validate-local) set -- iac validate --local "$file" ;;
esac
[ "$command" = 'apply' ] && [ "$prune" = 'true' ] && set -- "$@" --prune
set -- "$@" --json

tmp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
out="$(mktemp "$tmp/molnos-iac.XXXXXX")" || fail_early 'mktemp failed'
err="$(mktemp "$tmp/molnos-iac.XXXXXX")" || fail_early 'mktemp failed'
trap 'rm -f "$out" "$err"' EXIT INT TERM HUP

printf '+ molnos %s\n' "$*"
molnos "$@" >"$out" 2>"$err"
rc=$?
if [ "$rc" -ne 0 ]; then
  cat "$err" >&2
  printf '::error::molnos iac %s failed (exit %s)\n' "$command" "$rc"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    result="$(jq -c . "$out" 2>/dev/null || true)"
    {
      printf 'success=false\n'
      printf 'result=%s\n' "${result:-}"
      printf 'lane=%s\n' "$lane"
    } >> "$GITHUB_OUTPUT"
  fi
  exit "$rc"
fi

cat "$out"
[ -s "$err" ] && cat "$err" >&2

success=true
if jq -e . "$out" >/dev/null 2>&1; then
  payload_success="$(jq -r 'if has("success") then .success else "absent" end' "$out")"
  if [ "$payload_success" = 'false' ]; then
    success=false
    printf '::error::molnos iac %s reported success:false — some or all resources failed (an apply with failures answers HTTP 207, which the CLI exits 0 for). Inspect the per-resource errors in the payload.\n' "$command"
  fi
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    printf 'success=%s\n' "$success"
    printf 'result=%s\n' "$(jq -c . "$out" 2>/dev/null || printf '')"
    printf 'lane=%s\n' "$lane"
  } >> "$GITHUB_OUTPUT"
fi

[ "$success" = 'true' ]
