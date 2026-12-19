//! A test extension that uses WASI 0.1 (preview1) broadly. Every function is called as `-> Text (Io Text)` or
//! `-> Unit (Io Text)` and returns a report as Text, so that the same program can be run on the OCaml rana
//! (wasmtime) and on Rana-Scala (Chicory) and the outputs compared (tools/test-wasi.sh).
use std::fs;
use std::io::{Read, Seek, SeekFrom, Write};

#[no_mangle]
pub extern "C" fn ranuncula_abi_version() -> i32 {
    2
}

#[no_mangle]
pub extern "C" fn alloc(n: i32) -> i32 {
    let mut v: Vec<u8> = Vec::with_capacity(n.max(1) as usize);
    let p = v.as_mut_ptr();
    std::mem::forget(v);
    p as i32
}

static mut RET: [u32; 2] = [0, 0];

fn ret_text(s: &str) -> i32 {
    let mut o = (s.len() as u32).to_le_bytes().to_vec();
    o.extend_from_slice(s.as_bytes());
    let b = o.into_boxed_slice();
    let len = b.len() as u32;
    let p = Box::into_raw(b) as *mut u8 as u32;
    unsafe {
        RET = [p, len];
        std::ptr::addr_of!(RET) as i32
    }
}

fn arg_text(p: i32, n: i32) -> String {
    let b = unsafe { std::slice::from_raw_parts(p as usize as *const u8, n as usize) };
    if b.len() < 4 {
        return String::new();
    }
    let len = u32::from_le_bytes(b[0..4].try_into().unwrap()) as usize;
    String::from_utf8_lossy(&b[4..4 + len]).into_owned()
}

/// an io result as a short report: the value, or the error kind and the WASI errno
fn rep<T: std::fmt::Debug>(r: std::io::Result<T>) -> String {
    match r {
        Ok(v) => format!("ok {:?}", v),
        Err(e) => format!("err {:?} {:?}", e.kind(), e.raw_os_error()),
    }
}

/// files and folders below the folder given (relative to the preopened "."): -> Text (Io Text)
#[no_mangle]
pub extern "C" fn files(p: i32, n: i32) -> i32 {
    let d = arg_text(p, n);
    let mut out = Vec::new();
    let f = |x: &str| format!("{d}/{x}");
    out.push(format!("mkdir {}", rep(fs::create_dir(&d))));
    out.push(format!("mkdir again {}", rep(fs::create_dir(&d))));
    out.push(format!("mkdir nested {}", rep(fs::create_dir_all(f("sub/deeper")))));
    out.push(format!("write {}", rep(fs::write(f("a.txt"), b"hello\n"))));
    out.push(format!(
        "append {}",
        rep(fs::OpenOptions::new().append(true).open(f("a.txt")).and_then(|mut h| h.write_all(b"world\n")))
    ));
    out.push(format!("read {}", rep(fs::read_to_string(f("a.txt")))));
    out.push(format!("size {}", rep(fs::metadata(f("a.txt")).map(|m| (m.len(), m.is_file(), m.is_dir())))));
    out.push(format!("dir meta {}", rep(fs::metadata(&d).map(|m| (m.is_file(), m.is_dir())))));
    out.push(format!("mtime set {}", rep(fs::metadata(f("a.txt")).and_then(|m| m.modified()).map(|t| t > std::time::UNIX_EPOCH))));
    out.push(format!(
        "seek {}",
        rep(fs::File::open(f("a.txt")).and_then(|mut h| {
            h.seek(SeekFrom::Start(6))?;
            let mut s = String::new();
            h.read_to_string(&mut s)?;
            let end = h.seek(SeekFrom::Current(0))?;
            Ok((s, end))
        }))
    ));
    out.push(format!(
        "truncate {}",
        rep(fs::OpenOptions::new().write(true).open(f("a.txt")).and_then(|h| h.set_len(3)).and_then(|_| fs::read_to_string(f("a.txt"))))
    ));
    out.push(format!("create_new existing {}", rep(fs::OpenOptions::new().write(true).create_new(true).open(f("a.txt")).map(|_| ()))));
    out.push(format!("open missing {}", rep(fs::File::open(f("missing")).map(|_| ()))));
    out.push(format!("write b {}", rep(fs::write(f("b.txt"), "b"))));
    out.push(format!("rename {}", rep(fs::rename(f("b.txt"), f("sub/c.txt")))));
    out.push(format!("rename gone {}", rep(fs::metadata(f("b.txt")).map(|_| ()))));
    let names = |dir: &str| -> String {
        match fs::read_dir(dir) {
            Ok(it) => {
                let mut v: Vec<String> = it.map(|e| e.map(|e| e.file_name().to_string_lossy().into_owned()).unwrap_or_default()).collect();
                v.sort();
                format!("ok {:?}", v)
            }
            Err(e) => format!("err {:?} {:?}", e.kind(), e.raw_os_error()),
        }
    };
    out.push(format!("list {}", names(&d)));
    out.push(format!("list sub {}", names(&f("sub"))));
    out.push(format!("rmdir not empty {}", rep(fs::remove_dir(f("sub")))));
    out.push(format!("remove file as dir {}", rep(fs::remove_dir(f("a.txt")))));
    out.push(format!("unlink {}", rep(fs::remove_file(f("a.txt")))));
    out.push(format!("unlink dir {}", rep(fs::remove_file(f("sub")))));
    out.push(format!("remove all {}", rep(fs::remove_dir_all(&d))));
    out.push(format!("after {}", rep(fs::metadata(&d).map(|_| ()))));
    ret_text(&out.join("\n"))
}

