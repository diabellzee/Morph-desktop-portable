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
$runtimeExtract = Join-Path (Resolve-Path ".").Path "build/runtime/extracted"
if (-not (Test-Path (Join-Path $runtimeExtract "bin/java.exe") -PathType Leaf)) {
    $jreArchive = "build/runtime/temurin-jre.zip"
    if (-not (Test-Path $jreArchive -PathType Leaf)) {
        throw "Verified Temurin JRE archive is required before resolving Skiko."
    }
    if (Test-Path $runtimeExtract) { Remove-Item $runtimeExtract -Recurse -Force }
    Expand-Archive -LiteralPath $jreArchive -DestinationPath $runtimeExtract -Force
    $javaProbe = Get-ChildItem -Path $runtimeExtract -Filter "java.exe" -File -Recurse |
        Where-Object { $_.Directory.Name -eq "bin" } |
        Select-Object -First 1
    if (-not $javaProbe) { throw "Verified Temurin archive does not contain bin/java.exe." }
}

$javaExe = if (Test-Path (Join-Path $runtimeExtract "bin/java.exe") -PathType Leaf) {
    Join-Path $runtimeExtract "bin/java.exe"
} else {
    (Get-ChildItem -Path $runtimeExtract -Filter "java.exe" -File -Recurse |
        Where-Object { $_.Directory.Name -eq "bin" } |
        Select-Object -First 1).FullName
}

$probe = Join-Path (Resolve-Path ".").Path "build/read-bootstrap-constants.java"
@'
import java.lang.reflect.Field;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.file.Path;
import java.util.Map;

public class ReadBootstrapConstants {
    public static void main(String[] args) throws Exception {
        URL jar = Path.of(args[0]).toUri().toURL();
        try (URLClassLoader loader = new URLClassLoader(new URL[] { jar }, ClassLoader.getPlatformClassLoader())) {
            Class<?> type = Class.forName("app.morphe.engine.BootstrapConstants", true, loader);

            Field versionField = type.getDeclaredField("SKIKO_VERSION");
            versionField.setAccessible(true);
            String version = (String) versionField.get(null);

            Field hashesField = type.getDeclaredField("SKIKO_HASHES");
            hashesField.setAccessible(true);
            @SuppressWarnings("unchecked")
            Map<String, String> hashes = (Map<String, String>) hashesField.get(null);

            String windowsHash = hashes.get("windows-x64");
            if (windowsHash == null) {
                throw new IllegalStateException("BootstrapConstants has no windows-x64 Skiko hash.");
            }

            System.out.println(version);
            System.out.println(windowsHash);
        }
    }
}
'@ | Set-Content -Path $probe -Encoding utf8

$probeOutput = & $javaExe $probe "build/app/morphe-desktop.jar" 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    throw "Could not resolve Skiko metadata from the verified Morphe JAR: $probeOutput"
}
$probeLines = $probeOutput.Trim().Split([Environment]::NewLine)
if ($probeLines.Count -lt 2) { throw "Morphe BootstrapConstants probe returned incomplete Skiko metadata." }
$skikoVersion = $probeLines[0].Trim()
$embeddedSkikoHash = $probeLines[1].Trim()
if ($skikoVersion -notmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?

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
    if ($dep.artifact -eq "skiko-awt-runtime-windows-x64" -and $actual -ne $embeddedSkikoHash.ToLowerInvariant()) {
        Remove-Item $jarPath -Force
        throw "Skiko SHA-256 does not match the verified Morphe JAR bootstrap metadata. Expected $embeddedSkikoHash, got $actual."
    }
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
) {
    throw "Morphe JAR reported an invalid Skiko version: $skikoVersion"
}
if ($embeddedSkikoHash -notmatch '^[0-9a-fA-F]{64}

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
) {
    throw "Morphe JAR reported an invalid Windows x64 Skiko SHA-256."
}
Remove-Item $probe -Force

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
