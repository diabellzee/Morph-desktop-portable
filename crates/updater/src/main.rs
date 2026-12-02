#![cfg_attr(windows, windows_subsystem = "windows")]

use anyhow::{Context, Result, bail};
use reqwest::blocking::{Client, Response};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    env,
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    path::{Path, PathBuf},
    process::Command,
    time::Duration,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum UpdateMode {
    Background,
    Finalize,
    Repair,
}

#[derive(Debug, serde::Serialize, serde::Deserialize)]
struct ManifestCache {
    etag: Option<String>,
    manifest: Manifest,
}

#[derive(Debug, serde::Serialize, serde::Deserialize)]
struct PendingUpdate {
    schema: u32,
    app: String,
    runtime: String,
}

use zip::ZipArchive;

const MANIFEST_URL: &str =
    "https://github.com/diabellzee/Morph-desktop-portable/releases/latest/download/manifest.json";
const MAX_MANIFEST_BYTES: u64 = 1024 * 1024;
const MAX_JAR_BYTES: u64 = 128 * 1024 * 1024;
const MAX_JRE_ARCHIVE_BYTES: u64 = 220 * 1024 * 1024;
const MAX_JRE_EXPANDED_BYTES: u64 = 512 * 1024 * 1024;
const MAX_ZIP_ENTRIES: usize = 20_000;
const UPDATE_CHECK_INTERVAL_SECS: u64 = 6 * 60 * 60;

#[derive(Debug, Deserialize, serde::Serialize, Clone)]
#[serde(rename_all = "camelCase")]
struct Manifest {
    schema: u32,
    channel: String,
    morphe: MorphePackage,
    jre: JrePackage,
}

#[derive(Debug, Deserialize, serde::Serialize, Clone)]
#[serde(rename_all = "camelCase")]
struct MorphePackage {
    version: String,
    tag: String,
    url: String,
    sha256: String,
    size_bytes: u64,
}

#[derive(Debug, Deserialize, serde::Serialize, Clone)]
#[serde(rename_all = "camelCase")]
struct JrePackage {
    distribution: String,
    major: u32,
    version: String,
    architecture: String,
    os: String,
    url: String,
    sha256: String,
    size_bytes: u64,
}

#[derive(Debug)]
struct ActiveVersions {
    app: String,
    runtime: String,
}

fn root() -> Result<PathBuf> {
    Ok(env::current_exe()?
        .parent()
        .context("portable root directory is unavailable")?
        .to_path_buf())
}

fn valid_component(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 100
        && value != "."
        && value != ".."
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'+' | b'-' | b'_'))
        && value.as_bytes()[0].is_ascii_alphanumeric()
}

fn valid_sha256(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit())
}

fn read_state(path: &Path) -> Option<ActiveVersions> {
    let contents = fs::read_to_string(path).ok()?;
    let mut schema = None;
    let mut app = None;
    let mut runtime = None;

    for line in contents.lines() {
        let (key, value) = line.split_once('=')?;
        match key {
            "schema" => schema = Some(value),
            "app" => app = Some(value),
            "runtime" => runtime = Some(value),
            _ => return None,
        }
    }

    if schema != Some("1") {
        return None;
    }
    let app = app?;
    let runtime = runtime?;
    (valid_component(app) && valid_component(runtime)).then_some(ActiveVersions {
        app: app.to_owned(),
        runtime: runtime.to_owned(),
    })
}

fn append_log(root: &Path, message: &str) {
    let dir = root.join("data").join("logs");
    if fs::create_dir_all(&dir).is_err() {
        return;
    }
    if let Ok(mut file) = OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join("portable-updater.log"))
    {
        let _ = writeln!(
            file,
            "[unix:{}] {}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs())
                .unwrap_or_default(),
            message.replace('\n', " ")
        );
    }
}

fn validate_download_url(value: &str) -> Result<()> {
    let url = reqwest::Url::parse(value).context("invalid download URL")?;
    if url.scheme() != "https" || url.host_str() != Some("github.com") {
        bail!("downloads must use HTTPS from github.com");
    }
    if !url.username().is_empty() || url.password().is_some() {
        bail!("credentials are not allowed in download URLs");
    }
    Ok(())
}

