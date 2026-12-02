use std::{
    env,
    path::{Path, PathBuf},
    process::{Command, ExitCode},
};

fn portable_root() -> Option<PathBuf> {
    env::current_exe().ok()?.parent()?.to_path_buf().into()
}

fn read_current_runtime(root: &Path) -> Option<String> {
    let p = root.join("runtime").join("current.txt");
    std::fs::read_to_string(p).ok().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty())
}

fn main() -> ExitCode {
    let root = match portable_root() {
        Some(p) => p,
        None => {
            eprintln!("Morphe Portable: cannot determine executable directory.");
            return ExitCode::from(2);
        }
    };

    let runtime_version = match read_current_runtime(&root) {
        Some(v) => v,
        None => {
            eprintln!("Morphe Portable: runtime/current.txt is missing.");
            return ExitCode::from(3);
        }
    };

    let javaw = root
        .join("runtime")
        .join(&runtime_version)
        .join("bin")
        .join("javaw.exe");

    let jar = root.join("app").join("morphe-desktop.jar");
    let data = root.join("data");

    if !javaw.is_file() {
        eprintln!("Morphe Portable: bundled Java runtime is missing.");
        return ExitCode::from(4);
    }
    if !jar.is_file() {
        eprintln!("Morphe Portable: Morphe JAR is missing.");
        return ExitCode::from(5);
    }

    let _ = std::fs::create_dir_all(&data);

    let mut child = match Command::new(javaw)
        .arg("-jar")
        .arg(&jar)
        .args(env::args().skip(1))
        .env("MORPHE_DATA_DIR", &data)
        .current_dir(&root)
        .spawn()
    {
        Ok(c) => c,
        Err(e) => {
            eprintln!("Morphe Portable: failed to start Java: {e}");
            return ExitCode::from(6);
        }
    };

    // The updater runs independently and waits for the Java child to exit.
    // This keeps the launcher tiny and avoids network code in the hot path.
    let updater = root.join("MorphePortableUpdater.exe");
    if updater.is_file() {
        let _ = Command::new(updater)
            .arg("--wait-pid")
            .arg(child.id().to_string())
            .current_dir(&root)
            .spawn();
    }

    let status = child.wait();

    match status {
        Ok(s) => ExitCode::from(s.code().unwrap_or(1) as u8),
        Err(e) => {
            eprintln!("Morphe Portable: failed to start Java: {e}");
            ExitCode::from(6)
        }
    }
}
