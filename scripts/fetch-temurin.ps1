$ErrorActionPreference = "Stop"

$api = "https://api.adoptium.net/v3/assets/latest/25/hotspot?architecture=x64&image_type=jre&jvm_impl=hotspot&os=windows&vendor=eclipse"
$data = Invoke-RestMethod -Uri $api -Headers @{ "User-Agent" = "MorphePortableBuilder" }

$item = $data | Select-Object -First 1
$pkg = $item.binary.package

if (-not $pkg.link) { throw "Temurin JRE package URL not found." }

New-Item -ItemType Directory -Force -Path "build/runtime" | Out-Null
Invoke-WebRequest -Uri $pkg.link -OutFile "build/runtime/temurin.zip"

$version = $item.version.semver
$sha = (Get-FileHash "build/runtime/temurin.zip" -Algorithm SHA256).Hash.ToLowerInvariant()

$version | Out-File -FilePath "build/runtime/version.txt" -Encoding utf8
$sha | Out-File -FilePath "build/runtime/sha256.txt" -Encoding utf8
$pkg.link | Out-File -FilePath "build/runtime/url.txt" -Encoding utf8

Write-Host "Temurin: $version"
