$ErrorActionPreference = "Stop"

$root = (Resolve-Path ".").Path
$dist = Join-Path $root "dist"
$stage = Join-Path $root "build/stage"

if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
if (Test-Path $dist) { Remove-Item $dist -Recurse -Force }
New-Item -ItemType Directory -Force -Path "$stage/app", "$stage/runtime", "$stage/data" | Out-Null

Copy-Item "build/app/morphe-desktop.jar" "$stage/app/morphe-desktop.jar"
Copy-Item "target/x86_64-pc-windows-msvc/release/MorphePortable.exe" "$stage/MorphePortable.exe"
Copy-Item "target/x86_64-pc-windows-msvc/release/MorphePortableUpdater.exe" "$stage/MorphePortableUpdater.exe"

$version = (Get-Content "build/runtime/version.txt").Trim()
$sha = (Get-Content "build/runtime/sha256.txt").Trim()
$url = (Get-Content "build/runtime/url.txt").Trim()
$release = (Get-Content "build/morphe-tag.txt").Trim()

$runtimeDir = Join-Path $stage "runtime/$version"
New-Item -ItemType Directory -Force -Path $runtimeDir | Out-Null
Expand-Archive "build/runtime/temurin.zip" -DestinationPath "$stage/runtime/.extract" -Force

$javaHome = Get-ChildItem "$stage/runtime/.extract" -Directory | Where-Object {
    Test-Path (Join-Path $_.FullName "bin/javaw.exe")
} | Select-Object -First 1

if (-not $javaHome) {
    if (Test-Path "$stage/runtime/.extract/bin/javaw.exe") {
        $javaHome = Get-Item "$stage/runtime/.extract"
    } else {
        throw "Could not locate javaw.exe in Temurin archive."
    }
}

Copy-Item "$($javaHome.FullName)/*" $runtimeDir -Recurse -Force
Remove-Item "$stage/runtime/.extract" -Recurse -Force
Set-Content "$stage/runtime/current.txt" $version

$manifest = @{
    schema = 1
    channel = "stable"
    jre = @{
        distribution = "temurin"
        version = $version
        url = $url
        sha256 = $sha
    }
} | ConvertTo-Json -Depth 5

Set-Content "$stage/manifest.json" $manifest

$zipName = "Morphe-Portable-$release-win-x64.zip"
New-Item -ItemType Directory -Force -Path $dist | Out-Null
Compress-Archive -Path "$stage/*" -DestinationPath "$dist/$zipName" -CompressionLevel Optimal

(Get-FileHash "$dist/$zipName" -Algorithm SHA256).Hash.ToLowerInvariant() |
    Set-Content "$dist/$zipName.sha256"

Copy-Item "$stage/manifest.json" "$dist/manifest.json"

"RELEASE_TAG=$release" | Out-File -FilePath $env:GITHUB_ENV -Append -Encoding utf8

Write-Host "Created $zipName"
