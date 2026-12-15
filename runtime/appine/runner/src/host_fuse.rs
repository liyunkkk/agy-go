//! Host-side Linux FUSE 7.x passthrough filesystem daemon for `agy-appine-runner`.
//!
//! This module speaks ONLY the standard Linux kernel FUSE wire protocol (`fuse_in_header`,
//! `fuse_out_header`, and standard opcodes) and has zero coupling to Appine's internal VFS
//! data structures. It maps one host directory cleanly into one or more guest mountpoints
//! (for example `$homePath` at both `/root` and `$homePath`, or `/storage/emulated/0` at both
//! `/sdcard` and `/storage/emulated/0`).

use std::collections::HashMap;
use std::ffi::{CStr, CString, OsStr, OsString};
use std::fs;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use appine_kernel::Machine;
use appine_kernel::errno::Errno;

pub const DEFAULT_MAX_READ: u32 = 128 * 1024;
const DEFAULT_MAX_WRITE: u32 = 128 * 1024;
const DEFAULT_MAX_PAGES: u16 = 32;
const READ_BUF_LEN: usize = 256 * 1024;

const FUSE_KERNEL_VERSION: u32 = 7;
const FUSE_KERNEL_MINOR_VERSION: u32 = 31;
const FUSE_ROOT_ID: u64 = 1;
const IN_HEADER_LEN: usize = 40;
const OUT_HEADER_LEN: usize = 16;

// Linux FUSE opcodes.
mod op {
    pub const LOOKUP: u32 = 1;
    pub const FORGET: u32 = 2;
    pub const GETATTR: u32 = 3;
    pub const SETATTR: u32 = 4;
    pub const READLINK: u32 = 5;
    pub const SYMLINK: u32 = 6;
    pub const MKNOD: u32 = 8;
    pub const MKDIR: u32 = 9;
    pub const UNLINK: u32 = 10;
    pub const RMDIR: u32 = 11;
    pub const RENAME: u32 = 12;
    pub const LINK: u32 = 13;
    pub const OPEN: u32 = 14;
    pub const READ: u32 = 15;
    pub const WRITE: u32 = 16;
    pub const STATFS: u32 = 17;
    pub const RELEASE: u32 = 18;
    pub const FSYNC: u32 = 20;
    pub const SETXATTR: u32 = 21;
    pub const GETXATTR: u32 = 22;
    pub const LISTXATTR: u32 = 23;
    pub const REMOVEXATTR: u32 = 24;
    pub const FLUSH: u32 = 25;
    pub const INIT: u32 = 26;
    pub const OPENDIR: u32 = 27;
    pub const READDIR: u32 = 28;
    pub const RELEASEDIR: u32 = 29;
    pub const FSYNCDIR: u32 = 30;
    pub const ACCESS: u32 = 34;
    pub const CREATE: u32 = 35;
    pub const INTERRUPT: u32 = 36;
    pub const BATCH_FORGET: u32 = 42;
    pub const FALLOCATE: u32 = 43;
    pub const RENAME2: u32 = 45;
    pub const LSEEK: u32 = 46;
    pub const STATX: u32 = 52;
}

mod init_flags {
    pub const ATOMIC_O_TRUNC: u32 = 1 << 3;
    pub const BIG_WRITES: u32 = 1 << 5;
    // Deliberately NOT negotiating FUSE_DONT_MASK (1 << 6) so the guest kernel applies umask.
    pub const AUTO_INVAL_DATA: u32 = 1 << 12;
    pub const PARALLEL_DIROPS: u32 = 1 << 18;
    pub const HANDLE_KILLPRIV: u32 = 1 << 19;
    pub const MAX_PAGES: u32 = 1 << 22;

    pub const SUPPORTED: u32 = ATOMIC_O_TRUNC
        | BIG_WRITES
        | AUTO_INVAL_DATA
        | PARALLEL_DIROPS
        | HANDLE_KILLPRIV
        | MAX_PAGES;
}

mod fattr {
    pub const MODE: u32 = 1 << 0;
    pub const UID: u32 = 1 << 1;
    pub const GID: u32 = 1 << 2;
    pub const SIZE: u32 = 1 << 3;
    pub const ATIME: u32 = 1 << 4;
    pub const MTIME: u32 = 1 << 5;
    pub const FH: u32 = 1 << 6;
    pub const ATIME_NOW: u32 = 1 << 7;
    pub const MTIME_NOW: u32 = 1 << 8;
}

// Guest aarch64 Linux open(2) flags (always translated explicitly into host libc::O_* so tests
// on x86_64 hosts behave identically to Android arm64 devices).
mod guest_o {
    pub const ACCMODE: u32 = 0o3;
    pub const RDONLY: u32 = 0o0;
    pub const WRONLY: u32 = 0o1;
    pub const RDWR: u32 = 0o2;
    pub const CREAT: u32 = 0o100;
    pub const EXCL: u32 = 0o200;
    pub const TRUNC: u32 = 0o1000;
    pub const DSYNC: u32 = 0o10000;
    pub const SYNC: u32 = 0o4010000;
}

const FUSE_GETATTR_FH: u32 = 1;
const RENAME_NOREPLACE: u32 = 1;

struct NodeEntry {
    path: PathBuf,
    nlookup: u64,
    key: Option<(u64, u64, u32)>,
}

struct DirEntrySnap {
    ino: u64,
    typ: u32,
    name: Vec<u8>,
}

enum OpenKind {
    File(OwnedFd),
    Dir {
        fd: OwnedFd,
        entries: Vec<DirEntrySnap>,
    },
}

struct OpenHandle {
    nodeid: u64,
    kind: OpenKind,
}

/// Stateful Linux FUSE 7.x passthrough filesystem rooted at a single host directory.
pub struct HostFuse {
    root_path: PathBuf,
    nodes: HashMap<u64, NodeEntry>,
    by_key: HashMap<(u64, u64, u32), u64>,
    next_nodeid: u64,
    handles: HashMap<u64, OpenHandle>,
    next_fh: u64,
}

impl HostFuse {
    pub fn new(root_path: PathBuf) -> std::io::Result<Self> {
        let canonical = fs::canonicalize(&root_path)?;
        let mut nodes = HashMap::new();
        nodes.insert(
            FUSE_ROOT_ID,
            NodeEntry {
                path: canonical.clone(),
                nlookup: u64::MAX / 2,
                key: None,
            },
        );
        Ok(Self {
            root_path: canonical,
            nodes,
            by_key: HashMap::new(),
            next_nodeid: 2,
            handles: HashMap::new(),
            next_fh: 1,
        })
    }