/// symbolic links inside the folder given: -> Text (Io Text)
#[no_mangle]
pub extern "C" fn links(p: i32, n: i32) -> i32 {
    let d = arg_text(p, n);
    let mut out = Vec::new();
    let _ = fs::create_dir(&d);
    let _ = fs::write(format!("{d}/t.txt"), "target");
    out.push(format!("symlink {}", rep(symlink("t.txt", &format!("{d}/l.txt")))));
    out.push(format!("readlink {}", rep(fs::read_link(format!("{d}/l.txt")))));
    out.push(format!("read through {}", rep(fs::read_to_string(format!("{d}/l.txt")))));
    out.push(format!("lstat {}", rep(fs::symlink_metadata(format!("{d}/l.txt")).map(|m| m.file_type().is_symlink()))));
    out.push(format!("escape link {}", rep(symlink("../../outside", &format!("{d}/e.txt")))));
    out.push(format!("read escape link {}", rep(fs::read_to_string(format!("{d}/e.txt")))));
    out.push(format!("absolute link {}", rep(symlink("/etc/hostname", &format!("{d}/abs.txt")))));
    out.push(format!("link to subfolder {}", rep(fs::create_dir(format!("{d}/s")).and_then(|_| fs::write(format!("{d}/s/in.txt"), "in")).and_then(|_| symlink("s", &format!("{d}/ls"))))));
    out.push(format!("read through folder link {}", rep(fs::read_to_string(format!("{d}/ls/in.txt")))));
    out.push(format!("list through folder link {}", rep(fs::read_dir(format!("{d}/ls")).map(|it| it.count()))));
    out.push(format!("dangling link {}", rep(symlink("nothing", &format!("{d}/dang")).and_then(|_| fs::read_to_string(format!("{d}/dang"))))));
    out.push(format!("remove link {}", rep(fs::remove_file(format!("{d}/l.txt")).map(|_| fs::metadata(format!("{d}/t.txt")).is_ok()))));
    out.push(format!("hard link {}", rep(fs::hard_link(format!("{d}/t.txt"), format!("{d}/h.txt")).and_then(|_| fs::read_to_string(format!("{d}/h.txt"))))));
    let _ = fs::remove_dir_all(&d);
    ret_text(&out.join("\n"))
}

/// paths outside the preopened folder: -> Unit (Io Text)
#[no_mangle]
pub extern "C" fn outside(_p: i32, _n: i32) -> i32 {
    let mut out = Vec::new();
    out.push(format!("parent {}", rep(fs::read_dir("..").map(|_| ()))));
    out.push(format!("dotdot file {}", rep(fs::read("../README.md").map(|b| b.len()))));
    out.push(format!("absolute {}", rep(fs::read("/etc/hostname").map(|b| b.len()))));
    out.push(format!("write outside {}", rep(fs::write("../wasi-outside.txt", "x"))));
    out.push(format!("dot {}", rep(fs::metadata(".").map(|m| m.is_dir()))));
    // wasi_link_out is a link made by the test script, to a folder outside "." holding x.txt
    out.push(format!("host link out {}", rep(fs::read_to_string("wasi_link_out/x.txt"))));
    out.push(format!("host link out stat {}", rep(fs::metadata("wasi_link_out").map(|m| m.is_dir()))));
    out.push(format!("host link out lstat {}", rep(fs::symlink_metadata("wasi_link_out").map(|m| m.file_type().is_symlink()))));
    out.push(format!("host link out readlink is absolute {}", rep(fs::read_link("wasi_link_out").map(|p| p.is_absolute()))));
    out.push(format!("host link out write {}", rep(fs::write("wasi_link_out/y.txt", "y"))));
    ret_text(&out.join("\n"))
}

