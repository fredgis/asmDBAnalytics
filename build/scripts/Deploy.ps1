#Requires -Version 7.0
<#
.SYNOPSIS
Builds, deploys and packages the asmDB Analytical Capabilities Fabric workload.

.DESCRIPTION
Eight phases: validate prerequisites, Azure login and context, Entra app registration,
infrastructure, build, backend deploy, frontend deploy and packaging. Use -WhatIf for a
dry run and -Only to run a single phase. The CDC gateway has its own script,
DeployGateway.ps1, because it lives in the service resource group.

Uploading the package and enabling the workload remain manual Fabric admin steps.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [ValidateSet('all','validate','login','entra','infrastructure','build','backend','frontend','pack')]
    [string]$Only = 'all',

    [string]$SubscriptionId = '',
    [string]$ResourceGroup = '',
    [string]$Location = 'swedencentral',
    # Static Web Apps is not offered in every region: at the time of writing it
    # is limited to centralus, eastus2, westus2, westeurope and eastasia, so it
    # cannot follow $Location into swedencentral. A resource may sit in a
    # different region from its resource group, so the group stays put.
    [string]$StaticWebAppLocation = 'westeurope',
    # The service resource group and VNet, where the CDC gateway lives. The
    # gateway must mount the same Azure Files share the instances write to, so
    # it cannot move to the analytics group. Only the subnet below is created
    # here; nothing existing in the service group is modified.
    [string]$ServiceResourceGroup = '',
    [string]$ServiceVNet = 'asmdb-vnet',
    [string]$BackendSubnet = 'snet-appsvc',
    [string]$BackendSubnetPrefix = '10.20.6.0/24',
    [string]$AppServicePlan = 'plan-asmdb-analytical',
    [string]$BackendAppName = 'asmdb-analytical-backend',
    [string]$StaticWebAppName = 'asmdb-analytical-frontend',
    [string]$CustomDomain = '',
    [string]$EntraAppName = 'asmDB Analytical Capabilities',
    [string]$TenantId = '',
    [string]$AppId = '',
    [string]$BackendUrl = '',
    [string]$FrontendUrl = '',
    [string]$NuGetVersion = '',
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
    # Package for a Workload Hub submission: no placeholders, every support link reachable.
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'deploy-env.ps1')
$DeployEnv = Get-DeployEnv -Require @('ASMDB_SUBSCRIPTION_ID', 'ASMDB_WORKLOAD_RESOURCE_GROUP', 'ASMDB_RESOURCE_GROUP', 'ASMDB_WORKLOAD_DOMAIN')

$BuildRoot = Join-Path $RepoRoot 'build'
$Settings = Get-Content (Join-Path $BuildRoot 'workload.settings.json') -Raw | ConvertFrom-Json
$Versions = Get-Content (Join-Path $BuildRoot 'versions.json') -Raw | ConvertFrom-Json
$WorkloadId = [string]$Settings.workloadId
$AppIdUri = ([string]$Settings.appIdUriTemplate).Replace('{WorkloadId}', $WorkloadId)
$WorkloadDomain = $DeployEnv['ASMDB_WORKLOAD_DOMAIN']

# Explicit parameters win; deploy.env fills in what identifies the environment.
if (-not $SubscriptionId)       { $SubscriptionId = $DeployEnv['ASMDB_SUBSCRIPTION_ID'] }
if (-not $ResourceGroup)        { $ResourceGroup = $DeployEnv['ASMDB_WORKLOAD_RESOURCE_GROUP'] }
if (-not $ServiceResourceGroup) { $ServiceResourceGroup = $DeployEnv['ASMDB_RESOURCE_GROUP'] }
# The frontend must be exactly one label beyond the verified domain: Fabric
# strips the first label and requires the remainder to be a verified domain.
if (-not $CustomDomain)         { $CustomDomain = "fe.$WorkloadDomain" }
if (-not $TenantId -and $DeployEnv.ContainsKey('ASMDB_TENANT_ID')) { $TenantId = $DeployEnv['ASMDB_TENANT_ID'] }
if (-not $AppId -and $DeployEnv.ContainsKey('ASMDB_WORKLOAD_APP_ID')) { $AppId = $DeployEnv['ASMDB_WORKLOAD_APP_ID'] }
if (-not $NuGetVersion)         { $NuGetVersion = [string]$Versions.fabric }

