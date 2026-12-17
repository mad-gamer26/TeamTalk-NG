//! `ng-monitor`: a self-hosted TeamTalk NG Monitor.

use clap::{Parser, Subcommand};
use ng_monitor::home::{DEFAULT_RELAY, Home};
use ng_monitor::{daemon, service, setup};

#[derive(Parser)]
#[command(
    name = "ng-monitor",
    version,
    about = "Your own TeamTalk NG Monitor: watches your TeamTalk servers and tells your phones what happened, end-to-end encrypted."
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Set this Monitor up: register it, start it in the background, and
    /// pair your phone.
    Setup {
        /// The main service whose relay to use.
        #[arg(long, default_value = DEFAULT_RELAY)]
        relay: String,
        /// What to call this Monitor (shown in TeamTalk NG).
        #[arg(long)]
        name: Option<String>,
        /// Don't install the background service (run `ng-monitor run` yourself).
        #[arg(long)]
        no_service: bool,
        /// Don't pair a phone now.
        #[arg(long)]
        no_pair: bool,
    },
    /// Pair another phone or iPad (a new code).
    Pair,
    /// The phones paired with this Monitor.
    Phones,
    /// Unpair a phone (by its number in `ng-monitor phones`).
    Unpair { number: usize },
    /// Whether it's running and connected.
    Status,
    /// Run in the foreground (what the background service does).
    Run,
    /// Install or remove the background service.
    #[command(subcommand)]
    Service(ServiceCommand),
    /// (Windows) The service's own entry point.
    #[command(hide = true)]
    ServiceRun,
}

#[derive(Subcommand)]
enum ServiceCommand {
    Install,
    Uninstall,
}

fn main() {
    let cli = Cli::parse();
    // The background Monitor logs what it does; commands only problems
    // (their own output says the rest). No colours: plain for screen readers.
    let quiet = !matches!(cli.command, Command::Run | Command::ServiceRun);
    let default = if quiet { "warn" } else { "ng_monitor=info,ng_core=info" };
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_env("NG_MONITOR_LOG").unwrap_or_else(|_| default.into()),
        )
        .with_writer(std::io::stderr)
        .with_ansi(false)
        .init();
    if let Err(e) = run(cli) {
        eprintln!("ng-monitor: {e:#}");
        std::process::exit(1);
    }
}

fn run(cli: Cli) -> anyhow::Result<()> {
    if let Command::ServiceRun = cli.command {
        return windows_service_run();
    }
    let rt = tokio::runtime::Runtime::new()?;
    rt.block_on(async move {
        let home = Home::open()?;
        match cli.command {
            Command::Setup {
                relay,
                name,
                no_service,
                no_pair,
            } => {
                let name = name.unwrap_or_else(setup::computer_name);
                let s = setup::register(&home, &relay, &name).await?;
                println!("This Monitor is \"{}\", using the relay at {}.", s.name, s.relay);
                println!(
                    "Its data (servers, paired phones, keys) is in {}; back that folder up to keep it.",
                    home.dir.display()
                );
                if no_service {
                    println!("Run `ng-monitor run` to start it.");
                } else {
                    // What the old one last said doesn't count for the new one.
                    let _ = std::fs::remove_file(home.status_path());
                    service::install(&std::env::current_exe()?)?;
                    println!("It runs in the background, and starts with the computer.");
                    // Give it a moment to reach the relay.
                    setup::wait_connected(&home, 10).await;
                }
                if !no_pair {
                    setup::pair_interactively(&home).await?;
                }
                Ok(())
            }
            Command::Pair => setup::pair_interactively(&home).await,
            Command::Phones => {
                let phones = home.store()?.home_phones()?;
                if phones.is_empty() {
                    println!("No phones are paired. Run `ng-monitor pair`.");
                }
                for (i, p) in phones.iter().enumerate() {
                    println!("{}. {} (paired {})", i + 1, p.name, when(p.paired));
                }
                Ok(())
            }
            Command::Unpair { number } => {
                let store = home.store()?;
                let phones = store.home_phones()?;
                let p = phones
                    .get(number.wrapping_sub(1))
                    .ok_or_else(|| anyhow::anyhow!("There's no phone {number}; see `ng-monitor phones`"))?;
                store.remove_phone(&p.key)?;
                println!("{} can no longer reach this Monitor.", p.name);
                Ok(())
            }
            Command::Status => {
                match home.settings()? {
                    None => println!("Not set up. Run `ng-monitor setup`."),
                    Some(s) => {
                        println!("Monitor \"{}\" ({}), relay {}", s.name, s.monitor_id, s.relay);
                        match setup::status(&home) {
                            Some(v) => println!(
                                "Running, {}; {} phone(s) paired, {} server(s) monitored.",
                                if v["connected"] == true {
                                    "connected to the relay"
                                } else {
                                    "not connected to the relay right now"
                                },
                                v["phones"],
                                v["servers"]
                            ),
                            None => println!("Not running."),
                        }
                    }
                }
                Ok(())
            }
            Command::Run => {
                let (tx, rx) = tokio::sync::watch::channel(false);
                // Ctrl+C, or the service manager stopping it (SIGTERM).
                tokio::spawn(async move {
                    #[cfg(unix)]
                    {
                        let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                            .expect("SIGTERM handler");
                        tokio::select! {
                            _ = tokio::signal::ctrl_c() => {}
                            _ = term.recv() => {}
                        }
                    }
                    #[cfg(not(unix))]
                    let _ = tokio::signal::ctrl_c().await;
                    let _ = tx.send(true);
                });
                daemon::run(home, rx).await
            }
            Command::Service(ServiceCommand::Install) => {
                // What the old one last said doesn't count for the new one.
                let _ = std::fs::remove_file(home.status_path());
                service::install(&std::env::current_exe()?)?;
                println!("Installed and started.");
                if home.settings()?.is_some() && !setup::wait_connected(&home, 10).await {
                    println!("It hasn't reached the relay yet; `ng-monitor status` shows when it has.");
                }
                Ok(())
            }
            Command::Service(ServiceCommand::Uninstall) => {
                service::uninstall()?;
                println!("Removed. This Monitor's data stays in {}.", home.dir.display());
                Ok(())
            }
            Command::ServiceRun => unreachable!(),
        }
    })
}

