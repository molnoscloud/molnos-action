# Deploy to MolnOS

A GitHub Action that deploys to [MolnOS](https://molnos.cloud) — a self-hosted cloud control plane (functions, databases, object storage, static sites, schemas, IAM) — using declarative [Infrastructure as Code](https://molnos.cloud/docs). It wraps the [`molnos` CLI](https://github.com/molnoscloud/molnos-cli) (`molnos iac apply`) and adds machine-readable output, correct handling of partial failures, and least-surprise defaults for CI.

Because it applies your `molnos.json`, it deploys **everything declared there** — your site, functions, schemas and any other resources — not just one resource type. A `molnos.json` with only a `sites` entry deploys only the site.

> **Status:** the action is functional and tested but not yet published to the GitHub Marketplace. Reference it by repository (see below) until it is.

## Quickstart

```yaml
name: Deploy
on:
  push:
    branches: [main]

permissions: read-all

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7

      - name: Build
        run: npm ci && npm run build   # whatever produces your dist/

      - name: Deploy to MolnOS
        uses: molnoscloud/molnos-action@v1
        with:
          api-url: https://core.example.com
          service-account-key: ${{ secrets.MOLNOS_SERVICE_ACCOUNT_KEY }}
```

Until the action is published you can pin it by Git URL or commit SHA instead of a Marketplace tag, e.g. `uses: molnoscloud/molnos-action@<sha>` or a full `https://github.com/molnoscloud/molnos-action@<sha>` reference.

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

## Authentication

Use a **service account**, not your own login token. Create one on your MolnOS instance:

```bash
molnos roles create '{
  "roleId": "deploy-agent",
  "name": "Deploy Agent",
  "description": "IaC apply within one context",
  "permissions": [
    "iac.config.get", "iac.config.create",
    "contexts.context.create", "contexts.context.get",
    "contexts.context.delete", "contexts.context.delete-resources"
  ]
}'
molnos service-accounts create ci-deploy "GitHub Actions deploy" deploy-agent
```

The response includes the `apiKey` **once** — store it as the `MOLNOS_SERVICE_ACCOUNT_KEY` secret in your repository settings and pass it as `service-account-key`. Extend the role with create/update permissions for each resource family declared in your `molnos.json` (for example site or function permissions). The key looks like `sa.<id>.<key>` and is sent as a Bearer token.

Notes:

- `MOLNOS_TOKEN` (from an interactive `molnos auth login`) also works via the `token` input, and **takes precedence** over `service-account-key`. Prefer the service account for CI.
- Secrets are passed to the CLI through the environment and never appear in command arguments or logs.
- The default `http://localhost:3000` API URL only works on self-hosted runners in the same network as your Core. Hosted GitHub runners must reach your instance over HTTPS — expose it or use a self-hosted runner.
- Built-in roles (`administrator`, `user`) exist but are too coarse for CI; create a dedicated role.

## Partial failures and `207`

`POST /iac/apply` may answer **`207`** with a structured result — some resources applied, some failed — and the CLI exits `0` for any 2xx. This action therefore inspects the response payload: if it carries `success: false`, the step fails the job and an annotation is emitted, even though the CLI exited `0`. Inspect the `result` output (or the step log) for per-resource errors. Treat anything that is not `success: true` as a failed deploy.

## Preview, validate, and prune

`command` selects the IaC subcommand:

| Command | Auth needed | Purpose |
| --- | --- | --- |
| `apply` (default) | yes | Apply the configuration. |
| `diff` | yes | Preview changes without applying. |
| `validate` | yes | Validate server-side (semantics, references). |
| `validate-local` | no | Validate offline against the published JSON Schema plus source-existence checks. Ideal for PRs. |

Example — validate on pull requests, deploy on merge to `main`:

```yaml
- name: Validate on PRs
  if: github.event_name == 'pull_request'
  uses: molnoscloud/molnos-action@v1
  with:
    command: validate-local

- name: Deploy
  if: github.ref == 'refs/heads/main'
  uses: molnoscloud/molnos-action@v1
  with:
    api-url: https://core.example.com
    service-account-key: ${{ secrets.MOLNOS_SERVICE_ACCOUNT_KEY }}
```

`prune: 'true'` appends `--prune` to `apply`: resources tracked in the context but absent from `molnos.json` are **deleted**. Scope it with intent, and never enable it by default.

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `command` | `apply` | `apply` \| `diff` \| `validate` \| `validate-local`. |
| `file` | `molnos.json` | Path to the IaC file, relative to `working-directory`. |
| `working-directory` | `.` | Directory the CLI runs in (sites/functions `source` paths resolve relative to the file). |
| `api-url` | _(CLI default)_ | Base URL of your Core API; exported as `MOLNOS_API_URL`. |
| `service-account-key` | _(none)_ | `sa.<id>.<key>`; exported as `MOLNOS_SERVICE_ACCOUNT_KEY`. Recommended for CI. |
| `token` | _(none)_ | Session token; exported as `MOLNOS_TOKEN`. Takes precedence. |
| `prune` | `false` | `apply` only: pass `--prune` (deletes untracked context resources). |
| `install-method` | `npm` | `npm` (`npm install -g molnos-cli`) or `script` (download from releases.molnos.cloud). |
| `cli-version` | `latest` | npm only: dist-tag/version of `molnos-cli` to install. |
| `cli-sha256` | _(none)_ | script only: expected SHA-256 of the CLI download. Pin this — releases.molnos.cloud does not publish checksums. |

## Outputs

| Output | Description |
| --- | --- |
| `success` | `'true'` when the command succeeded **and** the payload did not report `success: false`. |
| `result` | Raw JSON payload the CLI printed (compact), e.g. `{"success":true,"results":[...]}`. |

## Security

- Pass credentials as inputs from secrets — never as literals in the workflow file.
- Give the service account a dedicated least-privilege role, scoped to the resources you deploy. Rotate keys (`POST /identity/service-accounts/{id}/rotate-key`) and revoke them when the integration is retired.
- Run `command: validate-local` on untrusted pull requests: it needs no credentials and cannot touch your instance.
- The plain-HTTP warning from the CLI is kept intact: do not point `api-url` at an `http://` non-localhost instance — your key would travel unencrypted.

## Development

```bash
shellcheck --shell=sh scripts/*.sh tests/*.sh
./tests/test-iac.sh       # offline; stubs the molnos CLI
./tests/test-install.sh   # offline; stubs npm/curl for the install paths
```

The action is a composite of dependency-free POSIX `sh` scripts; the only runtime requirements on the runner are `sh`, `curl` (or `npm`), `jq` and — for the `script` install method — `sha256sum` or `shasum`. All are preinstalled on GitHub-hosted runners.

## License

MolnOS License — proprietary, but free to use for any purpose including production and commercial use. See [LICENSE](./LICENSE) and <https://molnos.cloud/agreement>.
