#Requires -Version 7.0
<#
.SYNOPSIS
Builds the Fabric workload package (.nupkg) for asmDB Analytical Capabilities.

.DESCRIPTION
Binds the Entra application ID and the frontend host into a copy of the manifests,
checks that the workload, item, editor route and artwork agree, and writes a
deterministic .nupkg plus its SHA-256 file. The tracked manifests keep their
placeholders. Nothing is uploaded or deployed.

.EXAMPLE
pwsh ./build/scripts/Package.ps1 -AppId <workload-app-id> -Hostname fe.example.com

.EXAMPLE
pwsh ./build/scripts/Package.ps1 -AppId <workload-app-id> -Hostname fe.example.com -Release
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$AppId,
    # Frontend host, exactly one DNS label below the verified Entra domain.
    [Parameter(Mandatory)][string]$Hostname,
    [ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    # Defaults to verifiedDomain in build/workload.settings.json.
    [string]$VerifiedDomain,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '..\out'),
    # Workload Hub submission: refuse placeholders and check every support link over HTTPS.
    [switch]$Release
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$manifest = Join-Path $root 'Workload\Manifest'
$versions = Get-Content (Join-Path $root 'build\versions.json') -Raw | ConvertFrom-Json
$settings = Get-Content (Join-Path $root 'build\workload.settings.json') -Raw | ConvertFrom-Json
$name = [string]$settings.workloadId
$type = [string]$settings.itemName
if (!$VerifiedDomain) { $VerifiedDomain = [string]$settings.verifiedDomain }

if ($AppId -eq [guid]::Empty) { throw 'Enter the workload application (client) ID, not the all-zero placeholder.' }
$Hostname = $Hostname.ToLowerInvariant()
$VerifiedDomain = $VerifiedDomain.ToLowerInvariant()
# Fabric strips the first label of the frontend host and requires the rest to be a
# verified tenant domain, so fe.workload.example.com fails at upload.
if ($Hostname -notmatch '^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.(.+)$' -or $Matches[1] -cne $VerifiedDomain -or
    $Hostname -match '\.(azurestaticapps\.net|azurewebsites\.net|azurecontainerapps\.io|onmicrosoft\.com)$') {
    throw "Expected a frontend host exactly one label below the verified domain '$VerifiedDomain' (for example fe.$VerifiedDomain), without scheme or path."
}

$workloadXml = Get-Content (Join-Path $manifest 'WorkloadManifest.xml') -Raw
[xml]$workload = $workloadXml
$w = $workload.WorkloadManifestConfiguration.Workload
if ($w.Version -ne $versions.fabric -or $workload.WorkloadManifestConfiguration.SchemaVersion -ne $versions.manifestSchema) {
    throw 'WorkloadManifest.xml and build/versions.json disagree on the package version or schema.'
}
if (!$Version) { $Version = $versions.fabric }
if ([version]$Version -lt [version]$versions.fabric) { throw 'Fabric package downgrade refused.' }
$w.Version = $Version
$cloud = $w.RemoteServiceConfiguration.CloudServiceConfiguration
$cloud.AADFEApp.AppId = $AppId.ToString()
$cloud.Endpoints.ServiceEndpoint.Url = "https://$Hostname"

$productJson = Get-Content (Join-Path $manifest 'Product.json') -Raw
$product = $productJson | ConvertFrom-Json
$itemJson = Get-Content (Join-Path $manifest "items\$type\${type}Item.json") -Raw
$item = $itemJson | ConvertFrom-Json
$itemXml = Get-Content (Join-Path $manifest "items\$type\${type}Item.xml") -Raw
$be = ([xml]$itemXml).ItemManifestConfiguration.Item
$constants = Get-Content (Join-Path $root 'Workload\Frontend\src\workload-constants.ts') -Raw
$frontendWorkload = [regex]::Match($constants, 'WORKLOAD_ID\s*=\s*"([^"]+)"').Groups[1].Value
$frontendEditor = [regex]::Match($constants, 'SYNC_HUB_EDITOR_PATH\s*=\s*"([^"]+)"').Groups[1].Value
$frontendAppIdUri = [regex]::Match($constants, 'APP_ID_URI\s*=\s*"([^"]+)"').Groups[1].Value
$expectedAppIdUri = ([string]$settings.appIdUriTemplate).Replace('{WorkloadId}', $name)

