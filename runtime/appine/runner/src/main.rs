//! `agy-appine-runner` (`appine-run` / `libappine_run.so`): headless Appine runner for agy-go.
//!
//! Provides a stable CLI boundary between agy-go (Android Kotlin / Flutter) and the embedded
//! Appine userspace Linux kernel (`appine-kernel` + `appine-hal` + `appine-engine`), adding
//! host-side FUSE bind mounts (`--bind`), streaming host-to-store file imports (`--import-file`),
//! config writes (`--write-file`), and guest working directory entry (`--workdir`).
//!
//! Licensed under GNU AGPL-3.0-or-later (derived from Appine's `hosts/cli/src/main.rs`,
//! Copyright (C) 2026 Matthew Lee, with agy-go host-bridge extensions).

mod host_fuse;
mod saf_fuse;

use std::collections::HashMap;
use std::env;
use std::ffi::OsString;
use std::io::{self, ErrorKind, Read, Write};
use std::net::SocketAddr;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::thread;

use appine_kernel::errno::Errno;
use appine_kernel::{
    DbtStats, ExitStatus, Machine, MachineOptions, RunError, SHUTDOWN_TIMEOUT, Stdio, Tier,
};

use crate::host_fuse::{DEFAULT_MAX_READ, HostFuse};
use crate::saf_fuse::SafFuse;

/// Legal notice printed by `--version` (AGPL-3.0 section 5).
const NOTICE: &str = "agy-appine-runner (powered by Appine)
Copyright (C) 2026 Matthew Lee (Appine)
Copyright (C) 2026 agy-go contributors
License AGPLv3+: GNU AGPL version 3 or later <https://gnu.org/licenses/agpl.html>.
This is free software: you are free to change and redistribute it.
There is NO WARRANTY, to the extent permitted by law.";

