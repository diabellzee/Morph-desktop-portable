$ErrorActionPreference = "Stop"
$metadata = Get-Content "build/source-metadata.json" -Raw | ConvertFrom-Json
$portableVersion = (Get-Content "portable-version.txt" -Raw).Trim()
$stage = Join-Path (Resolve-Path ".").Path "build/stage"
$dist = Join-Path (Resolve-Path ".").Path "dist"
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
if (Test-Path $dist) { Remove-Item $dist -Recurse -Force }
New-Item -ItemType Directory -Force -Path "$stage/app/$($metadata.morphe.version)", "$stage/runtime/$($metadata.jre.version)", "$stage/data", "$stage/licenses" | Out-Null

Copy-Item "build/app/morphe-desktop.jar" "$stage/app/$($metadata.morphe.version)/morphe-desktop.jar"

$guiLibs = Join-Path (Resolve-Path ".").Path "build/gui-libs"
if (-not (Test-Path $guiLibs -PathType Container)) {
    throw "Verified local GUI runtime was not prepared: $guiLibs"
}
New-Item -ItemType Directory -Force -Path "$stage/gui-libs" | Out-Null
Copy-Item -Path (Join-Path $guiLibs "*") -Destination "$stage/gui-libs" -Recurse -Force
$requiredGuiPrefixes = @("skiko-awt-runtime-windows-x64-", "skiko-awt-", "jna-", "jna-platform-", "oshi-core-", "oshi-common-")
foreach ($prefix in $requiredGuiPrefixes) {
    if (-not (Get-ChildItem "$stage/gui-libs" -Filter "$prefix*.jar" -File)) {
        throw "Packaged GUI runtime is missing a dependency beginning with $prefix"
    }
}
Copy-Item "target/x86_64-pc-windows-msvc/release/PortableLauncher.exe" "$stage/PortableLauncher.exe"
Copy-Item "target/x86_64-pc-windows-msvc/release/PortableUpdater.exe" "$stage/PortableUpdater.exe"

$extract = Join-Path (Resolve-Path ".").Path "build/runtime/extracted"
$existingJavaw = if (Test-Path $extract -PathType Container) {
    Get-ChildItem -Path $extract -Filter "javaw.exe" -File -Recurse |
        Where-Object { $_.Directory.Name -eq "bin" } |
        Select-Object -First 1
}
if (-not $existingJavaw) {
    if (Test-Path $extract) { Remove-Item $extract -Recurse -Force }
    Expand-Archive -LiteralPath "build/runtime/temurin-jre.zip" -DestinationPath $extract -Force
}
$javaw = Get-ChildItem -Path $extract -Filter "javaw.exe" -File -Recurse | Where-Object { $_.Directory.Name -eq "bin" } | Select-Object -First 1
if (-not $javaw) { throw "Temurin archive does not contain bin/javaw.exe." }
$javaHome = $javaw.Directory.Parent.FullName
if (-not (Test-Path (Join-Path $javaHome "bin/java.exe"))) { throw "Temurin JRE is missing bin/java.exe." }
Copy-Item -Path (Join-Path $javaHome "*") -Destination "$stage/runtime/$($metadata.jre.version)" -Recurse -Force
if (-not (Test-Path "$stage/runtime/$($metadata.jre.version)/bin/javaw.exe")) { throw "Runtime packaging failed: javaw.exe is missing." }
$javaCheck = & "$stage/runtime/$($metadata.jre.version)/bin/java.exe" -version 2>&1 | Out-String
if ($LASTEXITCODE -ne 0 -or $javaCheck -notmatch ('"' + $metadata.jre.major)) {
    throw "Bundled Java runtime does not report the expected Java major $($metadata.jre.major)."
}

@("schema=1", "app=$($metadata.morphe.version)", "runtime=$($metadata.jre.version)") | Set-Content -Path "$stage/current.txt" -Encoding ascii
$manifest = [ordered]@{ schema = 2; channel = "stable"; portableVersion = $portableVersion; morphe = $metadata.morphe; jre = $metadata.jre }
$manifest | ConvertTo-Json -Depth 8 | Set-Content -Path "$stage/manifest.json" -Encoding utf8

