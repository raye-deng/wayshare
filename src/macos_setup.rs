//! Interactive setup for the installed preview bundle. LaunchAgent invocations pass
//! an explicit config path and never enter this UI.
use std::{
    env,
    ffi::{CString, c_char, c_int, c_uint},
    path::{Path, PathBuf},
    process::Command,
};

use anyhow::{Context, Result, ensure};

use crate::{Settings, VerifierRecord};

const LABEL: &str = "cn.makesall.wayshare-preview";

unsafe extern "C" {
    fn ws_setup_uid() -> c_uint;
    fn ws_setup_step(config: *const c_char, input_needed: c_int, ready: c_int, service: *const c_char) -> c_int;
}

pub fn opened_for_setup() -> bool {
    env::args_os().nth(1).is_none()
        && env::current_exe().ok().as_deref()
            .and_then(|p| p.ancestors().nth(3))
            .and_then(Path::extension)
            .is_some_and(|ext| ext == "app")
}

fn inspect(config: &Path) -> (String, bool, bool) {
    let Ok(settings) = Settings::load(Some(config)) else {
        return (format!("配置：缺失、无法读取或格式有误\n{}", config.display()), true, false);
    };
    let input = settings.input.enabled;
    let hp = settings.hp.enabled && settings.dev.hp_stub_dir.is_none() && !settings.dev.test_pattern;
    let srp = settings.dev.dh_username.is_none()
        && settings.srp_path().and_then(|p| VerifierRecord::load(&p)).is_ok();
    let valid = hp && srp && settings.output.is_none();
    let auth = if srp { "凭据文件可读，尚未验证 MOOR 密码" } else { "需要有效的 SRP 凭据文件" };
    let media = if hp { format!("已配置 UDP {}", settings.hp.port) } else { "实际屏幕的高性能模式未启用".to_string() };
    let display = if settings.output.is_some() { "\n显示器：当前配置指定了仅 Linux 支持的 output" } else { "" };
    (format!("配置：TCP {}\n高性能共享：{media}\n登录：{auth}{display}", settings.listen.port()), input, valid)
}

pub fn run() -> Result<()> {
    let home = PathBuf::from(env::var_os("HOME").context("HOME is not set")?);
    let config = home.join(".config/wayshare-preview/config.toml");
    // getuid has no preconditions and identifies the current login user.
    let target = format!("gui/{}/{LABEL}", unsafe { ws_setup_uid() });
    let mut service_note = "";
    loop {
        let (summary, input, ready) = inspect(&config);
        let summary = CString::new(summary)?;
        let note = CString::new(service_note)?;
        // The AppKit call runs on main and borrows these strings only until it returns.
        match unsafe { ws_setup_step(summary.as_ptr(), input.into(), (ready && service_note.is_empty()).into(), note.as_ptr()) } {
            1 => { service_note = ""; }
            2 => {
                service_note = match start_service(&target) {
                    Ok(()) => "\n已请求启动服务。实际连接请用 MOOR 验证。",
                    Err(_) => "\n启动请求失败。请检查 LaunchAgent，或重新检查后再试。",
                };
            }
            _ => return Ok(()),
        }
    }
}

fn start_service(target: &str) -> Result<()> {
    let status = Command::new("/bin/launchctl").args(["kickstart", target]).status()?;
    ensure!(status.success(), "could not start the preview LaunchAgent");
    Ok(())
}