fn validate_manifest(manifest: &Manifest) -> Result<()> {
    if manifest.schema != 2 {
        bail!("unsupported manifest schema: {}", manifest.schema);
    }
    if manifest.channel != "stable" {
        bail!("only the stable channel is accepted by this build");
    }
    if !valid_component(&manifest.morphe.version)
        || !manifest.morphe.tag.starts_with('v')
        || manifest.morphe.tag.trim_start_matches('v') != manifest.morphe.version
        || !valid_component(&manifest.jre.version)
    {
        bail!("manifest contains an invalid version or tag");
    }
    if !valid_sha256(&manifest.morphe.sha256) || !valid_sha256(&manifest.jre.sha256) {
        bail!("manifest contains an invalid SHA-256 digest");
    }
    if manifest.morphe.size_bytes == 0 || manifest.morphe.size_bytes > MAX_JAR_BYTES {
        bail!("Morphe JAR size is outside the accepted range");
    }
    if manifest.jre.size_bytes == 0 || manifest.jre.size_bytes > MAX_JRE_ARCHIVE_BYTES {
        bail!("JRE archive size is outside the accepted range");
    }
    if !manifest.jre.distribution.eq_ignore_ascii_case("temurin")
        || manifest.jre.major < 21
        || manifest.jre.architecture != "x64"
        || manifest.jre.os != "windows"
        || !manifest
            .jre
            .version
            .starts_with(&format!("{}.", manifest.jre.major))
    {
        bail!("manifest does not describe a supported Temurin Windows x64 JRE (Java 21 or newer)");
    }
    validate_download_url(&manifest.morphe.url)?;
    validate_download_url(&manifest.jre.url)?;
    Ok(())
}

fn build_http_client() -> Result<Client> {
    Ok(Client::builder()
        .user_agent(concat!("PortableUpdater/", env!("CARGO_PKG_VERSION")))
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(300))
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 5 {
                return attempt.stop();
            }
            match attempt.url().host_str() {
                Some("github.com")
                | Some("release-assets.githubusercontent.com")
                | Some("objects.githubusercontent.com") => {
                    if attempt.url().scheme() == "https" {
                        attempt.follow()
                    } else {
                        attempt.stop()
                    }
                }
                _ => attempt.stop(),
            }
        }))
        .build()?)
}

fn updater_data_dir(root: &Path) -> PathBuf {
    root.join("data").join("updater")
}

fn atomic_write_bytes(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path.parent().context("target has no parent")?;
    fs::create_dir_all(parent)?;
    let temporary = parent.join(format!(
        ".{}.{}.tmp",
        path.file_name().unwrap_or_default().to_string_lossy(),
        std::process::id()
    ));
    {
        let mut file = File::create(&temporary)?;
        file.write_all(bytes)?;
        file.sync_all()?;
    }
    atomic_replace(&temporary, path)?;
    Ok(())
}

fn load_manifest_cache(root: &Path) -> Option<ManifestCache> {
    let path = updater_data_dir(root).join("manifest-cache.json");
    let bytes = fs::read(path).ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn save_manifest_cache(root: &Path, cache: &ManifestCache) -> Result<()> {
    let bytes = serde_json::to_vec(cache)?;
    atomic_write_bytes(&updater_data_dir(root).join("manifest-cache.json"), &bytes)
}

fn fetch_manifest(client: &Client, root: &Path) -> Result<Manifest> {
    let cached = load_manifest_cache(root);
    let mut request = client.get(MANIFEST_URL);
    if let Some(etag) = cached.as_ref().and_then(|c| c.etag.as_deref()) {
        request = request.header(reqwest::header::IF_NONE_MATCH, etag);
    }

    let response = request
        .send()
        .context("could not contact the portable release manifest")?;

    if response.status() == reqwest::StatusCode::NOT_MODIFIED {
        return cached
            .map(|c| c.manifest)
            .context("server returned 304 but no cached manifest is available");
    }

    let response = response
        .error_for_status()
        .context("portable release manifest request failed")?;

    if response
        .content_length()
        .is_some_and(|len| len > MAX_MANIFEST_BYTES)
    {
        bail!("manifest exceeds the size limit");
    }
    let etag = response
        .headers()
        .get(reqwest::header::ETAG)
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned);

    let mut bytes = Vec::new();
    response
        .take(MAX_MANIFEST_BYTES + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_MANIFEST_BYTES {
        bail!("manifest exceeds the size limit");
    }
    let manifest: Manifest = serde_json::from_slice(&bytes).context("invalid manifest JSON")?;
    validate_manifest(&manifest)?;
    save_manifest_cache(
        root,
        &ManifestCache {
            etag,
            manifest: manifest.clone(),
        },
    )?;
    Ok(manifest)
}

fn sha256_file(path: &Path) -> Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buffer = [0_u8; 1024 * 1024];
    loop {
        let count = file.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        hasher.update(&buffer[..count]);
    }
    Ok(hex::encode(hasher.finalize()))
}