#[link(wasm_import_module = "wasi_snapshot_preview1")]
extern "C" {
    #[link_name = "random_get"]
    fn wasi_random_get(buf: *mut u8, len: usize) -> u16;
    #[link_name = "path_symlink"]
    fn wasi_path_symlink(old: *const u8, old_len: usize, fd: u32, new: *const u8, new_len: usize) -> u16;
}

/// a symbolic link `new` (relative to the preopened folder, descriptor 3) holding `old`
fn symlink(old: &str, new: &str) -> std::io::Result<()> {
    let e = unsafe { wasi_path_symlink(old.as_ptr(), old.len(), 3, new.as_ptr(), new.len()) };
    if e == 0 { Ok(()) } else { Err(std::io::Error::from_raw_os_error(e as i32)) }
}

/// clocks, random bytes and sleeping (poll_oneoff): -> Unit (Io Text)
#[no_mangle]
pub extern "C" fn clocks(_p: i32, _n: i32) -> i32 {
    let mut out = Vec::new();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    out.push(format!("realtime after 2024 {}", now > 1_704_067_200));
    let t0 = std::time::Instant::now();
    std::thread::sleep(std::time::Duration::from_millis(20));
    let el = t0.elapsed().as_millis();
    out.push(format!("slept at least 20 ms {}", el >= 20));
    out.push(format!("slept less than 2 s {}", el < 2000));
    let mut b = [0u8; 32];
    let e = unsafe { wasi_random_get(b.as_mut_ptr(), b.len()) };
    out.push(format!("random errno {} nonzero {}", e, b.iter().any(|&x| x != 0)));
    let mut c = [0u8; 32];
    unsafe { wasi_random_get(c.as_mut_ptr(), c.len()) };
    out.push(format!("random differs {}", b != c));
    ret_text(&out.join("\n"))
}

/// read standard input: one line, then the rest: -> Unit (Io Text)
#[no_mangle]
pub extern "C" fn input(_p: i32, _n: i32) -> i32 {
    let mut line = String::new();
    let r1 = std::io::stdin().read_line(&mut line);
    let mut rest = String::new();
    let r2 = std::io::stdin().read_to_string(&mut rest);
    ret_text(&format!("line {:?} {:?}\nrest {:?} {:?}", r1.map(|_| ()), line, r2.map(|_| ()), rest))
}

/// write bytes to standard output and error, invalid UTF-8 included: -> Unit (Io Text)
#[no_mangle]
pub extern "C" fn output(_p: i32, _n: i32) -> i32 {
    let mut o = std::io::stdout();
    o.write_all(b"out: caf\xc3").unwrap();
    o.write_all(b"\xa9 split\n").unwrap();
    o.write_all(b"out: bad \xff\xfe end\n").unwrap();
    o.flush().unwrap();
    let mut e = std::io::stderr();
    e.write_all(b"err: line\n").unwrap();
    e.flush().unwrap();
    ret_text("written")
}

/// the environment and arguments: -> Unit (Io Text)
#[no_mangle]
pub extern "C" fn environment(_p: i32, _n: i32) -> i32 {
    let a: Vec<String> = std::env::args().skip(1).collect();
    let v = std::env::var("RANA_WASI_TEST").unwrap_or_else(|_| "<none>".into());
    let cwd = rep(std::env::current_dir());
    ret_text(&format!("args {:?}\nRANA_WASI_TEST {:?}\ncwd {}", a, v, cwd))
}

/// proc_exit with the code given as Text: -> Text (Io Text)
#[no_mangle]
pub extern "C" fn quit(p: i32, n: i32) -> i32 {
    let c: i32 = arg_text(p, n).parse().unwrap_or(9);
    std::process::exit(c)
}
