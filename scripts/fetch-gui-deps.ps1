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

# Resolve the exact Skiko version and Windows x64 checksum from the verified
# Morphe JAR itself. Morphe generates BootstrapConstants from the resolved
# Gradle dependency graph, so this avoids guessing Skiko from a Compose POM.
$runtimeExtract = Join-Path (Resolve-Path ".").Path "build/runtime/extracted"
if (-not (Get-ChildItem -Path $runtimeExtract -Filter "java.exe" -File -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.Directory.Name -eq "bin" } |
        Select-Object -First 1)) {
    $jreArchive = "build/runtime/temurin-jre.zip"
    if (-not (Test-Path $jreArchive -PathType Leaf)) {
        throw "Verified Temurin JRE archive is required before resolving Skiko."
    }
    if (Test-Path $runtimeExtract) { Remove-Item $runtimeExtract -Recurse -Force }
    Expand-Archive -LiteralPath $jreArchive -DestinationPath $runtimeExtract -Force
}

# Source-file mode needs a JDK compiler, not a JRE. Use the hosted build
# JDK for metadata introspection; the bundled Temurin JRE remains the runtime
# that is packaged and later used by the application.
$javacCommand = Get-Command javac.exe -ErrorAction SilentlyContinue
if (-not $javacCommand) {
    throw "A JDK with javac.exe is required to introspect Morphe BootstrapConstants."
}
$javaExe = Join-Path $javacCommand.Source.Replace("javac.exe", "") "java.exe"
if (-not (Test-Path $javaExe -PathType Leaf)) {
    throw "The hosted JDK javac.exe does not have a matching java.exe."
}
$javaVersion = (& $javaExe -version 2>&1 | Out-String)
if ($javaVersion -notmatch '"(2[1-9]|[3-9][0-9])') {
    throw "The hosted JDK must be Java 21 or newer to load the Morphe JAR. Detected: $javaVersion"
}

$probe = Join-Path (Resolve-Path ".").Path "build/read-bootstrap-constants.java"
@'
import java.lang.reflect.Field;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.file.Path;
import java.util.Map;

public class ReadBootstrapConstants {
    private static String field(Class<?> type, String name) throws Exception {
        Field field = type.getDeclaredField(name);
        field.setAccessible(true);
        return String.valueOf(field.get(null));
    }

    public static void main(String[] args) throws Exception {
        URL jar = Path.of(args[0]).toUri().toURL();
        try (URLClassLoader loader = new URLClassLoader(
                new URL[] { jar },
                ClassLoader.getPlatformClassLoader())) {
            Class<?> type = Class.forName(
                    "app.morphe.engine.BootstrapConstants",
                    true,
                    loader);

            Field skikoHashesField = type.getDeclaredField("SKIKO_HASHES");
            skikoHashesField.setAccessible(true);
            @SuppressWarnings("unchecked")
            Map<String, String> skikoHashes =
                    (Map<String, String>) skikoHashesField.get(null);

            System.out.println(field(type, "SKIKO_VERSION"));
            System.out.println(skikoHashes.get("windows-x64"));
            System.out.println(field(type, "SKIKO_AWT_HASH"));
            System.out.println(field(type, "JNA_VERSION"));
            System.out.println(field(type, "JNA_HASH"));
            System.out.println(field(type, "JNA_PLATFORM_HASH"));
            System.out.println(field(type, "OSHI_VERSION"));
            System.out.println(field(type, "OSHI_CORE_HASH"));
            System.out.println(field(type, "OSHI_COMMON_HASH"));
        }
    }
}
'@ | Set-Content -Path $probe -Encoding utf8

$probeOutput = & $javaExe $probe "build/app/morphe-desktop.jar" 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    Remove-Item $probe -Force -ErrorAction SilentlyContinue
    throw "Could not resolve Skiko metadata from the verified Morphe JAR: $probeOutput"
}
$probeLines = $probeOutput.Trim().Split([Environment]::NewLine)
if ($probeLines.Count -lt 9) {
    Remove-Item $probe -Force -ErrorAction SilentlyContinue
    throw "Morphe BootstrapConstants probe returned incomplete GUI dependency metadata."
}
$skikoVersion = $probeLines[0].Trim()
$embeddedSkikoRuntimeHash = $probeLines[1].Trim()
$embeddedSkikoAwtHash = $probeLines[2].Trim()
$embeddedJnaVersion = $probeLines[3].Trim()
$embeddedJnaHash = $probeLines[4].Trim()
$embeddedJnaPlatformHash = $probeLines[5].Trim()
$embeddedOshiVersion = $probeLines[6].Trim()
$embeddedOshiCoreHash = $probeLines[7].Trim()
$embeddedOshiCommonHash = $probeLines[8].Trim()
Remove-Item $probe -Force

