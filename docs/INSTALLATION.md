# Install asmDB Analytical Capabilities

The publisher deploys four things: the CDC gateway next to the asmDB Cloud share, a backend and a static editor in a separate resource group, and a dedicated Entra application. A Fabric administrator then uploads the workload package. Each workspace that syncs data needs access to the Key Vault that holds the gateway token.

No script in this repository runs by itself. `Deploy.ps1` and `DeployGateway.ps1` support `-WhatIf`, and `Package.ps1` only writes a file.

## Before you start

| Requirement | Why |
| --- | --- |
| PowerShell 7, Azure CLI, Node.js 20 or later with npm | Deployment scripts, backend and editor builds |
| Python 3.11+ and Go 1.25+ | Only to run the tests locally. ACR Tasks builds the gateway image. |
| A running asmDB Cloud service: internal Container Apps environment, Azure Files NFS share, container registry | The gateway mounts the share the instances write to |
| A separate resource group for the workload, created in advance | The scripts refuse to create it and refuse the service group |
| A verified custom domain in Entra and a DNS zone you control | The editor host and the App ID URI derive from it |
| Rights to register an application and grant admin consent | The workload app needs delegated Fabric permissions |
| A Fabric administrator and capacity where the tenant allows additional workloads | Upload and activation are portal-only steps |

Copy `deploy.env.example` to `deploy.env` at the repository root and fill it in. It names one tenant, one subscription and your resource groups. It is ignored by Git and the scripts refuse to run without it.

The workload is `Org.AsmdbAnalytical` and its item type is `Org.AsmdbAnalytical.SyncHub`. Fabric reserves the workload name at the first upload, so decide it before then. A cross-tenant Workload Hub listing would use the `[Publisher].[Workload]` form.

## The order matters

Most mistakes below fail without naming their cause.

```mermaid
flowchart TD
  gw[1 · Deploy the CDC gateway] --> infra[2 · Create the backend and the static site]
  infra --> entra[3 · Register the Entra application]
  entra --> build[4 · Build with the backend URL]
  build --> be[5 · Deploy the backend]
  build --> fe[6 · Deploy the editor on the custom domain]
  be --> pack[7 · Package]
  fe --> pack
  pack --> upload[8 · Upload and activate · manual]
  upload --> ws[9 · Grant each workspace the vault · manual]
```

| Mistake | Symptom |
| --- | --- |
| Wrong application ID in the package | The workload loads and sign-in fails with nothing in the editor |
| Editor host two labels below the verified domain | Upload fails with *Frontend Uri domain … is not in the tenant domains list*, naming a domain nobody typed |
| Editor built before the backend URL is known | The bundle calls the wrong API and looks deployed |
| Host without the SPA fallback | Fabric opens a blank editor panel |
| Vault in access-policy mode | The role assignment is ignored and the notebook gets a bare 403 |
| Notebook scheduled natively for production | Works for months, then stops when its owner changes role |

## 1. Deploy the CDC gateway

```powershell
pwsh .\build\scripts\DeployGateway.ps1 -WhatIf
pwsh .\build\scripts\DeployGateway.ps1
```

The script deploys only new resources into the service resource group, `ASMDB_RESOURCE_GROUP`:

- It refuses to continue unless the Container Apps environment is internal. On a public environment the same request would publish the gateway on the internet.
- It copies the NFS registration of the instance share as a new **read-only** environment storage, `asmdb-data-ro`. The writable registration is not modified.
- It builds the image with ACR Tasks and deploys `asmdb-cdc-gateway` with one replica, 0.25 vCPU and the share mounted at `/mnt/asmdb`.
- It reuses the existing bearer token on a redeploy, so consumers keep working. Pass `-GatewayToken` to rotate it deliberately.