$rawBase = "https://raw.githubusercontent.com/MorpheApp/morphe-desktop/$($metadata.morphe.tag)"
Invoke-WebRequest -Uri "$rawBase/LICENSE" -OutFile "$stage/licenses/Morphe-GPL-3.0.txt"
Invoke-WebRequest -Uri "$rawBase/NOTICE" -OutFile "$stage/licenses/Morphe-NOTICE.txt"
Copy-Item "LICENSE" "$stage/licenses/Wrapper-MIT-LICENSE.txt"
@(
    "Wrapper source: https://github.com/diabellzee/Morph-desktop-portable"
    "Wrapper license: MIT; see licenses/Wrapper-MIT-LICENSE.txt"
    "Morphe Desktop source: https://github.com/MorpheApp/morphe-desktop/tree/$($metadata.morphe.tag)"
    "Corresponding Source archive: https://github.com/MorpheApp/morphe-desktop/archive/refs/tags/$($metadata.morphe.tag).zip"
    "Corresponding Source release asset: $($metadata.morphe.sourceArchiveName)"
    "Corresponding Source SHA-256: $($metadata.morphe.sourceArchiveSha256)"
    "Upstream release: $($metadata.morphe.tag)"
    "This package is an independent, unofficial portable distribution wrapper."
    "The bundled Temurin runtime retains its own legal/ directory and notices."
) | Set-Content -Path "$stage/licenses/UPSTREAM-SOURCES.txt" -Encoding utf8

$buildInfo = [ordered]@{ portableVersion = $portableVersion; wrapperRevision = $metadata.wrapperRevision; channel = "stable"; morphe = $metadata.morphe; jre = $metadata.jre; repository = "https://github.com/diabellzee/Morph-desktop-portable" }
$buildInfo | ConvertTo-Json -Depth 8 | Set-Content -Path "build/build-info.json" -Encoding utf8

$readme = @"
Portable Desktop distribution
==============================

Launch PortableLauncher.exe. No installer or system-wide Java installation is required.

The application JAR and Temurin runtime are versioned under app/ and runtime/.
The portable updater checks for updates when the application starts and again after it exits.
It stages verified versions while the application is running, then activates them after exit
by atomically replacing current.txt. Your data/ directory is never
replaced by an application or runtime update.

User data: data/
Update log: data/logs/portable-updater.log

This is an independent, unofficial distribution wrapper and is not endorsed by
Morphe or Eclipse Adoptium. Upstream license and notice files are in licenses/.
Temurin legal notices are retained in runtime/<version>/legal/ where provided.
The corresponding Morphe source archive is supplied as a separate asset in the same GitHub Release.
"@
$readme | Set-Content -Path "$stage/README-PORTABLE.txt" -Encoding utf8

New-Item -ItemType Directory -Force -Path $dist | Out-Null
$zipName = "Portable-Desktop-$($metadata.morphe.tag)-Temurin-$($metadata.jre.version -replace '[^A-Za-z0-9.-]', '-')-win-x64.zip"
$zipPath = Join-Path $dist $zipName
Compress-Archive -Path (Join-Path $stage "*") -DestinationPath $zipPath -CompressionLevel Optimal
$zipHash = (Get-FileHash $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
"$zipHash  $zipName" | Set-Content -Path "$zipPath.sha256" -Encoding ascii
Copy-Item "build/build-info.json" "$dist/build-info.json"
Copy-Item "$stage/manifest.json" "$dist/manifest.json"

$sourceZipName = [string]$metadata.morphe.sourceArchiveName
if ([string]::IsNullOrWhiteSpace($sourceZipName)) {
    throw "Corresponding Source archive name is missing from build metadata."
}
$sourceBuildPath = Join-Path "build/source" $sourceZipName
if (-not (Test-Path -LiteralPath $sourceBuildPath -PathType Leaf)) {
    throw "Corresponding Source archive was not found: $sourceBuildPath"
}
$sourceDistPath = Join-Path $dist $sourceZipName
Copy-Item -LiteralPath $sourceBuildPath -Destination $sourceDistPath
$sourceHash = (Get-FileHash -LiteralPath $sourceDistPath -Algorithm SHA256).Hash.ToLowerInvariant()
"$sourceHash  $sourceZipName" | Set-Content -Path "$sourceDistPath.sha256" -Encoding ascii

$manifestHash = (Get-FileHash -LiteralPath "$dist/manifest.json" -Algorithm SHA256).Hash.ToLowerInvariant()
$buildInfoHash = (Get-FileHash -LiteralPath "$dist/build-info.json" -Algorithm SHA256).Hash.ToLowerInvariant()
@(
    "$zipHash  $zipName"
    "$sourceHash  $sourceZipName"
    "$manifestHash  manifest.json"
    "$buildInfoHash  build-info.json"
) | Set-Content -Path "$dist/SHA256SUMS.txt" -Encoding ascii

if ($env:GITHUB_OUTPUT) {
    "zip_name=$zipName" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    "release_tag=$($metadata.releaseTag)" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    "release_title=$($metadata.releaseTitle)" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    "source_zip_name=$sourceZipName" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
}
Write-Host "Created $zipPath"
Write-Host "SHA-256: $zipHash"
