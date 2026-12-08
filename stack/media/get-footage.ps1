# Downloads the camera footage (not stored in the repo). See ATTRIBUTION.md for the source and license.
$ErrorActionPreference = "Stop"
$url = "https://upload.wikimedia.org/wikipedia/commons/d/d2/DiagonalCrosswalkYongeDundas.webm"
$out = Join-Path $PSScriptRoot "source.webm"
if (Test-Path $out) { Write-Host "Footage already downloaded: $out"; return }
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $out -Headers @{ "User-Agent" = "site-security-lab/1.0" }
Write-Host ("Downloaded {0:N1} MB to {1}" -f ((Get-Item $out).Length / 1MB), $out)
