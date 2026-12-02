$ErrorActionPreference = "Stop"

$repository = "diabellzee/Morphe-desktop-portable"
$morpheRepository = "MorpheApp/morphe-desktop"
$configuredJavaMajor = [int](Get-Content "java-major.txt" -Raw).Trim()

New-Item -ItemType Directory -Force -Path "build" | Out-Null

$headers = @{
    "User-Agent" = "PortableDistributionBuilder"
    "Accept" = "application/vnd.github+json"
}
if ($env:GITHUB_TOKEN) {
    $headers["Authorization"] = "Bearer $env:GITHUB_TOKEN"
    $headers["X-GitHub-Api-Version"] = "2022-11-28"
}

$portableVersion = (Get-Content "portable-version.txt" -Raw).Trim()
if ($portableVersion -notmatch '^\d+\.\d+\.\d+$') {
    throw "portable-version.txt must be a semantic version, for example 0.2.0."
}

Write-Host "Resolving latest stable Morphe release..."
$morpheRelease = Invoke-RestMethod -Headers $headers -Uri "https://api.github.com/repos/$morpheRepository/releases/latest"
if ($morpheRelease.prerelease -or $morpheRelease.draft) {
    throw "The upstream latest release is not a public stable release."
}

$morpheAsset = $morpheRelease.assets |
    Where-Object { $_.name -match '^morphe-desktop-.+-all\.jar$' } |
    Select-Object -First 1
if (-not $morpheAsset) {
    throw "The latest Morphe release does not contain an -all.jar asset."
}
if (-not $morpheAsset.digest -or $morpheAsset.digest -notmatch '^sha256:[0-9a-fA-F]{64}$') {
    throw "GitHub did not publish a SHA-256 digest for the Morphe JAR. Refusing an unverified package."
}

Write-Host "Detecting the minimum Java version required by this Morphe release..."
$upstreamReadmeUrl = "https://raw.githubusercontent.com/$morpheRepository/$($morpheRelease.tag_name)/README.md"
$upstreamReadme = Invoke-RestMethod -Uri $upstreamReadmeUrl -Headers @{ "User-Agent" = "PortableDistributionBuilder" }
if ($upstreamReadme -match '(?im)Java Runtime Environment\s+(\d+)\s+or above') {
    $minimumJavaMajor = [int]$Matches[1]
} else {
    throw "Could not determine Morphe's minimum Java requirement from its release README."
}

$javaMajor = [Math]::Max($configuredJavaMajor, $minimumJavaMajor)
if ($javaMajor -lt 21) {
    throw "Resolved Java baseline is below Morphe's documented supported minimum."
}
Write-Host "Selected Java major $javaMajor (Morphe minimum $minimumJavaMajor; configured baseline $configuredJavaMajor)."

Write-Host "Resolving latest Temurin $javaMajor Windows x64 JRE..."
$adoptiumUri = "https://api.adoptium.net/v3/assets/latest/$javaMajor/hotspot?architecture=x64&image_type=jre&jvm_impl=hotspot&os=windows&vendor=eclipse"
$temurinAssets = Invoke-RestMethod -Uri $adoptiumUri -Headers @{ "User-Agent" = "PortableDistributionBuilder" }
$temurin = $temurinAssets | Select-Object -First 1
$temurinPackage = $temurin.binary.package

if (-not $temurinPackage.link) { throw "Adoptium did not return a JRE download URL." }
if (-not $temurinPackage.checksum -or $temurinPackage.checksum -notmatch '^[0-9a-fA-F]{64}$') {
    throw "Adoptium did not return a valid SHA-256 checksum."
}
if (-not $temurin.version.semver) { throw "Adoptium did not return the Temurin semantic version." }
if (-not $temurinPackage.size -or [long]$temurinPackage.size -le 0) {
    throw "Adoptium did not return a valid JRE archive size."
}