const USAGE: &str = "usage: appine-run [options] [--] <program> [args...]
       appine-run --rootfs <dir> --import <rootfs.tar.gz>
       appine-run --rootfs <dir> --export <rootfs.tar.gz>
       appine-run --rootfs <dir> --import-file <host>:<guest>[:<octal-mode>]
       appine-run --rootfs <dir> --write-file <guest>[:<octal-mode>]  (reads stdin)

  --tier 0|1           0 = interpreter (default), 1 = aarch64 DBT
  --rootfs <dir>       inode store directory
  --import <tar.gz>    create inode store from a rootfs .tar.gz tarball, then exit
  --export <tar.gz>    export inode store as a backup .tar.gz tarball, then exit
  --import-file SPEC   stream a host file into the inode store (<host>:<guest>[:<mode>], repeatable)
  --write-file SPEC    write stdin into a guest file in the store (<guest>[:<mode>])
  --bind HOST:GUEST    expose host directory at guest path via Host-FUSE (repeatable)
  --saf-bind ADDR:GUEST
                       mount Android SAF RPC bridge (127.0.0.1:PORT) at guest path via Host-FUSE
  --workdir <dir>      guest working directory (entered via /bin/sh before exec)
  --env NAME=VALUE     add a guest environment variable (repeatable)
  --pty                run on an in-process PTY even if stdin is not a tty
  --no-pty             attach guest directly to host stdin/stdout/stderr
  --memory-limit <n>   anonymous memory limit (K/M/G suffixes, or \"none\")
  --low-port-offset <n>
                       host port offset for guest ports < 1024 (0 disables; default 10000)
  --always-map-low-ports
                       always remap guest ports < 1024
  --init               boot via /etc/inittab before starting <program>
  --stats              print Tier 1 statistics to stderr on exit";

#[derive(Debug, Clone, PartialEq, Eq)]
struct ImportFileSpec {
    host: PathBuf,
    guest: String,
    mode: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct WriteFileSpec {
    guest: String,
    mode: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct BindSpec {
    host: PathBuf,
    guest: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct SafBindSpec {
    addr: SocketAddr,
    guest: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct BindGroup {
    host: PathBuf,
    guests: Vec<Vec<u8>>,
}

fn main() -> ExitCode {
    let mut args: Vec<OsString> = env::args_os().skip(1).collect();
    let mut machine_opts = MachineOptions::default();
    let mut init = false;
    let mut stats = false;
    let mut import = None;
    let mut export = None;
    let mut import_files: Vec<ImportFileSpec> = Vec::new();
    let mut write_file: Option<WriteFileSpec> = None;
    let mut binds: Vec<BindSpec> = Vec::new();
    let mut saf_binds: Vec<SafBindSpec> = Vec::new();
    let mut workdir: Option<Vec<u8>> = None;
    let mut pty: Option<bool> = None;
    let mut envp: Vec<Vec<u8>> = Vec::new();

    while let Some(arg) = args.first().and_then(|a| a.to_str()).map(str::to_owned) {
        if !arg.starts_with('-') {
            break;
        }
        args.remove(0);
        let (name, inline) = match arg.split_once('=') {
            Some((n, v)) if n.starts_with("--") => (n.to_owned(), Some(OsString::from(v))),
            _ => (arg.clone(), None),
        };
        let is_flag = matches!(
            name.as_str(),
            "-h" | "--help"
                | "--version"
                | "--stats"
                | "--init"
                | "--always-map-low-ports"
                | "--pty"
                | "--no-pty"
        );
        if is_flag && inline.is_some() {
            return usage_error();
        }
        let mut value = || {
            inline
                .clone()
                .or_else(|| (!args.is_empty()).then(|| args.remove(0)))
        };
        match name.as_str() {
            "--" => break,
            "-h" | "--help" => {
                println!("{USAGE}");
                return ExitCode::SUCCESS;
            }
            "--version" => {
                println!("appine-run {}\n{NOTICE}", env!("CARGO_PKG_VERSION"));
                return ExitCode::SUCCESS;
            }
            "--stats" => stats = true,
            "--init" => init = true,
            "--always-map-low-ports" => machine_opts.always_map_low_ports = true,
            "--pty" => pty = Some(true),
            "--no-pty" => pty = Some(false),
            "--tier" => {
                machine_opts.tier = match value().as_ref().and_then(|v| v.to_str()) {
                    Some("0") => Tier::Interpreter,
                    Some("1") => Tier::Dbt,
                    _ => return usage_error(),
                };
            }
            "--rootfs" => match value() {
                Some(v) => machine_opts.rootfs = Some(PathBuf::from(v)),
                None => return usage_error(),
            },
            "--import" => match value() {
                Some(v) => import = Some(PathBuf::from(v)),
                None => return usage_error(),
            },
            "--export" => match value() {
                Some(v) => export = Some(PathBuf::from(v)),
                None => return usage_error(),
            },
            "--import-file" => match value().as_ref().and_then(|v| v.to_str()).and_then(parse_import_file_spec) {
                Some(spec) => import_files.push(spec),
                None => return usage_error(),
            },
            "--write-file" => match value().as_ref().and_then(|v| v.to_str()).and_then(parse_write_file_spec) {
                Some(spec) => write_file = Some(spec),
                None => return usage_error(),
            },
            "--bind" => match value().as_ref().and_then(|v| parse_bind_spec(v.as_bytes())) {
                Some(spec) => binds.push(spec),
                None => return usage_error(),
            },
            "--saf-bind" => match value().as_ref().and_then(|v| v.to_str()).and_then(parse_saf_bind_spec) {
                Some(spec) => saf_binds.push(spec),
                None => return usage_error(),
            },
            "--workdir" => match value() {
                Some(v) if v.as_bytes().starts_with(b"/") && !v.as_bytes().contains(&0) => {
                    workdir = Some(v.as_bytes().to_vec());
                }
                _ => return usage_error(),
            },
            "--env" => match value() {
                Some(v) if v.as_bytes().contains(&b'=') => envp.push(v.as_bytes().to_vec()),
                _ => return usage_error(),
            },
            "--memory-limit" => match value().as_ref().and_then(|v| v.to_str()).map(parse_size) {
                Some(Some(n)) => machine_opts.memory_limit = Some(n),
                _ => return usage_error(),
            },
            "--low-port-offset" => match value().as_ref().and_then(|v| v.to_str()?.parse().ok()) {
                Some(n) => machine_opts.low_port_offset = Some(n),
                None => return usage_error(),
            },
            _ => return usage_error(),
        }
    }

    if import.is_some() && export.is_some() {
        return usage_error();
    }
    if let Some(tarball) = import {
        let Some(store) = &machine_opts.rootfs else {
            return usage_error();
        };
        return run_import(store, &tarball);
    }
    if let Some(tarball) = export {
        let Some(store) = &machine_opts.rootfs else {
            return usage_error();
        };
        return run_export(store, &tarball);
    }
    if !import_files.is_empty() || write_file.is_some() {
        let Some(store) = &machine_opts.rootfs else {
            return usage_error();
        };
        if let Err(code) = apply_store_mutations(store, &import_files, write_file.as_ref()) {
            return code;
        }
        if args.is_empty() {
            return ExitCode::SUCCESS;
        }
    }

    let saf_token = if saf_binds.is_empty() {
        None
    } else {
        match env::var("AGY_SAF_BRIDGE_TOKEN") {
            Ok(t) if !t.is_empty() => Some(t),
            _ => {
                eprintln!("appine-run: --saf-bind requires non-empty AGY_SAF_BRIDGE_TOKEN env var");
                return ExitCode::from(2);
            }
        }
    };

    let Some(raw_program) = args.first().cloned() else {
        return usage_error();
    };
    let raw_argv: Vec<Vec<u8>> = args.iter().map(|a| a.as_bytes().to_vec()).collect();
    let (program, argv) = wrap_workdir(raw_program.as_bytes(), &raw_argv, workdir.as_deref());

    let input_tty = appine_hal::isatty(0);
    let output_tty = appine_hal::isatty(1);
    let use_pty = pty.unwrap_or(input_tty && output_tty);
    let mut raw_mode = None;
    if use_pty && input_tty {
        match appine_hal::RawMode::enter(0) {
            Ok(r) => raw_mode = Some(r),
            Err(e) => {
                eprintln!("appine-run: cannot switch terminal to raw mode: errno {e}");
            }
        }
    }
    let stop_fd = appine_hal::stop_notifier().ok();

    #[cfg(target_os = "android")]
    let dns_preload = (use_pty
        && interactive_shell(&args)
        && !matches!(env::var("APPINE_PRELOAD_ANDROID_DNS").as_deref(), Ok("0")))
    .then(|| {
        thread::Builder::new()
            .name("dns-preload".into())
            .spawn(appine_hal::net::preload_android_resolver)
            .ok()
    })
    .flatten();

    let result = run_guest(
        &machine_opts,
        &binds,
        &saf_binds,
        saf_token.as_deref(),
        init,
        use_pty,
        input_tty,
        output_tty,
        stop_fd,
        &program,
        &argv,
        &envp,
    );

    drop(raw_mode);
    #[cfg(target_os = "android")]
    if let Some(handle) = dns_preload {
        let _ = handle.join();
    }

    let (status, dbt_stats) = match result {
        Ok(r) => r,
        Err(err) => {
            eprintln!("appine-run: {}: {err}", raw_program.to_string_lossy());
            return match err {
                RunError::Io(io) if io.kind() == ErrorKind::NotFound => ExitCode::from(127),
                RunError::Exec(errno) if errno == Errno::ENOENT => ExitCode::from(127),
                RunError::Rootfs(_) => ExitCode::from(1),
                _ => ExitCode::from(126),
            };
        }
    };

    if let (true, Some(s)) = (stats, dbt_stats) {
        print_stats(&s);
    }

    match status {
        ExitStatus::Exited(code) => ExitCode::from(code as u8),
        ExitStatus::Signaled {
            signal,
            pc,
            fault_addr,
            ..
        } => {
            match (pc, fault_addr) {
                (Some(pc), Some(addr)) => {
                    eprintln!("appine-run: guest killed by {signal} (pc={pc:#x}, addr={addr:#x})")
                }
                (Some(pc), None) => eprintln!("appine-run: guest killed by {signal} (pc={pc:#x})"),
                _ => eprintln!("appine-run: guest killed by {signal}"),
            }
            ExitCode::from((128 + signal.number()) as u8)
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn run_guest(
    machine_opts: &MachineOptions,
    binds: &[BindSpec],
    saf_binds: &[SafBindSpec],
    saf_token: Option<&str>,
    init: bool,
    use_pty: bool,
    input_tty: bool,
    output_tty: bool,
    stop_fd: Option<i32>,
    program: &[u8],
    argv: &[Vec<u8>],
    envp: &[Vec<u8>],
) -> Result<(ExitStatus, Option<DbtStats>), RunError> {
    let groups = group_binds(binds).map_err(RunError::Io)?;
    if !saf_binds.is_empty() && saf_token.is_none_or(str::is_empty) {
        return Err(RunError::Io(io::Error::new(
            ErrorKind::InvalidInput,
            "missing SAF bridge auth token",
        )));
    }
    let machine = Arc::new(Machine::start(machine_opts)?);

    // Mount all Host-FUSE bind groups and SAF FUSE bridges before spawning the guest.
    let mut fuse_devs: Vec<u64> = Vec::with_capacity(groups.len() + saf_binds.len());
    let mut fuse_threads: Vec<thread::JoinHandle<()>> =
        Vec::with_capacity(groups.len() + saf_binds.len());
    for (idx, group) in groups.into_iter().enumerate() {
        let mut daemon = HostFuse::new(group.host).map_err(RunError::Io)?;
        let guest_slices: Vec<&[u8]> = group.guests.iter().map(Vec::as_slice).collect();
        let dev = machine
            .mount_host_fuse(&guest_slices, DEFAULT_MAX_READ)
            .map_err(|e| RunError::Io(io::Error::from_raw_os_error(e.0)))?;
        fuse_devs.push(dev);
        let m = machine.clone();
        let handle = thread::Builder::new()
            .name(format!("host-fuse-{idx}"))
            .spawn(move || daemon.serve_loop(&m, dev))
            .map_err(RunError::Io)?;
        fuse_threads.push(handle);
    }

    if let Some(token) = saf_token {
        for (idx, spec) in saf_binds.iter().enumerate() {
            let mut daemon = SafFuse::new(spec.addr, token.to_owned());
            let guest_slices: Vec<&[u8]> = vec![spec.guest.as_slice()];
            let dev = machine
                .mount_host_fuse(&guest_slices, DEFAULT_MAX_READ)
                .map_err(|e| RunError::Io(io::Error::from_raw_os_error(e.0)))?;
            fuse_devs.push(dev);
            let m = machine.clone();
            let handle = thread::Builder::new()
                .name(format!("saf-fuse-{idx}"))
                .spawn(move || daemon.serve_loop(&m, dev))
                .map_err(RunError::Io)?;
            fuse_threads.push(handle);
        }
    }

    let console_id = if use_pty {
        let size_fd = if output_tty {
            Some(1)
        } else if input_tty {
            Some(0)
        } else {
            None
        };
        let (rows, cols) = size_fd.map(query_winsize).unwrap_or_else(env_winsize);
        let id = machine
            .open_console(rows, cols)
            .map_err(RunError::Console)?;
        Some((id, size_fd))
    } else {
        None
    };

    if init {
        machine.boot();
    }

    let stdio = console_id.map_or(Stdio::Host, |(id, _)| Stdio::Console(id));
    let spawn_res = machine.spawn(program, argv, envp, stdio);
    let pid = match spawn_res {
        Ok(pid) => pid,
        Err(err) => {
            for dev in &fuse_devs {
                machine.fuse_abort(*dev);
            }
            for h in fuse_threads {
                let _ = h.join();
            }
            return Err(err);
        }
    };

    let done =
        appine_hal::Event::new().map_err(|e| RunError::Io(io::Error::from_raw_os_error(e)))?;

    let status = thread::scope(|scope| {
        if let Some(stop) = stop_fd {
            let m = machine.clone();
            let done_ref = &done;
            scope.spawn(move || {
                const AGAIN: std::time::Duration = std::time::Duration::from_secs(1);
                let mut asked: Option<std::time::Instant> = None;
                loop {
                    const POLLIN: i16 = 1;
                    let mut fds = [(stop, POLLIN, 0), (done_ref.fd(), POLLIN, 0)];
                    if appine_hal::poll(&mut fds, None).is_err() {
                        continue;
                    }
                    if fds[1].2 != 0 {
                        return;
                    }
                    let mut sig = [0u8; 1];
                    if appine_hal::read(stop, &mut sig) != Ok(1) {
                        continue;
                    }
                    match asked {
                        Some(at) if at.elapsed() >= AGAIN => m.kill_all(),
                        Some(_) => {}
                        None => {
                            asked = Some(std::time::Instant::now());
                            let _ = m.signal(pid, i32::from(sig[0]));
                        }
                    }
                }
            });
        }

        let out_bridge = console_id.map(|(cid, _)| {
            let m = machine.clone();
            scope.spawn(move || {
                let mut buf = [0u8; 8192];
                let mut stdout = io::stdout();
                loop {
                    match m.read_console(cid, &mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if stdout.write_all(&buf[..n]).is_err() {
                                break;
                            }
                            let _ = stdout.flush();
                        }
                    }
                }
            })
        });

        let _in_bridge = console_id.map(|(cid, size_fd)| {
            let m = machine.clone();
            let done_ref = &done;
            let resize_fd = size_fd.and_then(|_| appine_hal::sigwinch_notifier().ok());
            scope.spawn(move || {
                const POLLIN: i16 = 1;
                let mut buf = [0u8; 4096];
                let mut stdin_open = true;
                loop {
                    let mut fds = Vec::with_capacity(3);
                    fds.push((done_ref.fd(), POLLIN, 0));
                    let resize_idx = resize_fd.map(|fd| {
                        let idx = fds.len();
                        fds.push((fd, POLLIN, 0));
                        idx
                    });
                    let stdin_idx = if stdin_open {
                        let idx = fds.len();
                        fds.push((0, POLLIN, 0));
                        Some(idx)
                    } else {
                        None
                    };
                    if appine_hal::poll(&mut fds, None).is_err() {
                        continue;
                    }
                    if fds[0].2 != 0 {
                        return;
                    }
                    if let (Some(idx), Some(rfd), Some(sfd)) = (resize_idx, resize_fd, size_fd)
                        && fds[idx].2 != 0
                    {
                        let mut drain = [0u8; 64];
                        let _ = appine_hal::read(rfd, &mut drain);
                        let (rows, cols) = query_winsize(sfd);
                        let _ = m.resize_console(cid, rows, cols);
                    }
                    if let Some(idx) = stdin_idx
                        && fds[idx].2 != 0
                    {
                        match appine_hal::read(0, &mut buf) {
                            Ok(0) => {
                                stdin_open = false;
                            }
                            Ok(n) => {
                                let mut written = 0;
                                while written < n {
                                    match m.write_console(cid, &buf[written..n]) {
                                        Ok(0) | Err(_) => return,
                                        Ok(k) => written += k,
                                    }
                                }
                            }
                            Err(_) => {
                                stdin_open = false;
                            }
                        }
                    }
                }
            })
        });

        let status = if init {
            let power = machine.wait_or_power(pid).err();
            machine.shutdown(power.unwrap_or(appine_kernel::Power::PowerOff), SHUTDOWN_TIMEOUT);
            machine.wait(pid)
        } else {
            let status = machine.wait(pid);
            machine.kill_all();
            status
        };

        done.signal();
        if let Some((cid, _)) = console_id {
            let _ = machine.close_console(cid);
        }
        if let Some(b) = out_bridge {
            let _ = b.join();
        }
        status
    });

    // Abort every Host-FUSE connection now that all guest processes have exited, then join daemons.
    for dev in &fuse_devs {
        machine.fuse_abort(*dev);
    }
    for h in fuse_threads {
        let _ = h.join();
    }

    let dbt_stats = machine.dbt_stats();
    Ok((status, dbt_stats))
}

fn run_import(store: &Path, tarball: &Path) -> ExitCode {
    let imported = appine_kernel::import_rootfs(store, tarball)
        .and_then(|r| appine_kernel::sync_store(store).map(|()| r));
    match imported {
        Ok(r) => {
            eprintln!(
                "appine-run: imported {} files, {} directories, {} symlinks, {} hard links, {} device nodes",
                r.files, r.dirs, r.symlinks, r.hardlinks, r.nodes
            );
            ExitCode::SUCCESS
        }
        Err(err) => {
            let reason = if err == Errno::EEXIST {
                "the inode store already exists".to_owned()
            } else {
                err.to_string()
            };
            eprintln!("appine-run: cannot import {}: {reason}", tarball.display());
            ExitCode::from(1)
        }
    }
}

fn run_export(store: &Path, tarball: &Path) -> ExitCode {
    let file = match std::fs::File::create(tarball) {
        Ok(file) => file,
        Err(err) => {
            eprintln!("appine-run: cannot create {}: {err}", tarball.display());
            return ExitCode::from(1);
        }
    };
    let cancel = std::sync::atomic::AtomicBool::new(false);
    match appine_kernel::export_rootfs(store, io::BufWriter::new(file), &cancel, |_, _, _| {}) {
        Ok(r) => {
            eprintln!(
                "appine-run: exported {} entries ({} bytes)",
                r.entries, r.bytes
            );
            ExitCode::SUCCESS
        }
        Err(err) => {
            let _ = std::fs::remove_file(tarball);
            eprintln!("appine-run: cannot export {}: {err}", tarball.display());
            ExitCode::from(1)
        }
    }
}

fn apply_store_mutations(
    store: &Path,
    import_files: &[ImportFileSpec],
    write_file: Option<&WriteFileSpec>,
) -> Result<(), ExitCode> {
    for spec in import_files {
        match appine_kernel::import_host_file(
            store,
            &spec.host,
            &spec.guest,
            spec.mode,
            true,
            0,
            0,
        ) {
            Ok(bytes) => {
                eprintln!(
                    "appine-run: imported {} -> {} ({bytes} bytes, mode {:04o})",
                    spec.host.display(),
                    spec.guest,
                    spec.mode
                );
            }
            Err(err) => {
                eprintln!(
                    "appine-run: cannot import {} -> {}: {err}",
                    spec.host.display(),
                    spec.guest
                );
                return Err(ExitCode::from(1));
            }
        }
    }
    if let Some(spec) = write_file {
        let mut data = Vec::new();
        if let Err(err) = io::stdin().read_to_end(&mut data) {
            eprintln!("appine-run: cannot read stdin for {}: {err}", spec.guest);
            return Err(ExitCode::from(1));
        }
        if let Err(err) =
            appine_kernel::write_file(store, &spec.guest, &data, spec.mode, true, 0, 0)
        {
            eprintln!("appine-run: cannot write {}: {err}", spec.guest);
            return Err(ExitCode::from(1));
        }
    }
    if let Err(err) = appine_kernel::sync_store(store) {
        eprintln!("appine-run: cannot sync store: {err}");
        return Err(ExitCode::from(1));
    }
    Ok(())
}

/// Groups `--bind <host>:<guest>` specifications sharing the same canonical host directory so
/// they mount onto a single shared FUSE instance (e.g. `$home` at both `/root` and `$home`).
fn group_binds(binds: &[BindSpec]) -> io::Result<Vec<BindGroup>> {
    let mut order: Vec<PathBuf> = Vec::new();
    let mut map: HashMap<PathBuf, Vec<Vec<u8>>> = HashMap::new();
    for spec in binds {
        let canonical = std::fs::canonicalize(&spec.host)?;
        if !canonical.is_dir() {
            return Err(io::Error::new(
                ErrorKind::NotADirectory,
                format!("bind source is not a directory: {}", spec.host.display()),
            ));
        }
        let guests = map.entry(canonical.clone()).or_insert_with(|| {
            order.push(canonical);
            Vec::new()
        });
        if !guests.iter().any(|g| g == &spec.guest) {
            guests.push(spec.guest.clone());
        }
    }
    Ok(order
        .into_iter()
        .map(|host| {
            let guests = map.remove(&host).unwrap_or_default();
            BindGroup { host, guests }
        })
        .collect())
}

/// Wraps `<program> <argv...>` with `/bin/sh -c 'cd "$1" && shift && exec "$@"' _ <workdir> ...`
/// when `--workdir` is requested, because `Machine::spawn` runs in boot context before FUSE
/// retries can occur.
fn wrap_workdir(
    program: &[u8],
    argv: &[Vec<u8>],
    workdir: Option<&[u8]>,
) -> (Vec<u8>, Vec<Vec<u8>>) {
    let Some(dir) = workdir else {
        return (program.to_vec(), argv.to_vec());
    };
    let mut wrapped = Vec::with_capacity(argv.len() + 5);
    wrapped.push(b"/bin/sh".to_vec());
    wrapped.push(b"-c".to_vec());
    wrapped.push(b"cd \"$1\" && shift && exec \"$@\"".to_vec());
    wrapped.push(b"_".to_vec());
    wrapped.push(dir.to_vec());
    wrapped.push(program.to_vec());
    if argv.len() > 1 {
        wrapped.extend_from_slice(&argv[1..]);
    }
    (b"/bin/sh".to_vec(), wrapped)
}

fn parse_bind_spec(raw: &[u8]) -> Option<BindSpec> {
    let sep = raw.iter().position(|&b| b == b':')?;
    let host_bytes = &raw[..sep];
    let guest_bytes = &raw[sep + 1..];
    if host_bytes.is_empty()
        || !guest_bytes.starts_with(b"/")
        || guest_bytes == b"/"
        || host_bytes.contains(&0)
        || guest_bytes.contains(&0)
    {
        return None;
    }
    let normalized_guest = trim_trailing_slashes(guest_bytes);
    if normalized_guest.is_empty() || normalized_guest == b"/" {
        return None;
    }
    Some(BindSpec {
        host: PathBuf::from(std::ffi::OsStr::from_bytes(host_bytes)),
        guest: normalized_guest.to_vec(),
    })
}

fn parse_saf_bind_spec(raw: &str) -> Option<SafBindSpec> {
    let sep = raw.rfind(':')?;
    let addr_str = &raw[..sep];
    let guest_str = &raw[sep + 1..];
    if addr_str.is_empty()
        || !guest_str.starts_with('/')
        || guest_str == "/"
        || guest_str.contains('\0')
    {
        return None;
    }
    let addr: SocketAddr = addr_str.parse().ok()?;
    if !addr.ip().is_loopback() || addr.port() == 0 {
        return None;
    }
    let normalized_guest = trim_trailing_slashes(guest_str.as_bytes());
    if normalized_guest.is_empty() || normalized_guest == b"/" {
        return None;
    }
    Some(SafBindSpec {
        addr,
        guest: normalized_guest.to_vec(),
    })
}

fn parse_import_file_spec(raw: &str) -> Option<ImportFileSpec> {
    let mut parts = raw.splitn(3, ':');
    let host = parts.next()?;
    let guest = parts.next()?;
    let mode = match parts.next() {
        Some(m) => u32::from_str_radix(m, 8).ok()?,
        None => 0o755,
    };
    if host.is_empty() || !guest.starts_with('/') || guest == "/" {
        return None;
    }
    Some(ImportFileSpec {
        host: PathBuf::from(host),
        guest: guest.to_owned(),
        mode: mode & 0o7777,
    })
}

fn parse_write_file_spec(raw: &str) -> Option<WriteFileSpec> {
    let (guest, mode) = match raw.rsplit_once(':') {
        Some((g, m)) if !m.is_empty() && m.bytes().all(|b| (b'0'..=b'7').contains(&b)) => {
            (g, u32::from_str_radix(m, 8).ok()?)
        }
        _ => (raw, 0o644),
    };
    if !guest.starts_with('/') || guest == "/" {
        return None;
    }
    Some(WriteFileSpec {
        guest: guest.to_owned(),
        mode: mode & 0o7777,
    })
}

fn trim_trailing_slashes(p: &[u8]) -> &[u8] {
    let mut end = p.len();
    while end > 1 && p[end - 1] == b'/' {
        end -= 1;
    }
    &p[..end]
}

fn query_winsize(fd: i32) -> (u16, u16) {
    let mut ws: libc::winsize = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::ioctl(fd, libc::TIOCGWINSZ, &mut ws) };
    if rc == 0 && ws.ws_row > 0 && ws.ws_col > 0 {
        (ws.ws_row, ws.ws_col)
    } else {
        (24, 80)
    }
}

fn env_winsize() -> (u16, u16) {
    let rows = env::var("APPINE_PTY_ROWS").ok();
    let cols = env::var("APPINE_PTY_COLS").ok();
    parse_pty_winsize(rows.as_deref(), cols.as_deref())
}

fn parse_pty_winsize(rows: Option<&str>, cols: Option<&str>) -> (u16, u16) {
    let r = rows
        .and_then(|v| v.trim().parse::<u16>().ok())
        .filter(|&v| v > 0)
        .map(|v| v.clamp(4, 500))
        .unwrap_or(24);
    let c = cols
        .and_then(|v| v.trim().parse::<u16>().ok())
        .filter(|&v| v > 0)
        .map(|v| v.clamp(10, 500))
        .unwrap_or(80);
    (r, c)
}

#[cfg(any(target_os = "android", test))]
fn interactive_shell(args: &[OsString]) -> bool {
    let Some((program, flags)) = args.split_first() else {
        return false;
    };
    let shell = Path::new(program).file_name().and_then(|s| s.to_str());
    if !matches!(
        shell,
        Some("sh" | "ash" | "bash" | "dash" | "zsh" | "ksh" | "fish")
    ) {
        return false;
    }
    flags.iter().all(|flag| {
        matches!(
            flag.to_str(),
            Some("-i" | "-il" | "-li" | "--interactive" | "-l" | "--login")
        )
    })
}

fn parse_size(s: &str) -> Option<u64> {
    if s == "none" {
        return Some(u64::MAX);
    }
    let (digits, shift) = match s.as_bytes().last()? {
        b'K' | b'k' => (&s[..s.len() - 1], 10),
        b'M' | b'm' => (&s[..s.len() - 1], 20),
        b'G' | b'g' => (&s[..s.len() - 1], 30),
        _ => (s, 0),
    };
    digits.parse::<u64>().ok()?.checked_shl(shift)
}

fn print_stats(s: &DbtStats) {
    eprintln!("appine-run: {s:?}");
}

fn usage_error() -> ExitCode {
    eprintln!("{USAGE}");
    ExitCode::from(2)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::io::Cursor;
    use std::sync::atomic::AtomicBool;

    #[test]
    fn parses_bind_import_write_and_workdir_specs() {
        let bind = parse_bind_spec(b"/data/user/0/app/home:/root/").unwrap();
        assert_eq!(bind.host, PathBuf::from("/data/user/0/app/home"));
        assert_eq!(bind.guest, b"/root");
        assert!(parse_bind_spec(b"/host:/").is_none());
        assert!(parse_bind_spec(b"/host:relative").is_none());

        let saf = parse_saf_bind_spec("127.0.0.1:41234:/mnt/saf/").unwrap();
        assert_eq!(saf.addr.port(), 41234);
        assert_eq!(saf.guest, b"/mnt/saf");
        assert!(parse_saf_bind_spec("192.168.1.5:41234:/mnt/saf").is_none());
        assert!(parse_saf_bind_spec("127.0.0.1:0:/mnt/saf").is_none());
        assert!(parse_saf_bind_spec("127.0.0.1:41234:/").is_none());

        let imp = parse_import_file_spec("/tmp/agy:/usr/local/bin/agy:0755").unwrap();
        assert_eq!(imp.host, PathBuf::from("/tmp/agy"));
        assert_eq!(imp.guest, "/usr/local/bin/agy");
        assert_eq!(imp.mode, 0o755);

        let imp_default = parse_import_file_spec("/tmp/agy:/usr/local/bin/agy").unwrap();
        assert_eq!(imp_default.mode, 0o755);

        let wf = parse_write_file_spec("/etc/resolv.conf:0644").unwrap();
        assert_eq!(wf.guest, "/etc/resolv.conf");
        assert_eq!(wf.mode, 0o644);

        let (prog, argv) = wrap_workdir(
            b"/usr/local/bin/agy",
            &[
                b"/usr/local/bin/agy".to_vec(),
                b"--experimental-acp".to_vec(),
            ],
            Some(b"/root/workspace"),
        );
        assert_eq!(prog, b"/bin/sh");
        assert_eq!(argv[4], b"/root/workspace");
        assert_eq!(argv[5], b"/usr/local/bin/agy");
        assert_eq!(argv[6], b"--experimental-acp");

        let sh_args = |items: &[&str]| items.iter().map(OsString::from).collect::<Vec<_>>();
        assert!(interactive_shell(&sh_args(&["/bin/bash", "-l"])));
        assert!(!interactive_shell(&sh_args(&["/bin/bash", "-c", "id"])));

        assert_eq!(parse_pty_winsize(None, None), (24, 80));
        assert_eq!(parse_pty_winsize(Some("32"), Some("42")), (32, 42));
        assert_eq!(parse_pty_winsize(Some("0"), Some("bad")), (24, 80));
        assert_eq!(parse_pty_winsize(Some("999"), Some("5")), (500, 10));
    }

    #[test]
    fn groups_identical_host_binds_onto_single_fuse_instance() {
        let tmp = unique_temp_dir("bind-group");
        let h1 = tmp.join("home");
        let h2 = tmp.join("sdcard");
        fs::create_dir_all(&h1).unwrap();
        fs::create_dir_all(&h2).unwrap();

        let binds = vec![
            BindSpec {
                host: h1.clone(),
                guest: b"/root".to_vec(),
            },
            BindSpec {
                host: h1.clone(),
                guest: b"/data/home".to_vec(),
            },
            BindSpec {
                host: h2.clone(),
                guest: b"/sdcard".to_vec(),
            },
            BindSpec {
                host: h1.clone(),
                guest: b"/root".to_vec(), // duplicate guest path deduplicated
            },
        ];
        let groups = group_binds(&binds).unwrap();
        assert_eq!(groups.len(), 2);
        assert_eq!(groups[0].guests, vec![b"/root".to_vec(), b"/data/home".to_vec()]);
        assert_eq!(groups[1].guests, vec![b"/sdcard".to_vec()]);
        let _ = fs::remove_dir_all(&tmp);
    }

    /// End-to-end integration test running a real static AArch64 ELF binary inside Appine's
    /// Tier 0 interpreter with a multi-mountpoint Host-FUSE bind (`/mnt/a` and `/mnt/b` backed
    /// by the same host directory).
    ///
    /// The guest ELF performs real Linux aarch64 syscalls:
    ///   1. `openat(AT_FDCWD, "/mnt/a/hello.txt", O_CREAT|O_WRONLY|O_TRUNC, 0644)`
    ///   2. `write(fd, "ok-fuse\n", 8)` + `close(fd)`
    ///   3. `openat(AT_FDCWD, "/mnt/b/hello.txt", O_RDONLY, 0)` (reads back via second alias!)
    ///   4. `read(fd, buf, 8)` + `close(fd)`
    ///   5. `openat(AT_FDCWD, "/mnt/b/echo.txt", O_CREAT|O_WRONLY|O_TRUNC, 0644)`
    ///   6. `write(fd, buf, n)` + `close(fd)`
    ///   7. `exit_group(0)`
    #[test]
    fn end_to_end_guest_elf_reads_and_writes_through_shared_host_fuse_mounts() {
        let tmp = unique_temp_dir("e2e-fuse");
        let store_dir = tmp.join("store");
        let host_bind_dir = tmp.join("shared_host");
        let host_elf_path = tmp.join("probe.elf");
        fs::create_dir_all(&store_dir).unwrap();
        fs::create_dir_all(&host_bind_dir).unwrap();

        // 1. Create a valid empty inode store from a minimal gzipped empty tar archive.
        let empty_tar_gz = minimal_empty_tar_gz();
        let cancel = AtomicBool::new(false);
        appine_kernel::import_rootfs_reader(
            &store_dir,
            Cursor::new(empty_tar_gz),
            &cancel,
            |_| {},
        )
        .expect("import minimal rootfs");

        // 2. Write static aarch64 ELF to host file and stream-import it into store via import_host_file.
        let elf_bytes = build_aarch64_fuse_probe_elf();
        fs::write(&host_elf_path, &elf_bytes).unwrap();
        let written = appine_kernel::import_host_file(
            &store_dir,
            &host_elf_path,
            "/usr/local/bin/probe",
            0o755,
            true,
            0,
            0,
        )
        .expect("import_host_file");
        assert_eq!(written as usize, elf_bytes.len());
        appine_kernel::sync_store(&store_dir).unwrap();

        // 3. Run the guest ELF through run_guest with two guest mountpoints sharing host_bind_dir!
        let opts = MachineOptions {
            tier: Tier::Interpreter,
            rootfs: Some(store_dir.clone()),
            ..MachineOptions::default()
        };
        let binds = vec![
            BindSpec {
                host: host_bind_dir.clone(),
                guest: b"/mnt/a".to_vec(),
            },
            BindSpec {
                host: host_bind_dir.clone(),
                guest: b"/mnt/b".to_vec(),
            },
        ];
        let (status, _) = run_guest(
            &opts,
            &binds,
            &[],
            None,
            false,
            false,
            false,
            false,
            None,
            b"/usr/local/bin/probe",
            &[b"/usr/local/bin/probe".to_vec()],
            &[],
        )
        .expect("run_guest");

        assert_eq!(status, ExitStatus::Exited(0), "guest probe exit status");
        assert_eq!(
            fs::read_to_string(host_bind_dir.join("hello.txt")).unwrap(),
            "ok-fuse\n"
        );
        assert_eq!(
            fs::read_to_string(host_bind_dir.join("echo.txt")).unwrap(),
            "ok-fuse\n"
        );

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn end_to_end_guest_elf_reads_and_writes_through_saf_fuse_mount() {
        let tmp = unique_temp_dir("e2e-saf-fuse");
        let store_dir = tmp.join("store");
        let saf_root = tmp.join("saf_backend");
        let host_elf_path = tmp.join("probe.elf");
        fs::create_dir_all(&store_dir).unwrap();
        fs::create_dir_all(&saf_root).unwrap();

        let empty_tar_gz = minimal_empty_tar_gz();
        let cancel = AtomicBool::new(false);
        appine_kernel::import_rootfs_reader(
            &store_dir,
            Cursor::new(empty_tar_gz),
            &cancel,
            |_| {},
        )
        .expect("import minimal rootfs");

        let elf_bytes = build_aarch64_fuse_probe_elf();
        fs::write(&host_elf_path, &elf_bytes).unwrap();
        let written = appine_kernel::import_host_file(
            &store_dir,
            &host_elf_path,
            "/usr/local/bin/probe",
            0o755,
            true,
            0,
            0,
        )
        .expect("import_host_file");
        assert_eq!(written as usize, elf_bytes.len());
        appine_kernel::sync_store(&store_dir).unwrap();

        let bridge = crate::saf_fuse::test_support::MockSafBridge::start(
            saf_root.clone(),
            "e2e-saf-secret-token",
        );

        let opts = MachineOptions {
            tier: Tier::Interpreter,
            rootfs: Some(store_dir.clone()),
            ..MachineOptions::default()
        };
        let saf_binds = vec![
            SafBindSpec {
                addr: bridge.addr,
                guest: b"/mnt/a".to_vec(),
            },
            SafBindSpec {
                addr: bridge.addr,
                guest: b"/mnt/b".to_vec(),
            },
        ];
        let (status, _) = run_guest(
            &opts,
            &[],
            &saf_binds,
            Some(&bridge.token),
            false,
            false,
            false,
            false,
            None,
            b"/usr/local/bin/probe",
            &[b"/usr/local/bin/probe".to_vec()],
            &[],
        )
        .expect("run_guest with saf_fuse");

        assert_eq!(status, ExitStatus::Exited(0), "guest probe exit status");
        assert_eq!(
            fs::read_to_string(saf_root.join("hello.txt")).unwrap(),
            "ok-fuse\n"
        );
        assert_eq!(
            fs::read_to_string(saf_root.join("echo.txt")).unwrap(),
            "ok-fuse\n"
        );

        drop(bridge);
        let _ = fs::remove_dir_all(&tmp);
    }

    fn unique_temp_dir(prefix: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "agy-appine-{prefix}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// Valid gzip-compressed 1024-byte empty POSIX tar archive (for initializing an empty store).
    fn minimal_empty_tar_gz() -> Vec<u8> {
        // Gzip of 1024 zero bytes (two 512-byte EOF tar blocks):
        // Verified CRC32 = 0xefd0a8e3? Rather than hardcoding CRC, build an uncompressed
        // DEFLATE stored block inside a standard RFC 1952 gzip frame with exact CRC32!
        let raw = [0u8; 1024];
        let crc = crc32(&raw);
        let mut gz = Vec::new();
        gz.extend_from_slice(&[0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0x03]);
        // Final stored DEFLATE block (BFINAL=1, BTYPE=00), LEN=1024, NLEN=!1024
        gz.push(0x01);
        gz.extend_from_slice(&(1024u16).to_le_bytes());
        gz.extend_from_slice(&(!1024u16).to_le_bytes());
        gz.extend_from_slice(&raw);
        gz.extend_from_slice(&crc.to_le_bytes());
        gz.extend_from_slice(&(1024u32).to_le_bytes());
        gz
    }

    fn crc32(data: &[u8]) -> u32 {
        let mut crc = 0xffff_ffffu32;
        for &b in data {
            crc ^= u32::from(b);
            for _ in 0..8 {
                let mask = (crc & 1).wrapping_neg();
                crc = (crc >> 1) ^ (0xedb8_8320 & mask);
            }
        }
        !crc
    }

    /// Hand-assembled minimal static AArch64 ELF64 binary executing FUSE read/write syscalls.
    fn build_aarch64_fuse_probe_elf() -> Vec<u8> {
        const BASE_VADDR: u64 = 0x40_0000;
        const CODE_OFF: usize = 0x100;
        const DATA_OFF: usize = 0x300;
        const BUF_OFF: usize = 0x400;
        const TOTAL_SIZE: usize = 0x500;

        let path_a = b"/mnt/a/hello.txt\0";
        let path_b = b"/mnt/b/hello.txt\0";
        let path_echo = b"/mnt/b/echo.txt\0";
        let payload = b"ok-fuse\n";

        let off_a = DATA_OFF;
        let off_b = off_a + path_a.len();
        let off_echo = off_b + path_b.len();
        let off_payload = off_echo + path_echo.len();

        let va = |off: usize| BASE_VADDR + off as u64;

        let mut insns: Vec<u32> = Vec::new();
        let emit_mov64 = |insns: &mut Vec<u32>, reg: u32, val: u64| {
            // movz xReg, #(val & 0xffff)
            insns.push(0xd280_0000 | (((val & 0xffff) as u32) << 5) | reg);
            if (val >> 16) & 0xffff != 0 {
                // movk xReg, #((val >> 16) & 0xffff), lsl #16
                insns.push(0xf2a0_0000 | ((((val >> 16) & 0xffff) as u32) << 5) | reg);
            }
            if (val >> 32) & 0xffff != 0 {
                insns.push(0xf2c0_0000 | ((((val >> 32) & 0xffff) as u32) << 5) | reg);
            }
        };
        let emit_movn = |insns: &mut Vec<u32>, reg: u32, inv: u16| {
            // movn xReg, #inv  (e.g. inv=99 gives -100 = AT_FDCWD)
            insns.push(0x9280_0000 | (u32::from(inv) << 5) | reg);
        };
        let emit_mov_reg = |insns: &mut Vec<u32>, dst: u32, src: u32| {
            // orr xDst, xzr, xSrc
            insns.push(0xaa00_03e0 | (src << 16) | dst);
        };
        let emit_svc = |insns: &mut Vec<u32>, nr: u64| {
            emit_mov64(insns, 8, nr);
            insns.push(0xd400_0001); // svc #0
        };

        // 1. fd = openat(AT_FDCWD=-100, "/mnt/a/hello.txt", O_WRONLY|O_CREAT|O_TRUNC=0x241, 0644)
        emit_movn(&mut insns, 0, 99); // x0 = -100 (AT_FDCWD)
        emit_mov64(&mut insns, 1, va(off_a));
        emit_mov64(&mut insns, 2, 0o1101); // O_WRONLY(1) | O_CREAT(0o100) | O_TRUNC(0o1000)
        emit_mov64(&mut insns, 3, 0o644);
        emit_svc(&mut insns, 56); // SYS_openat
        // If x0 < 0, exit_group(-x0) immediately so test reports exact Linux errno!
        // tbnz x0, #63, +2 insns -> wait, simpler: cmp x0, #0; b.ge +3; neg x0, x0; mov x8, #94; svc #0
        let emit_fail_if_neg = |insns: &mut Vec<u32>| {
            insns.push(0xf100_001f); // cmp x0, #0 (subs xzr, x0, #0)
            insns.push(0x5400_008a); // b.ge +16 bytes (+4 insns: skips neg, movz x8, svc)
            insns.push(0xcb00_03e0); // neg x0, x0 (sub x0, xzr, x0)
            insns.push(0xd280_0bc8); // movz x8, #94 (SYS_exit_group)
            insns.push(0xd400_0001); // svc #0
        };
        emit_fail_if_neg(&mut insns);
        emit_mov_reg(&mut insns, 19, 0); // x19 = fd

        // 2. write(x19, "ok-fuse\n", 8)
        emit_mov_reg(&mut insns, 0, 19);
        emit_mov64(&mut insns, 1, va(off_payload));
        emit_mov64(&mut insns, 2, payload.len() as u64);
        emit_svc(&mut insns, 64); // SYS_write
        emit_fail_if_neg(&mut insns);

        // 3. close(x19)
        emit_mov_reg(&mut insns, 0, 19);
        emit_svc(&mut insns, 57); // SYS_close
        emit_fail_if_neg(&mut insns);

        // 4. fd2 = openat(AT_FDCWD, "/mnt/b/hello.txt", O_RDONLY=0, 0)
        emit_movn(&mut insns, 0, 99);
        emit_mov64(&mut insns, 1, va(off_b));
        emit_mov64(&mut insns, 2, 0);
        emit_mov64(&mut insns, 3, 0);
        emit_svc(&mut insns, 56); // SYS_openat
        emit_fail_if_neg(&mut insns);
        emit_mov_reg(&mut insns, 19, 0);

        // 5. n = read(x19, buf, 16)
        emit_mov_reg(&mut insns, 0, 19);
        emit_mov64(&mut insns, 1, va(BUF_OFF));
        emit_mov64(&mut insns, 2, 16);
        emit_svc(&mut insns, 63); // SYS_read
        emit_fail_if_neg(&mut insns);
        emit_mov_reg(&mut insns, 20, 0); // x20 = n

        // 6. close(x19)
        emit_mov_reg(&mut insns, 0, 19);
        emit_svc(&mut insns, 57);
        emit_fail_if_neg(&mut insns);

        // 7. fd3 = openat(AT_FDCWD, "/mnt/b/echo.txt", O_WRONLY|O_CREAT|O_TRUNC, 0644)
        emit_movn(&mut insns, 0, 99);
        emit_mov64(&mut insns, 1, va(off_echo));
        emit_mov64(&mut insns, 2, 0o1101);
        emit_mov64(&mut insns, 3, 0o644);
        emit_svc(&mut insns, 56);
        emit_fail_if_neg(&mut insns);
        emit_mov_reg(&mut insns, 19, 0);

        // 8. write(x19, buf, x20)
        emit_mov_reg(&mut insns, 0, 19);
        emit_mov64(&mut insns, 1, va(BUF_OFF));
        emit_mov_reg(&mut insns, 2, 20);
        emit_svc(&mut insns, 64);
        emit_fail_if_neg(&mut insns);

        // 9. close(x19)
        emit_mov_reg(&mut insns, 0, 19);
        emit_svc(&mut insns, 57);
        emit_fail_if_neg(&mut insns);

        // 10. exit_group(0)
        emit_mov64(&mut insns, 0, 0);
        emit_svc(&mut insns, 94); // SYS_exit_group

        let mut elf = vec![0u8; TOTAL_SIZE];
        // ELF64 header (64 bytes)
        elf[0..4].copy_from_slice(b"\x7fELF");
        elf[4] = 2; // ELFCLASS64
        elf[5] = 1; // ELFDATA2LSB
        elf[6] = 1; // EV_CURRENT
        elf[16..18].copy_from_slice(&2u16.to_le_bytes()); // ET_EXEC
        elf[18..20].copy_from_slice(&183u16.to_le_bytes()); // EM_AARCH64
        elf[20..24].copy_from_slice(&1u32.to_le_bytes()); // EV_CURRENT
        elf[24..32].copy_from_slice(&va(CODE_OFF).to_le_bytes()); // e_entry
        elf[32..40].copy_from_slice(&64u64.to_le_bytes()); // e_phoff
        elf[52..54].copy_from_slice(&64u16.to_le_bytes()); // e_ehsize
        elf[54..56].copy_from_slice(&56u16.to_le_bytes()); // e_phentsize
        elf[56..58].copy_from_slice(&1u16.to_le_bytes()); // e_phnum

        // Single PT_LOAD segment (RWX) covering the entire image (offset 64, 56 bytes)
        let ph = &mut elf[64..120];
        ph[0..4].copy_from_slice(&1u32.to_le_bytes()); // PT_LOAD
        ph[4..8].copy_from_slice(&7u32.to_le_bytes()); // PF_R | PF_W | PF_X
        ph[8..16].copy_from_slice(&0u64.to_le_bytes()); // p_offset
        ph[16..24].copy_from_slice(&BASE_VADDR.to_le_bytes()); // p_vaddr
        ph[24..32].copy_from_slice(&BASE_VADDR.to_le_bytes()); // p_paddr
        ph[32..40].copy_from_slice(&(TOTAL_SIZE as u64).to_le_bytes()); // p_filesz
        ph[40..48].copy_from_slice(&(TOTAL_SIZE as u64).to_le_bytes()); // p_memsz
        ph[48..56].copy_from_slice(&0x1000u64.to_le_bytes()); // p_align

        for (i, &insn) in insns.iter().enumerate() {
            let at = CODE_OFF + i * 4;
            elf[at..at + 4].copy_from_slice(&insn.to_le_bytes());
        }
        elf[off_a..off_a + path_a.len()].copy_from_slice(path_a);
        elf[off_b..off_b + path_b.len()].copy_from_slice(path_b);
        elf[off_echo..off_echo + path_echo.len()].copy_from_slice(path_echo);
        elf[off_payload..off_payload + payload.len()].copy_from_slice(payload);
        elf
    }
}
