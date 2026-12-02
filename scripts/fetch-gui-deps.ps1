$ErrorActionPreference = "Stop"

$metadata = Get-Content "build/source-metadata.json" -Raw | ConvertFrom-Json
$tag = [string]$metadata.morphe.tag
$rawBase = "https://raw.githubusercontent.com/MorpheApp/morphe-desktop/$tag"
$versionsToml = Invoke-RestMethod -Uri "$rawBase/gradle/libs.versions.toml" -Headers @{ "User-Agent" = "PortableDistributionBuilder" }

function Get-TomlVersion([string]$name, [string]$content) {
    $pattern = "(?m)^" + [regex]::Escape($name) + "\s*=\s*" + [char]34 + "([^" + [char]34 + "]+)" + [char]34 + "\s*$"
    $match = [regex]::Match($content, $pattern)
    if (-not $match.Success) { throw "Could not resolve $name from upstream libs.versions.toml." }
    return $match.Groups[1].Value
}

$composeVersion = Get-TomlVersion "compose" $versionsToml
$jnaVersion = Get-TomlVersion "jna" $versionsToml
$oshiVersion = Get-TomlVersion "oshi" $versionsToml
$skikoPomUrl = "https://repo.maven.apache.org/maven2/org/jetbrains/compose/desktop/desktop-jvm-windows-x64/$composeVersion/desktop-jvm-windows-x64-$composeVersion.pom"
$skikoPom = Invoke-RestMethod -Uri $skikoPomUrl -Headers @{ "User-Agent" = "PortableDistributionBuilder" }
$skikoMatch = [regex]::Match($skikoPom, "(?s)<artifactId>skiko-awt-runtime-windows-x64</artifactId>\s*<version>([^<]+)</version>")
if (-not $skikoMatch.Success) { throw "Could not resolve the Windows x64 Skiko runtime version." }
$skikoVersion = $skikoMatch.Groups[1].Value

$dependencies = @(
    @{ group = "org.jetbrains.skiko"; artifact = "skiko-awt-runtime-windows-x64"; version = $skikoVersion },
    @{ group = "org.jetbrains.skiko"; artifact = "skiko-awt"; version = $skikoVersion },
    @{ group = "net.java.dev.jna"; artifact = "jna"; version = $jnaVersion },
    @{ group = "net.java.dev.jna"; artifact = "jna-platform"; version = $jnaVersion },
    @{ group = "com.github.oshi"; artifact = "oshi-core"; version = $oshiVersion },
    @{ group = "com.github.oshi"; artifact = "oshi-common"; version = $oshiVersion }
)

$target = Join-Path (Resolve-Path ".").Path "build/gui-libs"
if (Test-Path $target) { Remove-Item $target -Recurse -Force }
New-Item -ItemType Directory -Force -Path $target | Out-Null

foreach ($dep in $dependencies) {
    $groupPath = $dep.group.Replace(".", "/")
    $base = "https://repo.maven.apache.org/maven2/$groupPath/$($dep.artifact)/$($dep.version)"
    $name = "$($dep.artifact)-$($dep.version).jar"
    $jarUrl = "$base/$name"
    $hashUrl = "$jarUrl.sha256"
    $jarPath = Join-Path $target $name
    Invoke-WebRequest -Uri $jarUrl -OutFile $jarPath -Headers @{ "User-Agent" = "PortableDistributionBuilder" }
    $expected = (Invoke-WebRequest -Uri $hashUrl -Headers @{ "User-Agent" = "PortableDistributionBuilder" }).Content.Trim().Split()[0].ToLowerInvariant()
    if ($expected -notmatch "^[0-9a-f]{64}$") { throw "Maven Central did not return a valid SHA-256 for $name." }
    $actual = (Get-FileHash $jarPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) { Remove-Item $jarPath -Force; throw "SHA-256 mismatch for $name. Expected $expected, got $actual." }
}

$manifest = [ordered]@{
    schema = 1
    upstreamTag = $tag
    composeVersion = $composeVersion
    skikoVersion = $skikoVersion
    jnaVersion = $jnaVersion
    oshiVersion = $oshiVersion
    files = @(Get-ChildItem $target -Filter "*.jar" -File | ForEach-Object { [ordered]@{ name = $_.Name; sha256 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant(); sizeBytes = [long]$_.Length } })
}
$manifest | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $target "manifest.json") -Encoding utf8
Write-Host "Prepared $($dependencies.Count) verified local GUI dependencies in $target."
