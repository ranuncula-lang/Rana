//! An extension that makes the calls of WASI 0.1 that its argument lists, for tests/wasi/sandbox.py. Each line is the name of a
//! call and its arguments, with tabs between them; %XX in a path is a byte. The answer has a line for each: the error
//! number, and what the call gave.
//!
//! rustc --edition 2021 --target wasm32-wasip1 --crate-type cdylib -C opt-level=s -C panic=abort -C strip=symbols \
//!   -o ../wasm_modules/wasi_calls.wasm calls.rs
use std::fmt::Write;

#[link(wasm_import_module = "wasi_snapshot_preview1")]
extern "C" {
    fn clock_res_get(id: u32, out: *mut u64) -> i32;
    fn clock_time_get(id: u32, precision: u64, out: *mut u64) -> i32;
    fn fd_advise(fd: u32, off: i64, len: i64, advice: u32) -> i32;
    fn fd_allocate(fd: u32, off: i64, len: i64) -> i32;
    fn fd_close(fd: u32) -> i32;
    fn fd_datasync(fd: u32) -> i32;
    fn fd_fdstat_get(fd: u32, out: *mut u64) -> i32;
    fn fd_fdstat_set_flags(fd: u32, flags: u32) -> i32;
    fn fd_filestat_get(fd: u32, out: *mut u64) -> i32;
    fn fd_filestat_set_size(fd: u32, size: i64) -> i32;
    fn fd_filestat_set_times(fd: u32, a: i64, m: i64, flags: u32) -> i32;
    fn fd_pread(fd: u32, iov: *const u32, n: u32, off: i64, out: *mut u32) -> i32;
    fn fd_prestat_get(fd: u32, out: *mut u32) -> i32;
    fn fd_prestat_dir_name(fd: u32, p: *mut u8, n: usize) -> i32;
    fn fd_pwrite(fd: u32, iov: *const u32, n: u32, off: i64, out: *mut u32) -> i32;
    fn fd_read(fd: u32, iov: *const u32, n: u32, out: *mut u32) -> i32;
    fn fd_readdir(fd: u32, p: *mut u8, n: usize, cookie: i64, out: *mut u32) -> i32;
    fn fd_renumber(a: u32, b: u32) -> i32;
    fn fd_seek(fd: u32, off: i64, whence: u32, out: *mut u64) -> i32;
    fn fd_sync(fd: u32) -> i32;
    fn fd_tell(fd: u32, out: *mut u64) -> i32;
    fn fd_write(fd: u32, iov: *const u32, n: u32, out: *mut u32) -> i32;
    fn path_create_directory(fd: u32, p: *const u8, n: usize) -> i32;
    fn path_filestat_get(fd: u32, flags: u32, p: *const u8, n: usize, out: *mut u64) -> i32;
    fn path_filestat_set_times(fd: u32, flags: u32, p: *const u8, n: usize, a: i64, m: i64, f: u32) -> i32;
    fn path_link(fd: u32, flags: u32, p: *const u8, n: usize, to: u32, q: *const u8, m: usize) -> i32;
    fn path_open(fd: u32, flags: u32, p: *const u8, n: usize, oflags: u32, rights: u64, inherit: u64, fdflags: u32, out: *mut u32) -> i32;
    fn path_readlink(fd: u32, p: *const u8, n: usize, b: *mut u8, m: usize, out: *mut u32) -> i32;
    fn path_remove_directory(fd: u32, p: *const u8, n: usize) -> i32;
    fn path_rename(fd: u32, p: *const u8, n: usize, to: u32, q: *const u8, m: usize) -> i32;
    fn path_symlink(p: *const u8, n: usize, fd: u32, q: *const u8, m: usize) -> i32;
    fn path_unlink_file(fd: u32, p: *const u8, n: usize) -> i32;
    fn poll_oneoff(subs: *const u64, events: *mut u64, n: u32, out: *mut u32) -> i32;
    fn sched_yield() -> i32;
    fn sock_shutdown(fd: u32, how: u32) -> i32;
}

