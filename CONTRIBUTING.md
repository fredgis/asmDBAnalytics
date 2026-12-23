# Contributing to asmDB Analytical Capabilities

Every part of the workload can be built and tested without an Azure account or a Fabric tenant. A real sync needs both, plus an asmDB Cloud service. Fork the repository, clone your fork and create a branch with `git switch -c feature/your-feature`.

## Run the checks

Use Node.js 22, Go 1.25, Python 3.12 and PowerShell 7. From the repository root:

```powershell
python -m pip install -r .\build\requirements-ci.txt
pwsh .\Verify.ps1
```

This runs the same steps as CI: the notebook template tests, `go vet` and `go test` for the gateway, the backend tests and build, the editor lint, tests, type-check and build, and a reference package with a test identity. It contacts no tenant. Never upload the reference package.

## Work on one part

| Part | Commands | Notes |
| --- | --- | --- |
| Notebook template | `python -m pytest tests` | After changing `notebooks/sync_template.py`, run `npm run generate:notebook-template` in `Workload/Backend` and commit both files. A backend test fails if the embedded copy drifts. |
| CDC gateway | `go test ./...` in `Workload/Gateway` | The process refuses to start on a writable share. The tests cover the read-only check, gaps, torn tails, resets and snapshot pinning. |
| Backend | `npm ci`, `npm test` in `Workload/Backend` | To run it, copy `.env.example` to `.env`, then `npm run build` and `node --env-file=.env dist/index.js`. |
| Editor | `npm ci`, `npm test`, `npm run lint` in `Workload/Frontend` | `npm run dev` serves `http://127.0.0.1:60006`. Set `ASMDB_WORKLOAD_API` to your backend for the `/api` proxy. |

A browser tab is not a Fabric host. Outside an iframe, the development build renders the editor with a stand-in client that returns no token, so you see the layout and the not-configured states, not data. Use an installed item to check sign-in, consent and real data.

## Working with the code

- Keep source, documentation and screenshots in English.
- The workload name, item type and editor route appear in [`workload.settings.json`](build/workload.settings.json), the manifests and [`workload-constants.ts`](Workload/Frontend/src/workload-constants.ts). `Package.ps1` refuses to build if they disagree.
- Fabric sandboxes the iframe without `allow-forms`. Use `type="button"` and explicit handlers, never native form submission.
- Keep the rules the tests pin: `from` is exclusive, the watermark follows the data, `cdc_gap` is an error and never an empty page, a `RESET` seeds from a pinned snapshot, and a row that fails to decode is kept.
- In the editor, a timeout is not a failure. Distinguish no data, not configured and request failed. Pair every status color with a word. Show a real number or an explicit dash, never a plausible placeholder.
- Use strict TypeScript and match the surrounding formatting.

## Refresh the artwork

The banners, the Get started card and the carousel are HTML pages in [`build/artwork`](build/artwork), rendered by headless Chromium:

```powershell
python -m pip install -r .\build\requirements-artwork.txt
python -m playwright install chromium
python .\build\scripts\artwork.py
```

Render on Windows, where Segoe UI is installed. The carousel frames the screenshots in `docs/images` and crops each one to the editor, so the Fabric navigation and workspace names stay out of the package. If you add a slide, add it to `GALLERY` in [`artwork.py`](build/scripts/artwork.py) and to `slideMedia` in `Product.json`. Fabric accepts 15 assets at most. Take screenshots with example names, never with customer data.

## Before opening a pull request

Explain what the operator did, what went wrong and how to reproduce the corrected behavior. Include screenshots for interface changes and state which checks used local tests, the standalone page or a real tenant. Update the affected guide.

Keep tokens, connection strings, tenant and subscription IDs, `deploy.env` and generated packages out of commits and logs. Use a public handle and a GitHub `noreply` address for author and committer.
