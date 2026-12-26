#!/bin/sh
# Installs the molnos CLI for the current job.
# Inputs (environment):
#   INSTALL_METHOD  script (default) | npm
#   CLI_VERSION     npm dist-tag or version, default 'latest'
#   CLI_SHA256      script: optional expected SHA-256 of the download
set -eu

fail() { printf '::error::%s\n' "$1"; exit 1; }

method="${INSTALL_METHOD:-script}"

# Puts DIR on PATH for this step and (inside GitHub Actions) for later steps.
ensure_on_path() {
  case ":$PATH:" in
    *":$1:"*) ;;
    *) export PATH="$1:$PATH"
       if [ -n "${GITHUB_PATH:-}" ]; then printf '%s\n' "$1" >> "$GITHUB_PATH"; fi ;;
  esac
}

case "$method" in
  npm)
    command -v npm >/dev/null 2>&1 || fail "npm not found — install Node.js or use install-method: script"
    version="${CLI_VERSION:-latest}"
    # NOTE: on npm the CLI ships inside the 'molnos' package (bin/molnos).
    # There is no 'molnos-cli' package on the public registry. The npm
    # package version is the release bundle version, not the CLI's own
    # version (at the time of writing, molnos@2.8.1 bundles CLI v2.0.23).
    printf 'Installing molnos@%s via npm...\n' "$version"
    if ! npm install -g "molnos@${version}"; then
      if command -v sudo >/dev/null 2>&1; then
        printf 'Retrying global npm install with sudo...\n'
        sudo npm install -g "molnos@${version}" || fail "npm install -g molnos@${version} failed"
      else
        fail "npm install -g molnos@${version} failed"
      fi
    fi
    npm_bin="$(npm prefix -g 2>/dev/null)/bin"
    [ -d "$npm_bin" ] && ensure_on_path "$npm_bin"
    ;;
  script)
    command -v curl >/dev/null 2>&1 || fail "curl not found"
    dest_dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/molnos-action-bin"
    dest="$dest_dir/molnos"
    mkdir -p "$dest_dir"
    printf 'Downloading the latest molnos CLI from releases.molnos.cloud...\n'
    curl -fsSL --retry 3 --retry-delay 2 -o "$dest" https://releases.molnos.cloud/molnos || fail "download from releases.molnos.cloud failed"
    if [ -n "${CLI_SHA256:-}" ]; then
      printf 'Verifying SHA-256...\n'
      if command -v sha256sum >/dev/null 2>&1; then
        printf '%s  %s\n' "$CLI_SHA256" "$dest" | sha256sum -c - >/dev/null || fail "SHA-256 mismatch for downloaded CLI"
      elif command -v shasum >/dev/null 2>&1; then
        printf '%s  %s\n' "$CLI_SHA256" "$dest" | shasum -a 256 -c - >/dev/null || fail "SHA-256 mismatch for downloaded CLI"
      else
        fail "no sha256sum or shasum available to verify cli-sha256"
      fi
    else
      printf '::warning::No cli-sha256 pinned — the downloaded CLI was not integrity-checked. Pin cli-sha256 to verify it.\n'
    fi
    chmod 755 "$dest"
    # PATH changes via GITHUB_PATH only apply to later steps, so also fix this step
    ensure_on_path "$dest_dir"
    ;;
  *)
    fail "Unknown install-method: '$method' (expected 'npm' or 'script')"
    ;;
esac

command -v molnos >/dev/null 2>&1 || fail "molnos is not on PATH after installation"
molnos version || true