    /// Serves FUSE requests from `machine` for mounted device `dev` until aborted (`ENODEV`).
    pub fn serve_loop(&mut self, machine: &Arc<Machine>, dev: u64) {
        loop {
            let msg = match machine.fuse_read(dev, READ_BUF_LEN) {
                Ok(m) => m,
                Err(Errno::ENODEV) => break,
                Err(_) => break,
            };
            if let Some(reply) = self.handle_message(&msg)
                && let Err(Errno::ENOENT | Errno::ENODEV) = machine.fuse_write(dev, &reply)
            {
                break;
            }
        }
    }

    /// Processes a single FUSE wire request and returns the serialized reply (`None` for FORGET).
    pub fn handle_message(&mut self, msg: &[u8]) -> Option<Vec<u8>> {
        if msg.len() < IN_HEADER_LEN {
            return None;
        }
        let mut r = Reader::new(msg);
        let len = r.u32().ok()? as usize;
        let opcode = r.u32().ok()?;
        let unique = r.u64().ok()?;
        let nodeid = r.u64().ok()?;
        let _uid = r.u32().ok()?;
        let _gid = r.u32().ok()?;
        let _pid = r.u32().ok()?;
        let _padding = r.u32().ok()?;
        if len > msg.len() || len < IN_HEADER_LEN {
            return Some(error_reply(unique, libc::EINVAL));
        }
        let body = &msg[IN_HEADER_LEN..len];

        match opcode {
            op::FORGET => {
                if let Ok(nlookup) = Reader::new(body).u64() {
                    self.forget(nodeid, nlookup);
                }
                None
            }
            op::BATCH_FORGET => {
                let mut b = Reader::new(body);
                if let Ok(count) = b.u32()
                    && b.u32().is_ok()
                {
                    for _ in 0..count {
                        let Ok(id) = b.u64() else { break };
                        let Ok(nlookup) = b.u64() else { break };
                        self.forget(id, nlookup);
                    }
                }
                None
            }
            _ => {
                let res = self.dispatch(opcode, nodeid, body);
                Some(match res {
                    Ok(payload) => ok_reply(unique, &payload),
                    Err(errno) => error_reply(unique, errno),
                })
            }
        }
    }

    fn dispatch(&mut self, opcode: u32, nodeid: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        match opcode {
            op::INIT => self.op_init(body),
            op::LOOKUP => self.op_lookup(nodeid, body),
            op::GETATTR => self.op_getattr(nodeid, body),
            op::SETATTR => self.op_setattr(nodeid, body),
            op::READLINK => self.op_readlink(nodeid),
            op::SYMLINK => self.op_symlink(nodeid, body),
            op::MKNOD => self.op_mknod(nodeid, body),
            op::MKDIR => self.op_mkdir(nodeid, body),
            op::UNLINK => self.op_unlink(nodeid, body, false),
            op::RMDIR => self.op_unlink(nodeid, body, true),
            op::RENAME => self.op_rename(nodeid, body, false),
            op::RENAME2 => self.op_rename(nodeid, body, true),
            op::LINK => self.op_link(nodeid, body),
            op::OPEN => self.op_open(nodeid, body),
            op::CREATE => self.op_create(nodeid, body),
            op::READ => self.op_read(body),
            op::WRITE => self.op_write(body),
            op::STATFS => self.op_statfs(),
            op::RELEASE | op::RELEASEDIR => self.op_release(body),
            op::FSYNC | op::FSYNCDIR => self.op_fsync(body),
            op::FLUSH => Ok(Vec::new()),
            op::OPENDIR => self.op_opendir(nodeid),
            op::READDIR => self.op_readdir(body),
            op::ACCESS => self.op_access(nodeid, body),
            op::FALLOCATE => self.op_fallocate(body),
            op::LSEEK => self.op_lseek(body),
            op::STATX
            | op::GETXATTR
            | op::SETXATTR
            | op::LISTXATTR
            | op::REMOVEXATTR
            | op::INTERRUPT => Err(libc::ENOSYS),
            _ => Err(libc::ENOSYS),
        }
    }

    fn op_init(&self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let major = r.u32()?;
        let minor = r.u32()?;
        let _max_readahead = r.u32()?;
        let flags = r.u32()?;
        if major != FUSE_KERNEL_VERSION {
            return Err(libc::EPROTO);
        }
        let negotiated = flags & init_flags::SUPPORTED;
        let out_minor = minor.min(FUSE_KERNEL_MINOR_VERSION);
        let mut w = Writer::with_capacity(64);
        w.u32(FUSE_KERNEL_VERSION);
        w.u32(out_minor);
        w.u32(DEFAULT_MAX_READ);
        w.u32(negotiated);
        w.u16(16); // max_background
        w.u16(12); // congestion_threshold
        w.u32(DEFAULT_MAX_WRITE);
        w.u32(1); // time_gran
        w.u16(DEFAULT_MAX_PAGES);
        w.u16(0); // map_alignment
        w.u32(0); // flags2
        w.zeros(28); // unused[7]
        Ok(w.into_inner())
    }

    fn op_lookup(&mut self, parent: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let name = read_cstr_name(body)?;
        let child_path = self.child_path(parent, name)?;
        let st = host_lstat(&child_path)?;
        let nodeid = self.register_node(child_path, &st);
        Ok(encode_entry_out(nodeid, &st))
    }

    fn op_getattr(&self, nodeid: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let getattr_flags = r.u32()?;
        let _dummy = r.u32()?;
        let fh = r.u64()?;
        let st = if getattr_flags & FUSE_GETATTR_FH != 0
            && let Some(fd) = self.handle_fd(fh)
        {
            host_fstat(fd)?
        } else {
            let path = self.node_path(nodeid)?;
            match host_lstat(path) {
                Ok(st) => st,
                Err(libc::ENOENT) => {
                    // Fallback for an open-but-unlinked file (e.g. SQLite temp / WAL).
                    if let Some(fd) = self.any_handle_fd_for_node(nodeid) {
                        host_fstat(fd)?
                    } else {
                        return Err(libc::ENOENT);
                    }
                }
                Err(e) => return Err(e),
            }
        };
        Ok(encode_attr_out(&st))
    }

