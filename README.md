# `molnos` GitHub Action

**Deploy to MolnOS in one step. Apply your `molnos.json` — sites, functions, schemas, everything declared in the file — with `molnos iac apply`.**

Runs the [molnos CLI](https://github.com/molnoscloud/molnos-cli) under the hood. Adds machine-readable output, correct handling of partial failures, and least-surprise defaults for CI.

> [!NOTE]
> You need a `molnos.json` in the repository, and a MolnOS instance the runner can reach (not `localhost:3000`, unless you're on a self-hosted runner in the same network). It deploys everything declared in the file — a file with only a `sites` entry deploys only the site. And `molnos iac apply` can answer `207` while the CLI still exits `0`; this action inspects the payload and fails the job if the payload reports `success: false` (see [Partial failures](#partial-failures)).

> [!NOTE]
> Functional and tested, but not yet on the GitHub Marketplace. Reference it by repository and tag or SHA until it is.

## Setup and usage

Create a service account on your MolnOS instance, then store its key as a secret. Do it however you like — in the Console (**Identity & Access** → service accounts), on the API, or with the CLI:

```bash
# CLI
molnos roles create '{
  "roleId": "deploy-agent",
  "name": "Deploy Agent",
  "description": "IaC apply",
  "permissions": [
    "iac.config.get", "iac.config.create",
    "contexts.context.create", "contexts.context.get",
    "contexts.context.update", "contexts.context.delete",
    "contexts.context.delete-resources",
    "sites.project.create", "sites.project.update",
    "sites.project.list", "sites.project.delete",
    "functions.function.get", "applications.application.list"
  ]
}'
molnos service-accounts create ci-deploy "GitHub Actions deploy" deploy-agent

# Or straight on the API
curl -X POST https://core.example.com/identity/roles -H "Authorization: Bearer $MOLNOS_TOKEN" -H 'Content-Type: application/json' -d '{
  "roleId": "deploy-agent",
  "name": "Deploy Agent",
  "description": "IaC apply",
  "permissions": [
    "iac.config.get", "iac.config.create",
    "contexts.context.create", "contexts.context.get",
    "contexts.context.update", "contexts.context.delete",
    "contexts.context.delete-resources",
    "sites.project.create", "sites.project.update",
    "sites.project.list", "sites.project.delete",
    "functions.function.get", "applications.application.list"
  ]
}'
curl -X POST https://core.example.com/identity/service-accounts -H "Authorization: Bearer $MOLNOS_TOKEN" -H 'Content-Type: application/json' -d '{
  "name": "ci-deploy",
  "description": "GitHub Actions deploy",
  "roles": ["deploy-agent"]
}'
```

The response contains the `apiKey` **once**. Save it as `MOLNOS_SERVICE_ACCOUNT_KEY` in your repository secrets. Extend the role with the permissions your `molnos.json` needs — one create/update permission per resource family you deploy. Note: `prune` additionally calls `functions.function.get` and `applications.application.list` unconditionally, and then needs `delete` on each resource family in the `molnos.json`. If a prune fails with HTTP `500` and `"code":"INTERNAL_ERROR"`, the role is missing one of these.

> [!TIP]
> Run `command: validate-local` on pull requests: no credentials needed, and nothing can touch your instance. One caveat: despite the name, the first run still fetches the published JSON Schema (`https://schemas.molnos.cloud/schema-iac-v2.json`) once before validating offline against it (cached at `~/.molnos/cache/schema-iac-v2.json` after that). On a network-restricted runner the first validation can fail unless the schema is pre-seeded or cached by a previous run.

Minimal use, deploying on every push to main:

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

      - name: Build
        run: npm ci && npm run build   # whatever produces your dist/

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

Source directories are inlined by the CLI at apply time. Dot-directories like `.git` and secret-looking files (`.env*`, `*.pem`, `*.key`) are skipped. Function `source` files are inlined the same way.

## Inputs

### `lane`

`mikro` (default) or `node` — which lane your MolnOS runs on. mikro is the minimal runtime; node is the full-compatibility lane. Pick for how Core runs. See [Node.js vs Mikro](https://docs.molnos.cloud/learn/node-vs-mikro) for the trade-offs. Exported as `MOLNOS_LANE`.

### `command`

One of `apply` (default), `diff`, `validate`, `validate-local`. `apply` applies the configuration. `diff` previews changes without applying. `validate` validates server-side. `validate-local` validates offline against the published JSON Schema plus source-existence checks, no credentials needed (first run still fetches the schema over the network — see the tip above).

### `file`

Path to the IaC file, relative to `working-directory`. Defaults to `molnos.json`.

### `working-directory`

Where the CLI runs, and where `file` and `source` paths resolve from. Defaults to `.`.

### `api-url`

Base URL of your MolnOS Core API, exported as `MOLNOS_API_URL` (e.g. `https://core.example.com`). Defaults to `http://localhost:3000` — on hosted runners you almost always want to set this.

### `service-account-key`

Service account key (`sa.<id>.<key>`), exported as `MOLNOS_SERVICE_ACCOUNT_KEY`. What you want for CI. Pass a secret, not a literal.

### `token`

Session token, exported as `MOLNOS_TOKEN`. Takes precedence over `service-account-key`. Prefer the service account.

### `prune`

`'true'` appends `--prune` to `apply`: resources tracked in the context but absent from `molnos.json` get deleted. Defaults to `'false'`. Only valid with `command: apply`. Never default this on.

### `install-method`

How the CLI is installed. `script` (default) downloads the CLI directly from releases.molnos.cloud — dependable everywhere. `npm` runs `npm install -g molnos` instead, which lets you pin `cli-version` but is best-effort (Node managers like Volta can hijack global installs).

Note there is **no `molnos-cli` package** on the public registry. The CLI ships inside the `molnos` package; its bundled `bin/molnos` is byte-for-byte the same CLI as releases.molnos.cloud. The npm version is the release-bundle version, not the CLI's own version — `molnos@2.8.1` bundles v2.0.23.

### `cli-version`

npm method only. Pins the `molnos` npm package version (the Core release, which bundles the CLI). Defaults to `latest`. With `script` there is no version selection — the CLI on releases.molnos.cloud is always the latest.

### `cli-sha256`

script only. Expected SHA-256 of the downloaded CLI. releases.molnos.cloud publishes no checksums, so pin this if you want integrity verification.

## Outputs

### `success`

`'true'` when the command succeeded **and** the payload did not report `success: false`.

### `result`

The raw JSON payload the CLI printed (compact), e.g. `{"success":true,"results":[...]}`. The per-resource story lives here.

### `lane`

The lane this run targeted (`mikro` or `node`).

## Partial failures

`POST /iac/apply` may answer `207` — some resources applied, some failed — and the CLI exits `0` for any 2xx. So this action reads the payload, not the exit code: `success: false` in the payload fails the step and emits an annotation, even though the CLI exited `0`. Treat anything other than `success: true` as a failed deploy, and read `result` for the per-resource errors.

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

The action is a composite of dependency-free POSIX `sh` scripts. The runner needs `sh`, `curl` (or `npm`), `jq`, and — for the script install method — `sha256sum` or `shasum`. All are preinstalled on GitHub-hosted runners.

```bash
shellcheck --shell=sh scripts/*.sh tests/*.sh
./tests/test-iac.sh       # offline; stubs the molnos CLI
./tests/test-install.sh   # offline; stubs npm/curl for the install paths
./tests/e2e-live.sh       # live; boots an isolated Core + SMTP sink locally
```

`tests/e2e-live.sh` performs a real install, `init`, and `start` of MolnOS Core against a throwaway local instance, signs in through a captured magic-link email, creates the documented deploy-agent role and service account, and runs the full apply matrix against it. It needs the `molnos` CLI, `node`, `curl` and `jq`, writes everything to a temp dir that is removed on success, and deletes the service account and role it created. Set `E2E_HTTP_PORT` / `E2E_SMTP_PORT` to move off the default ports.

## License

MIT — see [LICENSE](./LICENSE). Copyright (c) 2026 Mikael Vesavuori.