$javaVersion = [string]$temurin.version.semver
$morpheVersion = [string]$morpheRelease.tag_name -replace '^v', ''
if ($morpheVersion -notmatch '^\d+\.\d+\.\d+$') {
    throw "Unsupported upstream Morphe release tag: $($morpheRelease.tag_name)"
}

$morpheSha = ([string]$morpheAsset.digest -replace '^sha256:', '').ToLowerInvariant()
$jreSha = ([string]$temurinPackage.checksum).ToLowerInvariant()
$tagJava = $javaVersion -replace '[^A-Za-z0-9.+-]', '-'
$tagMorphe = [string]$morpheRelease.tag_name -replace '[^A-Za-z0-9.+-]', '-'
$wrapperRevision = "local"
if ($env:GITHUB_SHA -and ($env:GITHUB_SHA.Length -eq 40 -or $env:GITHUB_SHA.Length -eq 64)) {
    $wrapperRevision = $env:GITHUB_SHA.Substring(0, 12).ToLowerInvariant()
}
$releaseTag = "portable-$tagMorphe-temurin-$tagJava-wrapper-$portableVersion-$wrapperRevision"

$metadata = [ordered]@{
    schema = 2
    channel = "stable"
    portableVersion = $portableVersion
    wrapperRevision = $wrapperRevision
    releaseTag = $releaseTag
    releaseTitle = "Portable Desktop $($morpheRelease.tag_name) with Temurin $javaVersion"
    minimumJavaMajor = $minimumJavaMajor
    morphe = [ordered]@{
        version = $morpheVersion
        tag = [string]$morpheRelease.tag_name
        url = [string]$morpheAsset.browser_download_url
        sha256 = $morpheSha
        sizeBytes = [long]$morpheAsset.size
        sourceRepo = $morpheRepository
        sourceUrl = "https://github.com/$morpheRepository/archive/refs/tags/$($morpheRelease.tag_name).zip"
    }
    jre = [ordered]@{
        distribution = "temurin"
        major = $javaMajor
        version = $javaVersion
        architecture = "x64"
        os = "windows"
        url = [string]$temurinPackage.link
        sha256 = $jreSha
        sizeBytes = [long]$temurinPackage.size
    }
}

$changed = $true
if ($env:FORCE_BUILD -ne "true") {
    try {
        $latestPortable = Invoke-RestMethod -Headers $headers -Uri "https://api.github.com/repos/$repository/releases/latest"
        $buildInfoAsset = $latestPortable.assets |
            Where-Object { $_.name -eq "build-info.json" } |
            Select-Object -First 1

        if ($buildInfoAsset) {
            $buildInfoPath = "build/previous-build-info.json"
            Invoke-WebRequest -Headers $headers -Uri $buildInfoAsset.browser_download_url -OutFile $buildInfoPath
            $previous = Get-Content $buildInfoPath -Raw | ConvertFrom-Json
            $changed = (
                $previous.portableVersion -ne $portableVersion -or
                $previous.wrapperRevision -ne $metadata.wrapperRevision -or
                $previous.morphe.tag -ne $metadata.morphe.tag -or
                $previous.jre.version -ne $metadata.jre.version -or
                $previous.morphe.sha256 -ne $metadata.morphe.sha256 -or
                $previous.jre.sha256 -ne $metadata.jre.sha256
            )
        }
    } catch {
        Write-Host "No previous portable release could be inspected; a first build will be created."
        $changed = $true
    }
} else {
    $changed = $true
    if ($env:GITHUB_RUN_NUMBER) {
        $releaseTag = "$releaseTag-run$($env:GITHUB_RUN_NUMBER)-attempt$($env:GITHUB_RUN_ATTEMPT)"
        $metadata.releaseTag = $releaseTag
    }
}

$json = $metadata | ConvertTo-Json -Depth 8
[System.IO.File]::WriteAllText(
    "build/source-metadata.json",
    $json,
    [System.Text.UTF8Encoding]::new($false)
)