    fn op_setattr(&self, nodeid: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let valid = r.u32()?;
        let _padding = r.u32()?;
        let fh = r.u64()?;
        let size = r.u64()?;
        let _lock_owner = r.u64()?;
        let atime = r.u64()?;
        let mtime = r.u64()?;
        let _ctime = r.u64()?;
        let atimensec = r.u32()?;
        let mtimensec = r.u32()?;
        let _ctimensec = r.u32()?;
        let mode = r.u32()?;
        let _unused4 = r.u32()?;
        let _uid = r.u32()?;
        let _gid = r.u32()?;
        let _unused5 = r.u32()?;

        let open_fd = if valid & fattr::FH != 0 {
            self.handle_fd(fh)
        } else {
            None
        };
        let path = self.node_path(nodeid)?.to_path_buf();

        // UID/GID changes are intentionally no-ops because the host runs as an unprivileged
        // Android app UID while the guest runs as root (same model as PRoot -0).
        let _ = (valid & (fattr::UID | fattr::GID)) != 0;

        if valid & fattr::SIZE != 0 {
            if let Some(fd) = open_fd {
                let rc = unsafe { libc::ftruncate(fd, size as libc::off_t) };
                if rc != 0 {
                    return Err(last_errno());
                }
            } else {
                let cpath = to_cstring(&path)?;
                let rc = unsafe { libc::truncate(cpath.as_ptr(), size as libc::off_t) };
                if rc != 0 {
                    return Err(last_errno());
                }
            }
        }

        if valid & fattr::MODE != 0 {
            let perm = (mode & 0o7777) as libc::mode_t;
            let rc = if let Some(fd) = open_fd {
                unsafe { libc::fchmod(fd, perm) }
            } else {
                let cpath = to_cstring(&path)?;
                unsafe { libc::chmod(cpath.as_ptr(), perm) }
            };
            if rc != 0 {
                let e = last_errno();
                // Android shared storage (/storage/emulated/0) refuses chmod with EPERM/EOPNOTSUPP.
                if !matches!(e, libc::EPERM | libc::EOPNOTSUPP | libc::ENOSYS) {
                    return Err(e);
                }
            }
        }

        if valid & (fattr::ATIME | fattr::MTIME) != 0 {
            let at = if valid & fattr::ATIME == 0 {
                libc::timespec {
                    tv_sec: 0,
                    tv_nsec: libc::UTIME_OMIT,
                }
            } else if valid & fattr::ATIME_NOW != 0 {
                libc::timespec {
                    tv_sec: 0,
                    tv_nsec: libc::UTIME_NOW,
                }
            } else {
                libc::timespec {
                    tv_sec: atime as libc::time_t,
                    tv_nsec: atimensec as _,
                }
            };
            let mt = if valid & fattr::MTIME == 0 {
                libc::timespec {
                    tv_sec: 0,
                    tv_nsec: libc::UTIME_OMIT,
                }
            } else if valid & fattr::MTIME_NOW != 0 {
                libc::timespec {
                    tv_sec: 0,
                    tv_nsec: libc::UTIME_NOW,
                }
            } else {
                libc::timespec {
                    tv_sec: mtime as libc::time_t,
                    tv_nsec: mtimensec as _,
                }
            };
            let times = [at, mt];
            let rc = if let Some(fd) = open_fd {
                unsafe { libc::futimens(fd, times.as_ptr()) }
            } else {
                let cpath = to_cstring(&path)?;
                unsafe {
                    libc::utimensat(
                        libc::AT_FDCWD,
                        cpath.as_ptr(),
                        times.as_ptr(),
                        libc::AT_SYMLINK_NOFOLLOW,
                    )
                }
            };
            if rc != 0 {
                let e = last_errno();
                if !matches!(e, libc::EPERM | libc::EOPNOTSUPP | libc::ENOSYS) {
                    return Err(e);
                }
            }
        }

        let st = if let Some(fd) = open_fd {
            host_fstat(fd)?
        } else {
            host_lstat(&path)?
        };
        Ok(encode_attr_out(&st))
    }

    fn op_readlink(&self, nodeid: u64) -> Result<Vec<u8>, i32> {
        let path = self.node_path(nodeid)?;
        let target = fs::read_link(path).map_err(io_errno)?;
        Ok(target.into_os_string().into_vec())
    }

    fn op_symlink(&mut self, parent: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let (name, target) = read_two_cstrs(body)?;
        validate_entry_name(name)?;
        if target.is_empty() {
            return Err(libc::ENOENT);
        }
        let link_path = self.child_path(parent, name)?;
        let c_target = CString::new(target).map_err(|_| libc::EINVAL)?;
        let c_link = to_cstring(&link_path)?;
        let rc = unsafe { libc::symlink(c_target.as_ptr(), c_link.as_ptr()) };
        if rc != 0 {
            return Err(last_errno());
        }
        let st = host_lstat(&link_path)?;
        let nodeid = self.register_node(link_path, &st);
        Ok(encode_entry_out(nodeid, &st))
    }

    fn op_mknod(&mut self, parent: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let mode = r.u32()?;
        let rdev = r.u32()?;
        let _umask = r.u32()?;
        let _padding = r.u32()?;
        let name = read_cstr_name(r.rest())?;
        let child_path = self.child_path(parent, name)?;
        let cpath = to_cstring(&child_path)?;
        let kind = mode & libc::S_IFMT as u32;
        let perm = (mode & 0o7777) as libc::mode_t;
        if kind == libc::S_IFREG as u32 {
            let fd = unsafe {
                libc::open(
                    cpath.as_ptr(),
                    libc::O_CREAT | libc::O_EXCL | libc::O_WRONLY | libc::O_CLOEXEC,
                    perm as libc::c_uint,
                )
            };
            if fd < 0 {
                return Err(last_errno());
            }
            unsafe { libc::close(fd) };
        } else if kind == libc::S_IFIFO as u32 {
            if unsafe { libc::mkfifo(cpath.as_ptr(), perm) } != 0 {
                return Err(last_errno());
            }
        } else {
            let rc = unsafe {
                libc::mknod(cpath.as_ptr(), mode as libc::mode_t, rdev as libc::dev_t)
            };
            if rc != 0 {
                return Err(last_errno());
            }
        }
        let st = host_lstat(&child_path)?;
        let nodeid = self.register_node(child_path, &st);
        Ok(encode_entry_out(nodeid, &st))
    }

    fn op_mkdir(&mut self, parent: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let mode = r.u32()?;
        let _umask = r.u32()?;
        let name = read_cstr_name(r.rest())?;
        let child_path = self.child_path(parent, name)?;
        let cpath = to_cstring(&child_path)?;
        let perm = (mode & 0o7777) as libc::mode_t;
        if unsafe { libc::mkdir(cpath.as_ptr(), perm) } != 0 {
            return Err(last_errno());
        }
        let st = host_lstat(&child_path)?;
        let nodeid = self.register_node(child_path, &st);
        Ok(encode_entry_out(nodeid, &st))
    }