fn download_to_file(
    client: &Client,
    url: &str,
    destination: &Path,
    expected_size: u64,
    max_size: u64,
) -> Result<()> {
    let mut response: Response = client
        .get(url)
        .send()
        .with_context(|| format!("download request failed: {url}"))?
        .error_for_status()
        .context("download returned an unsuccessful HTTP status")?;

    if response
        .content_length()
        .is_some_and(|len| len != expected_size || len > max_size)
    {
        bail!("download size does not match the manifest");
    }

    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(destination)
        .with_context(|| format!("cannot create {}", destination.display()))?;

    let mut written = 0_u64;
    let mut buffer = [0_u8; 64 * 1024];
    loop {
        let count = response.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        written = written
            .checked_add(count as u64)
            .context("download size overflow")?;
        if written > max_size || written > expected_size {
            bail!("download exceeded the manifest size");
        }
        file.write_all(&buffer[..count])?;
    }

    file.sync_all()?;
    if written != expected_size {
        bail!("download was incomplete: expected {expected_size} bytes, received {written}");
    }
    Ok(())
}

fn download_verified(
    client: &Client,
    url: &str,
    destination: &Path,
    expected_size: u64,
    max_size: u64,
    expected_sha256: &str,
) -> Result<()> {
    if let Err(error) = download_to_file(client, url, destination, expected_size, max_size) {
        let _ = fs::remove_file(destination);
        return Err(error);
    }

    let actual = sha256_file(destination)?;
    if !actual.eq_ignore_ascii_case(expected_sha256) {
        let _ = fs::remove_file(destination);
        bail!(
            "SHA-256 mismatch: expected {}, received {}",
            expected_sha256,
            actual
        );
    }
    Ok(())
}

fn version_numbers(value: &str) -> Vec<u64> {
    value
        .trim_start_matches('v')
        .split(['.', '+', '-'])
        .filter_map(|part| {
            let digits: String = part.chars().take_while(|c| c.is_ascii_digit()).collect();
            if digits.is_empty() {
                None
            } else {
                digits.parse().ok()
            }
        })
        .collect()
}

fn compare_versions(left: &str, right: &str) -> std::cmp::Ordering {
    let left = version_numbers(left);
    let right = version_numbers(right);
    let length = left.len().max(right.len());
    for index in 0..length {
        match left
            .get(index)
            .copied()
            .unwrap_or(0)
            .cmp(&right.get(index).copied().unwrap_or(0))
        {
            std::cmp::Ordering::Equal => {}
            ordering => return ordering,
        }
    }
    std::cmp::Ordering::Equal
}

fn should_install(target: &str, current: &str, component: &str) -> Result<bool> {
    match compare_versions(target, current) {
        std::cmp::Ordering::Less => {
            bail!("refusing to downgrade {component} from {current} to {target}")
        }
        std::cmp::Ordering::Equal => Ok(target != current),
        std::cmp::Ordering::Greater => Ok(true),
    }
}

fn quarantine_version_dir(parent: &Path, version: &str, kind: &str) -> Result<()> {
    let source = parent.join(version);
    if !source.exists() {
        return Ok(());
    }
    let quarantine = parent.join(format!(".broken-{kind}-{version}-{}", std::process::id()));
    if quarantine.exists() {
        fs::remove_dir_all(&quarantine)?;
    }
    fs::rename(&source, &quarantine).with_context(|| {
        format!(
            "cannot quarantine broken {kind} version directory {}",
            source.display()
        )
    })?;
    Ok(())
}

