# Morph Desktop Portable

An unofficial, portable Windows x64 packaging layer for Morphe Desktop. The wrapper is written in Rust and bundles the latest compatible Eclipse Temurin JRE (Java 25 baseline, automatically raised when upstream requires a newer major).

> This is an independent community packaging project. It is not affiliated with, endorsed by, or an official distribution of Morphe or Eclipse Adoptium. No upstream logos are included.

## Design goals

- Native Windows x64 launcher and updater, both written in Rust.
- No installer, registry writes, services, or system-wide Java requirement.
- Bundled Temurin 25 JRE.
- The portable updater updates both the Morphe application JAR and the JRE. Upstream Morphe currently provides version checking and download links; it does not replace its own desktop JAR.
- Updates run after the Java process exits, so active JAR/runtime files are never overwritten.
- Both new components are staged and SHA-256 verified before one atomic current.txt switch activates them.
- Previous versions are retained for manual rollback.
- MORPHE_DATA_DIR points to the portable data directory. Updates never replace it.
- No network requests occur on the normal application startup path.

## Runtime layout

See portable-layout.txt.

The current.txt file is a small text pointer:

    schema=1
    app=2.5.0
    runtime=25.0.5+8

The launcher uses only the Rust standard library plus a small Windows MessageBox call. The Windows build statically links the MSVC C runtime to avoid requiring a separately installed Visual C++ Redistributable. It does not contain an HTTP client, JSON parser, ZIP extractor, or update logic.

## Update behavior

1. PortableLauncher.exe reads current.txt, sets MORPHE_DATA_DIR, and starts the selected javaw.exe with the selected Morphe JAR.
2. After Morphe exits, the launcher starts PortableUpdater.exe without a console window.
3. The updater downloads the latest stable release manifest from this repository's GitHub Releases.
4. It validates the manifest schema, supported platform, HTTPS download host, expected sizes, and SHA-256 digests.
5. It stages the new JAR and/or JRE in versioned directories. ZIP extraction rejects traversal paths, symbolic links, excessive entry counts, and oversized expanded archives.
6. Only after all required components are present does it atomically replace current.txt. The previous state remains in previous.txt.
7. If the network is unavailable or validation fails, the active version remains unchanged. Details are written to data/logs/portable-updater.log.

Updates are installed after the application closes and are used on the next launch. The updater does not unexpectedly reopen Morphe.

## Automated releases

GitHub Actions checks upstream stable Morphe releases and the latest compatible Temurin Windows x64 JRE once per day. It publishes a new portable release only when the Morphe version, JRE version, portable version, or wrapper source revision changes (or when manually forced).

The release contains:
- Portable-Desktop-...-win-x64.zip
- manifest.json
- build-info.json
- SHA-256 checksum files

The public updater manifest URL is:

    https://github.com/diabellzee/Morph-desktop-portable/releases/latest/download/manifest.json

To force a package rebuild, run Actions → Portable Release → Run workflow and set force=true. The updater can also be run manually with `PortableUpdater.exe --force` to bypass its six-hour automatic check interval.

To release a new wrapper build, increment portable-version.txt.

## Build locally

Requirements: Rust stable, Visual Studio Build Tools with the MSVC C++ workload, and PowerShell 7.

    cargo fmt --all -- --check
    cargo clippy --workspace --all-targets -- -D warnings
    cargo test --workspace

On a Windows x64 MSVC host:

    cargo build --release --workspace --target x86_64-pc-windows-msvc

The fetch and packaging scripts are designed for the Windows GitHub Actions runner.

## Data and portability

The launcher sets MORPHE_DATA_DIR to PortableDesktop/data. This is the supported Morphe override for its data root. Keep the entire directory together when moving the portable app or backing it up.

Do not place the portable package in a location that requires administrator privileges. A writable user folder or removable drive is recommended.

## Licensing and upstream notices

The Rust wrapper source is MIT-licensed; see LICENSE.

The redistributed Morphe JAR remains under its upstream GPLv3 license and NOTICE. The package carries the upstream LICENSE and NOTICE files. The exact Corresponding Source archive for the bundled upstream release is supplied as a separate asset in the same GitHub Release and referenced in `licenses/UPSTREAM-SOURCES.txt`. The bundled Temurin runtime retains the legal files supplied inside the upstream archive.

Review upstream branding and trademark notices before publishing binaries under a product name. This project does not include upstream logos or claim official status.
