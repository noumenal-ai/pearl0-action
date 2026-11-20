# Pearl0 pre-flight gate

A GitHub Action that fails a pull request when the change widens a blast radius, endangers a protected service or operation, or adds a single point of failure.
It runs `pearl0` on the runner.
Nothing leaves the runner.

## Use

Pin the action to a full commit SHA, not a tag.

```yaml
name: pearl0 pre-flight gate
on: { pull_request: {} }
jobs:
  blast-radius:
    runs-on: ubuntu-latest
    permissions: { contents: read, pull-requests: write, security-events: write }
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }
      - name: Manifests before this change
        run: git show "origin/${{ github.base_ref }}:k8s/app.yaml" > before.yaml
      - id: gate
        uses: noumenal-ai/pearl0-action@<full commit sha>   # v0.5.2
        with:
          graph: pearl0/production.p0      # the graph production runs today (pearl0 watch, import or reduce)
          before: before.yaml
          after: k8s/app.yaml
          policy: pearl0-policy.yaml
          license-file: pearl0.lic
      - name: Upload SARIF to code scanning
        if: always()
        uses: github/codeql-action/upload-sarif@v3
        with: { sarif_file: pearl0.sarif }
```

The gate writes `pearl0-report.md`, `pearl0-report.json` and `pearl0.sarif`, adds the report to the job summary, and comments on the pull request when `comment` is `true`.
The output `result` is `PASS` or `FAIL`.

## What runs, and how it is verified

Before the action runs anything it downloads, it checks three things:

1. `SHA256SUMS.sig` verifies against the release public keys pinned in this action (input `release-keys`).
2. The binary matches its line in `SHA256SUMS`.
3. For the release this version of the action pins (`version`, default `0.5.2`), the binary also matches the checksum in `pins.txt`, which ships inside the action and not on the download server.

If any check fails, the job stops before the binary runs.
The check is `pearl0-verify-release.sh` in this repository, the same script customers use to verify a release offline.
It needs only bash, OpenSSL 3 and `sha256sum`, all present on GitHub-hosted Ubuntu runners.

## Runners without internet access

- Mirror the release (the binaries, `SHA256SUMS` and `SHA256SUMS.sig`) to an internal HTTPS server and set `download-base` to it.
  The same signature and checksum checks run against the mirror.
- Or put the binary on the runner and pass `binary`, with `binary-sha256` set to its checksum from the signed `SHA256SUMS`.
  Without `binary-sha256`, a given binary must match this action's pinned checksum for `version`, otherwise the action refuses to run it.

## Inputs

| Input | Default | Meaning |
|---|---|---|
| `graph` | required | The graph production runs today (`.p0`) |
| `candidate` | | A candidate graph, if an earlier step built one |
| `before`, `after` | | Kubernetes manifests before and after the change |
| `add-edges` | | CSV of `caller,callee` dependencies the change adds |
| `exclude` | | Comma-separated workloads the map leaves out on purpose (a load generator, the telemetry pipeline); the list `pearl0 discover` recorded in the graph is read without this |
| `policy` | `pearl0-policy.yaml` | Limits, protected services and operations, owners |
| `topology` | | `topology.json` from `pearl0 topology` |
| `engine` | `auto` | `auto`, `core` or `envelope` |
| `license-file` | | Path to `pearl0.lic` |
| `version` | `0.5.2` | The pearl0 release to download |
| `download-base` | `https://downloads.noumenal.world/pearl0` | Release download location, or your mirror |
| `release-keys` | pinned | Release public keys (hex) the signature must verify against |
| `binary`, `binary-sha256` | | Use a binary already on the runner, with its expected checksum |
| `comment` | `true` | Post the report on the pull request |

## License

The action, its scripts and the `pearl0` binary it downloads are under the Pearl0 End User License Agreement, see `LICENSE`.
Pearl0 is a licensed product: pass your licence file with `license-file`, and write to sales@noumenal.world for one.
