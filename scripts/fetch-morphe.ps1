$ErrorActionPreference = "Stop"

$release = Invoke-RestMethod `
  -Headers @{ "User-Agent" = "MorphePortableBuilder" } `
  -Uri "https://api.github.com/repos/MorpheApp/morphe-desktop/releases/latest"

$asset = $release.assets | Where-Object { $_.name -like "morphe-desktop-*-all.jar" } | Select-Object -First 1
if (-not $asset) { throw "Could not find Morphe *-all.jar in latest stable release." }

New-Item -ItemType Directory -Force -Path "build/app" | Out-Null
Invoke-WebRequest -Uri $asset.browser_download_url -OutFile "build/app/morphe-desktop.jar"

"2.5.0" | Out-File -FilePath "build/morphe-version.txt" -Encoding utf8
$release.tag_name | Out-File -FilePath "build/morphe-tag.txt" -Encoding utf8

Write-Host "Morphe: $($release.tag_name)"
