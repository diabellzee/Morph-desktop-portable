#![cfg_attr(windows, windows_subsystem = "windows")]

use std::{
    env, fs,
    path::{Path, PathBuf},
    process::{Command, ExitCode},
};

#[derive(Debug)]
struct ActiveVersions {
    app: String,
    runtime: String,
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

fn read_state(path: &Path) -> Option<ActiveVersions> {
    let contents = std::fs::read_to_string(path).ok()?;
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

fn state_is_usable(root: &Path, state: &ActiveVersions) -> bool {
    root.join("app")
        .join(&state.app)
        .join("morphe-desktop.jar")
        .is_file()
        && root
            .join("runtime")
            .join(&state.runtime)
            .join("bin")
            .join("javaw.exe")
            .is_file()
}

fn active_state(root: &Path) -> Option<ActiveVersions> {
    read_state(&root.join("current.txt"))
        .filter(|state| state_is_usable(root, state))
        .or_else(|| {
            read_state(&root.join("previous.txt")).filter(|state| state_is_usable(root, state))
        })
}

#[cfg(windows)]
fn show_error(message: &str) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{MB_ICONERROR, MB_OK, MessageBoxW};

    let title: Vec<u16> = "Portable Desktop".encode_utf16().chain([0]).collect();
    let body: Vec<u16> = message.encode_utf16().chain([0]).collect();
    unsafe {
        MessageBoxW(
            std::ptr::null_mut(),
            body.as_ptr(),
            title.as_ptr(),
            MB_OK | MB_ICONERROR,
        );
    }
}

#[cfg(not(windows))]
fn show_error(message: &str) {
    eprintln!("{message}");
}

fn fail(message: impl AsRef<str>, code: u8) -> ExitCode {
    show_error(message.as_ref());
    ExitCode::from(code)
}

fn portable_root() -> Option<PathBuf> {
    env::current_exe().ok()?.parent().map(Path::to_path_buf)
}

fn local_gui_runtime_is_available(root: &Path) -> bool {
    let libs = root.join("gui-libs");
    if !libs.is_dir() {
        return false;
    }
    let required = [
        "skiko-awt-runtime-windows-x64-",
        "skiko-awt-",
        "jna-",
        "jna-platform-",
        "oshi-core-",
        "oshi-common-",
    ];
    required.iter().all(|prefix| {
        fs::read_dir(&libs)
            .ok()
            .into_iter()
            .flatten()
            .filter_map(Result::ok)
            .any(|entry| {
                entry.path().is_file()
                    && entry.file_name().to_string_lossy().starts_with(prefix)
                    && entry.path().extension().is_some_and(|ext| ext == "jar")
            })
    })
}

fn run() -> Result<ExitCode, (String, u8)> {
    let root = portable_root().ok_or_else(|| {
        (
            "Cannot determine the portable application directory.".to_owned(),
            2,
        )
    })?;

    let versions = active_state(&root).ok_or_else(|| {
        (
            "Portable version state is missing or invalid.".to_owned(),
            3,
        )
    })?;

    let javaw = root
        .join("runtime")
        .join(&versions.runtime)
        .join("bin")
        .join("javaw.exe");
    let jar = root
        .join("app")
        .join(&versions.app)
        .join("morphe-desktop.jar");
    let data = root.join("data");

    if !javaw.is_file() {
        return Err(("The selected Java runtime is missing. Re-extract the portable package or restore the previous version.".to_owned(), 4));
    }
    if !jar.is_file() {
        return Err(("The selected application JAR is missing. Re-extract the portable package or restore the previous version.".to_owned(), 5));
    }

    std::fs::create_dir_all(&data)
        .map_err(|e| (format!("Cannot create portable data directory:\n{e}"), 6))?;

    let java_bin = javaw.parent().ok_or_else(|| {
        (
            "Cannot determine the bundled Java bin directory.".to_owned(),
            7,
        )
    })?;
    let java_home = java_bin.parent().ok_or_else(|| {
        (
            "Cannot determine the bundled JAVA_HOME directory.".to_owned(),
            7,
        )
    })?;
    let mut path_entries = vec![java_bin.to_path_buf()];
    path_entries.extend(env::split_paths(&env::var_os("PATH").unwrap_or_default()));
    let process_path = env::join_paths(path_entries)
        .map_err(|e| (format!("Cannot construct the bundled Java PATH:\n{e}"), 7))?;

    let args: Vec<_> = env::args_os().skip(1).collect();
    let gui_local = args.is_empty() && local_gui_runtime_is_available(&root);

    let mut child_command = Command::new(&javaw);
    if gui_local {
        // Keep upstream GUI/patcher code intact, but bypass its network bootstrap
        // when the verified Windows GUI runtime is bundled with this distribution.
        let classpath = format!("{};{}\\*", jar.display(), root.join("gui-libs").display());
        child_command
            .arg("-cp")
            .arg(classpath)
            .arg("app.morphe.MorpheLauncherKt")
            .arg("--internal-gui-subprocess");
    } else {
        child_command.arg("-jar").arg(&jar).args(args);
    }

    // Start the updater in the background before launching Morphe. It never
    // blocks application startup and only stages newer versions; activation is
    // deferred until the finalizer runs after Morphe exits.
    let updater = root.join("PortableUpdater.exe");
    if updater.is_file() {
        #[cfg(windows)]
        use std::os::windows::process::CommandExt;

        let mut command = Command::new(&updater);
        command.arg("--background").current_dir(&root);
        #[cfg(windows)]
        command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
        let _ = command.spawn();
    }

    let mut child = child_command
        .env("MORPHE_DATA_DIR", &data)
        .env("JAVA_HOME", java_home)
        .env("PATH", process_path)
        .current_dir(&root)
        .spawn()
        .map_err(|e| (format!("Unable to start the bundled Java runtime:\n{e}"), 7))?;

    let status = child.wait().map_err(|e| {
        (
            format!("Unable to wait for the application process:\n{e}"),
            8,
        )
    })?;

    // The updater is detached so closing the application is never delayed by
    // network access. It stages verified versions and atomically switches current.txt;
    // existing version directories are retained for processes that already use them.
    let updater = root.join("PortableUpdater.exe");
    if updater.is_file() {
        #[cfg(windows)]
        use std::os::windows::process::CommandExt;

        let mut command = Command::new(updater);
        command.arg("--finalize").current_dir(&root);
        #[cfg(windows)]
        command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW

        let _ = command.spawn();
    }

    Ok(ExitCode::from(
        status.code().unwrap_or(1).clamp(0, 255) as u8
    ))
}

fn main() -> ExitCode {
    match run() {
        Ok(code) => code,
        Err((message, code)) => fail(message, code),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_path_traversal_components() {
        for bad in ["..", ".", "../runtime", "25/../../x", "25\\..\\x", ""] {
            assert!(!valid_component(bad), "accepted {bad:?}");
        }
    }

    #[test]
    fn accepts_version_components() {
        for good in ["2.5.0", "25.0.5+8", "25.0.5-1"] {
            assert!(valid_component(good), "rejected {good:?}");
        }
    }

    #[test]
    fn parses_state_and_rejects_unknown_fields() {
        let path = std::env::temp_dir().join(format!("portable-state-{}.txt", std::process::id()));
        std::fs::write(&path, "schema=1\napp=2.5.0\nruntime=25.0.5+8\n").unwrap();
        let state = read_state(&path).unwrap();
        assert_eq!(state.app, "2.5.0");
        assert_eq!(state.runtime, "25.0.5+8");
        std::fs::write(&path, "schema=1\napp=2.5.0\nruntime=25.0.5\nunknown=x\n").unwrap();
        assert!(read_state(&path).is_none());
        let _ = std::fs::remove_file(path);
    }
}