# A mismatch here is silent in Fabric: a blank editor panel, or an item that never opens.
if ($w.WorkloadName -cne $name -or $w.HostingType -cne 'FERemote' -or $be.Workload.WorkloadName -cne $name -or
    $be.TypeName -cne "$name.$type" -or $item.name -cne $type -or $frontendWorkload -cne $name -or
    $item.editor.path -cne $frontendEditor -or $product.createExperience.cards[0].itemType -cne $type -or
    $product.homePage.recommendedItemTypes[0] -cne $type -or $product.version -ne $item.version -or
    $item.version -ne $versions.uxContract -or ([xml]$itemXml).ItemManifestConfiguration.SchemaVersion -ne $versions.manifestSchema -or
    $item.icon.name -ne $item.activeIcon.name -or $item.createItemDialogConfig.onCreationSuccess.action -ne 'item.onCreationSuccess' -or
    $item.createItemDialogConfig.onCreationFailure.action -ne 'item.onCreationFailure') {
    throw 'Workload, item, editor route, frontend constants and creation card must agree.'
}
if ($frontendAppIdUri -cne $expectedAppIdUri) {
    throw "APP_ID_URI in workload-constants.ts ('$frontendAppIdUri') must equal $expectedAppIdUri from build/workload.settings.json."
}

$links = @($product.productDetail.supportLink.PSObject.Properties | ForEach-Object { [string]$_.Value.url })
$links += @($product.homePage.learningMaterials | ForEach-Object { [string]$_.link })
foreach ($url in $links) {
    $uri = $null
    if (![uri]::TryCreate($url, 'Absolute', [ref]$uri) -or $uri.Scheme -ne 'https') { throw "Not an HTTPS link in Product.json: $url" }
}
foreach ($slide in $product.productDetail.slideMedia) {
    if ($slide.mediaType -eq 1 -and $slide.source -notmatch '^https://(www\.youtube\.com/embed/[^/?#]+|player\.vimeo\.com/video/\d+)') {
        throw "Videos must be YouTube or Vimeo embed URLs: $($slide.source)"
    }
}
if ($Release) {
    if (($productJson + $workloadXml) -match 'REPLACE-ME' -or $Hostname -match '(^|\.)example\.(com|org|net|test)$') {
        throw 'Release packages cannot carry placeholders or example hosts.'
    }
    # The Workload Hub requires every support link to answer 200-399 to an anonymous caller.
    # GitHub answers 404 for a private repository, so the repository must be public first.
    foreach ($url in $links | Sort-Object -Unique) {
        try { $status = (Invoke-WebRequest -Uri $url -Method Head -MaximumRedirection 5 -TimeoutSec 20 -SkipHttpErrorCheck).StatusCode }
        catch { throw "Support link unreachable: $url" }
        if ($status -lt 200 -or $status -gt 399) { throw "Support link returned HTTP ${status}: $url" }
    }
}

$entries = [ordered]@{
    'BE/WorkloadManifest.xml' = $workload.OuterXml
    "BE/${type}Item.xml" = $itemXml
    'FE/Product.json' = $productJson
    "FE/${type}Item.json" = $itemJson
    "$name.nuspec" = @"
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://schemas.microsoft.com/packaging/2010/07/nuspec.xsd">
  <metadata>
    <id>$name</id><version>$Version</version><authors>asmDB</authors>
    <description>asmDB Analytical Capabilities: sync premium asmDB databases into Fabric lakehouse Delta tables through generated notebooks.</description>
    <license type="expression">MIT</license><requireLicenseAcceptance>false</requireLicenseAcceptance>
    <projectUrl>https://github.com/fredgis/asmDBAnalytics</projectUrl>
  </metadata>
</package>
"@
    '[Content_Types].xml' = @'
<?xml version="1.0" encoding="utf-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="xml" ContentType="application/xml" />
  <Default Extension="json" ContentType="application/json" />
  <Default Extension="png" ContentType="image/png" />
  <Default Extension="nuspec" ContentType="application/octet" />
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml" />
</Types>
'@
    '_rels/.rels' = @"
<?xml version="1.0" encoding="utf-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Type="http://schemas.microsoft.com/packaging/2010/07/manifest" Target="/$name.nuspec" Id="R1" />
</Relationships>
"@
}

