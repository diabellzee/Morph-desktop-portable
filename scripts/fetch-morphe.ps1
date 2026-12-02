$ErrorActionPreference = "Stop"
$metadata = Get-Content "build/source-metadata.json" -Raw | ConvertFrom-Json
New-Item -ItemType Directory -Force -Path "build/app" | Out-Null
$destination = "build/app/morphe-desktop.jar"
Invoke-WebRequest -Uri $metadata.morphe.url -OutFile $destination
$actual = (Get-FileHash $destination -Algorithm SHA256).Hash.ToLowerInvariant()
if ((Get-Item $destination).Length -ne [long]$metadata.morphe.sizeBytes) {
    Remove-Item $destination -Force -ErrorAction SilentlyContinue
    throw "Morphe JAR size mismatch. Expected $($metadata.morphe.sizeBytes) bytes."
}
if ((Get-Item $destination).Length -ne [long]$metadata.morphe.sizeBytes) {
    Remove-Item $destination -Force -ErrorAction SilentlyContinue
    throw "Morphe JAR size mismatch. Expected $($metadata.morphe.sizeBytes) bytes."
}
if ($actual -ne $metadata.morphe.sha256.ToLowerInvariant()) {
    Remove-Item $destination -Force -ErrorAction SilentlyContinue
    throw "Morphe JAR SHA-256 mismatch. Expected $($metadata.morphe.sha256), got $actual."
}
Write-Host "Verified Morphe $($metadata.morphe.tag) ($actual)"