if ($env:GITHUB_OUTPUT) {
    "changed=$($changed.ToString().ToLowerInvariant())" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    "release_tag=$releaseTag" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
}
Write-Host "Morphe: $($metadata.morphe.tag)"
Write-Host "Minimum Java: $minimumJavaMajor"
Write-Host "Selected Temurin: $($metadata.jre.version)"
Write-Host "Portable wrapper: $portableVersion"
Write-Host "Build required: $changed"
) {
    $env:GITHUB_SHA.Substring(0, 12).ToLowerInvariant()
} else {
    "local"
}
$releaseTag = "portable-$tagMorphe-temurin-$tagJava-wrapper-$portableVersion-$wrapperRevision"

$metadata = [ordered]@{
    schema = 2
    channel = "stable"
    portableVersion = $portableVersion
    releaseTag = $releaseTag
    releaseTitle = "Portable Desktop $($morpheRelease.tag_name) with Temurin $javaVersion"
    minimumJavaMajor = $minimumJavaMajor
    morphe = [ordered]@{
        version = $morpheVersion
        tag = [string]$morpheRelease.tag_name
        url = [string]$morpheAsset.browser_download_url
        sha256 = $morpheSha
        sizeBytes = [long]$morpheAsset.size
        sourceRepo = $morpheRepository
        sourceUrl = "https://github.com/$morpheRepository/archive/refs/tags/$($morpheRelease.tag_name).zip"
    }
    jre = [ordered]@{
        distribution = "temurin"
        major = $javaMajor
        version = $javaVersion
        architecture = "x64"
        os = "windows"
        url = [string]$temurinPackage.link
        sha256 = $jreSha
        sizeBytes = [long]$temurinPackage.size
    }
}

$changed = $true
if ($env:FORCE_BUILD -ne "true") {
    try {
        $latestPortable = Invoke-RestMethod -Headers $headers -Uri "https://api.github.com/repos/$repository/releases/latest"
        $buildInfoAsset = $latestPortable.assets |
            Where-Object { $_.name -eq "build-info.json" } |
            Select-Object -First 1

        if ($buildInfoAsset) {
            $buildInfoPath = "build/previous-build-info.json"
            Invoke-WebRequest -Headers $headers -Uri $buildInfoAsset.browser_download_url -OutFile $buildInfoPath
            $previous = Get-Content $buildInfoPath -Raw | ConvertFrom-Json
            $changed = (
                $previous.portableVersion -ne $portableVersion -or
                $previous.morphe.tag -ne $metadata.morphe.tag -or
                $previous.jre.version -ne $metadata.jre.version -or
                $previous.morphe.sha256 -ne $metadata.morphe.sha256 -or
                $previous.jre.sha256 -ne $metadata.jre.sha256
            )
        }
    } catch {
        Write-Host "No previous portable release could be inspected; a first build will be created."
        $changed = $true
    }
} else {
    $changed = $true
    if ($env:GITHUB_RUN_NUMBER) {
        $releaseTag = "$releaseTag-run$($env:GITHUB_RUN_NUMBER)-attempt$($env:GITHUB_RUN_ATTEMPT)"
        $metadata.releaseTag = $releaseTag
    }
}

$json = $metadata | ConvertTo-Json -Depth 8
[System.IO.File]::WriteAllText(
    "build/source-metadata.json",
    $json,
    [System.Text.UTF8Encoding]::new($false)
)

if ($env:GITHUB_OUTPUT) {
    "changed=$($changed.ToString().ToLowerInvariant())" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    "release_tag=$releaseTag" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
}
Write-Host "Morphe: $($metadata.morphe.tag)"
Write-Host "Minimum Java: $minimumJavaMajor"
Write-Host "Selected Temurin: $($metadata.jre.version)"
Write-Host "Portable wrapper: $portableVersion"
Write-Host "Build required: $changed"