# The App ID URI, the frontend constant APP_ID_URI and the frontend host all
# derive from one verified domain. Two different domains would produce a
# package whose sign-in fails with nothing in the UI.
if ($WorkloadDomain -ne [string]$Settings.verifiedDomain) {
    throw "deploy.env ASMDB_WORKLOAD_DOMAIN ($WorkloadDomain) differs from verifiedDomain in build/workload.settings.json ($($Settings.verifiedDomain)). Change workload.settings.json and APP_ID_URI in Workload/Frontend/src/workload-constants.ts together."
}

$PowerBiServiceAppId = '00000009-0000-0000-c000-000000000000'
# Fabric.Extend is mandatory for a workload. The backend lists lakehouses and
# creates notebooks; the editor runs and schedules them with Item.Execute.All.
$RequiredPowerBiScopes = @('Fabric.Extend', 'Workspace.Read.All', 'Item.Read.All', 'Item.ReadWrite.All', 'Item.Execute.All')
# Microsoft clients that request the workload scope on the user's behalf:
# Power BI, Fabric Client for Workloads and the Power BI Service.
$PreAuthorizedClientIds = @('871c010f-5e61-4fb1-83ac-98610a7e9110', 'd2450708-699c-41e3-8077-b0c8341509aa', $PowerBiServiceAppId)
$WorkloadScopeValue = 'FabricWorkloadControl'

$FrontendRoot = Join-Path $RepoRoot 'Workload\Frontend'
$BackendRoot = Join-Path $RepoRoot 'Workload\Backend'
$LocalRoot = Join-Path $BuildRoot 'local'
$PackageScript = Join-Path $PSScriptRoot 'Package.ps1'

function Write-Phase { param([string]$Number, [string]$Title) Write-Host "`n$('=' * 72)" -ForegroundColor Cyan; Write-Host "Phase $Number - $Title" -ForegroundColor Cyan; Write-Host "$('=' * 72)" -ForegroundColor Cyan }
function Write-Step { param([string]$Message) Write-Host "  -> $Message" -ForegroundColor Green }
function Write-Warn { param([string]$Message) Write-Host "  !  $Message" -ForegroundColor Yellow }
function Write-Ok { param([string]$Message) Write-Host "  OK $Message" -ForegroundColor Green }

function Assert-Command {
    param([string]$Name)
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "$Name is required. Install it before running Deploy.ps1."
    }
    Write-Ok "$Name found"
}

function Invoke-External {
    param(
        [string]$FilePath,
        [string[]]$ArgumentList,
        [string]$Description,
        [switch]$SkipWhenWhatIf
    )
    if ($SkipWhenWhatIf -and $WhatIfPreference) {
        if ($PSCmdlet.ShouldProcess($Description, "$FilePath $($ArgumentList -join ' ')")) { }
        return ''
    }
    Write-Step $Description
    & $FilePath @ArgumentList
    if ($LASTEXITCODE -ne 0) {
        throw "$Description failed with exit code $LASTEXITCODE"
    }
}

function Invoke-Az {
    param(
        [string[]]$ArgumentList,
        [string]$Description,
        [switch]$SkipWhenWhatIf
    )
    Invoke-External 'az' ($ArgumentList + @('--subscription', $SubscriptionId)) $Description -SkipWhenWhatIf:$SkipWhenWhatIf
}

# Graph bodies always go through a file. Passed inline on Windows they reach
# az.cmd via cmd.exe, which strips the double quotes, and Graph then reports
# "Unable to read JSON request payload. Please ensure Content-Type header is
# set" - blaming a header that was correct all along.
function Invoke-GraphPatch {
    param(
        [string]$ObjectId,
        [string]$Body,
        [string]$Description
    )
    $file = Join-Path ([IO.Path]::GetTempPath()) ("graph-{0}.json" -f [Guid]::NewGuid())
    [IO.File]::WriteAllText($file, $Body, (New-Object Text.UTF8Encoding $false))
    try {
        Invoke-External 'az' @('rest','--method','PATCH','--uri',"https://graph.microsoft.com/v1.0/applications/$ObjectId",'--headers','Content-Type=application/json','--body',"@$file") $Description
    } finally { Remove-Item $file -Force -ErrorAction SilentlyContinue }
}

