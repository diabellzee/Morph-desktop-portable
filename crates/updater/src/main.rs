use anyhow::{bail, Context, Result};
use reqwest::Client;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    env,
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    process::Command,
    thread,
    time::Duration,
};
use tempfile::NamedTempFile;

#[derive(Debug, Deserialize)]
struct Manifest {
    schema: u32,
    channel: String,
    jre: Jre,
}

#[derive(Debug, Deserialize)]
struct Jre {
    distribution: String,
    version: String,
    url: String,
    sha256: String,
}

fn root() -> Result<PathBuf> {
    Ok(env::current_exe()?.parent().context("no executable parent")?.to_path_buf())
}

fn current_version(root: &Path) -> Option<String> {
    fs::read_to_string(root.join("runtime").join("current.txt"))
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
}

async fn fetch_manifest(client: &Client, url: &str) -> Result<Manifest> {
    Ok(client.get(url).send().await?.error_for_status()?.json().await?)
}

async fn download(client: &Client, url: &str, dst: &Path) -> Result<()> {
    let mut response = client.get(url).send().await?.error_for_status()?;
    let mut file = fs::File::create(dst)?;
    while let Some(chunk) = response.chunk().await? {
        file.write_all(&chunk)?;
    }
    Ok(())
}

fn sha256_file(path: &Path) -> Result<String> {
    let mut file = fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 1024 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 { break; }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

fn extract_zip(zip_path: &Path, target: &Path) -> Result<()> {
    let file = fs::File::open(zip_path)?;
    let mut archive = zip::ZipArchive::new(file)?;
    fs::create_dir_all(target)?;

    for i in 0..archive.len() {
        let mut entry = archive.by_index(i)?;
        let enclosed = entry.enclosed_name().context("unsafe zip path")?.to_owned();
        let out = target.join(enclosed);

        if entry.is_dir() {
            fs::create_dir_all(&out)?;
        } else {
            if let Some(parent) = out.parent() {
                fs::create_dir_all(parent)?;
            }
            let mut out_file = fs::File::create(&out)?;
            std::io::copy(&mut entry, &mut out_file)?;
        }
    }
    Ok(())
}

fn find_java_home(extracted: &Path) -> Result<PathBuf> {
    let direct = extracted.join("bin").join("javaw.exe");
    if direct.is_file() {
        return Ok(extracted.to_path_buf());
    }

    for entry in fs::read_dir(extracted)? {
        let p = entry?.path();
        if p.is_dir() && p.join("bin").join("javaw.exe").is_file() {
            return Ok(p);
        }
    }

    bail!("ZIP does not contain a Windows Java runtime")
}



fn wait_for_pid(pid: u32) -> Result<()> {
    #[cfg(windows)]
    {
        // `tasklist` is available on supported Windows versions and avoids
        // adding a process-inspection dependency to this small updater.
        loop {
            let output = Command::new("tasklist")
                .args(["/FI", &format!("PID eq {pid}"), "/NH"])
                .output()?;
            let stdout = String::from_utf8_lossy(&output.stdout);
            if !stdout.contains(&pid.to_string()) {
                break;
            }
            thread::sleep(Duration::from_millis(500));
        }
    }
    Ok(())
}

fn launch_morphe(root: &Path) -> Result<()> {
    let exe = root.join("MorphePortable.exe");
    Command::new(exe).current_dir(root).spawn()?;
    Ok(())
}

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<String> = env::args().collect();
    if let Some(pos) = args.iter().position(|a| a == "--wait-pid") {
        let pid: u32 = args.get(pos + 1).context("missing PID after --wait-pid")?.parse()?;
        wait_for_pid(pid)?;
    }

    let root = root()?;
    let manifest_url = env::var("MORPHE_PORTABLE_MANIFEST")
        .unwrap_or_else(|_| "https://raw.githubusercontent.com/yourname/morphe-desktop-portable/main/manifest.json".into());

    let client = Client::builder()
        .user_agent("MorphePortableUpdater/0.1")
        .build()?;

    let manifest = fetch_manifest(&client, &manifest_url).await?;
    if manifest.schema != 1 {
        bail!("unsupported manifest schema {}", manifest.schema);
    }

    if manifest.jre.distribution.to_ascii_lowercase() != "temurin" {
        bail!("unsupported JRE distribution: {}", manifest.jre.distribution);
    }

    if current_version(&root).as_deref() == Some(&manifest.jre.version) {
        println!("JRE {} is already current.", manifest.jre.version);
        // The normal launcher will already exit after Morphe. Do not relaunch.
        return Ok(());
    }

    let temp = NamedTempFile::new_in(&root)?;
    download(&client, &manifest.jre.url, temp.path()).await?;

    let actual = sha256_file(temp.path())?;
    if !actual.eq_ignore_ascii_case(&manifest.jre.sha256) {
        bail!("SHA-256 mismatch: expected {}, got {}", manifest.jre.sha256, actual);
    }

    let staging = root.join("runtime").join(format!(".staging-{}", manifest.jre.version));
    if staging.exists() {
        fs::remove_dir_all(&staging)?;
    }
    extract_zip(temp.path(), &staging)?;

    let java_home = find_java_home(&staging)?;
    let final_dir = root.join("runtime").join(&manifest.jre.version);
    if final_dir.exists() {
        fs::remove_dir_all(&final_dir)?;
    }

    fs::rename(&java_home, &final_dir)?;

    // Remove the temporary extraction directory if the ZIP had a top-level folder.
    if staging.exists() {
        let _ = fs::remove_dir_all(&staging);
    }

    let current = root.join("runtime").join("current.txt");
    let tmp_current = root.join("runtime").join("current.txt.tmp");
    fs::write(&tmp_current, format!("{}\n", manifest.jre.version))?;
    fs::rename(tmp_current, current)?;

    println!("Updated bundled JRE to {}", manifest.jre.version);
    launch_morphe(&root)?;
    Ok(())
}
