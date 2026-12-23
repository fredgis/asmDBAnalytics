# How Fabric hosts asmDB Analytical Capabilities

Choosing **New item > asmDB Sync Hub** creates a workspace item, not a sync. The item stores links and their lineage. Each link has its own notebook, and a job is one execution of that notebook. The [Microsoft Fabric Extensibility Toolkit](https://learn.microsoft.com/fabric/extensibility-toolkit/extensibility-toolkit-overview) supplies the host and client contract.

| Part | In this project | Who owns it |
| --- | --- | --- |
| Workload | `Org.AsmdbAnalytical`, hosting type `FERemote` | An administrator publishes its package in the tenant. |
| Custom item | `Org.AsmdbAnalytical.SyncHub` | An operator creates a Sync Hub in a workspace. |
| Editor | `/sync-hub/<item-id>` | The publisher hosts the static site over HTTPS. |
| Backend | `/health`, `/api/*` | The publisher runs it on App Service. |
| Execution | A `RunNotebook` job on a generated notebook | Fabric runs Spark, with or without the editor open. |

## Repository layout

| Path | Contents |
| --- | --- |
| [`Workload/Manifest`](../Workload/Manifest) | `WorkloadManifest.xml`, `Product.json`, the SyncHub item manifests and the catalog artwork. The application ID and host are placeholders. |
| [`Workload/Frontend`](../Workload/Frontend) | Vite, React and Fluent UI editor, styled with the Fabric UX theme tokens. [`workload-constants.ts`](../Workload/Frontend/src/workload-constants.ts) must agree with the manifests. |
| [`Workload/Backend`](../Workload/Backend) | Express token broker and `/api/sync` relay, with Vitest tests. |
| [`Workload/Gateway`](../Workload/Gateway) | Go CDC gateway, its tests and its container image. |
| [`notebooks`](../notebooks) | The PySpark sync template and `render.py`. |
| [`tests`](../tests) | pytest suite for the template's CDC logic. |
| [`build/scripts`](../build/scripts) | `Package.ps1`, `Deploy.ps1`, `DeployGateway.ps1` and `artwork.py`. |
| [`build/artwork`](../build/artwork) | HTML sources of the banners, the Get started card and the carousel. |
| [`docs/mockup`](mockup/index.html) | The original design target, a self-contained page. |

## From New item to an open editor

1. The operator chooses **New item > asmDB Sync Hub**. Fabric owns the naming dialog and creates the item.
2. On success, Fabric sends `item.onCreationSuccess`. The [worker](../Workload/Frontend/src/index.worker.ts) opens `/sync-hub/<item-id>`. On failure, it shows a notification instead.
3. Fabric embeds the [editor](../Workload/Frontend/src/index.ui.tsx) in an iframe. The editor starts in **Light**. **System** follows the Fabric theme and its changes, and **Dark** forces the dark theme. The browser keeps the choice when storage is allowed.
4. The editor takes the item ID from the route, resolves the workspace through `itemCrud.getItem` and reads the item definition.

The static host must serve `index.html` for `/sync-hub/<item-id>`. [`staticwebapp.config.json`](../Workload/Frontend/public/staticwebapp.config.json) does it for Azure Static Web Apps and [`_redirects`](../Workload/Frontend/public/_redirects) for Netlify-style hosts. With nginx:

```nginx
location /assets/ { try_files $uri =404; }
location / { try_files $uri /index.html; }
```

## What the item stores

The `FERemote` client exposes no usable file API for workload state, so the editor writes the item definition with `itemCrud.updateItemDefinition`. It owns two parts, each a Base64 payload:

| Part | Contents |
| --- | --- |
| `links.json` | One entry per link: source and target names and IDs, prefix, decoder, notebook ID and name, notebook status, schedule ID and the last creation error |
| `lineage/graph.json` | Database and lakehouse nodes, and one edge per link |

Base64 is a transport encoding, not encryption. The definition holds identifiers and names, not rows or tokens. Deleting the item deletes these parts and leaves the notebooks, schedules and tables in place. The lineage survives a deleted database or a lakehouse the reader can no longer see, because it is written down rather than rebuilt.

The watermark is the exception. It lives in the Delta table's own properties, written by the notebook right after the data it describes.

## Which action does what

| Action | What it changes | Starts Spark? |
| --- | --- | --- |
| **Create link** | Saves the link and its edge, then asks the backend to create the notebook | No |
| **Fetch CDC sample**, **Preview CDC** | Reads one bounded page through the backend | No |
| **Run now** | Requests one `RunNotebook` job | Yes |
| **Save schedule** | Creates or updates a native schedule on the notebook | At the scheduled time |
| **Disable** | Disables that schedule | No |
| **Delete link** | Deletes the notebook, then the link and its edge | No |
| **Refresh** | Rereads databases, lakehouses, links and job history | No |

## Who calls what

| Caller | Token | Calls |
| --- | --- | --- |
| Editor to backend | Frontend token for the workload scope `FabricWorkloadControl` | `/health`, `/api/databases`, `/api/lakehouses`, `/api/notebooks`, `/api/cdc/{id}/preview` |
| Backend to asmDB Cloud | On-behalf-of the user | The user's databases. The backend keeps the `premium` ones. |
| Backend to Fabric | On-behalf-of the user, Fabric audience | Lakehouses in the workspace, notebook creation and its long-running operation |
| Editor to Fabric | Frontend token with `Item.Execute.All` and `Item.ReadWrite.All` | Run, schedules, job history and notebook deletion |
| Notebook to backend | Gateway token read from Key Vault | `/api/sync/cdc`, `/api/sync/snapshot` |

The backend authenticates to Entra with a federated credential on its managed identity. It never falls back to a service identity: if the on-behalf-of exchange fails, the request fails, and asmDB Cloud stays the only authority on who sees which database. Requests are rate limited per client: 60 per minute for databases and lakehouses, 30 for previews, 20 for notebook creation and 240 for `/api/sync`.

Every backend response, errors included, carries `Cache-Control: no-store` and the [Helmet](https://helmetjs.github.io/) security headers, with a `default-src 'none'; frame-ancestors 'none'` content security policy. CORS admits the editor origin and the Fabric and Power BI hosts without credentials: callers send bearer tokens, never cookies.

## Scheduling a Notebook

The SDK's `itemSchedule` client serves the custom item types a workload declares. A Notebook is a first-party item, so the editor calls the Fabric REST API with a Fabric-audience token:

```text
POST  /v1/workspaces/{ws}/items/{nb}/jobs/RunNotebook/schedules
PATCH /v1/workspaces/{ws}/items/{nb}/jobs/RunNotebook/schedules/{id}
GET   /v1/workspaces/{ws}/items/{nb}/jobs/RunNotebook/schedules
POST  /v1/workspaces/{ws}/items/{nb}/jobs/RunNotebook/instances
GET   /v1/workspaces/{ws}/items/{nb}/jobs/instances
```

Four details decide whether Fabric accepts a schedule. `localTimeZoneId` is a Windows identifier. `startDateTime` and `endDateTime` are required in practice. Timestamps carry no trailing `Z`. An hourly cadence is `Cron` with `interval: 60`, in minutes. **Run now** returns *202 Accepted* with an empty body, so the editor reads the job list back. The job history includes runs started by a schedule or from the portal, which is what keeps link states honest.

## Versions and local checks

[`versions.json`](../build/versions.json) records independent values:

| Setting | Value | What it identifies |
| --- | --- | --- |
| `product` | `0.1.0` | Editor and backend packages |
| `fabric` | `1.1.0` | Catalog package. Each upload must be higher than the installed one. |
| `manifestSchema` | `2.0.0` | XML manifest format |
| `uxContract` | `1.100` | Frontend JSON contract |

On pushes and pull requests, [CI](../.github/workflows/ci.yml) runs with read-only repository access and no Azure or Fabric credentials. It tests the notebook template, vets and tests the gateway, tests and builds the backend, lints, tests, type-checks and builds the editor, audits npm dependencies at the high severity threshold and builds a reference package with a test identity. It deploys nothing. [Dependabot](../.github/dependabot.yml) is set up for npm, Go modules, the gateway's base image, pip and GitHub Actions, but opens no pull requests. Raise `open-pull-requests-limit` above 0 to receive weekly updates.

To reproduce CI locally with Node.js 22, Go 1.25 and Python 3.12, from the repository root:

```powershell
python -m pip install -r .\build\requirements-ci.txt
pwsh .\Verify.ps1
```

The backend overrides `qs` to 6.16 or later for CVE-2026-82417 and CVE-2026-82562. Keep Express on version 4 and install with `npm ci` so the override applies to every copy.

## Scope

This is an independent workload for asmDB, not a Microsoft product or certification. It syncs analytics on a cadence of minutes, in one direction, from premium databases only. The lineage it draws belongs to the workload: Fabric offers no API for a custom workload to contribute edges, so Fabric's own lineage view does not show them.

The editor follows the [Fabric UX system](https://aka.ms/fabricux): Fabric theme tokens, Fluent UI controls and Segoe UI, light by default with System and Dark. Status always pairs a color with a word. The catalog banner leaves its left side to the title Fabric draws there.

## Attribution

The packaging approach adapts [FabricPRA](https://github.com/fredgis/FabricPRA) and [Parloa Lens](https://github.com/fredgis/ParloaLensDemo) under the [MIT license](../LICENSE). The editor uses the Fabric workload client SDK, Microsoft Fabric UX theme tokens, Fluent UI and React. The artwork uses Fabric item icons from `@fabric-msft/svg-icons` and the asmDB logo. [Third-party notices](../THIRD-PARTY-NOTICES.txt)

Microsoft Fabric, OneLake and Azure are trademarks of Microsoft Corporation. The source code license does not grant trademark rights or imply endorsement.