function Invoke-Package {
    param([string]$ResolvedAppId, [string]$OutputDirectory, [switch]$Release)
    $arguments = @{ AppId = $ResolvedAppId; Hostname = $CustomDomain; VerifiedDomain = $WorkloadDomain; Version = $NuGetVersion; OutputDirectory = $OutputDirectory }
    if ($Release) { $arguments.Release = $true }
    return & $PackageScript @arguments
}

function Get-AzAccountTenantId {
    try {
        $account = az account show --subscription $SubscriptionId --output json 2>$null | ConvertFrom-Json
        return [string]$account.tenantId
    } catch {
        if ($WhatIfPreference) { Write-Warn 'Not signed in to Azure; dry run continues.'; return '00000000-0000-0000-0000-000000000000' }
        throw 'Azure CLI is not signed in. Run az login or let the login phase do it.'
    }
}

function Get-AnalyticsResourceGroup {
    try {
        $groupJson = az group show --subscription $SubscriptionId --name $ResourceGroup --output json 2>$null
        if (-not $groupJson) { return $null }
        return ($groupJson | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Assert-AnalyticsResourceGroup {
    if ($ResourceGroup -eq $ServiceResourceGroup) {
        throw "Isolation violation: the workload must not deploy into the service resource group '$ServiceResourceGroup'. Set ASMDB_WORKLOAD_RESOURCE_GROUP to a separate group."
    }
    $group = Get-AnalyticsResourceGroup
    if (-not $group) {
        throw "Resource group '$ResourceGroup' was not found in subscription '$SubscriptionId'. Refusing to create it automatically; create/choose the correct isolated analytics group before deployment."
    }
    Write-Ok "Resource group $ResourceGroup exists in $($group.location) under subscription $SubscriptionId"
    if ($group.location -ne $Location) {
        Write-Warn "Requested location is $Location, but the existing resource group is in $($group.location). Azure resources will be deployed into the existing group."
    }
    return $group
}

function Get-PowerBiScopeId {
    param([string]$ScopeValue)
    $scopeId = az ad sp show --id $PowerBiServiceAppId --query "oauth2PermissionScopes[?value=='$ScopeValue'].id | [0]" -o tsv
    if ([string]::IsNullOrWhiteSpace($scopeId)) { throw "Could not resolve Power BI delegated permission: $ScopeValue" }
    return $scopeId
}

function Test-Phase { param([string]$Phase) return ($Only -eq 'all' -or $Only -eq $Phase) }

if (Test-Phase 'validate') {
    Write-Phase '0' 'Validate prerequisites and local inputs'
    Assert-Command 'node'
    $nodeVersion = (node --version).TrimStart('v')
    if ([version]$nodeVersion -lt [version]'20.0.0') { throw "Node.js 20+ required; found $nodeVersion" }
    Write-Ok "Node.js $nodeVersion"
    if ($PSVersionTable.PSVersion.Major -lt 7) { throw "PowerShell 7+ required; found $($PSVersionTable.PSVersion)" }
    Write-Ok "PowerShell $($PSVersionTable.PSVersion)"
    Assert-Command 'npm'
    Assert-Command 'az'
    if (-not (Test-Path $FrontendRoot)) { throw "Missing frontend: $FrontendRoot" }
    if (-not (Test-Path $BackendRoot)) { throw "Missing backend: $BackendRoot" }
    # Package once with a probe application ID so manifest, route and artwork
    # problems surface now rather than after a ten-minute deployment.
    $probe = Join-Path ([IO.Path]::GetTempPath()) ("asmdb-package-check-{0}" -f [Guid]::NewGuid())
    try {
        $null = Invoke-Package -ResolvedAppId '00000000-0000-4000-8000-000000000001' -OutputDirectory $probe -Release:$Strict
        Write-Ok "Manifests, editor route and catalog artwork are consistent for https://$CustomDomain"
    } finally { Remove-Item $probe -Recurse -Force -ErrorAction SilentlyContinue }
}

if (Test-Phase 'login') {
    Write-Phase '1' 'Azure login and context'
    if ($WhatIfPreference) {
        $null = Get-AzAccountTenantId
    } else {
        try { $null = az account show --output none 2>$null } catch { Invoke-External 'az' @('login') 'Azure interactive login' }
    }
    $resolvedTenant = if ($TenantId) { $TenantId } else { Get-AzAccountTenantId }
    Write-Ok "Tenant: $resolvedTenant"
    $null = Assert-AnalyticsResourceGroup
}

if (Test-Phase 'entra') {
    Write-Phase '2' 'Dedicated Entra app registration'
    $resolvedTenant = if ($TenantId) { $TenantId } else { Get-AzAccountTenantId }
    $redirectUris = @(
        'http://localhost:60006/close',
        "https://app.fabric.microsoft.com/workloadSignIn/$resolvedTenant/$WorkloadId",
        "https://app.powerbi.com/workloadSignIn/$resolvedTenant/$WorkloadId",
        "https://$CustomDomain/close"
    )
    if ($WhatIfPreference) {
        $AppId = if ($AppId) { $AppId } else { '00000000-0000-0000-0000-000000000000' }
        Write-Warn "Would create/update multitenant SPA '$EntraAppName' with PKCE redirects and no client secret."
    } else {
        $existing = az ad app list --display-name $EntraAppName --query '[0]' -o json | ConvertFrom-Json
        if ($existing) {
            $AppId = [string]$existing.appId
            $objectId = [string]$existing.id
            Write-Ok "Using existing Entra app $AppId"
        } else {
            $created = az ad app create --display-name $EntraAppName --sign-in-audience AzureADMultipleOrgs --enable-id-token-issuance true --enable-access-token-issuance true -o json | ConvertFrom-Json
            $AppId = [string]$created.appId
            $objectId = [string]$created.id
            Write-Ok "Created Entra app $AppId"
        }
        $resourceAccess = @()
        foreach ($scope in $RequiredPowerBiScopes) { $resourceAccess += @{ id = (Get-PowerBiScopeId -ScopeValue $scope); type = 'Scope' } }
        $body = @{
            signInAudience = 'AzureADMultipleOrgs'
            spa = @{ redirectUris = $redirectUris }
            identifierUris = @($AppIdUri)
            requiredResourceAccess = @(@{ resourceAppId = $PowerBiServiceAppId; resourceAccess = $resourceAccess })
        } | ConvertTo-Json -Depth 10
        # Pass the body as a file, not inline. On Windows an inline JSON string
        # reaches az.cmd through cmd.exe, which strips the double quotes, and
        # Graph rejects it with "Unable to read JSON request payload".
        Invoke-GraphPatch -ObjectId $objectId -Body $body -Description 'Patch SPA redirects and Fabric delegated permissions'
        Invoke-External 'az' @('ad','app','permission','admin-consent','--id',$AppId) 'Grant admin consent for Fabric delegated permissions'

        # Fabric cannot call the workload unless the app exposes a scope and
        # preauthorises the Fabric clients. These have to be two separate PATCH
        # calls: a scope cannot be preauthorised in the same request that
        # creates it, and Graph rejects the combined body with "has a Permission
        # Id that cannot be found in the AppPermissions sets".
        $existingScope = az ad app show --id $AppId --query "api.oauth2PermissionScopes[?value=='$WorkloadScopeValue'].id | [0]" -o tsv
        $scopeId = if ($existingScope) { $existingScope } else { [Guid]::NewGuid().ToString() }
        if (-not $existingScope) {
            $scopeBody = @{ api = @{ oauth2PermissionScopes = @(@{
                id = $scopeId; value = $WorkloadScopeValue; type = 'User'; isEnabled = $true
                adminConsentDisplayName = 'asmDB Analytical workload control'
                adminConsentDescription = 'Allows Fabric to call the asmDB Analytical workload on behalf of the signed-in user.'
                userConsentDisplayName  = 'asmDB Analytical workload control'
                userConsentDescription  = 'Allows Fabric to call the asmDB Analytical workload on your behalf.'
            }) } } | ConvertTo-Json -Depth 10
            Invoke-GraphPatch -ObjectId $objectId -Body $scopeBody -Description 'Expose the workload OAuth2 scope'
        }
        $preAuthorized = @($PreAuthorizedClientIds | ForEach-Object { @{ appId = $_; delegatedPermissionIds = @($scopeId) } })
        $preAuthBody = @{ api = @{ preAuthorizedApplications = $preAuthorized } } | ConvertTo-Json -Depth 10
        Invoke-GraphPatch -ObjectId $objectId -Body $preAuthBody -Description 'Preauthorise the Fabric and Power BI clients on the exposed scope'

        # The app registration alone is not enough: without a service principal
        # the tenant has no object to consent to or assign roles on.
        $sp = az ad sp show --id $AppId --query id -o tsv 2>$null
        if (-not $sp) { Invoke-External 'az' @('ad','sp','create','--id',$AppId) 'Create the service principal' }
        else { Write-Ok "Service principal already exists ($sp)" }

        # Federated credential so the backend authenticates to Entra as a
        # confidential client using its managed identity, with no stored secret.
        # Skipped when the backend is not yet provisioned; rerun this phase after
        # the infrastructure phase to add it.
        $backendPrincipal = az webapp identity show --resource-group $ResourceGroup --name $BackendAppName --subscription $SubscriptionId --query principalId -o tsv 2>$null
        if ($backendPrincipal) {
            $existingFic = az rest --method GET --uri "https://graph.microsoft.com/v1.0/applications/$objectId/federatedIdentityCredentials" --query "value[?subject=='$backendPrincipal'] | [0].id" -o tsv 2>$null
            if ($existingFic) { Write-Ok 'Federated credential for the backend managed identity already exists' }
            else {
                $ficBody = @{
                    name = 'asmdb-backend-mi'
                    issuer = "https://login.microsoftonline.com/$resolvedTenant/v2.0"
                    subject = $backendPrincipal
                    audiences = @('api://AzureADTokenExchange')
                    description = 'asmDB Analytical backend App Service managed identity'
                } | ConvertTo-Json -Depth 5
                $ficFile = Join-Path ([IO.Path]::GetTempPath()) ("entra-fic-{0}.json" -f [Guid]::NewGuid())
                [IO.File]::WriteAllText($ficFile, $ficBody, (New-Object Text.UTF8Encoding $false))
                try { Invoke-External 'az' @('rest','--method','POST','--uri',"https://graph.microsoft.com/v1.0/applications/$objectId/federatedIdentityCredentials",'--headers','Content-Type=application/json','--body',"@$ficFile") 'Add federated credential for the backend managed identity' }
                finally { Remove-Item $ficFile -Force -ErrorAction SilentlyContinue }
            }
        } else {
            Write-Warn "Backend managed identity not found; run -Only infrastructure first, then rerun -Only entra to add the federated credential."
        }
    }
    Write-Ok "Application ID URI: $AppIdUri"
    Write-Warn "Record ASMDB_WORKLOAD_APP_ID=$AppId in deploy.env for later -Only runs."
}

if (Test-Phase 'infrastructure') {
    Write-Phase '3' "Azure infrastructure in $ResourceGroup"
    $null = Assert-AnalyticsResourceGroup
    Invoke-Az @('appservice','plan','create','--name',$AppServicePlan,'--resource-group',$ResourceGroup,'--location',$Location,'--sku','B1','--is-linux') 'Ensure backend App Service plan' -SkipWhenWhatIf
    # NODE:20-lts was retired from App Service on Linux; 22-lts is the current
    # LTS the platform accepts. Check with `az webapp list-runtimes --os-type
    # linux` before changing this — an unsupported string fails at create time.
    Invoke-Az @('webapp','create','--resource-group',$ResourceGroup,'--plan',$AppServicePlan,'--name',$BackendAppName,'--runtime','NODE:22-lts') 'Ensure backend Web App' -SkipWhenWhatIf
    Invoke-Az @('webapp','identity','assign','--resource-group',$ResourceGroup,'--name',$BackendAppName) 'Enable backend managed identity' -SkipWhenWhatIf
    Invoke-Az @('staticwebapp','create','--name',$StaticWebAppName,'--resource-group',$ResourceGroup,'--location',$StaticWebAppLocation,'--sku','Standard') 'Ensure Static Web App' -SkipWhenWhatIf

    # The CDC gateway runs in an internal Container Apps environment inside the
    # service VNet, on a private IP with no public DNS. App Service can only
    # reach a private address through regional VNet integration - a private
    # endpoint would govern inbound traffic, which is not the direction that
    # needs solving here.
    #
    # This is additive: a new delegated subnet, and outbound integration on our
    # own app. Nothing existing in the service resource group is reconfigured,
    # and the gateway stays off the public internet. Name resolution works
    # because Azure already links the environment's private DNS zone to the
    # VNet, so the App Service resolves the gateway to its private IP once it
    # uses the platform resolver.
    Invoke-Az @('network','vnet','subnet','create','--resource-group',$ServiceResourceGroup,'--vnet-name',$ServiceVNet,'--name',$BackendSubnet,'--address-prefixes',$BackendSubnetPrefix,'--delegations','Microsoft.Web/serverFarms') 'Ensure delegated subnet for backend VNet integration' -SkipWhenWhatIf
    $vnetId = "/subscriptions/$SubscriptionId/resourceGroups/$ServiceResourceGroup/providers/Microsoft.Network/virtualNetworks/$ServiceVNet"
    Invoke-Az @('webapp','vnet-integration','add','--resource-group',$ResourceGroup,'--name',$BackendAppName,'--vnet',$vnetId,'--subnet',$BackendSubnet) 'Integrate the backend into the service VNet' -SkipWhenWhatIf
    Invoke-Az @('webapp','config','set','--resource-group',$ResourceGroup,'--name',$BackendAppName,'--vnet-route-all-enabled','true') 'Route backend outbound traffic through the VNet' -SkipWhenWhatIf
    $BackendUrl = if ($BackendUrl) { $BackendUrl } else { "https://$BackendAppName.azurewebsites.net" }
    $FrontendUrl = if ($FrontendUrl) { $FrontendUrl } else { "https://$CustomDomain" }
    Write-Ok "Backend URL: $BackendUrl"
    Write-Ok "Frontend URL: $FrontendUrl"
}

if (Test-Phase 'build') {
    Write-Phase '4' 'Build backend and frontend'
    $BackendUrl = if ($BackendUrl) { $BackendUrl } else { "https://$BackendAppName.azurewebsites.net" }
    Push-Location $BackendRoot
    try {
        Invoke-External 'npm' @('ci','--no-audit','--no-fund') 'Install backend dependencies' -SkipWhenWhatIf
        Invoke-External 'npm' @('run','build') 'Build backend' -SkipWhenWhatIf
    } finally { Pop-Location }
    Push-Location $FrontendRoot
    try {
        # The frontend bakes the backend URL in at build time, so it must be
        # built after the backend URL is known.
        $env:VITE_API_URL = $BackendUrl
        $env:ASMDB_WORKLOAD_API = $BackendUrl
        Invoke-External 'npm' @('ci','--no-audit','--no-fund') 'Install frontend dependencies' -SkipWhenWhatIf
        Invoke-External 'npm' @('run','build') "Build frontend with API URL $BackendUrl" -SkipWhenWhatIf
    } finally { Remove-Item Env:\VITE_API_URL, Env:\ASMDB_WORKLOAD_API -ErrorAction SilentlyContinue; Pop-Location }
}

if (Test-Phase 'backend') {
    Write-Phase '5' 'Deploy backend'
    $zipPath = Join-Path $LocalRoot 'backend.zip'
    $stageDir = Join-Path $LocalRoot 'backend-stage'
    if ($PSCmdlet.ShouldProcess($zipPath, 'Create backend deployment zip')) {
        if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
        if (Test-Path $stageDir) { Remove-Item $stageDir -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $stageDir | Out-Null

        # Ship a self-contained payload and keep the platform's build out of it.
        # Server-side build fails here because the build script is `tsc` and
        # typescript is a devDependency, which Oryx does not install; and
        # zipping the working tree swept in ~96 MB of development node_modules.
        # So: the already-built dist, plus production dependencies only.
        foreach ($item in @('dist', 'package.json', 'package-lock.json', '.npmrc')) {
            $source = Join-Path $BackendRoot $item
            if (-not (Test-Path $source)) { throw "Backend payload is missing $item; run the build first." }
            Copy-Item $source (Join-Path $stageDir $item) -Recurse -Force
        }
        Push-Location $stageDir
        try { Invoke-External 'npm' @('ci','--omit=dev','--no-audit','--no-fund') 'Install backend production dependencies' -SkipWhenWhatIf }
        finally { Pop-Location }

        Compress-Archive -Path (Join-Path $stageDir '*') -DestinationPath $zipPath -Force
    }
    Invoke-Az @('webapp','config','appsettings','set','--resource-group',$ResourceGroup,'--name',$BackendAppName,'--settings','SCM_DO_BUILD_DURING_DEPLOYMENT=false','WEBSITE_RUN_FROM_PACKAGE=0') 'Disable server-side build' -SkipWhenWhatIf
    Invoke-Az @('webapp','config','set','--resource-group',$ResourceGroup,'--name',$BackendAppName,'--startup-file','node dist/index.js') 'Set backend startup command' -SkipWhenWhatIf
    Invoke-Az @('webapp','deploy','--resource-group',$ResourceGroup,'--name',$BackendAppName,'--src-path',$zipPath,'--type','zip') 'Deploy backend zip' -SkipWhenWhatIf
}

if (Test-Phase 'frontend') {
    Write-Phase '6' 'Deploy frontend'
    $token = if ($WhatIfPreference) { '<dry-run-token>' } else { az staticwebapp secrets list --subscription $SubscriptionId --name $StaticWebAppName --resource-group $ResourceGroup --query 'properties.apiKey' -o tsv }
    if (-not $token) { throw 'Could not retrieve Static Web App deployment token.' }
    Push-Location $FrontendRoot
    # The package must be fully qualified and pinned. `npx swa` resolves to an
    # unrelated third-party package of that name on the public registry, which
    # fails with "unknown arguments" - and is a supply-chain hazard, since a
    # short generic name is exactly what gets squatted.
    try { Invoke-External 'npm' @('exec','--yes','--package=@azure/static-web-apps-cli@2.1.0','--','swa','deploy','dist','--deployment-token',$token,'--env','production','--no-use-keychain') 'Deploy frontend with SWA CLI' -SkipWhenWhatIf }
    finally { Pop-Location }
}

if (Test-Phase 'pack') {
    Write-Phase '7' 'Build and validate the uploadable workload package'
    if (-not $AppId -or $AppId -eq '00000000-0000-0000-0000-000000000000') {
        throw 'The workload application ID is unknown. Run -Only entra first or set ASMDB_WORKLOAD_APP_ID in deploy.env.'
    }
    if ($PSCmdlet.ShouldProcess($PackageScript, "Package $WorkloadId $NuGetVersion for https://$CustomDomain")) {
        $package = Invoke-Package -ResolvedAppId $AppId -OutputDirectory (Join-Path $BuildRoot 'out') -Release:$Strict
        Write-Ok "Package: $package"
        Write-Host "UPLOAD: $package - upload this file in Fabric (OneLake catalog > Govern > Configurations > Workloads > Publish > Upload workload)."
    }
}

Write-Host "`nDeployment script finished. Manual steps remain: upload the .nupkg, activate it, grant the workspace identity Key Vault Secrets User." -ForegroundColor Cyan