fn install_morphe(client: &Client, root: &Path, package: &MorphePackage) -> Result<PathBuf> {
    let app_root = root.join("app");
    fs::create_dir_all(&app_root)?;
    let final_dir = app_root.join(&package.version);
    let jar = final_dir.join("morphe-desktop.jar");

    if jar.is_file() {
        let actual = sha256_file(&jar)?;
        if actual.eq_ignore_ascii_case(&package.sha256) {
            return Ok(final_dir);
        }
        append_log(
            root,
            &format!(
                "Morphe {} is corrupt; quarantining it for self-healing.",
                package.version
            ),
        );
        quarantine_version_dir(&app_root, &package.version, "app")?;
    } else if final_dir.exists() {
        append_log(
            root,
            &format!(
                "Morphe {} is incomplete; quarantining it for self-healing.",
                package.version
            ),
        );
        quarantine_version_dir(&app_root, &package.version, "app")?;
    }

    let staging = app_root.join(format!(
        ".staging-{}-{}",
        package.version,
        std::process::id()
    ));
    if staging.exists() {
        fs::remove_dir_all(&staging)?;
    }
    fs::create_dir(&staging)?;
    let staged_jar = staging.join("morphe-desktop.jar");

    let result = (|| {
        download_verified(
            client,
            &package.url,
            &staged_jar,
            package.size_bytes,
            MAX_JAR_BYTES,
            &package.sha256,
        )?;
        fs::rename(&staging, &final_dir)?;
        Ok(final_dir.clone())
    })();

    if result.is_err() {
        let _ = fs::remove_dir_all(&staging);
    }
    result
}

fn find_java_home(extracted: &Path) -> Result<PathBuf> {
    if extracted.join("bin").join("javaw.exe").is_file()
        && extracted.join("bin").join("java.exe").is_file()
    {
        return Ok(extracted.to_path_buf());
    }
    for entry in fs::read_dir(extracted)? {
        let path = entry?.path();
        if path.is_dir()
            && path.join("bin").join("javaw.exe").is_file()
            && path.join("bin").join("java.exe").is_file()
        {
            return Ok(path);
        }
    }
    bail!("archive does not contain a valid Windows JRE home")
}

fn validate_java_home(java_home: &Path, required_major: u32) -> Result<()> {
    let output = Command::new(java_home.join("bin").join("java.exe"))
        .arg("-version")
        .output()
        .context("could not execute the staged Java runtime")?;
    if !output.status.success() {
        bail!("staged Java runtime failed its -version check");
    }
    let version_output = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    if !version_output.contains(&format!("\"{required_major}")) {
        bail!("staged Java runtime is not Java {required_major}");
    }
    Ok(())
}

fn extract_zip_safely(archive_path: &Path, destination: &Path) -> Result<()> {
    let file = File::open(archive_path)?;
    let mut archive = ZipArchive::new(file).context("invalid JRE ZIP archive")?;
    if archive.len() > MAX_ZIP_ENTRIES {
        bail!("JRE archive contains too many entries");
    }

    fs::create_dir_all(destination)?;
    let mut expanded = 0_u64;

    for index in 0..archive.len() {
        let mut entry = archive.by_index(index)?;
        let name = entry
            .enclosed_name()
            .context("JRE archive contains an unsafe path")?
            .to_owned();

        if entry
            .unix_mode()
            .is_some_and(|mode| (mode & 0o170000) == 0o120000)
        {
            bail!("symbolic links are not accepted in JRE archives");
        }

        let declared_size = entry.size();
        expanded = expanded
            .checked_add(declared_size)
            .context("expanded archive size overflow")?;
        if expanded > MAX_JRE_EXPANDED_BYTES {
            bail!("expanded JRE archive exceeds the size limit");
        }

        let output = destination.join(name);
        if entry.is_dir() {
            fs::create_dir_all(&output)?;
            continue;
        }
        let parent = output
            .parent()
            .context("archive entry has no parent directory")?;
        fs::create_dir_all(parent)?;

        let mut output_file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&output)
            .with_context(|| format!("cannot create extracted file {}", output.display()))?;
        let mut copied = 0_u64;
        let mut buffer = [0_u8; 64 * 1024];
        loop {
            let count = entry.read(&mut buffer)?;
            if count == 0 {
                break;
            }
            copied = copied
                .checked_add(count as u64)
                .context("expanded file size overflow")?;
            if copied > declared_size || expanded - declared_size + copied > MAX_JRE_EXPANDED_BYTES
            {
                bail!("JRE ZIP entry exceeded its declared or global expanded size");
            }
            output_file.write_all(&buffer[..count])?;
        }
        if copied != declared_size {
            bail!("JRE ZIP entry size did not match its directory metadata");
        }
        output_file.sync_all()?;
    }
    Ok(())
}

