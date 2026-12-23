#Requires -Version 7.0
<#
.SYNOPSIS
Runs the same checks as CI, without Azure or Fabric credentials.

.DESCRIPTION
Tests the notebook template, the CDC gateway, the backend and the editor, then
builds a reference package with a test identity and inspects it. Nothing is
deployed and the reference package must never be uploaded.
#>
[CmdletBinding()]
param([switch]$SkipInstall, [switch]$PackageOnly, [switch]$KeepReferencePackage)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-Native([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Command $($Arguments -join ' ') failed with exit code $LASTEXITCODE" }
}

function Invoke-Step([string]$Name, [string]$Directory, [scriptblock]$Body) {
    Write-Host "`n==> $Name" -ForegroundColor Cyan
    Push-Location (Join-Path $PSScriptRoot $Directory)
    try { & $Body } finally { Pop-Location }
}

$versions = Get-Content (Join-Path $PSScriptRoot 'build\versions.json') -Raw | ConvertFrom-Json
foreach ($project in 'Workload\Frontend', 'Workload\Backend') {
    foreach ($file in 'package.json', 'package-lock.json') {
        if ((Get-Content (Join-Path $PSScriptRoot "$project\$file") -Raw | ConvertFrom-Json -AsHashtable).version -ne $versions.product) {
            throw "$project\$file does not match the product version in build/versions.json."
        }
    }
}

if (!$PackageOnly) {
    Invoke-Step 'Notebook template' '.' { Invoke-Native python @('-m', 'pytest', 'tests', '-q', '-p', 'no:cacheprovider') }
    Invoke-Step 'CDC gateway' 'Workload\Gateway' {
        Invoke-Native go @('vet', './...')
        Invoke-Native go @('test', './...')
    }
    Invoke-Step 'Backend' 'Workload\Backend' {
        if (!$SkipInstall) { Invoke-Native npm @('ci', '--no-audit', '--no-fund') }
        Invoke-Native npm @('test')
        Invoke-Native npm @('run', 'build')
    }
    Invoke-Step 'Editor' 'Workload\Frontend' {
        if (!$SkipInstall) { Invoke-Native npm @('ci', '--no-audit', '--no-fund') }
        Invoke-Native npm @('run', 'lint')
        Invoke-Native npm @('test')
        Invoke-Native npm @('run', 'build')
    }
}

Write-Host "`n==> Reference package (test identity, never upload)" -ForegroundColor Cyan
$testId = [guid]'00000000-0000-4000-8000-000000000001'
$file = & (Join-Path $PSScriptRoot 'build\scripts\Package.ps1') -AppId $testId -Hostname 'fe.example.test' -VerifiedDomain 'example.test' -OutputDirectory (Join-Path $PSScriptRoot 'build\check')
$zip = [IO.Compression.ZipFile]::OpenRead($file)
try {
    foreach ($key in 'BE/WorkloadManifest.xml', 'BE/SyncHubItem.xml', 'FE/Product.json', 'FE/SyncHubItem.json', 'FE/Assets/asmdb.png', 'FE/Assets/banner.png', '[Content_Types].xml', '_rels/.rels', 'Org.AsmdbAnalytical.nuspec') {
        if (!$zip.GetEntry($key)) { throw "Missing $key" }
    }
    if ($zip.Entries.FullName -match '\.(js|map|env|ts|py)$') { throw 'The package must contain manifests and artwork only.' }
    $reader = [IO.StreamReader]::new($zip.GetEntry('BE/WorkloadManifest.xml').Open())
    try { [xml]$manifest = $reader.ReadToEnd() } finally { $reader.Dispose() }
    $workload = $manifest.WorkloadManifestConfiguration.Workload
    $cloud = $workload.RemoteServiceConfiguration.CloudServiceConfiguration
    if ($cloud.AADFEApp.AppId -ne $testId -or $cloud.Endpoints.ServiceEndpoint.Url -ne 'https://fe.example.test') { throw 'Deployment inputs were not applied.' }
    if ($workload.Version -ne $versions.fabric) { throw 'Unexpected package version.' }
    if ((Get-FileHash -LiteralPath $file).Hash -ne (Get-Content -LiteralPath "$file.sha256" -Raw).Split(' ')[0]) { throw 'Package digest mismatch.' }
    Write-Host "$([IO.Path]::GetFileName($file)): $($zip.Entries.Count) entries, test identity bound, digest verified."
} finally {
    $zip.Dispose()
    if (!$KeepReferencePackage) { Remove-Item -LiteralPath $file, "$file.sha256" }
}
