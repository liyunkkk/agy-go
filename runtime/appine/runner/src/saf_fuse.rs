//! Host-side Linux FUSE 7.x filesystem daemon proxying Android Storage Access Framework (SAF)
//! `DocumentsProvider` trees over a token-authenticated loopback TCP binary RPC bridge.
//!
//! Zero-copy reads: `O_RDONLY` handles stream directly from Kotlin's `ContentResolver`
//! (`FileChannel.read(buf, offset)` for seekable local providers, `InputStream` fallback for cloud
//! providers). Writable handles stage edits in an unlinked temporary file and flush back to SAF on
//! `FLUSH` / `FSYNC` / `RELEASE` so full POSIX random-access writes (`git`, `sed -i`, editors)
//! work seamlessly without copying whole directories.

use std::collections::HashMap;
use std::ffi::CString;
use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use appine_kernel::Machine;
use appine_kernel::errno::Errno;

use crate::host_fuse::DEFAULT_MAX_READ;

const DEFAULT_MAX_WRITE: u32 = 128 * 1024;
const DEFAULT_MAX_PAGES: u16 = 32;
const READ_BUF_LEN: usize = 256 * 1024;
const STREAM_CHUNK_LEN: usize = 128 * 1024;

const FUSE_KERNEL_VERSION: u32 = 7;
const FUSE_KERNEL_MINOR_VERSION: u32 = 31;
const FUSE_ROOT_ID: u64 = 1;
const IN_HEADER_LEN: usize = 40;
const OUT_HEADER_LEN: usize = 16;

const RPC_MAGIC: &[u8; 4] = b"AGSF";
const RPC_VERSION: u8 = 1;
const MAX_RPC_FRAME: usize = 4 * 1024 * 1024;

mod rpc_op {
    pub const STAT: u8 = 1;
    pub const READDIR: u8 = 2;
    pub const READ: u8 = 3;
    pub const CREATE_FILE: u8 = 4;
    pub const MKDIR: u8 = 5;
    pub const UNLINK: u8 = 6;
    pub const RENAME: u8 = 7;
    pub const TRUNCATE: u8 = 8;
    pub const UPLOAD_BEGIN: u8 = 9;
    pub const UPLOAD_CHUNK: u8 = 10;
    pub const UPLOAD_FINISH: u8 = 11;
    pub const STATFS: u8 = 12;
}

mod op {
    pub const LOOKUP: u32 = 1;
    pub const FORGET: u32 = 2;
    pub const GETATTR: u32 = 3;
    pub const SETATTR: u32 = 4;
    pub const MKDIR: u32 = 9;
    pub const UNLINK: u32 = 10;
    pub const RMDIR: u32 = 11;
    pub const RENAME: u32 = 12;
    pub const OPEN: u32 = 14;
    pub const READ: u32 = 15;
    pub const WRITE: u32 = 16;
    pub const STATFS: u32 = 17;
    pub const RELEASE: u32 = 18;
    pub const FSYNC: u32 = 20;
    pub const FLUSH: u32 = 25;
    pub const INIT: u32 = 26;
    pub const OPENDIR: u32 = 27;
    pub const READDIR: u32 = 28;
    pub const RELEASEDIR: u32 = 29;
    pub const FSYNCDIR: u32 = 30;
    pub const ACCESS: u32 = 34;
    pub const CREATE: u32 = 35;
    pub const BATCH_FORGET: u32 = 42;
    pub const FALLOCATE: u32 = 43;
    pub const RENAME2: u32 = 45;
    pub const LSEEK: u32 = 46;
}

mod init_flags {
    pub const ATOMIC_O_TRUNC: u32 = 1 << 3;
    pub const BIG_WRITES: u32 = 1 << 5;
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
    pub const SIZE: u32 = 1 << 3;
    pub const FH: u32 = 1 << 6;
}

mod guest_o {
    pub const ACCMODE: u32 = 0o3;
    pub const WRONLY: u32 = 0o1;
    pub const RDWR: u32 = 0o2;
    pub const TRUNC: u32 = 0o1000;
}

const FUSE_GETATTR_FH: u32 = 1;
const RENAME_NOREPLACE: u32 = 1;

static STAGE_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Copy)]
struct SafStat {
    ino: u64,
    mode: u32,
    size: u64,
    mtime_ms: i64,
}

impl SafStat {
    fn is_dir(self) -> bool {
        (self.mode & (libc::S_IFMT as u32)) == (libc::S_IFDIR as u32)
    }

    fn d_type(self) -> u32 {
        if self.is_dir() {
            u32::from(libc::DT_DIR)
        } else {
            u32::from(libc::DT_REG)
        }
    }
}

struct DirEntrySnap {
    ino: u64,
    typ: u32,
    name: Vec<u8>,
}

struct SafNode {
    rel_path: String,
    nlookup: u64,
}

enum SafHandleKind {
    ReadOnly,
    StagedWrite {
        fd: OwnedFd,
        dirty: bool,
        base_stat: SafStat,
    },
    Dir {
        entries: Vec<DirEntrySnap>,
    },
}

struct SafOpenHandle {
    nodeid: u64,
    kind: SafHandleKind,
}

/// Persistent loopback TCP binary RPC client to Kotlin's `SafBridgeServer`.
struct SafRpcClient {
    addr: SocketAddr,
    token: String,
    stream: Option<TcpStream>,
}

impl SafRpcClient {
    fn new(addr: SocketAddr, token: String) -> Self {
        Self {
            addr,
            token,
            stream: None,
        }
    }

    fn connect(&mut self) -> Result<&mut TcpStream, i32> {
        if self.stream.is_none() {
            let mut s = TcpStream::connect_timeout(&self.addr, Duration::from_secs(5))
                .map_err(|_| libc::EIO)?;
            let _ = s.set_nodelay(true);
            let _ = s.set_read_timeout(Some(Duration::from_secs(60)));
            let _ = s.set_write_timeout(Some(Duration::from_secs(60)));

            let token_bytes = self.token.as_bytes();
            let mut hs = Vec::with_capacity(7 + token_bytes.len());
            hs.extend_from_slice(RPC_MAGIC);
            hs.push(RPC_VERSION);
            hs.extend_from_slice(&(token_bytes.len() as u16).to_le_bytes());
            hs.extend_from_slice(token_bytes);
            s.write_all(&hs).map_err(|_| libc::EIO)?;
            s.flush().map_err(|_| libc::EIO)?;

            let mut ack = [0u8; 1];
            s.read_exact(&mut ack).map_err(|_| libc::EIO)?;
            if ack[0] != 0 {
                return Err(libc::EACCES);
            }
            self.stream = Some(s);
        }
        Ok(self.stream.as_mut().unwrap())
    }