#[no_mangle]
pub extern "C" fn ranuncula_abi_version() -> i32 { 2 }
#[no_mangle]
pub extern "C" fn alloc(n: i32) -> i32 { Vec::<u8>::leak(vec![0; n as usize]).as_ptr() as i32 }

const READ: u64 = 2;
const WRITE: u64 = 64;

fn bytes(s: &str) -> Vec<u8> {
    let b = s.as_bytes();
    let (mut r, mut i) = (Vec::new(), 0);
    while i < b.len() {
        if b[i] == b'%' { r.push(u8::from_str_radix(&s[i + 1..i + 3], 16).unwrap()); i += 3 } else { r.push(b[i]); i += 1 }
    }
    r
}

/// the bytes in two pieces, as the calls take them
fn iov(b: &[u8]) -> [u32; 4] {
    let half = b.len() / 2;
    [b.as_ptr() as u32, half as u32, b.as_ptr() as u32 + half as u32, (b.len() - half) as u32]
}

fn stat(e: i32, s: &[u64; 8]) -> String {
    if e != 0 { format!("{e}") } else { format!("{e} type {} size {}", s[2] as u8, s[4]) }
}

/// open PATH for reading, and the text in it
unsafe fn content(p: &[u8]) -> Result<String, i32> {
    let (mut fd, mut n, mut b) = (0, 0, [0u8; 64]);
    let e = path_open(3, 1, p.as_ptr(), p.len(), 0, READ, 0, 0, &mut fd);
    if e != 0 { return Err(e) }
    let e = fd_read(fd, iov(&b).as_ptr(), 2, &mut n);
    fd_close(fd);
    b[n as usize..].fill(0);
    if e == 0 { Ok(String::from_utf8_lossy(&b[..n as usize]).into_owned()) } else { Err(e) }
}