fn install_jre(client: &Client, root: &Path, package: &JrePackage) -> Result<PathBuf> {
    let runtime_root = root.join("runtime");
    fs::create_dir_all(&runtime_root)?;
    let final_dir = runtime_root.join(&package.version);

    if final_dir.join("bin").join("javaw.exe").is_file()
        && final_dir.join("bin").join("java.exe").is_file()
    {
        match validate_java_home(&final_dir, package.major) {
            Ok(()) => return Ok(final_dir),
            Err(error) => {
                append_log(
                    root,
                    &format!(
                        "Temurin {} failed validation ({error:#}); quarantining it for self-healing.",
                        package.version
                    ),
                );
                quarantine_version_dir(&runtime_root, &package.version, "runtime")?;
            }
        }
    } else if final_dir.exists() {
        append_log(
            root,
            &format!(
                "Temurin {} is incomplete; quarantining it for self-healing.",
                package.version
            ),
        );
        quarantine_version_dir(&runtime_root, &package.version, "runtime")?;
    }

    let staging = runtime_root.join(format!(
        ".staging-{}-{}",
        package.version,
        std::process::id()
    ));
    if staging.exists() {
        fs::remove_dir_all(&staging)?;
    }
    fs::create_dir(&staging)?;
    let archive_path = staging.join("temurin.zip");
    let extracted = staging.join("extracted");

    let result = (|| {
        download_verified(
            client,
            &package.url,
            &archive_path,
            package.size_bytes,
            MAX_JRE_ARCHIVE_BYTES,
            &package.sha256,
        )?;
        extract_zip_safely(&archive_path, &extracted)?;
        let java_home = find_java_home(&extracted)?;
        validate_java_home(&java_home, package.major)?;

        // Keep the runtime version directory flat: runtime/<version>/bin/javaw.exe.
        fs::rename(&java_home, &final_dir)?;
        if staging.exists() {
            fs::remove_dir_all(&staging)?;
        }
        Ok(final_dir.clone())
    })();

    if result.is_err() {
        let _ = fs::remove_dir_all(&staging);
    }
    result
}

#[cfg(windows)]
fn atomic_replace(source: &Path, destination: &Path) -> Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{
        MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH, MoveFileExW,
    };

    let source_w: Vec<u16> = source.as_os_str().encode_wide().chain([0]).collect();
    let destination_w: Vec<u16> = destination.as_os_str().encode_wide().chain([0]).collect();
    let result = unsafe {
        MoveFileExW(
            source_w.as_ptr(),
            destination_w.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    };
    if result == 0 {
        bail!(
            "atomic state-file replacement failed (Windows error {})",
            unsafe { windows_sys::Win32::Foundation::GetLastError() }
        );
    }
    Ok(())
}

#[cfg(not(windows))]
fn atomic_replace(source: &Path, destination: &Path) -> Result<()> {
    if destination.exists() {
        fs::remove_file(destination)?;
    }
    fs::rename(source, destination)?;
    Ok(())
}

fn write_state_atomic(root: &Path, name: &str, state: &str) -> Result<()> {
    let destination = root.join(name);
    let temporary = root.join(format!(".{name}.{}.tmp", std::process::id()));
    {
        let mut file = File::create(&temporary)?;
        file.write_all(state.as_bytes())?;
        file.sync_all()?;
    }
    atomic_replace(&temporary, &destination)
}

#[cfg(windows)]
struct UpdaterMutex(windows_sys::Win32::Foundation::HANDLE);

#[cfg(windows)]
impl Drop for UpdaterMutex {
    fn drop(&mut self) {
        unsafe {
            windows_sys::Win32::Foundation::CloseHandle(self.0);
        }
    }
}

fn updater_mutex_name(root: &Path) -> String {
    let canonical = fs::canonicalize(root).unwrap_or_else(|_| root.to_path_buf());
    let normalized = canonical.to_string_lossy().to_ascii_lowercase();
    let digest = Sha256::digest(normalized.as_bytes());
    format!(
        "Local\\PortableDesktopDistributionUpdater-{}",
        &hex::encode(digest)[..24]
    )
}