fn when(ms: i64) -> String {
    let days = (ng_core::store::now_ms() - ms) / 86_400_000;
    match days {
        0 => "today".into(),
        1 => "yesterday".into(),
        n => format!("{n} days ago"),
    }
}

#[cfg(not(windows))]
fn windows_service_run() -> anyhow::Result<()> {
    anyhow::bail!("This is only for the Windows service")
}

#[cfg(windows)]
fn windows_service_run() -> anyhow::Result<()> {
    windows::start()
}

#[cfg(windows)]
mod windows {
    use std::ffi::OsString;
    use std::time::Duration;

    use windows_service::service::{
        ServiceControl, ServiceControlAccept, ServiceExitCode, ServiceState, ServiceStatus, ServiceType,
    };
    use windows_service::service_control_handler::{self, ServiceControlHandlerResult};
    use windows_service::{define_windows_service, service_dispatcher};

    define_windows_service!(ffi_service_main, service_main);

    pub fn start() -> anyhow::Result<()> {
        service_dispatcher::start(ng_monitor::service::WINDOWS_NAME, ffi_service_main)?;
        Ok(())
    }

    fn service_main(_args: Vec<OsString>) {
        let (stop_tx, stop_rx) = tokio::sync::watch::channel(false);
        let handler = move |event| match event {
            ServiceControl::Stop | ServiceControl::Shutdown => {
                let _ = stop_tx.send(true);
                ServiceControlHandlerResult::NoError
            }
            ServiceControl::Interrogate => ServiceControlHandlerResult::NoError,
            _ => ServiceControlHandlerResult::NotImplemented,
        };
        let Ok(status) = service_control_handler::register(ng_monitor::service::WINDOWS_NAME, handler) else {
            return;
        };
        let set = |state, accept| {
            let _ = status.set_service_status(ServiceStatus {
                service_type: ServiceType::OWN_PROCESS,
                current_state: state,
                controls_accepted: accept,
                exit_code: ServiceExitCode::Win32(0),
                checkpoint: 0,
                wait_hint: Duration::from_secs(5),
                process_id: None,
            });
        };
        set(
            ServiceState::Running,
            ServiceControlAccept::STOP | ServiceControlAccept::SHUTDOWN,
        );
        if let Ok(rt) = tokio::runtime::Runtime::new()
            && let Ok(home) = ng_monitor::home::Home::open()
        {
            let _ = rt.block_on(ng_monitor::daemon::run(home, stop_rx));
        }
        set(ServiceState::Stopped, ServiceControlAccept::empty());
    }
}