The script prints the internal URL and the token. Store the token in Key Vault as described in [step 9](#9-grant-each-workspace-the-vault), then clear your terminal history.

## 2–6. Deploy the backend and the editor

`Deploy.ps1` runs eight phases. Run them one at a time the first time:

```powershell
pwsh .\build\scripts\Deploy.ps1 -Only validate
pwsh .\build\scripts\Deploy.ps1 -Only infrastructure
pwsh .\build\scripts\Deploy.ps1 -Only entra
pwsh .\build\scripts\Deploy.ps1 -Only build
pwsh .\build\scripts\Deploy.ps1 -Only backend
pwsh .\build\scripts\Deploy.ps1 -Only frontend
```

**validate** checks the tools and packages the manifests once with a probe identity, so a route or artwork problem shows up before the deployment.

**infrastructure** creates a Linux App Service plan and a Node.js 22 web app with a managed identity, a Static Web App, and a delegated subnet `snet-appsvc` in the service VNet. It integrates the backend into that VNet and routes all outbound traffic through it. Nothing that already exists in the service group is changed, and the gateway stays private.

**entra** creates or updates the multitenant SPA `asmDB Analytical Capabilities`. It has no client secret.

| Setting | Value |
| --- | --- |
| Redirect URIs | `https://<host>/close`, `https://app.fabric.microsoft.com/workloadSignIn/<tenant>/Org.AsmdbAnalytical`, the same on `app.powerbi.com`, and `http://localhost:60006/close` |
| Application ID URI | `https://<verified-domain>/fe/be/Org.AsmdbAnalytical/1`. The host is the verified domain itself. |
| Exposed scope | `FabricWorkloadControl`, preauthorized for Power BI, Fabric Client for Workloads and the Power BI Service |
| Delegated Fabric permissions | `Fabric.Extend`, `Workspace.Read.All`, `Item.Read.All`, `Item.ReadWrite.All`, `Item.Execute.All` |
| Federated credential | Trusts the backend's managed identity, audience `api://AzureADTokenExchange` |

The phase grants admin consent for these permissions. It adds the federated credential only once the backend exists, so rerun `-Only entra` after `infrastructure` if needed. Record the application ID as `ASMDB_WORKLOAD_APP_ID` in `deploy.env`.

**build** installs and builds both packages. The editor bakes the backend URL in at build time, so it is built after the backend URL is known.

**backend** deploys the compiled backend with production dependencies only and disables the server-side build.

**frontend** deploys `Workload/Frontend/dist` with a pinned Static Web Apps CLI. `staticwebapp.config.json` serves `index.html` for `/sync-hub/<item-id>`, the route Fabric opens.

### Attach the custom domain

Fabric strips the first label of the editor host and requires the rest to be a verified domain. Use exactly one label, such as `fe.example.com`.

1. Create a CNAME from `fe` to the Static Web App's default hostname at your DNS provider.
2. Check it from a public resolver: `Resolve-DnsName fe.example.com -Type CNAME -Server 8.8.8.8`.
3. Attach it with `az staticwebapp hostname set --name <site> --resource-group <rg> --hostname fe.example.com`, then wait until `az staticwebapp hostname list` shows **Ready**.
4. Check that `/`, `/sync-hub` and `/close` all return 200 over HTTPS.

### Configure the backend

The infrastructure and backend phases do not set the runtime configuration that [`config.ts`](../Workload/Backend/src/config.ts) reads. Set it before you test:

| Setting | Value |
| --- | --- |
| `PORT`, `WEBSITES_PORT` | `5010` |
| `WEBSITE_DNS_SERVER` | `168.63.129.16`, so the backend resolves the gateway's private name |
| `ASMDB_WL_ENTRA_TENANT_ID`, `ASMDB_WL_ENTRA_CLIENT_ID` | Your tenant and the workload application ID |
| `ASMDB_WL_USE_MANAGED_IDENTITY` | `true`. The backend signs its on-behalf-of requests with the federated credential. |
| `ASMDB_WL_APP_ID_URI` | The Application ID URI. Without it, tokens for that audience get a 401. |
| `ASMDB_ALLOWED_ORIGINS` | `https://fe.example.com`. The editor calls the API from its own origin, not from a Fabric one. |
| `ASMDB_CLOUD_API` | The asmDB Cloud API, by default `https://www.asmdb.cloud/api/v1` |
| `ASMDB_GATEWAY_URL`, `ASMDB_GATEWAY_TOKEN` | The gateway's internal URL and its raw bearer token |
| `ASMDB_KEY_VAULT_URL`, `ASMDB_KEY_VAULT_SECRET_NAME` | The vault and secret every generated notebook reads, by default `asmdb-gateway-token` |
| `ASMDB_NOTEBOOK_GATEWAY_URL` | `https://<backend>.azurewebsites.net/api/sync`. Notebooks read the change log through the backend. [Why](ARCHITECTURE.md#reaching-the-gateway-from-spark) |

The backend keeps its copy of the gateway token as an application setting, not a Key Vault reference: the vault accepts private traffic only, and App Service has no private path to it. `ASMDB_WL_ENTRA_CLIENT_SECRET` replaces the managed identity for local development only. [`.env.example`](../Workload/Backend/.env.example) lists every setting.

`https://<backend>.azurewebsites.net/health` returns `{"status":"ok","version":"0.1.0"}` once the backend starts, with the version from the backend's `package.json`. A missing required setting stops the process before it serves anything.

## 7. Package

```powershell
pwsh .\build\scripts\Package.ps1 -AppId <workload-app-id> -Hostname fe.example.com
```

`Deploy.ps1 -Only pack` does the same with the values from `deploy.env`. The script binds the application ID and the host into a copy of the manifests. It checks that the workload, item, editor route, frontend constants and artwork agree, that the banner is 1920 x 240, and that every image is a PNG under 1.5 MB. It writes `build/out/Org.AsmdbAnalytical.1.1.0.nupkg` and its SHA-256 file. The tracked manifests keep their placeholders.

If your verified domain is not `asmdb.cloud`, change `verifiedDomain` in [`workload.settings.json`](../build/workload.settings.json) and `APP_ID_URI` in [`workload-constants.ts`](../Workload/Frontend/src/workload-constants.ts) together. The package refuses to build if they disagree.

For a Workload Hub submission, add `-Release`. It refuses example hosts and placeholders and requires every support link to answer over HTTPS. GitHub answers 404 for a private repository, so the repository must be public or the pages must be hosted elsewhere.

## 8. Upload and activate

1. As a Fabric administrator, open **OneLake catalog > Govern > Configurations > Workloads > Publish > Upload workload**. Select the `.nupkg`, not the checksum.
2. Choose `Org.AsmdbAnalytical`, select the version, then **Add**. Confirm that it is active in the tenant and enabled for the capacity.
3. In a workspace, choose **New item > asmDB Sync Hub** and check that the editor opens and lists your databases.

![The workload's page in the Fabric Workload Hub with the asmDB Sync Hub item type, publisher links, the Get started card and the At a glance carousel](images/workload-hub.png)

## 9. Grant each workspace the vault

Every generated notebook reads the gateway token from the vault in `ASMDB_KEY_VAULT_URL`, as the identity that runs it.

1. Create the vault with RBAC authorization: `az keyvault create --name <vault> --resource-group <rg> --enable-rbac-authorization true`. Store the token with `az keyvault secret set --vault-name <vault> --name asmdb-gateway-token --value <token>`.
2. Enable the [workspace identity](https://learn.microsoft.com/fabric/security/workspace-identity) in the workspace settings. Use its object **ID**, not the application ID, for Azure roles.
3. Grant it **Key Vault Secrets User** on the vault. Read-only is all the notebook needs.
4. Create a [managed private endpoint](https://learn.microsoft.com/fabric/security/security-managed-private-endpoints-overview) from the workspace to the vault, subresource `vault`. Approve it in Azure and wait for **Approved** in Fabric. Keep public access disabled.
5. Grant the same role to people who use **Run now** or save a native schedule. Their runs read the secret as them.

```powershell
$vaultId = az keyvault show --name <vault> --query id -o tsv
az role assignment create --assignee-object-id <workspace-identity-object-id> `
  --assignee-principal-type ServicePrincipal --role 'Key Vault Secrets User' --scope $vaultId
```

`--assignee-object-id` with an explicit principal type avoids a Graph lookup that fails intermittently for a principal created moments earlier.

## Schedule for production

A native notebook schedule runs as the user who created or last updated it. A pipeline activity runs as the pipeline's last-modified user, unless its connection uses **Workspace Identity**. Only that last form survives people changing roles.

1. A Fabric administrator enables **Tenant settings > Developer settings > Service principals can call Fabric public APIs**. It is off by default.
2. In the workspace, create a **Data pipeline** with a **Notebook** activity that points at the generated notebook.
3. Set the activity's connection to **Workspace Identity**. It defaults to the last-modified user without saying so.
4. Schedule the pipeline, and disable any native schedule on the same notebook in the editor.

Check the first pipeline run: Fabric attributes it to the workspace identity, not to you.

## Upgrade

| Change | What to do |
| --- | --- |
| Editor or backend code | `Deploy.ps1 -Only build`, then `-Only backend` or `-Only frontend`. Reopen the items. No new package is needed. |
| Catalog text, artwork, endpoint or manifest | Raise `fabric` in [`versions.json`](../build/versions.json) and `Version` in `WorkloadManifest.xml`, package, and upload the higher version. |
| Notebook template | Run `npm run generate:notebook-template` in `Workload/Backend` and deploy the backend. Existing notebooks keep their code: delete and recreate the link, or update the notebook in Fabric after review. |

Keep `Org.AsmdbAnalytical` and `SyncHub` unchanged. Package 1.1.0 is the first from this repository. It replaces the catalog artwork and links of 1.0.1 and changes no item behavior.

## Privacy

The Sync Hub item stores database names and IDs, lakehouse names and IDs, prefixes, decoders, notebook IDs and lineage edges. It stores no rows and no tokens. The notebook stores no secret: it reads the gateway token at run time.

Rows leave asmDB Cloud only to reach the customer's lakehouse. The gateway and the backend relay change frames and snapshots without storing them. In the reference deployment, those frames cross the backend's public TLS endpoint, protected by the gateway token. Treat the Delta tables, notebook outputs and run logs as customer data. Restrict who can edit the notebooks: code running as an identity with vault access can read the token.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| **asmDB Sync Hub** is missing from **New item** | The package is active in the tenant and enabled for the workspace capacity. |
| The editor panel is blank | `/sync-hub` returns 200 on the editor host, and the item's `editor.path` matches `SYNC_HUB_EDITOR_PATH`. |
| Sign-in fails without a message | The package's application ID, the redirect URIs, `Fabric.Extend` consent and the preauthorized clients. |
| The header shows the backend as unavailable | `ASMDB_ALLOWED_ORIGINS` includes the editor origin, and `/health` answers. |
| Requests return 401 | `ASMDB_WL_APP_ID_URI` is set to the Application ID URI. |
| No premium databases | The user can reach asmDB Cloud and owns premium databases. The backend never falls back to a service identity. |
| **CDC preview** reports an unavailable dependency | The backend's VNet integration, route-all and `WEBSITE_DNS_SERVER`. From the App Service console, `curl https://<gateway>/healthz` must answer `{"status":"ok"}` from a private address. |
| A run fails with `System_Cancelled_Session_Statements_Failed` or an `SSLError` | The notebook calls the gateway directly. Set `ASMDB_NOTEBOOK_GATEWAY_URL` to the backend's `/api/sync` and recreate the link. |
| Key Vault returns 403 | The vault is in RBAC mode, the identity that ran the notebook holds **Key Vault Secrets User**, and the private endpoint is approved. |
| A pipeline run fails at the secret read | The tenant setting for service principals, and the activity connection set to **Workspace Identity**. |
| A run fails with `FullReloadUnavailable` | Retention trimmed frames that the table still needs, and the notebook refuses to rebuild from a partial log. There is no automatic recovery yet. Trim a change log only after every linked table has caught up. |
| A link stays **Planned** | Nothing runs its notebook. Run it once or schedule it. |

[Microsoft publishing requirements](https://learn.microsoft.com/fabric/extensibility-toolkit/publishing-requirements-general) · [Publish a workload](https://learn.microsoft.com/fabric/extensibility-toolkit/tutorial-publish-workload) · [First sync](QUICKSTART.md)