#[cfg(windows)]
fn acquire_updater_mutex(root: &Path, wait: bool) -> Result<Option<UpdaterMutex>> {
    use windows_sys::Win32::Foundation::{ERROR_ALREADY_EXISTS, GetLastError, SetLastError};
    use windows_sys::Win32::System::Threading::CreateMutexW;

    let name = updater_mutex_name(root);
    let name: Vec<u16> = name.encode_utf16().chain([0]).collect();
    unsafe { SetLastError(0) };
    let handle = unsafe { CreateMutexW(std::ptr::null(), 0, name.as_ptr()) };
    if handle.is_null() {
        bail!(
            "could not create updater mutex (Windows error {})",
            unsafe { GetLastError() }
        );
    }
    if unsafe { GetLastError() } == ERROR_ALREADY_EXISTS {
        unsafe {
            windows_sys::Win32::Foundation::CloseHandle(handle);
        }
        if !wait {
            return Ok(None);
        }
        for _ in 0..600 {
            std::thread::sleep(Duration::from_millis(500));
            unsafe { SetLastError(0) };
            let retry = unsafe { CreateMutexW(std::ptr::null(), 0, name.as_ptr()) };
            if retry.is_null() {
                bail!("could not retry updater mutex (Windows error {})", unsafe {
                    GetLastError()
                });
            }
            if unsafe { GetLastError() } != ERROR_ALREADY_EXISTS {
                return Ok(Some(UpdaterMutex(retry)));
            }
            unsafe { windows_sys::Win32::Foundation::CloseHandle(retry) };
        }
        bail!("timed out waiting for another updater instance");
    }
    Ok(Some(UpdaterMutex(handle)))
}

#[cfg(not(windows))]
fn acquire_updater_mutex(_root: &Path, _wait: bool) -> Result<Option<()>> {
    Ok(Some(()))
}

fn update_check_due(root: &Path) -> Result<bool> {
    let marker = root.join("data").join("portable-updater-last-check.txt");
    let previous = match fs::read_to_string(marker) {
        Ok(contents) => contents.trim().parse::<u64>().unwrap_or_default(),
        Err(_) => 0,
    };
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or_default();
    Ok(now.saturating_sub(previous) >= UPDATE_CHECK_INTERVAL_SECS)
}

fn record_update_check(root: &Path) -> Result<()> {
    let data = root.join("data");
    fs::create_dir_all(&data)?;
    let marker = data.join("portable-updater-last-check.txt");
    let temporary = data.join(format!(".last-check-{}.tmp", std::process::id()));
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or_default();

    {
        let mut file = File::create(&temporary)?;
        writeln!(file, "{now}")?;
        file.sync_all()?;
    }
    atomic_replace(&temporary, &marker)
}

fn pending_path(root: &Path) -> PathBuf {
    updater_data_dir(root).join("pending.json")
}

fn write_pending(root: &Path, app: &str, runtime: &str) -> Result<()> {
    let pending = PendingUpdate {
        schema: 1,
        app: app.to_owned(),
        runtime: runtime.to_owned(),
    };
    let bytes = serde_json::to_vec(&pending)?;
    atomic_write_bytes(&pending_path(root), &bytes)
}

fn read_pending(root: &Path) -> Option<PendingUpdate> {
    let bytes = fs::read(pending_path(root)).ok()?;
    let pending: PendingUpdate = serde_json::from_slice(&bytes).ok()?;
    if pending.schema == 1 && valid_component(&pending.app) && valid_component(&pending.runtime) {
        Some(pending)
    } else {
        None
    }
}

fn clear_pending(root: &Path) -> Result<()> {
    let path = pending_path(root);
    if path.exists() {
        fs::remove_file(path)?;
    }
    Ok(())
}