function Get-PngSize([byte[]]$Bytes) {
    # PNG stores the width and height in big-endian order at byte offset 16.
    $width = [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($Bytes, 16))
    $height = [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($Bytes, 20))
    return @($width, $height)
}

$banner = [IO.Path]::GetFileName([string]$product.productDetail.image.source)
$cards = @($product.homePage.learningMaterials | ForEach-Object { [IO.Path]::GetFileName([string]$_.image) })
$slides = @($product.productDetail.slideMedia | Where-Object mediaType -eq 0 | ForEach-Object { [IO.Path]::GetFileName([string]$_.source) })
$icons = @($product.icon.name, $product.favicon, $item.icon.name, $item.activeIcon.name) | ForEach-Object { [IO.Path]::GetFileName([string]$_) }
foreach ($match in [regex]::Matches(($productJson + $itemJson), '"assets/([A-Za-z0-9_-]+\.png)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique) {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $manifest "assets\$match"))
    if ($bytes.Length -gt 1500000 -or $bytes.Length -lt 24 -or [BitConverter]::ToString($bytes, 0, 8) -ne '89-50-4E-47-0D-0A-1A-0A') {
        throw "Invalid or oversized PNG: $match"
    }
    $width, $height = Get-PngSize $bytes
    if ($match -eq $banner -and ($width -ne 1920 -or $height -ne 240)) { throw "The catalog banner must be 1920x240, got ${width}x$height." }
    if (($match -in $cards -or $match -in $slides) -and $width * 9 -ne $height * 16) { throw "$match must be 16:9, got ${width}x$height." }
    if ($match -in $icons -and ($width -ne $height -or $width -lt 240)) { throw "$match must be a square of at least 240 pixels, got ${width}x$height." }
    $entries["FE/Assets/$match"] = $bytes
}
if (@($entries.Keys | Where-Object { $_ -like 'FE/Assets/*' }).Count -gt 15 -or [Text.Encoding]::UTF8.GetByteCount($productJson) -ge 50KB) {
    throw 'Fabric accepts at most 15 assets and a Product.json under 50 KB.'
}

$out = [IO.Directory]::CreateDirectory($OutputDirectory).FullName
$target = Join-Path $out "$name.$Version.nupkg"
$stream = [IO.MemoryStream]::new()
try {
    $zip = [IO.Compression.ZipArchive]::new($stream, 'Create', $true)
    try {
        foreach ($key in $entries.Keys) {
            $entry = $zip.CreateEntry($key)
            $entry.LastWriteTime = [DateTimeOffset]::Parse('2000-01-01T00:00:00Z')
            $data = $entries[$key]
            if ($data -is [string]) { $data = [Text.Encoding]::UTF8.GetBytes($data) }
            $part = $entry.Open()
            try { $part.Write($data, 0, $data.Length) } finally { $part.Dispose() }
        }
    } finally { $zip.Dispose() }
    [IO.File]::WriteAllBytes($target, $stream.ToArray())
} finally { $stream.Dispose() }
$checksum = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
"$checksum  $([IO.Path]::GetFileName($target))" | Set-Content -LiteralPath "$target.sha256" -Encoding ascii
if (!$Release -and $productJson -match 'REPLACE-ME') { Write-Warning 'Product.json still has placeholder links. Use -Release before a Workload Hub submission.' }
Write-Output $target