    fn call_once(&mut self, op: u8, payload: &[u8]) -> Result<Result<Vec<u8>, i32>, io::Error> {
        let s = match self.connect() {
            Ok(s) => s,
            Err(libc::EACCES) => return Ok(Err(libc::EACCES)),
            Err(_) => return Err(io::Error::new(io::ErrorKind::ConnectionReset, "connect failed")),
        };
        let mut hdr = [0u8; 5];
        hdr[0] = op;
        hdr[1..5].copy_from_slice(&(payload.len() as u32).to_le_bytes());
        s.write_all(&hdr)?;
        if !payload.is_empty() {
            s.write_all(payload)?;
        }
        s.flush()?;

        let mut resp_hdr = [0u8; 8];
        s.read_exact(&mut resp_hdr)?;
        let errno = i32::from_le_bytes(resp_hdr[0..4].try_into().unwrap());
        let resp_len = u32::from_le_bytes(resp_hdr[4..8].try_into().unwrap()) as usize;
        if resp_len > MAX_RPC_FRAME {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "frame too large"));
        }
        let mut resp = vec![0u8; resp_len];
        if resp_len > 0 {
            s.read_exact(&mut resp)?;
        }
        if errno != 0 {
            Ok(Err(errno))
        } else {
            Ok(Ok(resp))
        }
    }

    fn call(&mut self, op: u8, payload: &[u8], retryable: bool) -> Result<Vec<u8>, i32> {
        let attempts = if retryable { 2 } else { 1 };
        for attempt in 0..attempts {
            match self.call_once(op, payload) {
                Ok(res) => return res,
                Err(_) => {
                    self.stream = None;
                    if attempt + 1 >= attempts {
                        return Err(libc::EIO);
                    }
                }
            }
        }
        Err(libc::EIO)
    }

    fn stat(&mut self, rel_path: &str) -> Result<SafStat, i32> {
        let mut w = Writer::with_capacity(4 + rel_path.len());
        w.str(rel_path);
        let resp = self.call(rpc_op::STAT, &w.into_inner(), true)?;
        decode_stat(&mut Reader::new(&resp))
    }

    fn readdir(&mut self, rel_path: &str) -> Result<Vec<(String, SafStat)>, i32> {
        let mut w = Writer::with_capacity(4 + rel_path.len());
        w.str(rel_path);
        let resp = self.call(rpc_op::READDIR, &w.into_inner(), true)?;
        let mut r = Reader::new(&resp);
        let count = r.u32()? as usize;
        let mut out = Vec::with_capacity(count.min(1024));
        for _ in 0..count {
            let name = r.str()?;
            let st = decode_stat(&mut r)?;
            out.push((name, st));
        }
        Ok(out)
    }

    fn read(&mut self, rel_path: &str, offset: u64, size: u32) -> Result<Vec<u8>, i32> {
        let mut w = Writer::with_capacity(16 + rel_path.len());
        w.str(rel_path);
        w.u64(offset);
        w.u32(size);
        self.call(rpc_op::READ, &w.into_inner(), true)
    }

    fn create_file(&mut self, parent: &str, name: &str) -> Result<SafStat, i32> {
        let mut w = Writer::with_capacity(8 + parent.len() + name.len());
        w.str(parent);
        w.str(name);
        let resp = self.call(rpc_op::CREATE_FILE, &w.into_inner(), true)?;
        decode_stat(&mut Reader::new(&resp))
    }

    fn mkdir(&mut self, parent: &str, name: &str) -> Result<SafStat, i32> {
        let mut w = Writer::with_capacity(8 + parent.len() + name.len());
        w.str(parent);
        w.str(name);
        let resp = self.call(rpc_op::MKDIR, &w.into_inner(), false)?;
        decode_stat(&mut Reader::new(&resp))
    }

    fn unlink(&mut self, parent: &str, name: &str, is_rmdir: bool) -> Result<(), i32> {
        let mut w = Writer::with_capacity(9 + parent.len() + name.len());
        w.str(parent);
        w.str(name);
        w.u8(u8::from(is_rmdir));
        let _ = self.call(rpc_op::UNLINK, &w.into_inner(), false)?;
        Ok(())
    }

    fn rename(
        &mut self,
        old_parent: &str,
        old_name: &str,
        new_parent: &str,
        new_name: &str,
        no_replace: bool,
    ) -> Result<(), i32> {
        let mut w = Writer::with_capacity(
            17 + old_parent.len() + old_name.len() + new_parent.len() + new_name.len(),
        );
        w.str(old_parent);
        w.str(old_name);
        w.str(new_parent);
        w.str(new_name);
        w.u8(u8::from(no_replace));
        let _ = self.call(rpc_op::RENAME, &w.into_inner(), false)?;
        Ok(())
    }

    fn truncate(&mut self, rel_path: &str, new_size: u64) -> Result<SafStat, i32> {
        let mut w = Writer::with_capacity(12 + rel_path.len());
        w.str(rel_path);
        w.u64(new_size);
        let resp = self.call(rpc_op::TRUNCATE, &w.into_inner(), false)?;
        decode_stat(&mut Reader::new(&resp))
    }

    fn upload_begin(&mut self, rel_path: &str) -> Result<u64, i32> {
        let mut w = Writer::with_capacity(4 + rel_path.len());
        w.str(rel_path);
        let resp = self.call(rpc_op::UPLOAD_BEGIN, &w.into_inner(), true)?;
        Reader::new(&resp).u64()
    }

    fn upload_chunk(&mut self, upload_id: u64, data: &[u8]) -> Result<(), i32> {
        let mut w = Writer::with_capacity(8 + data.len());
        w.u64(upload_id);
        w.bytes(data);
        let _ = self.call(rpc_op::UPLOAD_CHUNK, &w.into_inner(), false)?;
        Ok(())
    }

    fn upload_finish(&mut self, upload_id: u64, commit: bool) -> Result<Option<SafStat>, i32> {
        let mut w = Writer::with_capacity(9);
        w.u64(upload_id);
        w.u8(u8::from(commit));
        let resp = self.call(rpc_op::UPLOAD_FINISH, &w.into_inner(), false)?;
        if commit {
            Ok(Some(decode_stat(&mut Reader::new(&resp))?))
        } else {
            Ok(None)
        }
    }

    fn statfs(&mut self) -> Result<(u64, u64, u64), i32> {
        let resp = self.call(rpc_op::STATFS, &[], true)?;
        let mut r = Reader::new(&resp);
        Ok((r.u64()?, r.u64()?, r.u64()?))
    }
}

/// Stateful Linux FUSE 7.x filesystem backed by Android SAF via [SafRpcClient].
pub struct SafFuse {
    rpc: SafRpcClient,
    nodes: HashMap<u64, SafNode>,
    by_path: HashMap<String, u64>,
    next_nodeid: u64,
    handles: HashMap<u64, SafOpenHandle>,
    next_fh: u64,
}