    fn op_unlink(&mut self, parent: u64, body: &[u8], is_rmdir: bool) -> Result<Vec<u8>, i32> {
        let name = read_cstr_name(body)?;
        let child_path = self.child_path(parent, name)?;
        let cpath = to_cstring(&child_path)?;
        let rc = if is_rmdir {
            unsafe { libc::rmdir(cpath.as_ptr()) }
        } else {
            unsafe { libc::unlink(cpath.as_ptr()) }
        };
        if rc != 0 {
            return Err(last_errno());
        }
        Ok(Vec::new())
    }

    fn op_rename(&mut self, old_parent: u64, body: &[u8], rename2: bool) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let new_parent = r.u64()?;
        let flags = if rename2 {
            let f = r.u32()?;
            let _padding = r.u32()?;
            f
        } else {
            0
        };
        let (old_name, new_name) = read_two_cstrs(r.rest())?;
        validate_entry_name(old_name)?;
        validate_entry_name(new_name)?;
        let old_path = self.child_path(old_parent, old_name)?;
        let new_path = self.child_path(new_parent, new_name)?;
        let c_old = to_cstring(&old_path)?;
        let c_new = to_cstring(&new_path)?;
        if flags == 0 {
            if unsafe { libc::rename(c_old.as_ptr(), c_new.as_ptr()) } != 0 {
                return Err(last_errno());
            }
        } else {
            let rc = unsafe {
                libc::syscall(
                    libc::SYS_renameat2,
                    libc::AT_FDCWD,
                    c_old.as_ptr(),
                    libc::AT_FDCWD,
                    c_new.as_ptr(),
                    flags as libc::c_uint,
                )
            };
            if rc != 0 {
                let err = last_errno();
                if matches!(err, libc::ENOSYS | libc::EINVAL) && flags == RENAME_NOREPLACE {
                    if host_lstat(&new_path).is_ok() {
                        return Err(libc::EEXIST);
                    }
                    if unsafe { libc::rename(c_old.as_ptr(), c_new.as_ptr()) } != 0 {
                        return Err(last_errno());
                    }
                } else {
                    return Err(err);
                }
            }
        }
        self.update_renamed_paths(&old_path, &new_path);
        Ok(Vec::new())
    }

    fn op_link(&mut self, new_parent: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let old_nodeid = r.u64()?;
        let new_name = read_cstr_name(r.rest())?;
        let old_path = self.node_path(old_nodeid)?.to_path_buf();
        let new_path = self.child_path(new_parent, new_name)?;
        let c_old = to_cstring(&old_path)?;
        let c_new = to_cstring(&new_path)?;
        if unsafe { libc::link(c_old.as_ptr(), c_new.as_ptr()) } != 0 {
            return Err(last_errno());
        }
        let st = host_lstat(&new_path)?;
        let nodeid = self.register_node(new_path, &st);
        Ok(encode_entry_out(nodeid, &st))
    }

    fn op_open(&mut self, nodeid: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let flags = r.u32()?;
        let _open_flags = r.u32()?;
        let path = self.node_path(nodeid)?.to_path_buf();
        let host_flags = translate_open_flags(flags, false);
        let cpath = to_cstring(&path)?;
        let raw_fd = unsafe { libc::open(cpath.as_ptr(), host_flags) };
        if raw_fd < 0 {
            return Err(last_errno());
        }
        let fd = unsafe { OwnedFd::from_raw_fd(raw_fd) };
        let fh = self.alloc_handle(nodeid, OpenKind::File(fd));
        Ok(encode_open_out(fh, 0))
    }

    fn op_create(&mut self, parent: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let flags = r.u32()?;
        let mode = r.u32()?;
        let _umask = r.u32()?;
        let _open_flags = r.u32()?;
        let name = read_cstr_name(r.rest())?;
        let child_path = self.child_path(parent, name)?;
        let cpath = to_cstring(&child_path)?;
        let host_flags = translate_open_flags(flags, true);
        let perm = (mode & 0o7777) as libc::mode_t;
        let raw_fd = unsafe { libc::open(cpath.as_ptr(), host_flags, perm as libc::c_uint) };
        if raw_fd < 0 {
            return Err(last_errno());
        }
        let fd = unsafe { OwnedFd::from_raw_fd(raw_fd) };
        let st = host_fstat(fd.as_raw_fd())?;
        let nodeid = self.register_node(child_path, &st);
        let fh = self.alloc_handle(nodeid, OpenKind::File(fd));
        let mut out = encode_entry_out(nodeid, &st);
        out.extend_from_slice(&encode_open_out(fh, 0));
        Ok(out)
    }

    fn op_read(&self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let offset = r.u64()?;
        let size = r.u32()? as usize;
        let fd = self.handle_fd(fh).ok_or(libc::EBADF)?;
        let capped = size.min(DEFAULT_MAX_READ as usize);
        let mut buf = vec![0u8; capped];
        let mut total = 0usize;
        while total < capped {
            let n = unsafe {
                libc::pread(
                    fd,
                    buf[total..].as_mut_ptr().cast(),
                    capped - total,
                    (offset + total as u64) as libc::off_t,
                )
            };
            if n < 0 {
                let err = last_errno();
                if err == libc::EINTR {
                    continue;
                }
                if total == 0 {
                    return Err(err);
                }
                break;
            }
            if n == 0 {
                break;
            }
            total += n as usize;
        }
        buf.truncate(total);
        Ok(buf)
    }

    fn op_write(&self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let offset = r.u64()?;
        let size = r.u32()? as usize;
        let _write_flags = r.u32()?;
        let _lock_owner = r.u64()?;
        let _flags = r.u32()?;
        let _padding = r.u32()?;
        let data = r.rest().get(..size).ok_or(libc::EINVAL)?;
        let fd = self.handle_fd(fh).ok_or(libc::EBADF)?;
        let mut written = 0usize;
        while written < data.len() {
            let n = unsafe {
                libc::pwrite(
                    fd,
                    data[written..].as_ptr().cast(),
                    data.len() - written,
                    (offset + written as u64) as libc::off_t,
                )
            };
            if n < 0 {
                let err = last_errno();
                if err == libc::EINTR {
                    continue;
                }
                if written == 0 {
                    return Err(err);
                }
                break;
            }
            if n == 0 {
                break;
            }
            written += n as usize;
        }
        let mut w = Writer::with_capacity(8);
        w.u32(written as u32);
        w.u32(0);
        Ok(w.into_inner())
    }

    fn op_statfs(&self) -> Result<Vec<u8>, i32> {
        let cpath = to_cstring(&self.root_path)?;
        let mut sv: libc::statvfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statvfs(cpath.as_ptr(), &mut sv) } != 0 {
            return Err(last_errno());
        }
        let mut w = Writer::with_capacity(80);
        w.u64(sv.f_blocks as u64);
        w.u64(sv.f_bfree as u64);
        w.u64(sv.f_bavail as u64);
        w.u64(sv.f_files as u64);
        w.u64(sv.f_ffree as u64);
        w.u32((sv.f_bsize as u32).max(4096));
        w.u32((sv.f_namemax as u32).max(255));
        w.u32((sv.f_frsize as u32).max(4096));
        w.u32(0);
        w.zeros(24);
        Ok(w.into_inner())
    }

    fn op_release(&mut self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let fh = Reader::new(body).u64()?;
        if let Some(handle) = self.handles.remove(&fh) {
            let nodeid = handle.nodeid;
            drop(handle);
            self.maybe_prune_node(nodeid);
        }
        Ok(Vec::new())
    }

    fn op_fsync(&self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let fsync_flags = r.u32()?;
        let fd = self.handle_fd(fh).ok_or(libc::EBADF)?;
        let rc = if fsync_flags & 1 != 0 {
            unsafe { libc::fdatasync(fd) }
        } else {
            unsafe { libc::fsync(fd) }
        };
        if rc != 0 {
            let err = last_errno();
            if !matches!(err, libc::EINVAL | libc::EROFS) {
                return Err(err);
            }
        }
        Ok(Vec::new())
    }

    fn op_opendir(&mut self, nodeid: u64) -> Result<Vec<u8>, i32> {
        let path = self.node_path(nodeid)?.to_path_buf();
        let cpath = to_cstring(&path)?;
        let raw_fd = unsafe {
            libc::open(
                cpath.as_ptr(),
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
            )
        };
        if raw_fd < 0 {
            return Err(last_errno());
        }
        let fd = unsafe { OwnedFd::from_raw_fd(raw_fd) };
        let entries = read_dir_entries(fd.as_raw_fd(), &path)?;
        let fh = self.alloc_handle(nodeid, OpenKind::Dir { fd, entries });
        Ok(encode_open_out(fh, 0))
    }

    fn op_readdir(&mut self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let offset = r.u64()? as usize;
        let size = r.u32()? as usize;
        let dir_path = self
            .handles
            .get(&fh)
            .and_then(|h| self.nodes.get(&h.nodeid))
            .map(|n| n.path.clone())
            .ok_or(libc::EBADF)?;
        let handle = self.handles.get_mut(&fh).ok_or(libc::EBADF)?;
        let OpenKind::Dir { fd, entries } = &mut handle.kind else {
            return Err(libc::ENOTDIR);
        };
        if offset == 0 {
            *entries = read_dir_entries(fd.as_raw_fd(), &dir_path)?;
        }
        let mut out = Vec::with_capacity(size.min(16 * 1024));
        for (idx, ent) in entries.iter().enumerate().skip(offset) {
            let rec_len = (24 + ent.name.len()).next_multiple_of(8);
            if out.len() + rec_len > size {
                break;
            }
            out.extend_from_slice(&ent.ino.to_le_bytes());
            out.extend_from_slice(&((idx + 1) as u64).to_le_bytes());
            out.extend_from_slice(&(ent.name.len() as u32).to_le_bytes());
            out.extend_from_slice(&ent.typ.to_le_bytes());
            out.extend_from_slice(&ent.name);
            let pad = rec_len - (24 + ent.name.len());
            out.resize(out.len() + pad, 0);
        }
        Ok(out)
    }

    fn op_access(&self, nodeid: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mask = Reader::new(body).u32()?;
        let path = self.node_path(nodeid)?;
        let st = host_lstat(path)?;
        let kind = st.st_mode as u32 & libc::S_IFMT as u32;
        // Root inside the guest can read/write any file, and execute directories or regular files
        // that have at least one execute bit set (standard Linux root access(2) semantics).
        if mask & (libc::X_OK as u32) != 0
            && kind == libc::S_IFREG as u32
            && (st.st_mode as u32 & 0o111) == 0
        {
            return Err(libc::EACCES);
        }
        Ok(Vec::new())
    }

    fn op_fallocate(&self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let offset = r.u64()?;
        let len = r.u64()?;
        let mode = r.u32()?;
        let fd = self.handle_fd(fh).ok_or(libc::EBADF)?;
        let rc = unsafe {
            libc::fallocate(
                fd,
                mode as libc::c_int,
                offset as libc::off_t,
                len as libc::off_t,
            )
        };
        if rc != 0 {
            return Err(last_errno());
        }
        Ok(Vec::new())
    }

    fn op_lseek(&self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let offset = r.u64()? as i64;
        let whence = r.u32()? as libc::c_int;
        let fd = self.handle_fd(fh).ok_or(libc::EBADF)?;
        let pos = unsafe { libc::lseek(fd, offset as libc::off_t, whence) };
        if pos < 0 {
            return Err(last_errno());
        }
        Ok((pos as u64).to_le_bytes().to_vec())
    }

    fn node_path(&self, nodeid: u64) -> Result<&Path, i32> {
        self.nodes
            .get(&nodeid)
            .map(|n| n.path.as_path())
            .ok_or(libc::ENOENT)
    }

    fn child_path(&self, parent: u64, name: &[u8]) -> Result<PathBuf, i32> {
        validate_entry_name(name)?;
        let base = self.node_path(parent)?;
        Ok(base.join(OsStr::from_bytes(name)))
    }

    fn register_node(&mut self, path: PathBuf, st: &libc::stat) -> u64 {
        let key = (
            st.st_dev as u64,
            st.st_ino as u64,
            st.st_mode as u32 & libc::S_IFMT as u32,
        );
        if let Some(&existing) = self.by_key.get(&key)
            && existing != FUSE_ROOT_ID
            && let Some(entry) = self.nodes.get_mut(&existing)
        {
            entry.nlookup = entry.nlookup.saturating_add(1);
            entry.path = path;
            return existing;
        }
        let id = self.next_nodeid;
        self.next_nodeid += 1;
        self.by_key.insert(key, id);
        self.nodes.insert(
            id,
            NodeEntry {
                path,
                nlookup: 1,
                key: Some(key),
            },
        );
        id
    }

    fn forget(&mut self, nodeid: u64, nlookup: u64) {
        if nodeid == FUSE_ROOT_ID {
            return;
        }
        if let Some(entry) = self.nodes.get_mut(&nodeid) {
            entry.nlookup = entry.nlookup.saturating_sub(nlookup);
        }
        self.maybe_prune_node(nodeid);
    }

    fn maybe_prune_node(&mut self, nodeid: u64) {
        if nodeid == FUSE_ROOT_ID {
            return;
        }
        let can_drop = self
            .nodes
            .get(&nodeid)
            .is_some_and(|e| e.nlookup == 0)
            && !self.handles.values().any(|h| h.nodeid == nodeid);
        if can_drop
            && let Some(entry) = self.nodes.remove(&nodeid)
            && let Some(key) = entry.key
            && self.by_key.get(&key) == Some(&nodeid)
        {
            self.by_key.remove(&key);
        }
    }

    fn update_renamed_paths(&mut self, old_path: &Path, new_path: &Path) {
        for (&id, entry) in self.nodes.iter_mut() {
            if id == FUSE_ROOT_ID {
                continue;
            }
            if entry.path == old_path {
                entry.path = new_path.to_path_buf();
            } else if let Ok(rel) = entry.path.strip_prefix(old_path) {
                entry.path = new_path.join(rel);
            }
        }
    }

    fn alloc_handle(&mut self, nodeid: u64, kind: OpenKind) -> u64 {
        let fh = self.next_fh;
        self.next_fh += 1;
        self.handles.insert(fh, OpenHandle { nodeid, kind });
        fh
    }

    fn handle_fd(&self, fh: u64) -> Option<RawFd> {
        self.handles.get(&fh).map(|h| match &h.kind {
            OpenKind::File(fd) => fd.as_raw_fd(),
            OpenKind::Dir { fd, .. } => fd.as_raw_fd(),
        })
    }

    fn any_handle_fd_for_node(&self, nodeid: u64) -> Option<RawFd> {
        self.handles
            .values()
            .find(|h| h.nodeid == nodeid)
            .map(|h| match &h.kind {
                OpenKind::File(fd) => fd.as_raw_fd(),
                OpenKind::Dir { fd, .. } => fd.as_raw_fd(),
            })
    }
}

