$ErrorActionPreference = "Stop"
$metadata = Get-Content "build/source-metadata.json" -Raw | ConvertFrom-Json
New-Item -ItemType Directory -Force -Path "build/runtime" | Out-Null
$destination = "build/runtime/temurin-jre.zip"
Invoke-WebRequest -Uri $metadata.jre.url -OutFile $destination
$actual = (Get-FileHash $destination -Algorithm SHA256).Hash.ToLowerInvariant()
if ((Get-Item $destination).Length -ne [long]$metadata.jre.sizeBytes) {
    Remove-Item $destination -Force -ErrorAction SilentlyContinue
    throw "Temurin archive size mismatch. Expected $($metadata.jre.sizeBytes) bytes."
}
if ((Get-Item $destination).Length -ne [long]$metadata.jre.sizeBytes) {
    Remove-Item $destination -Force -ErrorAction SilentlyContinue
    throw "Temurin archive size mismatch. Expected $($metadata.jre.sizeBytes) bytes."
}
if ($actual -ne $metadata.jre.sha256.ToLowerInvariant()) {
    Remove-Item $destination -Force -ErrorAction SilentlyContinue
    throw "Temurin JRE SHA-256 mismatch. Expected $($metadata.jre.sha256), got $actual."
}
Write-Host "Verified Temurin $($metadata.jre.version) ($actual)"