unsafe fn one(line: &str) -> String {
    let w: Vec<&str> = line.split('\t').collect();
    let int = |i: usize| w[i].parse::<i64>().unwrap();
    let u = |i: usize| int(i) as u32;
    let (mut out, mut long) = (0u32, 0u64);
    let mut s = [0u64; 8];
    let with = |e: i32, v: String| if e == 0 { format!("0 {v}") } else { format!("{e}") };
    match w[0] {
        "open" => {
            let p = bytes(w[3]);
            let rights = if w[5].contains('r') { READ } else { 0 } | if w[5].contains('w') { WRITE } else { 0 };
            let e = path_open(u(1), u(2), p.as_ptr(), p.len(), u(4), rights, 0, u(6), &mut out);
            with(e, out.to_string())
        }
        "read" | "pread" => {
            let b = vec![0u8; int(2) as usize];
            let e = if w[0] == "read" { fd_read(u(1), iov(&b).as_ptr(), 2, &mut out) } else { fd_pread(u(1), iov(&b).as_ptr(), 2, int(3), &mut out) };
            with(e, format!("{:?}", String::from_utf8_lossy(&b[..out as usize])))
        }
        "write" => with(fd_write(u(1), iov(w[2].as_bytes()).as_ptr(), 2, &mut out), out.to_string()),
        "pwrite" => with(fd_pwrite(u(1), iov(w[2].as_bytes()).as_ptr(), 2, int(3), &mut out), out.to_string()),
        "seek" => with(fd_seek(u(1), int(2), u(3), &mut long), long.to_string()),
        "tell" => with(fd_tell(u(1), &mut long), long.to_string()),
        "close" => fd_close(u(1)).to_string(),
        "sync" => format!("{} {}", fd_sync(u(1)), fd_datasync(u(1))),
        "advise" => fd_advise(u(1), int(2), int(3), 0).to_string(),
        "allocate" => fd_allocate(u(1), int(2), int(3)).to_string(),
        "size" => fd_filestat_set_size(u(1), int(2)).to_string(),
        "fdstat" => {
            let e = fd_fdstat_get(u(1), s.as_mut_ptr());
            with(e, format!("type {} flags {} rights {:x} {:x}", s[0] as u8, s[0] >> 16 & 0xffff, s[1], s[2]))
        }
        "setflags" => fd_fdstat_set_flags(u(1), u(2)).to_string(),
        "fstat" => { let e = fd_filestat_get(u(1), s.as_mut_ptr()); stat(e, &s) }
        "stat" => { let p = bytes(w[3]); let e = path_filestat_get(u(1), u(2), p.as_ptr(), p.len(), s.as_mut_ptr()); stat(e, &s) }
        "ftimes" => fd_filestat_set_times(u(1), int(2), int(3), u(4)).to_string(),
        "times" => { let p = bytes(w[3]); path_filestat_set_times(u(1), u(2), p.as_ptr(), p.len(), int(4), int(5), u(6)).to_string() }
        "mtime" => { let p = bytes(w[3]); let e = path_filestat_get(u(1), u(2), p.as_ptr(), p.len(), s.as_mut_ptr()); with(e, format!("{} {}", s[5], s[6])) }
        "renumber" => fd_renumber(u(1), u(2)).to_string(),
        "prestat" => {
            let (mut pre, mut name) = ([0u32; 2], [0u8; 8]);
            let e = fd_prestat_get(u(1), pre.as_mut_ptr());
            let e2 = fd_prestat_dir_name(u(1), name.as_mut_ptr(), 8);
            format!("{e} {e2} {}", String::from_utf8_lossy(&name[..pre[1] as usize]))
        }
        // the names of a folder, read with a buffer of the size given
        "list" => {
            let (mut cookie, mut names) = (0i64, Vec::new());
            let mut b = vec![0u8; int(2) as usize];
            loop {
                let e = fd_readdir(u(1), b.as_mut_ptr(), b.len(), cookie, &mut out);
                if e != 0 { return e.to_string() }
                let (mut i, n) = (0, out as usize);
                while i + 24 <= n {
                    let len = u32::from_le_bytes(b[i + 16..i + 20].try_into().unwrap()) as usize;
                    if i + 24 + len > n { break }
                    cookie = i64::from_le_bytes(b[i..i + 8].try_into().unwrap());
                    names.push(format!("{}:{}", String::from_utf8_lossy(&b[i + 24..i + 24 + len]), b[i + 20]));
                    i += 24 + len;
                }
                if n < b.len() { break }
            }
            names.sort();
            format!("0 {}", names.join(" "))
        }
        "mkdir" => { let p = bytes(w[2]); path_create_directory(u(1), p.as_ptr(), p.len()).to_string() }
        "rmdir" => { let p = bytes(w[2]); path_remove_directory(u(1), p.as_ptr(), p.len()).to_string() }
        "unlink" => { let p = bytes(w[2]); path_unlink_file(u(1), p.as_ptr(), p.len()).to_string() }
        "rename" => { let (p, q) = (bytes(w[2]), bytes(w[4])); path_rename(u(1), p.as_ptr(), p.len(), u(3), q.as_ptr(), q.len()).to_string() }
        "link" => { let (p, q) = (bytes(w[3]), bytes(w[5])); path_link(u(1), u(2), p.as_ptr(), p.len(), u(4), q.as_ptr(), q.len()).to_string() }
        "symlink" => { let (p, q) = (bytes(w[1]), bytes(w[3])); path_symlink(p.as_ptr(), p.len(), u(2), q.as_ptr(), q.len()).to_string() }
        "readlink" => {
            let (p, mut b) = (bytes(w[2]), vec![0u8; int(3) as usize]);
            let e = path_readlink(u(1), p.as_ptr(), p.len(), b.as_mut_ptr(), b.len(), &mut out);
            with(e, String::from_utf8_lossy(&b[..out as usize]).into_owned())
        }
        "clock" => with(clock_time_get(u(1), 1, &mut long), long.to_string()),
        "clockres" => with(clock_res_get(u(1), &mut long), (long > 0 && long < 1_000_000_000).to_string()),
        "yield" => sched_yield().to_string(),
        "shutdown" => sock_shutdown(u(1), 0).to_string(),
        // each subscription is KIND:USER:N, N a descriptor, or ID/NANOSECONDS/FLAGS of a clock
        "poll" => {
            let mut subs = vec![0u64; 6 * (w.len() - 1)];
            for (i, t) in w[1..].iter().enumerate() {
                let p: Vec<&str> = t.split(':').collect();
                let b = &mut subs[6 * i..];
                b[0] = p[1].parse().unwrap();
                b[1] = ["clock", "read", "write"].iter().position(|k| *k == p[0]).unwrap_or(9) as u64;
                let q: Vec<u64> = p[2].split('/').map(|x| x.parse().unwrap()).collect();
                b[2] = q[0];
                if q.len() > 1 { b[3] = q[1]; b[5] = q[2] }
            }
            let mut events = vec![0u64; 4 * (w.len() - 1)];
            let e = poll_oneoff(subs.as_ptr(), events.as_mut_ptr(), (w.len() - 1) as u32, &mut out);
            if e != 0 { return e.to_string() }
            let mut r = String::from("0");
            for ev in events.chunks(4).take(out as usize) { write!(r, " {}:{}:{}:{}", ev[1] >> 16 & 255, ev[0], ev[1] & 0xffff, ev[2]).unwrap() }
            r
        }
        // N times: the text in a file while something changes the way to it. How often each answer came
        "race" => {
            let p = bytes(w[2]);
            let mut seen = std::collections::BTreeMap::new();
            for _ in 0..int(1) {
                let r = match content(&p) { Ok(t) => t, Err(e) => e.to_string() };
                *seen.entry(r).or_insert(0) += 1;
            }
            format!("{seen:?}")
        }
        // the same, creating a file each time
        "race-write" => {
            let p = bytes(w[2]);
            let mut made = 0;
            for _ in 0..int(1) {
                if path_open(3, 1, p.as_ptr(), p.len(), 1, WRITE, 0, 0, &mut out) == 0 { made += 1; fd_close(out); }
            }
            (made > 0).to_string()
        }
        // the same, with each call that changes something. DIR has the file `secret.txt`; what is made in it is taken away
        "race-change" => {
            let at = |name: &str| bytes(&format!("{}/{}", w[2], name));
            let (file, dir, link, hard, moved) = (at("secret.txt"), at("new-dir"), at("new-link"), at("new-hard"), at("new-moved"));
            let (mut done, mut refused) = (0, 0);
            for i in 0..int(1) {
                let mut count = |e: i32| if e == 0 { done += 1 } else { refused += 1 };
                count(path_create_directory(3, dir.as_ptr(), dir.len()));
                count(path_symlink(b"x".as_ptr(), 1, 3, link.as_ptr(), link.len()));
                count(path_link(3, 0, file.as_ptr(), file.len(), 3, hard.as_ptr(), hard.len()));
                count(path_rename(3, hard.as_ptr(), hard.len(), 3, moved.as_ptr(), moved.len()));
                count(path_filestat_set_times(3, 1, file.as_ptr(), file.len(), i, i, 5));
                count(path_unlink_file(3, moved.as_ptr(), moved.len()));
                count(path_unlink_file(3, hard.as_ptr(), hard.len()));
                count(path_unlink_file(3, link.as_ptr(), link.len()));
                count(path_remove_directory(3, dir.as_ptr(), dir.len()));
            }
            format!("{} {}", done > 0, refused > 0)
        }
        "outside-memory" => clock_time_get(0, 1, -8i32 as *mut u64).to_string(),
        _ => "unknown".into(),
    }
}

static mut RET: [u32; 2] = [0; 2];

#[no_mangle]
pub extern "C" fn calls(p: i32, n: i32) -> i32 {
    unsafe {
        // Text: its length, then its bytes
        let b = std::slice::from_raw_parts((p + 4) as *const u8, n as usize - 4);
        let text = std::str::from_utf8(b).unwrap();
        let r = text.lines().map(|l| one(l)).collect::<Vec<_>>().join("\n");
        let mut v = (r.len() as u32).to_le_bytes().to_vec();
        v.extend_from_slice(r.as_bytes());
        RET = [v.as_ptr() as u32, v.len() as u32];
        std::mem::forget(v);
        std::ptr::addr_of!(RET) as i32
    }
}