fn activate_pending(root: &Path, current: &ActiveVersions) -> Result<bool> {
    let pending = match read_pending(root) {
        Some(p) => p,
        None => return Ok(false),
    };

    let app = root
        .join("app")
        .join(&pending.app)
        .join("morphe-desktop.jar");
    let runtime = root
        .join("runtime")
        .join(&pending.runtime)
        .join("bin")
        .join("javaw.exe");
    if !app.is_file() || !runtime.is_file() {
        append_log(root, "Pending update is incomplete; discarding it.");
        clear_pending(root)?;
        return Ok(false);
    }

    let previous = format!(
        "schema=1\napp={}\nruntime={}\n",
        current.app, current.runtime
    );
    let next = format!(
        "schema=1\napp={}\nruntime={}\n",
        pending.app, pending.runtime
    );

    if next != previous {
        write_state_atomic(root, "previous.txt", &previous)?;
        write_state_atomic(root, "current.txt", &next)?;
        append_log(
            root,
            &format!(
                "Activated staged Morphe {} and Temurin {}.",
                pending.app, pending.runtime
            ),
        );
    }
    clear_pending(root)?;
    Ok(true)
}

fn run_update(mode: UpdateMode) -> Result<()> {
    let root = root()?;

    let wait_for_lock = matches!(mode, UpdateMode::Finalize | UpdateMode::Repair);
    let _mutex = match acquire_updater_mutex(&root, wait_for_lock)? {
        Some(guard) => guard,
        None => {
            append_log(&root, "Another updater instance is already running.");
            return Ok(());
        }
    };

    if mode == UpdateMode::Finalize {
        let current = read_state(&root.join("current.txt"))
            .or_else(|| read_state(&root.join("previous.txt")))
            .context("no valid current or previous version state was found")?;

        if activate_pending(&root, &current)? {
            cleanup_old_versions(&root)?;
            record_update_check(&root)?;
            return Ok(());
        }

        if !update_check_due(&root)? {
            append_log(
                &root,
                "Finalize found no staged update; six-hour check interval has not elapsed.",
            );
            return Ok(());
        }
    }

    if mode == UpdateMode::Background && !update_check_due(&root)? {
        append_log(
            &root,
            "Skipped background update check; six-hour interval has not elapsed.",
        );
        return Ok(());
    }

    let client = build_http_client()?;
    let manifest = fetch_manifest(&client, &root)?;
    let current = read_state(&root.join("current.txt"))
        .or_else(|| read_state(&root.join("previous.txt")))
        .context("no valid current or previous version state was found")?;

    let app_update = compare_versions(&manifest.morphe.version, &current.app).is_gt();
    let jre_update = compare_versions(&manifest.jre.version, &current.runtime).is_gt();

    if mode == UpdateMode::Background && !app_update && !jre_update {
        record_update_check(&root)?;
        append_log(&root, "No Morphe or JRE update is available.");
        return Ok(());
    }

    if compare_versions(&manifest.morphe.version, &current.app).is_lt() {
        bail!(
            "refusing to downgrade Morphe from {} to {}",
            current.app,
            manifest.morphe.version
        );
    }
    if compare_versions(&manifest.jre.version, &current.runtime).is_lt() {
        bail!(
            "refusing to downgrade Temurin from {} to {}",
            current.runtime,
            manifest.jre.version
        );
    }

    // Only repair the active installation in explicit repair/finalize mode.
    // Background mode never mutates the version currently being used.
    if mode != UpdateMode::Background && !app_update {
        let active_jar = root
            .join("app")
            .join(&current.app)
            .join("morphe-desktop.jar");
        if !active_jar.is_file()
            || !sha256_file(&active_jar)?.eq_ignore_ascii_case(&manifest.morphe.sha256)
        {
            append_log(
                &root,
                &format!(
                    "Active Morphe {} is missing or corrupt; self-healing.",
                    current.app
                ),
            );
        }
    }

    if mode != UpdateMode::Background && !jre_update {
        let active_runtime = root.join("runtime").join(&current.runtime);
        if let Err(error) = validate_java_home(&active_runtime, manifest.jre.major) {
            append_log(
                &root,
                &format!(
                    "Active Temurin {} failed validation ({error:#}); self-healing.",
                    current.runtime
                ),
            );
        }
    }

    let target_app = if app_update || mode != UpdateMode::Background {
        install_morphe(&client, &root, &manifest.morphe)?
    } else {
        root.join("app").join(&current.app)
    };
    let target_runtime = if jre_update || mode != UpdateMode::Background {
        install_jre(&client, &root, &manifest.jre)?
    } else {
        root.join("runtime").join(&current.runtime)
    };

    if mode == UpdateMode::Background {
        if app_update || jre_update {
            write_pending(&root, &manifest.morphe.version, &manifest.jre.version)?;
            append_log(
                &root,
                &format!(
                    "Staged Morphe {} and Temurin {}; activation deferred until application exit.",
                    manifest.morphe.version, manifest.jre.version
                ),
            );
        }
        record_update_check(&root)?;
        return Ok(());
    }

    let next_state = format!(
        "schema=1\napp={}\nruntime={}\n",
        manifest.morphe.version, manifest.jre.version
    );
    let previous_state = format!(
        "schema=1\napp={}\nruntime={}\n",
        current.app, current.runtime
    );

    if next_state != previous_state {
        write_state_atomic(&root, "previous.txt", &previous_state)?;
        write_state_atomic(&root, "current.txt", &next_state)?;
        append_log(
            &root,
            &format!(
                "Activated Morphe {} ({}) and Temurin {}.",
                manifest.morphe.version, manifest.morphe.tag, manifest.jre.version
            ),
        );
    } else {
        append_log(&root, "No Morphe or JRE update is available.");
    }

    let _ = (target_app, target_runtime);
    clear_pending(&root)?;
    cleanup_old_versions(&root)?;
    record_update_check(&root)?;
    Ok(())
}