/// Translates guest arm64 Linux open flags to host `libc::O_*` flags.
///
/// Strips `O_APPEND` intentionally: Appine's kernel computes the exact append offset under the
/// node's I/O lock before sending `FUSE_WRITE`, whereas Linux `pwrite(2)` ignores offset when the
/// underlying host fd has `O_APPEND` set.
pub fn translate_open_flags(guest_flags: u32, is_create: bool) -> libc::c_int {
    let acc = match guest_flags & guest_o::ACCMODE {
        guest_o::WRONLY => libc::O_WRONLY,
        guest_o::RDWR => libc::O_RDWR,
        _ => libc::O_RDONLY,
    };
    let mut out = acc | libc::O_CLOEXEC;
    if guest_flags & guest_o::TRUNC != 0 {
        out |= libc::O_TRUNC;
    }
    if guest_flags & guest_o::SYNC == guest_o::SYNC {
        out |= libc::O_SYNC;
    } else if guest_flags & guest_o::DSYNC != 0 {
        out |= libc::O_DSYNC;
    }
    if is_create {
        out |= libc::O_CREAT;
        if guest_flags & guest_o::EXCL != 0 {
            out |= libc::O_EXCL;
        }
    } else {
        let _ = guest_o::CREAT | guest_o::RDONLY;
    }
    out
}