impl SafFuse {
    pub fn new(addr: SocketAddr, token: String) -> Self {
        let mut nodes = HashMap::new();
        nodes.insert(
            FUSE_ROOT_ID,
            SafNode {
                rel_path: String::new(),
                nlookup: u64::MAX / 2,
            },
        );
        let mut by_path = HashMap::new();
        by_path.insert(String::new(), FUSE_ROOT_ID);
        Self {
            rpc: SafRpcClient::new(addr, token),
            nodes,
            by_path,
            next_nodeid: 2,
            handles: HashMap::new(),
            next_fh: 1,
        }
    }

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
            op::MKDIR => self.op_mkdir(nodeid, body),
            op::UNLINK => self.op_unlink(nodeid, body, false),
            op::RMDIR => self.op_unlink(nodeid, body, true),
            op::RENAME => self.op_rename(nodeid, body, false),
            op::RENAME2 => self.op_rename(nodeid, body, true),
            op::OPEN => self.op_open(nodeid, body),
            op::CREATE => self.op_create(nodeid, body),
            op::READ => self.op_read(body),
            op::WRITE => self.op_write(body),
            op::STATFS => self.op_statfs(),
            op::FLUSH => self.op_flush(body),
            op::FSYNC | op::FSYNCDIR => self.op_fsync(body),
            op::RELEASE | op::RELEASEDIR => self.op_release(body),
            op::OPENDIR => self.op_opendir(nodeid),
            op::READDIR => self.op_readdir(body),
            op::ACCESS => self.op_access(nodeid, body),
            op::FALLOCATE => self.op_fallocate(body),
            op::LSEEK => self.op_lseek(body),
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
        w.u16(16);
        w.u16(12);
        w.u32(DEFAULT_MAX_WRITE);
        w.u32(1);
        w.u16(DEFAULT_MAX_PAGES);
        w.u16(0);
        w.u32(0);
        w.zeros(28);
        Ok(w.into_inner())
    }

    fn op_lookup(&mut self, parent: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let name = read_utf8_name(body)?;
        let child_rel = self.child_rel_path(parent, name)?;
        let st = self.rpc.stat(&child_rel)?;
        let nodeid = self.register_node(child_rel);
        Ok(encode_entry_out(nodeid, st))
    }

    fn op_getattr(&mut self, nodeid: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let getattr_flags = r.u32()?;
        let _dummy = r.u32()?;
        let fh = r.u64()?;
        if getattr_flags & FUSE_GETATTR_FH != 0
            && let Some(st) = self.staged_handle_stat(fh)?
        {
            return Ok(encode_attr_out(st));
        }
        // If any open staged-write handle exists for this nodeid, reflect its latest staged size.
        if let Some(st) = self.any_staged_stat_for_node(nodeid)? {
            return Ok(encode_attr_out(st));
        }
        let rel = self.node_rel_path(nodeid)?.to_owned();
        let st = self.rpc.stat(&rel)?;
        Ok(encode_attr_out(st))
    }

    fn op_setattr(&mut self, nodeid: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let valid = r.u32()?;
        let _padding = r.u32()?;
        let fh = r.u64()?;
        let size = r.u64()?;

        if valid & fattr::SIZE != 0 {
            if valid & fattr::FH != 0
                && let Some(handle) = self.handles.get_mut(&fh)
                && let SafHandleKind::StagedWrite { fd, dirty, .. } = &mut handle.kind
            {
                let rc = unsafe { libc::ftruncate(fd.as_raw_fd(), size as libc::off_t) };
                if rc != 0 {
                    return Err(last_errno());
                }
                *dirty = true;
                if let Some(st) = self.staged_handle_stat(fh)? {
                    return Ok(encode_attr_out(st));
                }
            }
            // If another staged handle is open on this node, truncate it too.
            let mut updated_open = false;
            for handle in self.handles.values_mut() {
                if handle.nodeid == nodeid
                    && let SafHandleKind::StagedWrite { fd, dirty, .. } = &mut handle.kind
                {
                    let rc = unsafe { libc::ftruncate(fd.as_raw_fd(), size as libc::off_t) };
                    if rc != 0 {
                        return Err(last_errno());
                    }
                    *dirty = true;
                    updated_open = true;
                }
            }
            if updated_open && let Some(st) = self.any_staged_stat_for_node(nodeid)? {
                return Ok(encode_attr_out(st));
            }
            let rel = self.node_rel_path(nodeid)?.to_owned();
            let st = self.rpc.truncate(&rel, size)?;
            return Ok(encode_attr_out(st));
        }

        // MODE / UID / GID / ATIME / MTIME are graceful no-ops on SAF.
        if valid & fattr::FH != 0
            && let Some(st) = self.staged_handle_stat(fh)?
        {
            return Ok(encode_attr_out(st));
        }
        let rel = self.node_rel_path(nodeid)?.to_owned();
        let st = self.rpc.stat(&rel)?;
        Ok(encode_attr_out(st))
    }

    fn op_mkdir(&mut self, parent: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let _mode = r.u32()?;
        let _umask = r.u32()?;
        let name = read_utf8_name(r.rest())?;
        let parent_rel = self.node_rel_path(parent)?.to_owned();
        let st = self.rpc.mkdir(&parent_rel, name)?;
        let child_rel = join_rel(&parent_rel, name);
        let nodeid = self.register_node(child_rel);
        Ok(encode_entry_out(nodeid, st))
    }

    fn op_unlink(&mut self, parent: u64, body: &[u8], is_rmdir: bool) -> Result<Vec<u8>, i32> {
        let name = read_utf8_name(body)?;
        let parent_rel = self.node_rel_path(parent)?.to_owned();
        self.rpc.unlink(&parent_rel, name, is_rmdir)?;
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
        let no_replace = (flags & RENAME_NOREPLACE) != 0;
        if flags & !RENAME_NOREPLACE != 0 {
            return Err(libc::EINVAL);
        }
        let (old_name_b, new_name_b) = read_two_cstrs(r.rest())?;
        let old_name = validate_utf8_name(old_name_b)?;
        let new_name = validate_utf8_name(new_name_b)?;
        let old_parent_rel = self.node_rel_path(old_parent)?.to_owned();
        let new_parent_rel = self.node_rel_path(new_parent)?.to_owned();
        self.rpc
            .rename(&old_parent_rel, old_name, &new_parent_rel, new_name, no_replace)?;
        let old_rel = join_rel(&old_parent_rel, old_name);
        let new_rel = join_rel(&new_parent_rel, new_name);
        self.update_renamed_paths(&old_rel, &new_rel);
        Ok(Vec::new())
    }

    fn op_open(&mut self, nodeid: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let flags = r.u32()?;
        let _open_flags = r.u32()?;
        let rel = self.node_rel_path(nodeid)?.to_owned();
        let st = self.rpc.stat(&rel)?;
        if st.is_dir() {
            return Err(libc::EISDIR);
        }

        let acc = flags & guest_o::ACCMODE;
        let want_write = acc == guest_o::WRONLY || acc == guest_o::RDWR;
        let want_trunc = (flags & guest_o::TRUNC) != 0;

        if !want_write && !want_trunc {
            let fh = self.alloc_handle(nodeid, SafHandleKind::ReadOnly);
            return Ok(encode_open_out(fh, 0));
        }

        // Writable open: stage in an unlinked temp file; preload existing bytes unless O_TRUNC.
        let fd = create_unlinked_stage_file()?;
        if !want_trunc && st.size > 0 {
            self.populate_stage_from_saf(&rel, fd.as_raw_fd(), st.size)?;
        }
        let fh = self.alloc_handle(
            nodeid,
            SafHandleKind::StagedWrite {
                fd,
                dirty: want_trunc,
                base_stat: st,
            },
        );
        Ok(encode_open_out(fh, 0))
    }

    fn op_create(&mut self, parent: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let _flags = r.u32()?;
        let _mode = r.u32()?;
        let _umask = r.u32()?;
        let _open_flags = r.u32()?;
        let name = read_utf8_name(r.rest())?;
        let parent_rel = self.node_rel_path(parent)?.to_owned();
        let st = self.rpc.create_file(&parent_rel, name)?;
        let child_rel = join_rel(&parent_rel, name);
        let nodeid = self.register_node(child_rel);
        let fd = create_unlinked_stage_file()?;
        let fh = self.alloc_handle(
            nodeid,
            SafHandleKind::StagedWrite {
                fd,
                dirty: false,
                base_stat: st,
            },
        );
        let mut out = encode_entry_out(nodeid, st);
        out.extend_from_slice(&encode_open_out(fh, 0));
        Ok(out)
    }

    fn op_read(&mut self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let offset = r.u64()?;
        let size = (r.u32()? as usize).min(DEFAULT_MAX_READ as usize);
        let handle = self.handles.get(&fh).ok_or(libc::EBADF)?;
        match &handle.kind {
            SafHandleKind::StagedWrite { fd, .. } => pread_all(fd.as_raw_fd(), offset, size),
            SafHandleKind::ReadOnly => {
                let nodeid = handle.nodeid;
                let rel = self.node_rel_path(nodeid)?.to_owned();
                self.rpc.read(&rel, offset, size as u32)
            }
            SafHandleKind::Dir { .. } => Err(libc::EISDIR),
        }
    }

    fn op_write(&mut self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let offset = r.u64()?;
        let size = r.u32()? as usize;
        let _write_flags = r.u32()?;
        let _lock_owner = r.u64()?;
        let _flags = r.u32()?;
        let _padding = r.u32()?;
        let data = r.rest().get(..size).ok_or(libc::EINVAL)?;

        let handle = self.handles.get_mut(&fh).ok_or(libc::EBADF)?;
        let SafHandleKind::StagedWrite { fd, dirty, .. } = &mut handle.kind else {
            return Err(libc::EBADF);
        };
        let written = pwrite_all(fd.as_raw_fd(), offset, data)?;
        *dirty = true;
        let mut w = Writer::with_capacity(8);
        w.u32(written as u32);
        w.u32(0);
        Ok(w.into_inner())
    }

    fn op_flush(&mut self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let fh = Reader::new(body).u64()?;
        self.flush_staged_handle(fh)?;
        Ok(Vec::new())
    }

    fn op_fsync(&mut self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let fh = Reader::new(body).u64()?;
        self.flush_staged_handle(fh)?;
        Ok(Vec::new())
    }

    fn op_release(&mut self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let fh = Reader::new(body).u64()?;
        let flush_res = self.flush_staged_handle(fh);
        if let Some(handle) = self.handles.remove(&fh) {
            let nodeid = handle.nodeid;
            drop(handle);
            self.maybe_prune_node(nodeid);
        }
        flush_res?;
        Ok(Vec::new())
    }

    fn op_opendir(&mut self, nodeid: u64) -> Result<Vec<u8>, i32> {
        let rel = self.node_rel_path(nodeid)?.to_owned();
        let entries = self.fetch_dir_entries(&rel)?;
        let fh = self.alloc_handle(nodeid, SafHandleKind::Dir { entries });
        Ok(encode_open_out(fh, 0))
    }

    fn op_readdir(&mut self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let offset = r.u64()? as usize;
        let size = r.u32()? as usize;
        let nodeid = self.handles.get(&fh).ok_or(libc::EBADF)?.nodeid;
        if offset == 0 {
            let rel = self.node_rel_path(nodeid)?.to_owned();
            let fresh = self.fetch_dir_entries(&rel)?;
            let handle = self.handles.get_mut(&fh).ok_or(libc::EBADF)?;
            let SafHandleKind::Dir { entries } = &mut handle.kind else {
                return Err(libc::ENOTDIR);
            };
            *entries = fresh;
        }
        let handle = self.handles.get(&fh).ok_or(libc::EBADF)?;
        let SafHandleKind::Dir { entries } = &handle.kind else {
            return Err(libc::ENOTDIR);
        };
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

    fn op_access(&mut self, nodeid: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mask = Reader::new(body).u32()?;
        let rel = self.node_rel_path(nodeid)?.to_owned();
        let st = self.rpc.stat(&rel)?;
        if mask & (libc::X_OK as u32) != 0 && !st.is_dir() && (st.mode & 0o111) == 0 {
            return Err(libc::EACCES);
        }
        if mask & (libc::W_OK as u32) != 0 && (st.mode & 0o222) == 0 {
            return Err(libc::EACCES);
        }
        Ok(Vec::new())
    }

    fn op_fallocate(&mut self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let offset = r.u64()?;
        let len = r.u64()?;
        let mode = r.u32()?;
        let handle = self.handles.get_mut(&fh).ok_or(libc::EBADF)?;
        let SafHandleKind::StagedWrite { fd, dirty, .. } = &mut handle.kind else {
            return Err(libc::EBADF);
        };
        let rc = unsafe {
            libc::fallocate(
                fd.as_raw_fd(),
                mode as libc::c_int,
                offset as libc::off_t,
                len as libc::off_t,
            )
        };
        if rc != 0 {
            return Err(last_errno());
        }
        *dirty = true;
        Ok(Vec::new())
    }

    fn op_lseek(&self, body: &[u8]) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(body);
        let fh = r.u64()?;
        let offset = r.u64()? as i64;
        let whence = r.u32()? as libc::c_int;
        let handle = self.handles.get(&fh).ok_or(libc::EBADF)?;
        let SafHandleKind::StagedWrite { fd, .. } = &handle.kind else {
            return Err(libc::ENOSYS);
        };
        let pos = unsafe { libc::lseek(fd.as_raw_fd(), offset as libc::off_t, whence) };
        if pos < 0 {
            return Err(last_errno());
        }
        Ok((pos as u64).to_le_bytes().to_vec())
    }

    fn op_statfs(&mut self) -> Result<Vec<u8>, i32> {
        let (blocks, bfree, bavail) = self
            .rpc
            .statfs()
            .unwrap_or((16 * 1024 * 1024, 4 * 1024 * 1024, 4 * 1024 * 1024));
        let mut w = Writer::with_capacity(80);
        w.u64(blocks);
        w.u64(bfree);
        w.u64(bavail);
        w.u64(1_000_000); // files
        w.u64(900_000); // ffree
        w.u32(4096); // bsize
        w.u32(255); // namelen
        w.u32(4096); // frsize
        w.u32(0);
        w.zeros(24);
        Ok(w.into_inner())
    }

    // ── Staging & node table helpers ─────────────────────────────────────────────────

    fn populate_stage_from_saf(
        &mut self,
        rel_path: &str,
        stage_fd: RawFd,
        expected_size: u64,
    ) -> Result<(), i32> {
        let mut offset = 0u64;
        while offset < expected_size {
            let to_read = (expected_size - offset).min(STREAM_CHUNK_LEN as u64) as u32;
            let chunk = self.rpc.read(rel_path, offset, to_read)?;
            if chunk.is_empty() {
                break;
            }
            pwrite_all(stage_fd, offset, &chunk)?;
            offset += chunk.len() as u64;
        }
        Ok(())
    }

    fn flush_staged_handle(&mut self, fh: u64) -> Result<(), i32> {
        let (nodeid, raw_fd) = match self.handles.get(&fh) {
            Some(h) => match &h.kind {
                SafHandleKind::StagedWrite {
                    fd, dirty: true, ..
                } => (h.nodeid, fd.as_raw_fd()),
                _ => return Ok(()),
            },
            None => return Ok(()),
        };
        let rel = self.node_rel_path(nodeid)?.to_owned();
        let st_local = fstat_fd(raw_fd)?;
        let total_size = st_local.st_size.max(0) as u64;

        let upload_id = self.rpc.upload_begin(&rel)?;
        let mut offset = 0u64;
        while offset < total_size {
            let to_read = (total_size - offset).min(STREAM_CHUNK_LEN as u64) as usize;
            let chunk = match pread_all(raw_fd, offset, to_read) {
                Ok(c) => c,
                Err(e) => {
                    let _ = self.rpc.upload_finish(upload_id, false);
                    return Err(e);
                }
            };
            if chunk.is_empty() {
                break;
            }
            if let Err(e) = self.rpc.upload_chunk(upload_id, &chunk) {
                let _ = self.rpc.upload_finish(upload_id, false);
                return Err(e);
            }
            offset += chunk.len() as u64;
        }
        let updated_stat = self.rpc.upload_finish(upload_id, true)?;
        if let Some(handle) = self.handles.get_mut(&fh)
            && let SafHandleKind::StagedWrite {
                dirty, base_stat, ..
            } = &mut handle.kind
        {
            *dirty = false;
            if let Some(st) = updated_stat {
                *base_stat = st;
            }
        }
        Ok(())
    }

    fn fetch_dir_entries(&mut self, rel: &str) -> Result<Vec<DirEntrySnap>, i32> {
        let self_st = self.rpc.stat(rel)?;
        let children = self.rpc.readdir(rel)?;
        let mut out = Vec::with_capacity(children.len() + 2);
        out.push(DirEntrySnap {
            ino: self_st.ino,
            typ: u32::from(libc::DT_DIR),
            name: b".".to_vec(),
        });
        out.push(DirEntrySnap {
            ino: FUSE_ROOT_ID,
            typ: u32::from(libc::DT_DIR),
            name: b"..".to_vec(),
        });
        for (name, st) in children {
            out.push(DirEntrySnap {
                ino: st.ino,
                typ: st.d_type(),
                name: name.into_bytes(),
            });
        }
        Ok(out)
    }

    fn staged_handle_stat(&self, fh: u64) -> Result<Option<SafStat>, i32> {
        let Some(h) = self.handles.get(&fh) else {
            return Ok(None);
        };
        let SafHandleKind::StagedWrite { fd, base_stat, .. } = &h.kind else {
            return Ok(None);
        };
        let local = fstat_fd(fd.as_raw_fd())?;
        Ok(Some(SafStat {
            ino: base_stat.ino,
            mode: base_stat.mode,
            size: local.st_size.max(0) as u64,
            mtime_ms: (local.st_mtime as i64) * 1000 + (local.st_mtime_nsec as i64) / 1_000_000,
        }))
    }

    fn any_staged_stat_for_node(&self, nodeid: u64) -> Result<Option<SafStat>, i32> {
        for (&fh, h) in &self.handles {
            if h.nodeid == nodeid && matches!(h.kind, SafHandleKind::StagedWrite { .. }) {
                return self.staged_handle_stat(fh);
            }
        }
        Ok(None)
    }

    fn node_rel_path(&self, nodeid: u64) -> Result<&str, i32> {
        self.nodes
            .get(&nodeid)
            .map(|n| n.rel_path.as_str())
            .ok_or(libc::ENOENT)
    }

    fn child_rel_path(&self, parent: u64, name: &str) -> Result<String, i32> {
        let base = self.node_rel_path(parent)?;
        Ok(join_rel(base, name))
    }

    fn register_node(&mut self, rel_path: String) -> u64 {
        if let Some(&existing) = self.by_path.get(&rel_path)
            && existing != FUSE_ROOT_ID
            && let Some(entry) = self.nodes.get_mut(&existing)
        {
            entry.nlookup = entry.nlookup.saturating_add(1);
            return existing;
        }
        let id = self.next_nodeid;
        self.next_nodeid += 1;
        self.by_path.insert(rel_path.clone(), id);
        self.nodes.insert(
            id,
            SafNode {
                rel_path,
                nlookup: 1,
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
        if can_drop && let Some(entry) = self.nodes.remove(&nodeid) {
            if self.by_path.get(&entry.rel_path) == Some(&nodeid) {
                self.by_path.remove(&entry.rel_path);
            }
        }
    }

    fn update_renamed_paths(&mut self, old_rel: &str, new_rel: &str) {
        let prefix = format!("{old_rel}/");
        let mut remapped: Vec<(u64, String, String)> = Vec::new();
        for (&id, node) in &mut self.nodes {
            if id == FUSE_ROOT_ID {
                continue;
            }
            if node.rel_path == old_rel {
                let prev = std::mem::replace(&mut node.rel_path, new_rel.to_owned());
                remapped.push((id, prev, node.rel_path.clone()));
            } else if let Some(rest) = node.rel_path.strip_prefix(&prefix) {
                let next = format!("{new_rel}/{rest}");
                let prev = std::mem::replace(&mut node.rel_path, next);
                remapped.push((id, prev, node.rel_path.clone()));
            }
        }
        for (id, prev, next) in remapped {
            if self.by_path.get(&prev) == Some(&id) {
                self.by_path.remove(&prev);
            }
            self.by_path.insert(next, id);
        }
    }

    fn alloc_handle(&mut self, nodeid: u64, kind: SafHandleKind) -> u64 {
        let fh = self.next_fh;
        self.next_fh += 1;
        self.handles.insert(fh, SafOpenHandle { nodeid, kind });
        fh
    }
}

fn create_unlinked_stage_file() -> Result<OwnedFd, i32> {
    let dir = std::env::temp_dir();
    let pid = std::process::id();
    for _ in 0..32 {
        let seq = STAGE_SEQ.fetch_add(1, Ordering::Relaxed);
        let path = dir.join(format!(".agy-saf-stage-{pid}-{seq}.tmp"));
        let Ok(cpath) = CString::new(path.as_os_str().as_bytes()) else {
            return Err(libc::EINVAL);
        };
        let raw_fd = unsafe {
            libc::open(
                cpath.as_ptr(),
                libc::O_RDWR | libc::O_CREAT | libc::O_EXCL | libc::O_CLOEXEC,
                0o600 as libc::c_uint,
            )
        };
        if raw_fd >= 0 {
            unsafe { libc::unlink(cpath.as_ptr()) };
            return Ok(unsafe { OwnedFd::from_raw_fd(raw_fd) });
        }
        let err = last_errno();
        if err != libc::EEXIST {
            return Err(err);
        }
    }
    Err(libc::EIO)
}

fn fstat_fd(fd: RawFd) -> Result<libc::stat, i32> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(fd, &mut st) } != 0 {
        return Err(last_errno());
    }
    Ok(st)
}