fn cleanup_old_versions(root: &Path) -> Result<()> {
    // Cleanup is intentionally conservative: current/previous are retained, and
    // only version directories older than those two are considered. Since this
    // runs from --finalize after Morphe exits, it is safe for the normal single
    // instance case. If multiple portable instances/processes are used, an old
    // version is simply retained when deletion fails.
    let current = read_state(&root.join("current.txt"));
    let previous = read_state(&root.join("previous.txt"));
    let keep_app = [
        current.as_ref().map(|s| s.app.as_str()),
        previous.as_ref().map(|s| s.app.as_str()),
    ];
    let keep_runtime = [
        current.as_ref().map(|s| s.runtime.as_str()),
        previous.as_ref().map(|s| s.runtime.as_str()),
    ];

    for (kind, keep) in [("app", keep_app), ("runtime", keep_runtime)] {
        let dir = root.join(kind);
        if !dir.is_dir() {
            continue;
        }
        for entry in fs::read_dir(&dir)? {
            let path = entry?.path();
            if !path.is_dir() {
                continue;
            }
            let name = path
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or_default();
            if name.starts_with(".") || keep.iter().flatten().any(|v| *v == name) {
                continue;
            }
            if fs::remove_dir_all(&path).is_ok() {
                append_log(root, &format!("Removed obsolete {kind} version {name}."));
            }
        }
    }
    Ok(())
}

fn main() {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let mode = if args.iter().any(|arg| arg == "--repair") {
        UpdateMode::Repair
    } else if args.iter().any(|arg| arg == "--finalize") {
        UpdateMode::Finalize
    } else {
        UpdateMode::Background
    };
    if let Err(error) = run_update(mode)
        && let Ok(root) = root()
    {
        append_log(&root, &format!("Update failed: {error:#}"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn updater_mutex_is_scoped_to_installation_directory() {
        let one = std::env::temp_dir().join("portable-distribution-one");
        let two = std::env::temp_dir().join("portable-distribution-two");
        assert_ne!(updater_mutex_name(&one), updater_mutex_name(&two));
    }

    #[test]
    fn version_comparison_handles_java_build_numbers() {
        assert!(compare_versions("25.0.5+8", "25.0.4+9").is_gt());
        assert!(compare_versions("25.0.5+8", "25.0.5+7").is_gt());
        assert!(compare_versions("2.5.0", "2.4.9").is_gt());
        assert!(compare_versions("2.5.0", "2.5.0").is_eq());
    }

    #[test]
    fn version_component_rejects_paths() {
        assert!(!valid_component("../runtime"));
        assert!(!valid_component("25\\..\\evil"));
        assert!(valid_component("25.0.5+8"));
    }

    #[test]
    fn sha256_validator_requires_64_hex_characters() {
        assert!(valid_sha256(&"a".repeat(64)));
        assert!(!valid_sha256("xyz"));
        assert!(!valid_sha256(&"g".repeat(64)));
    }
}