$versionValues = @($skikoVersion, $embeddedJnaVersion, $embeddedOshiVersion)
foreach ($version in $versionValues) {
    if ($version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?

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
    $jarPath = Join-Path $target $name

    Invoke-WebRequest -Uri $jarUrl -OutFile $jarPath -Headers @{ "User-Agent" = "PortableDistributionBuilder" }

    $expected = switch ($dep.artifact) {
        "skiko-awt-runtime-windows-x64" { $embeddedSkikoRuntimeHash }
        "skiko-awt" { $embeddedSkikoAwtHash }
        "jna" { $embeddedJnaHash }
        "jna-platform" { $embeddedJnaPlatformHash }
        "oshi-core" { $embeddedOshiCoreHash }
        "oshi-common" { $embeddedOshiCommonHash }
        default { throw "No trusted bootstrap checksum is defined for $($dep.artifact)." }
    }

    $actual = (Get-FileHash $jarPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected.ToLowerInvariant()) {
        Remove-Item $jarPath -Force
        throw "SHA-256 mismatch for $name. Expected $expected, got $actual."
    }
}


$manifest = [ordered]@{
    schema = 1
    upstreamTag = $tag
    composeVersion = $composeVersion
    skikoVersion = $skikoVersion
    jnaVersion = $jnaVersion
    oshiVersion = $oshiVersion
    files = @(Get-ChildItem $target -Filter "*.jar" -File | ForEach-Object {
        [ordered]@{
            name = $_.Name
            sha256 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            sizeBytes = [long]$_.Length
        }
    })
}
$manifest | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $target "manifest.json") -Encoding utf8
Write-Host "Prepared $($dependencies.Count) verified local GUI dependencies in $target."
) {
        throw "Morphe JAR reported an invalid GUI dependency version: $version"
    }
}
$hashValues = @(
    $embeddedSkikoRuntimeHash,
    $embeddedSkikoAwtHash,
    $embeddedJnaHash,
    $embeddedJnaPlatformHash,
    $embeddedOshiCoreHash,
    $embeddedOshiCommonHash
)
foreach ($hash in $hashValues) {
    if ($hash -notmatch '^[0-9a-fA-F]{64}$') {
        throw "Morphe JAR reported an invalid GUI dependency SHA-256."
    }
}

if ($embeddedJnaVersion -ne $jnaVersion) {
    throw "Upstream JNA version mismatch: libs.versions.toml=$jnaVersion, Morphe bootstrap=$embeddedJnaVersion"
}
if ($embeddedOshiVersion -ne $oshiVersion) {
    throw "Upstream OSHI version mismatch: libs.versions.toml=$oshiVersion, Morphe bootstrap=$embeddedOshiVersion"
}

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
    if ($expected -notmatch "^[0-9a-f]{64}$") {
        Remove-Item $jarPath -Force
        throw "Maven Central did not return a valid SHA-256 for $name."
    }

    $actual = (Get-FileHash $jarPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) {
        Remove-Item $jarPath -Force
        throw "SHA-256 mismatch for $name. Expected $expected, got $actual."
    }

    if ($dep.artifact -eq "skiko-awt-runtime-windows-x64" -and
        $actual -ne $embeddedSkikoHash.ToLowerInvariant()) {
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
    files = @(Get-ChildItem $target -Filter "*.jar" -File | ForEach-Object {
        [ordered]@{
            name = $_.Name
            sha256 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            sizeBytes = [long]$_.Length
        }
    })
}
$manifest | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $target "manifest.json") -Encoding utf8
Write-Host "Prepared $($dependencies.Count) verified local GUI dependencies in $target."
) {
        throw "Morphe JAR reported an invalid GUI dependency SHA-256."
    }
}

if ($embeddedJnaVersion -ne $jnaVersion) {
    throw "Upstream JNA version mismatch: libs.versions.toml=$jnaVersion, Morphe bootstrap=$embeddedJnaVersion"
}
if ($embeddedOshiVersion -ne $oshiVersion) {
    throw "Upstream OSHI version mismatch: libs.versions.toml=$oshiVersion, Morphe bootstrap=$embeddedOshiVersion"
}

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
    if ($expected -notmatch "^[0-9a-f]{64}$") {
        Remove-Item $jarPath -Force
        throw "Maven Central did not return a valid SHA-256 for $name."
    }

    $actual = (Get-FileHash $jarPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) {
        Remove-Item $jarPath -Force
        throw "SHA-256 mismatch for $name. Expected $expected, got $actual."
    }

    if ($dep.artifact -eq "skiko-awt-runtime-windows-x64" -and
        $actual -ne $embeddedSkikoHash.ToLowerInvariant()) {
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
    files = @(Get-ChildItem $target -Filter "*.jar" -File | ForEach-Object {
        [ordered]@{
            name = $_.Name
            sha256 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            sizeBytes = [long]$_.Length
        }
    })
}
$manifest | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $target "manifest.json") -Encoding utf8
Write-Host "Prepared $($dependencies.Count) verified local GUI dependencies in $target."