fn pread_all(fd: RawFd, offset: u64, size: usize) -> Result<Vec<u8>, i32> {
    let mut buf = vec![0u8; size];
    let mut total = 0usize;
    while total < size {
        let n = unsafe {
            libc::pread(
                fd,
                buf[total..].as_mut_ptr().cast(),
                size - total,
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

fn pwrite_all(fd: RawFd, offset: u64, data: &[u8]) -> Result<usize, i32> {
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
    Ok(written)
}

fn join_rel(base: &str, name: &str) -> String {
    if base.is_empty() {
        name.to_owned()
    } else {
        format!("{base}/{name}")
    }
}

fn validate_utf8_name(name: &[u8]) -> Result<&str, i32> {
    if name.is_empty()
        || name == b"."
        || name == b".."
        || name.contains(&b'/')
        || name.contains(&0)
    {
        return Err(libc::EINVAL);
    }
    std::str::from_utf8(name).map_err(|_| libc::EINVAL)
}

fn read_utf8_name(data: &[u8]) -> Result<&str, i32> {
    let end = data.iter().position(|&b| b == 0).unwrap_or(data.len());
    validate_utf8_name(&data[..end])
}

fn read_two_cstrs(data: &[u8]) -> Result<(&[u8], &[u8]), i32> {
    let first_end = data.iter().position(|&b| b == 0).ok_or(libc::EINVAL)?;
    let first = &data[..first_end];
    let rest = &data[first_end + 1..];
    let second_end = rest.iter().position(|&b| b == 0).unwrap_or(rest.len());
    Ok((first, &rest[..second_end]))
}

fn decode_stat(r: &mut Reader<'_>) -> Result<SafStat, i32> {
    let ino = r.u64()?;
    let mode = r.u32()?;
    let size = r.u64()?;
    let mtime_ms = r.u64()? as i64;
    Ok(SafStat {
        ino,
        mode,
        size,
        mtime_ms,
    })
}

fn encode_fuse_attr(w: &mut Writer, st: SafStat) {
    let sec = if st.mtime_ms > 0 {
        (st.mtime_ms / 1000) as u64
    } else {
        0
    };
    let nsec = if st.mtime_ms > 0 {
        ((st.mtime_ms % 1000) * 1_000_000) as u32
    } else {
        0
    };
    let blocks = st.size.div_ceil(512);
    w.u64(st.ino);
    w.u64(st.size);
    w.u64(blocks);
    w.u64(sec); // atime
    w.u64(sec); // mtime
    w.u64(sec); // ctime
    w.u32(nsec); // atimensec
    w.u32(nsec); // mtimensec
    w.u32(nsec); // ctimensec
    w.u32(st.mode);
    w.u32(if st.is_dir() { 2 } else { 1 }); // nlink
    w.u32(0); // uid (root inside guest)
    w.u32(0); // gid
    w.u32(0); // rdev
    w.u32(4096); // blksize
    w.u32(0); // flags
}

fn encode_entry_out(nodeid: u64, st: SafStat) -> Vec<u8> {
    let mut w = Writer::with_capacity(128);
    w.u64(nodeid);
    w.u64(0);
    w.u64(0); // entry_valid
    w.u64(0); // attr_valid
    w.u32(0);
    w.u32(0);
    encode_fuse_attr(&mut w, st);
    w.into_inner()
}

fn encode_attr_out(st: SafStat) -> Vec<u8> {
    let mut w = Writer::with_capacity(104);
    w.u64(0);
    w.u32(0);
    w.u32(0);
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

fn last_errno() -> i32 {
    io::Error::last_os_error()
        .raw_os_error()
        .unwrap_or(libc::EIO)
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

    fn str(&mut self) -> Result<String, i32> {
        let len = self.u32()? as usize;
        let bytes = self.take(len)?;
        std::str::from_utf8(bytes)
            .map(str::to_owned)
            .map_err(|_| libc::EINVAL)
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

    fn u8(&mut self, v: u8) {
        self.0.push(v);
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

    fn str(&mut self, s: &str) {
        let b = s.as_bytes();
        self.u32(b.len() as u32);
        self.bytes(b);
    }

    fn zeros(&mut self, n: usize) {
        self.0.resize(self.0.len() + n, 0);
    }

    fn into_inner(self) -> Vec<u8> {
        self.0
    }
}

#[cfg(test)]
pub(crate) mod test_support {
    use super::*;
    use std::fs;
    use std::net::TcpListener;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::AtomicBool;
    use std::thread;

    /// Real local-filesystem mock of Kotlin's `SafBridgeServer` speaking the exact `AGSF` v1
    /// binary protocol, used by both `saf_fuse` unit tests and `main.rs` AArch64 ELF E2E tests.
    pub(crate) struct MockSafBridge {
        pub addr: SocketAddr,
        pub token: String,
        stop: Arc<AtomicBool>,
        handle: Option<thread::JoinHandle<()>>,
    }

    impl MockSafBridge {
        pub fn start(root_dir: PathBuf, token: &str) -> Self {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let addr = listener.local_addr().unwrap();
            listener.set_nonblocking(true).unwrap();
            let stop = Arc::new(AtomicBool::new(false));
            let stop_bg = stop.clone();
            let tok = token.to_owned();
            let handle = thread::spawn(move || {
                while !stop_bg.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((mut stream, _)) => {
                            let _ = stream.set_nonblocking(false);
                            let root = root_dir.clone();
                            let expected = tok.clone();
                            thread::spawn(move || serve_mock_client(&mut stream, &root, &expected));
                        }
                        Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                            thread::sleep(Duration::from_millis(5));
                        }
                        Err(_) => break,
                    }
                }
            });
            Self {
                addr,
                token: token.to_owned(),
                stop,
                handle: Some(handle),
            }
        }
    }

    impl Drop for MockSafBridge {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::Relaxed);
            let _ = TcpStream::connect(self.addr);
            if let Some(h) = self.handle.take() {
                let _ = h.join();
            }
        }
    }

    fn serve_mock_client(stream: &mut TcpStream, root: &Path, expected_token: &str) {
        let mut hs = [0u8; 7];
        if stream.read_exact(&mut hs).is_err() {
            return;
        }
        let tok_len = u16::from_le_bytes(hs[5..7].try_into().unwrap()) as usize;
        let mut tok = vec![0u8; tok_len];
        if stream.read_exact(&mut tok).is_err() {
            return;
        }
        if &hs[0..4] != RPC_MAGIC || hs[4] != RPC_VERSION || tok != expected_token.as_bytes() {
            let _ = stream.write_all(&[1]);
            return;
        }
        if stream.write_all(&[0]).is_err() {
            return;
        }

        let mut uploads: HashMap<u64, (PathBuf, Vec<u8>)> = HashMap::new();
        let mut next_uid = 1u64;

        loop {
            let mut hdr = [0u8; 5];
            if stream.read_exact(&mut hdr).is_err() {
                break;
            }
            let op = hdr[0];
            let len = u32::from_le_bytes(hdr[1..5].try_into().unwrap()) as usize;
            let mut req = vec![0u8; len];
            if len > 0 && stream.read_exact(&mut req).is_err() {
                break;
            }
            let res = handle_mock_op(op, &req, root, &mut uploads, &mut next_uid);
            let (errno, body) = match res {
                Ok(b) => (0i32, b),
                Err(e) => (e, Vec::new()),
            };
            let mut out_hdr = [0u8; 8];
            out_hdr[0..4].copy_from_slice(&errno.to_le_bytes());
            out_hdr[4..8].copy_from_slice(&(body.len() as u32).to_le_bytes());
            if stream.write_all(&out_hdr).is_err() {
                break;
            }
            if !body.is_empty() && stream.write_all(&body).is_err() {
                break;
            }
            let _ = stream.flush();
        }
    }

    fn resolve_mock_path(root: &Path, rel: &str) -> Result<PathBuf, i32> {
        let clean = rel.trim_matches('/');
        if clean.is_empty() {
            return Ok(root.to_path_buf());
        }
        if clean.split('/').any(|s| s.is_empty() || s == "." || s == "..") {
            return Err(libc::EINVAL);
        }
        Ok(root.join(clean))
    }

    fn stat_mock(p: &Path, rel: &str) -> Result<Vec<u8>, i32> {
        let md = fs::metadata(p).map_err(|e| e.raw_os_error().unwrap_or(libc::ENOENT))?;
        let mode = if md.is_dir() {
            (libc::S_IFDIR as u32) | 0o755
        } else {
            (libc::S_IFREG as u32) | 0o644
        };
        let mut h = 0xcbf29ce484222325u64;
        for &b in rel.as_bytes() {
            h ^= u64::from(b);
            h = h.wrapping_mul(1099511628211);
        }
        let ino = if rel.is_empty() { 1 } else { (h & 0x7fff_ffff_ffff_ffff).max(2) };
        let mut w = Writer::with_capacity(28);
        w.u64(ino);
        w.u32(mode);
        w.u64(if md.is_dir() { 0 } else { md.len() });
        w.u64(1_700_000_000_000);
        Ok(w.into_inner())
    }

    fn handle_mock_op(
        op: u8,
        req: &[u8],
        root: &Path,
        uploads: &mut HashMap<u64, (PathBuf, Vec<u8>)>,
        next_uid: &mut u64,
    ) -> Result<Vec<u8>, i32> {
        let mut r = Reader::new(req);
        match op {
            rpc_op::STAT => {
                let rel = r.str()?;
                let p = resolve_mock_path(root, &rel)?;
                stat_mock(&p, &rel)
            }
            rpc_op::READDIR => {
                let rel = r.str()?;
                let p = resolve_mock_path(root, &rel)?;
                let rd = fs::read_dir(&p).map_err(|e| e.raw_os_error().unwrap_or(libc::EIO))?;
                let mut items = Vec::new();
                for ent in rd.flatten() {
                    let name = ent.file_name().to_string_lossy().into_owned();
                    let child_rel = join_rel(&rel, &name);
                    if let Ok(st_bytes) = stat_mock(&ent.path(), &child_rel) {
                        items.push((name, st_bytes));
                    }
                }
                let mut w = Writer::with_capacity(4 + items.len() * 48);
                w.u32(items.len() as u32);
                for (name, st_bytes) in items {
                    w.str(&name);
                    w.bytes(&st_bytes);
                }
                Ok(w.into_inner())
            }
            rpc_op::READ => {
                let rel = r.str()?;
                let offset = r.u64()? as usize;
                let size = r.u32()? as usize;
                let p = resolve_mock_path(root, &rel)?;
                let data = fs::read(&p).map_err(|e| e.raw_os_error().unwrap_or(libc::ENOENT))?;
                if offset >= data.len() {
                    return Ok(Vec::new());
                }
                let end = (offset + size).min(data.len());
                Ok(data[offset..end].to_vec())
            }
            rpc_op::CREATE_FILE => {
                let parent = r.str()?;
                let name = r.str()?;
                let rel = join_rel(&parent, &name);
                let p = resolve_mock_path(root, &rel)?;
                if !p.exists() {
                    fs::File::create(&p).map_err(|e| e.raw_os_error().unwrap_or(libc::EIO))?;
                }
                stat_mock(&p, &rel)
            }
            rpc_op::MKDIR => {
                let parent = r.str()?;
                let name = r.str()?;
                let rel = join_rel(&parent, &name);
                let p = resolve_mock_path(root, &rel)?;
                fs::create_dir(&p).map_err(|e| e.raw_os_error().unwrap_or(libc::EIO))?;
                stat_mock(&p, &rel)
            }
            rpc_op::UNLINK => {
                let parent = r.str()?;
                let name = r.str()?;
                let is_rmdir = r.take(1)?[0] != 0;
                let rel = join_rel(&parent, &name);
                let p = resolve_mock_path(root, &rel)?;
                if is_rmdir {
                    fs::remove_dir(&p).map_err(|e| e.raw_os_error().unwrap_or(libc::EIO))?;
                } else {
                    fs::remove_file(&p).map_err(|e| e.raw_os_error().unwrap_or(libc::EIO))?;
                }
                Ok(Vec::new())
            }
            rpc_op::RENAME => {
                let oparent = r.str()?;
                let oname = r.str()?;
                let nparent = r.str()?;
                let nname = r.str()?;
                let no_replace = r.take(1)?[0] != 0;
                let old_p = resolve_mock_path(root, &join_rel(&oparent, &oname))?;
                let new_p = resolve_mock_path(root, &join_rel(&nparent, &nname))?;
                if no_replace && new_p.exists() {
                    return Err(libc::EEXIST);
                }
                fs::rename(&old_p, &new_p).map_err(|e| e.raw_os_error().unwrap_or(libc::EIO))?;
                Ok(Vec::new())
            }
            rpc_op::TRUNCATE => {
                let rel = r.str()?;
                let new_size = r.u64()?;
                let p = resolve_mock_path(root, &rel)?;
                let f = fs::OpenOptions::new()
                    .write(true)
                    .open(&p)
                    .map_err(|e| e.raw_os_error().unwrap_or(libc::EIO))?;
                f.set_len(new_size)
                    .map_err(|e| e.raw_os_error().unwrap_or(libc::EIO))?;
                stat_mock(&p, &rel)
            }
            rpc_op::UPLOAD_BEGIN => {
                let rel = r.str()?;
                let p = resolve_mock_path(root, &rel)?;
                let id = *next_uid;
                *next_uid += 1;
                uploads.insert(id, (p, Vec::new()));
                Ok(id.to_le_bytes().to_vec())
            }
            rpc_op::UPLOAD_CHUNK => {
                let id = r.u64()?;
                let chunk = r.rest();
                let (_, buf) = uploads.get_mut(&id).ok_or(libc::EBADF)?;
                buf.extend_from_slice(chunk);
                Ok((chunk.len() as u32).to_le_bytes().to_vec())
            }
            rpc_op::UPLOAD_FINISH => {
                let id = r.u64()?;
                let commit = r.take(1)?[0] != 0;
                let (p, buf) = uploads.remove(&id).ok_or(libc::EBADF)?;
                if commit {
                    fs::write(&p, &buf).map_err(|e| e.raw_os_error().unwrap_or(libc::EIO))?;
                    let rel = p
                        .strip_prefix(root)
                        .unwrap_or(&p)
                        .to_string_lossy()
                        .into_owned();
                    stat_mock(&p, &rel)
                } else {
                    Ok(Vec::new())
                }
            }
            rpc_op::STATFS => {
                let mut w = Writer::with_capacity(24);
                w.u64(1024 * 1024);
                w.u64(512 * 1024);
                w.u64(512 * 1024);
                Ok(w.into_inner())
            }
            _ => Err(libc::ENOSYS),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use test_support::MockSafBridge;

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
    fn saf_fuse_crud_staged_write_rename_and_auth_rejection() {
        let tmp = std::env::temp_dir().join(format!(
            "agy-saf-fuse-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(tmp.join("surfboard")).unwrap();
        fs::write(tmp.join("surfboard/init.conf"), b"hello-saf").unwrap();

        let bridge = MockSafBridge::start(tmp.clone(), "secret-token-42");

        // Wrong token must fail with EACCES.
        let mut bad_fuse = SafFuse::new(bridge.addr, "wrong-token".into());
        let rep = bad_fuse
            .handle_message(&make_req(op::LOOKUP, 1, FUSE_ROOT_ID, b"surfboard\0"))
            .unwrap();
        assert_eq!(parse_reply(&rep).0, -libc::EACCES);

        // Correct token: lookup mount dir -> lookup file -> read -> staged overwrite -> flush -> rename.
        let mut fuse = SafFuse::new(bridge.addr, bridge.token.clone());
        let rep = fuse
            .handle_message(&make_req(op::LOOKUP, 2, FUSE_ROOT_ID, b"surfboard\0"))
            .unwrap();
        let (err, _, p) = parse_reply(&rep);
        assert_eq!(err, 0);
        let mount_id = u64::from_le_bytes(p[0..8].try_into().unwrap());

        let rep = fuse
            .handle_message(&make_req(op::LOOKUP, 3, mount_id, b"init.conf\0"))
            .unwrap();
        let (err, _, p) = parse_reply(&rep);
        assert_eq!(err, 0);
        let file_id = u64::from_le_bytes(p[0..8].try_into().unwrap());

        // Read-only open + read (zero-copy RPC read).
        let mut open_ro = Writer::with_capacity(8);
        open_ro.u32(0); // O_RDONLY
        open_ro.u32(0);
        let rep = fuse
            .handle_message(&make_req(op::OPEN, 4, file_id, &open_ro.into_inner()))
            .unwrap();
        let (err, _, p) = parse_reply(&rep);
        assert_eq!(err, 0);
        let ro_fh = u64::from_le_bytes(p[0..8].try_into().unwrap());

        let mut rd = Writer::with_capacity(40);
        rd.u64(ro_fh);
        rd.u64(0);
        rd.u32(64);
        rd.zeros(20);
        let rep = fuse
            .handle_message(&make_req(op::READ, 5, file_id, &rd.into_inner()))
            .unwrap();
        assert_eq!(parse_reply(&rep).2, b"hello-saf");

        // Open O_RDWR (no O_TRUNC): overwrite first 5 bytes -> "HELLO-saf", then FLUSH.
        let mut open_rw = Writer::with_capacity(8);
        open_rw.u32(guest_o::RDWR);
        open_rw.u32(0);
        let rep = fuse
            .handle_message(&make_req(op::OPEN, 6, file_id, &open_rw.into_inner()))
            .unwrap();
        let (err, _, p) = parse_reply(&rep);
        assert_eq!(err, 0);
        let rw_fh = u64::from_le_bytes(p[0..8].try_into().unwrap());

        let mut wr = Writer::with_capacity(48);
        wr.u64(rw_fh);
        wr.u64(0);
        wr.u32(5);
        wr.u32(0);
        wr.u64(0);
        wr.u32(0);
        wr.u32(0);
        wr.bytes(b"HELLO");
        let rep = fuse
            .handle_message(&make_req(op::WRITE, 7, file_id, &wr.into_inner()))
            .unwrap();
        assert_eq!(parse_reply(&rep).0, 0);

        let mut rel = Writer::with_capacity(24);
        rel.u64(rw_fh);
        rel.zeros(16);
        let rep = fuse
            .handle_message(&make_req(op::RELEASE, 8, file_id, &rel.into_inner()))
            .unwrap();
        assert_eq!(parse_reply(&rep).0, 0);
        assert_eq!(
            fs::read(tmp.join("surfboard/init.conf")).unwrap(),
            b"HELLO-saf"
        );

        // MKDIR + RENAME + READDIR
        let mut mk = Writer::with_capacity(16);
        mk.u32(0o755);
        mk.u32(0o022);
        mk.bytes(b"profiles\0");
        let rep = fuse
            .handle_message(&make_req(op::MKDIR, 9, mount_id, &mk.into_inner()))
            .unwrap();
        assert_eq!(parse_reply(&rep).0, 0);

        let mut rn = Writer::with_capacity(32);
        rn.u64(mount_id);
        rn.bytes(b"init.conf\0main.conf\0");
        let rep = fuse
            .handle_message(&make_req(op::RENAME, 10, mount_id, &rn.into_inner()))
            .unwrap();
        assert_eq!(parse_reply(&rep).0, 0);
        assert_eq!(
            fs::read(tmp.join("surfboard/main.conf")).unwrap(),
            b"HELLO-saf"
        );

        let _ = fs::remove_dir_all(&tmp);
    }
}