fn read_dir_entries(dir_fd: RawFd, dir_path: &Path) -> Result<Vec<DirEntrySnap>, i32> {
    let dup_fd = unsafe { libc::fcntl(dir_fd, libc::F_DUPFD_CLOEXEC, 0) };
    if dup_fd < 0 {
        return Err(last_errno());
    }
    let dirp = unsafe { libc::fdopendir(dup_fd) };
    if dirp.is_null() {
        let err = last_errno();
        unsafe { libc::close(dup_fd) };
        return Err(err);
    }
    unsafe { libc::rewinddir(dirp) };
    let mut entries = Vec::new();
    loop {
        set_errno(0);
        let ent = unsafe { libc::readdir(dirp) };
        if ent.is_null() {
            let err = last_errno();
            unsafe { libc::closedir(dirp) };
            if err != 0 {
                return Err(err);
            }
            break;
        }
        let d_ino = unsafe { (*ent).d_ino } as u64;
        let d_type = unsafe { (*ent).d_type };
        let name = unsafe { CStr::from_ptr((*ent).d_name.as_ptr()) }
            .to_bytes()
            .to_vec();
        let typ = if d_type != libc::DT_UNKNOWN {
            u32::from(d_type)
        } else {
            let child = dir_path.join(OsString::from_vec(name.clone()));
            host_lstat(&child)
                .map(|st| ((st.st_mode as u32 & libc::S_IFMT as u32) >> 12) & 0xf)
                .unwrap_or(0)
        };
        entries.push(DirEntrySnap {
            ino: d_ino,
            typ,
            name,
        });
    }
    Ok(entries)
}

fn host_lstat(path: &Path) -> Result<libc::stat, i32> {
    let cpath = to_cstring(path)?;
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::lstat(cpath.as_ptr(), &mut st) } != 0 {
        return Err(last_errno());
    }
    Ok(st)
}

fn host_fstat(fd: RawFd) -> Result<libc::stat, i32> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(fd, &mut st) } != 0 {
        return Err(last_errno());
    }
    Ok(st)
}

fn to_cstring(path: &Path) -> Result<CString, i32> {
    CString::new(path.as_os_str().as_bytes()).map_err(|_| libc::EINVAL)
}

fn validate_entry_name(name: &[u8]) -> Result<(), i32> {
    if name.is_empty() || name == b"." || name == b".." || name.contains(&b'/') || name.contains(&0)
    {
        return Err(libc::EINVAL);
    }
    Ok(())
}

fn read_cstr_name(data: &[u8]) -> Result<&[u8], i32> {
    let end = data.iter().position(|&b| b == 0).unwrap_or(data.len());
    let name = &data[..end];
    validate_entry_name(name)?;
    Ok(name)
}

fn read_two_cstrs(data: &[u8]) -> Result<(&[u8], &[u8]), i32> {
    let first_end = data.iter().position(|&b| b == 0).ok_or(libc::EINVAL)?;
    let first = &data[..first_end];
    let rest = &data[first_end + 1..];
    let second_end = rest.iter().position(|&b| b == 0).unwrap_or(rest.len());
    let second = &rest[..second_end];
    Ok((first, second))
}

