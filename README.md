# Morphe Desktop Portable for Windows

Portable Windows distribution layer for [Morphe Desktop](https://github.com/MorpheApp/morphe-desktop).

## Design

- Native Rust launcher.
- Native Rust updater.
- Bundled Eclipse Temurin JRE 25.
- No installer and no registry writes.
- Morphe Desktop remains responsible for updating its own JAR.
- Portable updater is responsible for the bundled JRE.
- The launcher starts the updater as a lightweight post-exit helper; the updater waits for Morphe to close before touching the runtime.
- User data lives in `data/` and survives application/runtime updates.
- Runtime versions are stored side-by-side for rollback.

## Runtime layout

```text
MorphePortable/
├── MorphePortable.exe
├── MorphePortableUpdater.exe
├── app/
│   └── morphe-desktop.jar
├── runtime/
│   ├── current.txt
│   └── <temurin-version>/
├── data/
└── manifest.json
```

## Development

```powershell
cargo build --release --target x86_64-pc-windows-msvc
```

The GitHub Actions workflow performs the real packaging and release process.

## Important

The placeholder GitHub repository URL in `scripts/fetch-morphe.ps1` / updater defaults must be changed to the final repository before publishing.
