//! AppKit controller for the managed macOS preview bundle.
use std::{
    env,
    ffi::{CStr, c_char, c_int, c_uint},
    fs,
    io::Write,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

use anyhow::{Context, Result, ensure};

use crate::{Settings, VerifierRecord, srp};

const LABEL: &str = "cn.makesall.wayshare-preview";

unsafe extern "C" {
    fn ws_setup_uid() -> c_uint;
    fn ws_setup_run();
}

pub fn opened_for_setup() -> bool {
    env::args_os().nth(1).is_none()
        && env::current_exe().ok().as_deref()
            .and_then(|p| p.ancestors().nth(3))
            .and_then(Path::extension)
            .is_some_and(|ext| ext == "app")
}

pub fn run() -> Result<()> {
    // AppKit retains the controller and runs its event loop on the main thread.
    unsafe { ws_setup_run() };
    Ok(())
}

fn settings() -> Result<Settings> {
    let home = PathBuf::from(env::var_os("HOME").context("HOME is not set")?);
    Settings::load(Some(&home.join(".config/wayshare-preview/config.toml")))
}

fn target() -> String {
    format!("gui/{}/{LABEL}", unsafe { ws_setup_uid() })
}

enum Service {
    Missing,
    Stopped,
    Starting,
    Listening,
}

fn service(port: u16) -> Service {
    let Ok(output) = Command::new("/bin/launchctl").args(["print", &target()]).output() else {
        return Service::Missing;
    };
    if !output.status.success() {
        return Service::Missing;
    }
    let job = String::from_utf8_lossy(&output.stdout);
    let pid = job.lines().find_map(|line| line.trim().strip_prefix("pid = "))
        .and_then(|v| v.parse::<u32>().ok());
    let Some(pid) = pid else { return Service::Stopped };
    if port != 0 && Command::new("/usr/sbin/lsof")
        .args(["-nP", "-a", "-p", &pid.to_string(), &format!("-iTCP:{port}"), "-sTCP:LISTEN"])
        .stdout(Stdio::null()).stderr(Stdio::null()).status().is_ok_and(|s| s.success())
    {
        Service::Listening
    } else {
        Service::Starting
    }
}

// The buffers are fixed by the matching AppKit declaration and live for this call.
#[unsafe(no_mangle)]
unsafe extern "C" fn ws_state(info: *mut u16, user: *mut c_char) {
    let info = unsafe { &mut *info.cast::<[u16; 5]>() };
    let user = unsafe { &mut *user.cast::<[u8; 65]>() };
    let mut name = String::new();
    let mut ready = false;
    let (mut input, mut port, mut udp) = (true, 0, 0);
    if let Ok(s) = settings() {
        (input, port, udp) = (s.input.enabled, s.listen.port(), s.hp.port);
        let config_ok = s.output.is_none() && s.dev.dh_username.is_none()
            && !s.dev.test_pattern && s.dev.hp_stub_dir.is_none() && s.hp.enabled;
        if let Ok(verifier) = s.srp_path().and_then(|p| VerifierRecord::load(&p)) {
            name = verifier.username;
            ready = config_ok;
        }
    }
    let state = match service(port) {
        Service::Missing => 0,
        Service::Stopped => 1,
        Service::Starting => 2,
        Service::Listening => 3,
    };
    *info = [state, u16::from(ready), u16::from(input), port, udp];
    *user = [0; 65];
    if name.len() <= 64 {
        user[..name.len()].copy_from_slice(name.as_bytes());
    }
}

#[unsafe(no_mangle)]
extern "C" fn ws_control(action: c_int) -> c_int {
    let target = target();
    let args = match action {
        0 => vec!["kill", "SIGTERM", &target],
        1 => vec!["kickstart", &target],
        2 => vec!["kickstart", "-k", &target],
        _ => return 0,
    };
    c_int::from(Command::new("/bin/launchctl").args(args)
        .stdout(Stdio::null()).stderr(Stdio::null()).status().is_ok_and(|s| s.success()))
}

fn valid_user(name: &str) -> bool {
    !name.is_empty() && name.len() <= 64
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

fn save_verifier(path: &Path, record: &VerifierRecord) -> Result<()> {
    let parent = path.parent().context("missing SRP directory")?;
    fs::create_dir_all(parent)?;
    let temp = parent.join(format!(".wayshare-srp-{:016x}", rand::random::<u64>()));
    let mut out = fs::OpenOptions::new().create_new(true).write(true).mode(0o600).open(&temp)?;
    let result = (|| -> std::io::Result<()> {
        out.write_all(record.to_text().as_bytes())?;
        out.sync_all()?;
        fs::rename(&temp, path)
    })();
    if result.is_err() { let _ = fs::remove_file(temp); }
    Ok(result?)
}

fn save_credentials(user: &str, pw: &[u8], confirmation: &[u8]) -> Result<()> {
    ensure!(valid_user(user), "invalid username");
    ensure!(std::str::from_utf8(pw)?.chars().count() >= 8 && pw.len() <= 256 && pw == confirmation, "invalid password");
    let path = settings()?.srp_path()?;
    save_verifier(&path, &VerifierRecord::generate(user, pw, srp::DEFAULT_ITERATIONS))
}

// AppKit retains the three strings only until this call returns. Nothing is logged.
#[unsafe(no_mangle)]
unsafe extern "C" fn ws_save_credentials(user: *const c_char, pw: *const c_char, confirmation: *const c_char) -> c_int {
    if user.is_null() || pw.is_null() || confirmation.is_null() {
        return 0;
    }
    let Ok(user) = (unsafe { CStr::from_ptr(user) }).to_str() else { return 0 };
    let pw = unsafe { CStr::from_ptr(pw) }.to_bytes();
    let confirmation = unsafe { CStr::from_ptr(confirmation) }.to_bytes();
    c_int::from(save_credentials(user, pw, confirmation).is_ok())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_moor_user_names_without_allowing_verifier_field_injection() {
        assert!(valid_user("raye.deng"));
        for value in ["", "bad=user", "bad\nsalt", "bad user", "中文"] {
            assert!(!valid_user(value));
        }
    }
}