fn encode_fuse_attr(w: &mut Writer, st: &libc::stat) {
    let clamp_nsec = |n: i64| -> u32 { n.clamp(0, 999_999_999) as u32 };
    w.u64(st.st_ino as u64);
    w.u64(st.st_size.max(0) as u64);
    w.u64(st.st_blocks.max(0) as u64);
    w.u64(st.st_atime as u64);
    w.u64(st.st_mtime as u64);
    w.u64(st.st_ctime as u64);
    w.u32(clamp_nsec(st.st_atime_nsec as i64));
    w.u32(clamp_nsec(st.st_mtime_nsec as i64));
    w.u32(clamp_nsec(st.st_ctime_nsec as i64));
    w.u32(st.st_mode as u32);
    w.u32((st.st_nlink as u32).max(1));
    // Expose host files as root:root inside the guest (matches PRoot -0).
    w.u32(0); // uid
    w.u32(0); // gid
    w.u32(st.st_rdev as u32);
    w.u32((st.st_blksize as u32).max(4096));
    w.u32(0); // flags
}

fn encode_entry_out(nodeid: u64, st: &libc::stat) -> Vec<u8> {
    let mut w = Writer::with_capacity(128);
    w.u64(nodeid);
    w.u64(0); // generation
    // Zero validity ensures instant visibility of host <-> guest file edits.
    w.u64(0); // entry_valid
    w.u64(0); // attr_valid
    w.u32(0); // entry_valid_nsec
    w.u32(0); // attr_valid_nsec
    encode_fuse_attr(&mut w, st);
    w.into_inner()
}

fn encode_attr_out(st: &libc::stat) -> Vec<u8> {
    let mut w = Writer::with_capacity(104);
    w.u64(0); // attr_valid
    w.u32(0); // attr_valid_nsec
    w.u32(0); // dummy
    encode_fuse_attr(&mut w, st);
    w.into_inner()
}

fn encode_open_out(fh: u64, open_flags: u32) -> Vec<u8> {
    let mut w = Writer::with_capacity(16);
    w.u64(fh);
    w.u32(open_flags);
    w.u32(0);
    w.into_inner()
}

fn ok_reply(unique: u64, payload: &[u8]) -> Vec<u8> {
    let mut w = Writer::with_capacity(OUT_HEADER_LEN + payload.len());
    w.u32((OUT_HEADER_LEN + payload.len()) as u32);
    w.u32(0);
    w.u64(unique);
    w.bytes(payload);
    w.into_inner()
}

fn error_reply(unique: u64, errno: i32) -> Vec<u8> {
    let code = if errno > 0 && errno < 512 {
        -errno
    } else {
        -libc::EIO
    };
    let mut w = Writer::with_capacity(OUT_HEADER_LEN);
    w.u32(OUT_HEADER_LEN as u32);
    w.u32(code as u32);
    w.u64(unique);
    w.into_inner()
}

fn io_errno(err: std::io::Error) -> i32 {
    err.raw_os_error().unwrap_or(libc::EIO)
}

fn last_errno() -> i32 {
    std::io::Error::last_os_error()
        .raw_os_error()
        .unwrap_or(libc::EIO)
}

#[cfg(target_os = "android")]
fn set_errno(val: i32) {
    unsafe {
        *libc::__errno() = val;
    }
}

#[cfg(not(target_os = "android"))]
fn set_errno(val: i32) {
    unsafe {
        *libc::__errno_location() = val;
    }
}

struct Reader<'a> {
    buf: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self { buf, at: 0 }
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], i32> {
        let s = self.buf.get(self.at..self.at + n).ok_or(libc::EINVAL)?;
        self.at += n;
        Ok(s)
    }

    fn u32(&mut self) -> Result<u32, i32> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }

    fn u64(&mut self) -> Result<u64, i32> {
        Ok(u64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }

    fn rest(&self) -> &'a [u8] {
        &self.buf[self.at.min(self.buf.len())..]
    }
}

struct Writer(Vec<u8>);

impl Writer {
    fn with_capacity(cap: usize) -> Self {
        Self(Vec::with_capacity(cap))
    }

