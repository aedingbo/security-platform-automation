<#
.SYNOPSIS
  Packs a version of the siteagent test package and (optionally) uploads it to the site's private package source.

.DESCRIPTION
  Builds the .nupkg with built-in .NET zip support, so the laptop needs no extra tools.
  A .nupkg is a zip file holding the package description (.nuspec) and its install scripts.
  Output: pipelines/patch/out/siteagent.<version>.nupkg plus a .sha256 file with its fingerprint.
  -Broken swaps in agent-broken.ps1 to make the bad package for the test.
  -Upload copies it to the S3 bucket from `terraform output packages_bucket`.

.EXAMPLE
  .\build-package.ps1 -Version 1.1.0 -Upload
  .\build-package.ps1 -Version 1.2.0 -Broken -Upload
#>
param(
    [Parameter(Mandatory)][string]$Version,
    [switch]$Broken,
    [switch]$Upload,
    [string]$AwsProfile = "lab",
    [string]$Region = "us-east-2"
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

$root   = Resolve-Path "$PSScriptRoot\..\.."
$srcDir = Join-Path $root "infra\windows\packages\siteagent"
$outDir = Join-Path $PSScriptRoot "out"
$id     = "siteagent"
$nupkg  = Join-Path $outDir "$id.$Version.nupkg"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
if (Test-Path $nupkg) { Remove-Item $nupkg -Force }

$utf8 = [System.Text.UTF8Encoding]::new($false)
$nuspec = (Get-Content (Join-Path $srcDir "$id.nuspec") -Raw).Replace("__VERSION__", $Version)
$agentFile = if ($Broken) { "agent-broken.ps1" } else { "agent.ps1" }

# Files inside the package: zip path => content
$entries = [ordered]@{
    "$id.nuspec"                     = $nuspec
    "tools/chocolateyinstall.ps1"    = Get-Content (Join-Path $srcDir "tools\chocolateyinstall.ps1") -Raw
    "tools/chocolateyuninstall.ps1"  = Get-Content (Join-Path $srcDir "tools\chocolateyuninstall.ps1") -Raw
    "tools/agent.ps1"                = Get-Content (Join-Path $srcDir "tools\$agentFile") -Raw
    # Packaging bookkeeping that NuGet-format readers expect
    "[Content_Types].xml"            = '<?xml version="1.0" encoding="utf-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml" /><Default Extension="nuspec" ContentType="application/octet" /><Default Extension="ps1" ContentType="application/octet" /></Types>'
    "_rels/.rels"                    = "<?xml version=`"1.0`" encoding=`"utf-8`"?><Relationships xmlns=`"http://schemas.openxmlformats.org/package/2006/relationships`"><Relationship Type=`"http://schemas.microsoft.com/packaging/2010/07/manifest`" Target=`"/$id.nuspec`" Id=`"R1`" /></Relationships>"
}

$zip = [System.IO.Compression.ZipFile]::Open($nupkg, [System.IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($name in $entries.Keys) {
        $entry  = $zip.CreateEntry($name, [System.IO.Compression.CompressionLevel]::Optimal)
        $writer = [System.IO.StreamWriter]::new($entry.Open(), $utf8)
        $writer.Write($entries[$name])
        $writer.Dispose()
    }
}
finally { $zip.Dispose() }

$hash = (Get-FileHash $nupkg -Algorithm SHA256).Hash
Set-Content -Path "$nupkg.sha256" -Value $hash -NoNewline
$label = if ($Broken) { "BROKEN (test only)" } else { "good" }
Write-Host "Built $id $Version [$label]  sha256 $hash"

if ($Upload) {
    $terraform = (Get-Command terraform -ErrorAction SilentlyContinue).Source
    if (-not $terraform) { $terraform = "C:\Program Files\Terraform\terraform.exe" }
    Push-Location (Join-Path $root "infra\terraform\site")
    $bucket = (& $terraform output -raw packages_bucket)
    Pop-Location
    if (-not $bucket) { throw "No packages_bucket output. Run terraform apply in infra/terraform/site first." }
    $aws = "C:\Program Files\Amazon\AWSCLIV2\aws.exe"
    & $aws s3 cp $nupkg "s3://$bucket/$id/$id.$Version.nupkg" --profile $AwsProfile --region $Region --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Upload failed" }
    Write-Host "Uploaded to s3://$bucket/$id/$id.$Version.nupkg"
}
