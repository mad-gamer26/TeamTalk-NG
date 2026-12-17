//! Running in the background: a Windows service, a launchd agent on macOS,
//! a systemd user service on Linux (kept running after sign-out with
//! lingering, when the system allows it).

use std::path::Path;
#[cfg(not(windows))]
use std::process::Command;

use anyhow::Context;
#[cfg(not(windows))]
use anyhow::bail;

pub const NAME: &str = "ng-monitor";
#[cfg(target_os = "macos")]
const LABEL: &str = "com.mad-gamer.ng-monitor";
#[cfg(windows)]
pub const WINDOWS_NAME: &str = "NGMonitor";

#[cfg(not(windows))]
fn run(cmd: &mut Command) -> anyhow::Result<()> {
    let out = cmd.output().with_context(|| format!("Could not run {cmd:?}"))?;
    if !out.status.success() {
        bail!(
            "{cmd:?} failed: {}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
    }
    Ok(())
}

/// Installs and starts it, running `exe run`.
pub fn install(exe: &Path) -> anyhow::Result<()> {
    #[cfg(target_os = "linux")]
    {
        let dir = dirs::config_dir().context("no config folder")?.join("systemd/user");
        std::fs::create_dir_all(&dir)?;
        let unit = format!(
            "[Unit]\nDescription=TeamTalk NG Monitor\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nExecStart=\"{}\" run\nRestart=always\nRestartSec=5\nUMask=0077\nNoNewPrivileges=true\n\n[Install]\nWantedBy=default.target\n",
            exe.display()
        );
        std::fs::write(dir.join(format!("{NAME}.service")), unit)?;
        run(Command::new("systemctl").args(["--user", "daemon-reload"]))?;
        run(Command::new("systemctl").args(["--user", "enable", "--now", NAME]))?;
        run(Command::new("systemctl").args(["--user", "restart", NAME]))?;
        // Keep running when signed out (may need permission; fine if not).
        if let Ok(user) = std::env::var("USER") {
            let _ = Command::new("loginctl").args(["enable-linger", &user]).output();
        }
        Ok(())
    }
    #[cfg(target_os = "macos")]
    {
        let dir = dirs::home_dir().context("no home folder")?.join("Library/LaunchAgents");
        std::fs::create_dir_all(&dir)?;
        let plist = dir.join(format!("{LABEL}.plist"));
        let xml = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>{LABEL}</string>
<key>ProgramArguments</key><array><string>{}</string><string>run</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ProcessType</key><string>Background</string>
</dict></plist>
"#,
            exe.display()
        );
        std::fs::write(&plist, xml)?;
        let uid = unsafe_free_uid();
        let _ = Command::new("launchctl")
            .args(["bootout", &format!("gui/{uid}/{LABEL}")])
            .output();
        // `bootout` returns before the old one has gone; until it has, a
        // new `bootstrap` fails (error 5).
        wait_gone(&uid);
        let mut tries = 0;
        loop {
            match run(Command::new("launchctl").args(["bootstrap", &format!("gui/{uid}"), plist.to_str().unwrap()])) {
                Ok(()) => return Ok(()),
                Err(_) if tries < 10 => {
                    tries += 1;
                    std::thread::sleep(std::time::Duration::from_millis(500));
                }
                Err(e) => return Err(e),
            }
        }
    }
    #[cfg(windows)]
    {
        use windows_service::service::{
            ServiceAccess, ServiceErrorControl, ServiceInfo, ServiceStartType, ServiceType,
        };
        use windows_service::service_manager::{ServiceManager, ServiceManagerAccess};
        let manager = ServiceManager::local_computer(
            None::<&str>,
            ServiceManagerAccess::CONNECT | ServiceManagerAccess::CREATE_SERVICE,
        )
        .context("Installing the service needs an administrator (run PowerShell as administrator)")?;
        let info = ServiceInfo {
            name: WINDOWS_NAME.into(),
            display_name: "TeamTalk NG Monitor".into(),
            service_type: ServiceType::OWN_PROCESS,
            start_type: ServiceStartType::AutoStart,
            error_control: ServiceErrorControl::Normal,
            executable_path: exe.to_path_buf(),
            launch_arguments: vec!["service-run".into()],
            dependencies: vec![],
            account_name: None,
            account_password: None,
        };
        let service = match manager.open_service(WINDOWS_NAME, ServiceAccess::all()) {
            Ok(s) => {
                s.change_config(&info)?;
                s
            }
            Err(_) => manager.create_service(&info, ServiceAccess::all())?,
        };
        let _ =
            service.set_description("Watches your TeamTalk servers and tells your phones what happened (TeamTalk NG).");
        let _ = service.stop();
        wait_stopped(&service);
        service.start::<&str>(&[])?;
        Ok(())
    }
}

/// Stops and removes it (the Monitor's data stays).
pub fn uninstall() -> anyhow::Result<()> {
    #[cfg(target_os = "linux")]
    {
        let _ = Command::new("systemctl")
            .args(["--user", "disable", "--now", NAME])
            .output();
        if let Some(dir) = dirs::config_dir() {
            let _ = std::fs::remove_file(dir.join(format!("systemd/user/{NAME}.service")));
        }
        let _ = Command::new("systemctl").args(["--user", "daemon-reload"]).output();
        Ok(())
    }
    #[cfg(target_os = "macos")]
    {
        let uid = unsafe_free_uid();
        let _ = Command::new("launchctl")
            .args(["bootout", &format!("gui/{uid}/{LABEL}")])
            .output();
        wait_gone(&uid);
        if let Some(home) = dirs::home_dir() {
            let _ = std::fs::remove_file(home.join(format!("Library/LaunchAgents/{LABEL}.plist")));
        }
        Ok(())
    }
    #[cfg(windows)]
    {
        use windows_service::service::ServiceAccess;
        use windows_service::service_manager::{ServiceManager, ServiceManagerAccess};
        let manager = ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)?;
        if let Ok(s) = manager.open_service(
            WINDOWS_NAME,
            ServiceAccess::STOP | ServiceAccess::DELETE | ServiceAccess::QUERY_STATUS,
        ) {
            let _ = s.stop();
            // Stopped for real (its files free) before it goes.
            wait_stopped(&s);
            s.delete()?;
        }
        Ok(())
    }
}

/// Waits (up to 20 seconds) for the service to stop.
#[cfg(windows)]
fn wait_stopped(s: &windows_service::service::Service) {
    for _ in 0..80 {
        match s.query_status() {
            Ok(st) if st.current_state != windows_service::service::ServiceState::Stopped => {
                std::thread::sleep(std::time::Duration::from_millis(250))
            }
            _ => return,
        }
    }
}

/// Waits (up to 15 seconds) until launchd no longer has the agent.
#[cfg(target_os = "macos")]
fn wait_gone(uid: &str) {
    for _ in 0..60 {
        let loaded = Command::new("launchctl")
            .args(["print", &format!("gui/{uid}/{LABEL}")])
            .output()
            .is_ok_and(|o| o.status.success());
        if !loaded {
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(250));
    }
}

#[cfg(target_os = "macos")]
fn unsafe_free_uid() -> String {
    Command::new("id")
        .arg("-u")
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .unwrap_or_else(|_| "501".into())
}