    fn u16(&mut self, v: u16) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }

    fn u32(&mut self, v: u32) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }

    fn u64(&mut self, v: u64) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }

    fn bytes(&mut self, b: &[u8]) {
        self.0.extend_from_slice(b);
    }

    fn zeros(&mut self, n: usize) {
        self.0.resize(self.0.len() + n, 0);
    }

    fn into_inner(self) -> Vec<u8> {
        self.0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_req(opcode: u32, unique: u64, nodeid: u64, body: &[u8]) -> Vec<u8> {
        let mut w = Writer::with_capacity(IN_HEADER_LEN + body.len());
        w.u32((IN_HEADER_LEN + body.len()) as u32);
        w.u32(opcode);
        w.u64(unique);
        w.u64(nodeid);
        w.u32(0);
        w.u32(0);
        w.u32(1);
        w.u32(0);
        w.bytes(body);
        w.into_inner()
    }

    fn parse_reply(reply: &[u8]) -> (i32, u64, &[u8]) {
        let len = u32::from_le_bytes(reply[0..4].try_into().unwrap()) as usize;
        assert_eq!(len, reply.len());
        let err = i32::from_le_bytes(reply[4..8].try_into().unwrap());
        let unique = u64::from_le_bytes(reply[8..16].try_into().unwrap());
        (err, unique, &reply[OUT_HEADER_LEN..])
    }

    #[test]
    fn host_fuse_crud_rename_symlink_and_unlinked_open_file() {
        let tmp = std::env::temp_dir().join(format!(
            "agy-host-fuse-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&tmp).unwrap();
        let mut fuse = HostFuse::new(tmp.clone()).unwrap();

        // 1. INIT
        let mut init_body = Writer::with_capacity(16);
        init_body.u32(7);
        init_body.u32(41);
        init_body.u32(131072);
        init_body.u32(init_flags::SUPPORTED | (1 << 6)); // include DONT_MASK to ensure it is NOT negotiated
        let rep = fuse
            .handle_message(&make_req(op::INIT, 2, 0, &init_body.into_inner()))
            .unwrap();
        let (err, unique, payload) = parse_reply(&rep);
        assert_eq!((err, unique), (0, 2));
        let negotiated = u32::from_le_bytes(payload[12..16].try_into().unwrap());
        assert_eq!(negotiated & (1 << 6), 0, "FUSE_DONT_MASK must not be negotiated");
        assert_ne!(negotiated & init_flags::ATOMIC_O_TRUNC, 0);

        // 2. Reject path traversal names
        let bad = fuse
            .handle_message(&make_req(op::LOOKUP, 4, FUSE_ROOT_ID, b"../escape\0"))
            .unwrap();
        assert_eq!(parse_reply(&bad).0, -libc::EINVAL);

        // 3. CREATE file, WRITE, READ, GETATTR
        let mut create_body = Writer::with_capacity(32);
        create_body.u32(guest_o::RDWR | guest_o::CREAT | 0o2000); // include O_APPEND to verify strip
        create_body.u32(libc::S_IFREG as u32 | 0o644);
        create_body.u32(0o022);
        create_body.u32(0);
        create_body.bytes(b"hello.txt\0");
        let rep = fuse
            .handle_message(&make_req(
                op::CREATE,
                6,
                FUSE_ROOT_ID,
                &create_body.into_inner(),
            ))
            .unwrap();
        let (err, _, payload) = parse_reply(&rep);
        assert_eq!(err, 0);
        let nodeid = u64::from_le_bytes(payload[0..8].try_into().unwrap());
        let fh = u64::from_le_bytes(payload[128..136].try_into().unwrap());
        assert!(nodeid >= 2 && fh >= 1);

        // Write at offset 0 then overwrite at offset 0 (would fail if O_APPEND wasn't stripped!)
        for content in [b"abcdef".as_slice(), b"XY".as_slice()] {
            let mut wr = Writer::with_capacity(48);
            wr.u64(fh);
            wr.u64(0);
            wr.u32(content.len() as u32);
            wr.u32(0);
            wr.u64(0);
            wr.u32(0);
            wr.u32(0);
            wr.bytes(content);
            let rep = fuse
                .handle_message(&make_req(op::WRITE, 8, nodeid, &wr.into_inner()))
                .unwrap();
            let (err, _, p) = parse_reply(&rep);
            assert_eq!(err, 0);
            assert_eq!(u32::from_le_bytes(p[0..4].try_into().unwrap()) as usize, content.len());
        }
        assert_eq!(fs::read(tmp.join("hello.txt")).unwrap(), b"XYcdef");

        // 4. Unlink while still open, then READ and GETATTR via nodeid must still work!
        let rep = fuse
            .handle_message(&make_req(op::UNLINK, 10, FUSE_ROOT_ID, b"hello.txt\0"))
            .unwrap();
        assert_eq!(parse_reply(&rep).0, 0);
        assert!(!tmp.join("hello.txt").exists());

        let mut rd = Writer::with_capacity(40);
        rd.u64(fh);
        rd.u64(0);
        rd.u32(16);
        rd.zeros(20);
        let rep = fuse
            .handle_message(&make_req(op::READ, 12, nodeid, &rd.into_inner()))
            .unwrap();
        let (err, _, data) = parse_reply(&rep);
        assert_eq!(err, 0);
        assert_eq!(data, b"XYcdef");

        let rep = fuse
            .handle_message(&make_req(op::GETATTR, 14, nodeid, &[0u8; 16]))
            .unwrap();
        let (err, _, attr) = parse_reply(&rep);
        assert_eq!(err, 0);
        assert_eq!(u64::from_le_bytes(attr[24..32].try_into().unwrap()), 6); // size

        // Release handle
        let mut rel = Writer::with_capacity(24);
        rel.u64(fh);
        rel.zeros(16);
        let rep = fuse
            .handle_message(&make_req(op::RELEASE, 16, nodeid, &rel.into_inner()))
            .unwrap();
        assert_eq!(parse_reply(&rep).0, 0);

        // 5. MKDIR + SYMLINK + READLINK + RENAME
        let mut mk = Writer::with_capacity(16);
        mk.u32(0o755);
        mk.u32(0o022);
        mk.bytes(b"sub\0");
        assert_eq!(
            parse_reply(
                &fuse
                    .handle_message(&make_req(op::MKDIR, 18, FUSE_ROOT_ID, &mk.into_inner()))
                    .unwrap()
            )
            .0,
            0
        );
        let rep = fuse
            .handle_message(&make_req(
                op::SYMLINK,
                20,
                FUSE_ROOT_ID,
                b"link\0target-val\0",
            ))
            .unwrap();
        let (err, _, p) = parse_reply(&rep);
        assert_eq!(err, 0);
        let link_id = u64::from_le_bytes(p[0..8].try_into().unwrap());
        let rep = fuse
            .handle_message(&make_req(op::READLINK, 22, link_id, &[]))
            .unwrap();
        assert_eq!(parse_reply(&rep).2, b"target-val");

        let mut rn = Writer::with_capacity(32);
        rn.u64(FUSE_ROOT_ID);
        rn.bytes(b"sub\0sub2\0");
        assert_eq!(
            parse_reply(
                &fuse
                    .handle_message(&make_req(op::RENAME, 24, FUSE_ROOT_ID, &rn.into_inner()))
                    .unwrap()
            )
            .0,
            0
        );
        assert!(tmp.join("sub2").is_dir());

        // 6. OPENDIR + READDIR
        let rep = fuse
            .handle_message(&make_req(op::OPENDIR, 26, FUSE_ROOT_ID, &[0u8; 8]))
            .unwrap();
        let (err, _, p) = parse_reply(&rep);
        assert_eq!(err, 0);
        let dir_fh = u64::from_le_bytes(p[0..8].try_into().unwrap());
        let mut rdir = Writer::with_capacity(40);
        rdir.u64(dir_fh);
        rdir.u64(0);
        rdir.u32(4096);
        rdir.zeros(20);
        let rep = fuse
            .handle_message(&make_req(op::READDIR, 28, FUSE_ROOT_ID, &rdir.into_inner()))
            .unwrap();
        let (err, _, entries_buf) = parse_reply(&rep);
        assert_eq!(err, 0);
        assert!(entries_buf.windows(4).any(|w| w == b"sub2"));
        assert!(entries_buf.windows(4).any(|w| w == b"link"));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn guest_open_flags_strip_append_and_map_access_mode() {
        let f = translate_open_flags(guest_o::RDWR | guest_o::TRUNC | 0o2000, false);
        assert_eq!(f & libc::O_ACCMODE, libc::O_RDWR);
        assert_ne!(f & libc::O_TRUNC, 0);
        assert_eq!(f & libc::O_APPEND, 0);
        assert_ne!(f & libc::O_CLOEXEC, 0);
    }
}
