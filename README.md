# `molnos` GitHub Action

**Deploy to MolnOS in one step. Give it your `molnos.json` and it applies the whole configuration — sites, functions, schemas, everything declared in the file — using [`molnos iac apply`](https://github.com/molnoscloud/molnos-cli).**

Uses the [molnos CLI](https://github.com/molnoscloud/molnos-cli) under the hood and adds machine-readable output plus correct handling of partial failures for CI.

_Note that you will need a `molnos.json` in your repository and a MolnOS instance the runner can reach (not `localhost:3000`, unless you are on a self-hosted runner in the same network). The action deploys everything declared in the file — a file with only a `sites` entry deploys only the site. And it can answer `207` with a partial failure while the CLI still exits `0`; this action inspects the payload and fails the job if anything failed (see "Partial failures" below)._

> **Status:** functional and tested, but not yet published to the GitHub Marketplace. Reference it by repository and tag/SHA until it is.

## Setup and usage

There really is not that much to setup! Create a service account on your MolnOS instance, then store its key as a secret.

```bash
molnos roles create '{
  "roleId": "deploy-agent",
  "name": "Deploy Agent",
  "description": "IaC apply",
  "permissions": [
    "iac.config.get", "iac.config.create",
    "contexts.context.create", "contexts.context.get",
    "contexts.context.delete", "contexts.context.delete-resources"
  ]
}'
molnos service-accounts create ci-deploy "GitHub Actions deploy" deploy-agent
```

The response contains the `apiKey` **once** — save it as `MOLNOS_SERVICE_ACCOUNT_KEY` in your repository secrets. Extend the role with the permissions your `molnos.json` needs (for example create permissions for each resource family you deploy).

A hot tip is to run `command: validate-local` on pull requests — it needs no credentials and cannot touch your instance. One nuance: despite the name, "local" isn't fully offline on the first run. The CLI fetches the published JSON Schema (`https://schemas.molnos.cloud/schema-iac-v2.json`) once, caches it at `~/.molnos/cache/schema-iac-v2.json`, and falls back to the cache if the fetch fails — so on a network-restricted runner the first validation can fail unless the schema is pre-seeded or a previous run cached it. Everything after the fetch is fully offline.

Minimal use-case where you want to just deploy on every push to main:

```yml
on:
  push:
    branches: [main]

permissions: read-all

jobs:
  main:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - run: npm ci && npm run build   # whatever produces your dist/
      - name: Deploy to MolnOS
        uses: molnoscloud/molnos-action@v0
        with:
          api-url: https://core.example.com
          service-account-key: ${{ secrets.MOLNOS_SERVICE_ACCOUNT_KEY }}
```

A minimal `molnos.json` deploying a static site from `dist/`:

```json
{
  "$schema": "https://schemas.molnos.cloud/schema-iac-v2.json",
  "version": "1",
  "context": {
    "name": "my-site",
    "intent": "Deploy my static site to MolnOS"
  },
  "resources": {
    "sites": {
      "my-site": {
        "source": "dist"
      }
    }
  },
  "identities": {
    "users": {},
    "serviceAccounts": {}
  }
}
```

Site source directories are inlined by the CLI at apply time (dot-directories like `.git` and secret-looking files such as `.env*`, `*.pem`, `*.key` are skipped). Function `source` files are inlined the same way.

## Optional input arguments

### `lane`

`mikro` (default) or `node` — which MolnOS lane your instance runs on, exposed for clarity and consistency with MolnOS's own runtime terminology. Installation and the deploy itself are **identical either way**: the lane is a property of the machine booting Core, not of the deploy path, and the same bits are sent to your instance either way. Exported to the CLI as `MOLNOS_LANE`. Mikro is the recommended lane everywhere by default.

### `command`

What to run. One of `apply` (default), `diff`, `validate`, `validate-local`. `apply` applies the configuration, `diff` previews it without applying, `validate` validates server-side, `validate-local` validates against the published JSON Schema plus source-existence checks without credentials (see the caveat in "Setup and usage" — the first run still fetches the schema once over the network).

### `file`

Path to the IaC file, relative to `working-directory`. Defaults to `molnos.json`.

### `working-directory`

Directory the CLI runs in, and where `file` and `source` paths resolve. Defaults to `.`.

### `api-url`

Base URL of your MolnOS Core API, exported as `MOLNOS_API_URL` (e.g. `https://core.example.com`). Defaults to the CLI default, `http://localhost:3000` — on hosted runners you almost always want to set this.

### `service-account-key`

Service account key (`sa.<id>.<key>`), exported as `MOLNOS_SERVICE_ACCOUNT_KEY`. This is what you want for CI. Pass a secret, not a literal.

### `token`

Session token, exported as `MOLNOS_TOKEN`. Takes precedence over `service-account-key`. Prefer the service account for automation.

### `prune`

If `'true'`, appends `--prune` to `apply`: resources tracked in the context but absent from `molnos.json` get **deleted**. Defaults to `'false'`. Only valid with `command: apply`. Never default this on.

### `install-method`

How to install the molnos CLI: `script` (default; download the CLI directly from releases.molnos.cloud — dependable everywhere) or `npm` (`npm install -g molnos`; lets you pin `cli-version`, but note that Node managers such as Volta can hijack global installs, so this is best-effort). Note there is **no `molnos-cli` package** on the public registry — the CLI ships inside the `molnos` package (its bundled `bin/molnos` is the same byte-for-byte CLI as releases.molnos.cloud), and the package version is the release-bundle version, not the CLI's own version (e.g. `molnos@2.8.1` bundles CLI v2.0.23).

### `cli-version`

npm only: the dist-tag or version of the `molnos` package to install. Defaults to `latest`. Pin it in production.

### `cli-sha256`

script only: expected SHA-256 of the downloaded CLI. releases.molnos.cloud does not publish checksums, so pin this if you want integrity verification.

## Outputs

### `success`

`'true'` when the command succeeded **and** the payload did not report `success: false`.

### `result`

The raw JSON payload the CLI printed (compact), e.g. `{"success":true,"results":[...]}`. Handy for inspecting per-resource outcomes.

### `lane`

The lane this run targeted (`mikro` or `node`). Informational — the deploy is identical either way.

## Partial failures

`POST /iac/apply` may answer **`207`** with a structured result — some resources applied, some failed — and the CLI exits `0` for any 2xx. This action therefore checks the payload: if it carries `success: false`, the step fails the job and an annotation is emitted, even though the CLI exited `0`. Treat anything that is not `success: true` as a failed deploy and read the `result` output for per-resource errors.

## Example of how to use this action in a workflow

Validate on pull requests, deploy on merge to main:

```yml
on:
  push:
    branches: [main]
  pull_request:

permissions: read-all

jobs:
  main:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7

      - name: Validate IaC on PRs
        if: github.event_name == 'pull_request'
        uses: molnoscloud/molnos-action@v0
        with:
          command: validate-local

      - name: Build
        if: github.ref == 'refs/heads/main'
        run: npm ci && npm run build

      - name: Deploy
        if: github.ref == 'refs/heads/main'
        uses: molnoscloud/molnos-action@v0
        with:
          api-url: https://core.example.com
          service-account-key: ${{ secrets.MOLNOS_SERVICE_ACCOUNT_KEY }}
```

## Testing and development

The action is a composite of dependency-free POSIX `sh` scripts; the only runtime requirements on the runner are `sh`, `curl` (or `npm`), `jq` and — for the script install method — `sha256sum` or `shasum`. All are preinstalled on GitHub-hosted runners.

```bash
shellcheck --shell=sh scripts/*.sh tests/*.sh
./tests/test-iac.sh       # offline; stubs the molnos CLI
./tests/test-install.sh   # offline; stubs npm/curl for the install paths
```

## License

MolnOS License — proprietary, but free to use for any purpose including production and commercial use. See [LICENSE](./LICENSE) and <https://molnos.cloud/agreement>.
