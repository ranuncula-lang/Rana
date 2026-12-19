//! A test module with WASI 0.1 imports
use std::io::Write;

/// version of the passing format (spec "Extensions" D55). Rana does not load modules where this is not 2 (version 2 since 0.23)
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
static mut COUNT: u32 = 0;

fn ret(v: Vec<u8>) -> i32 {
    let b = v.into_boxed_slice();
    let len = b.len() as u32;
    let p = Box::into_raw(b) as *mut u8 as u32;
    unsafe {
        RET = [p, len];
        std::ptr::addr_of!(RET) as i32
    }
}

/// return the number of calls as a Num. The instance is kept, so it grows 1, 2, 3 (-> Unit (Io Num))
#[no_mangle]
pub extern "C" fn count(_p: i32, _n: i32) -> i32 {
    unsafe {
        COUNT += 1;
        let mut o = vec![0u8];
        o.extend_from_slice(&4u32.to_le_bytes());
        o.extend_from_slice(&COUNT.to_le_bytes());
        o.extend_from_slice(&1u32.to_le_bytes()); // denominator 1
        o.push(1);
        ret(o)
    }
}

/// write to standard output (-> Text (Io Unit))
#[no_mangle]
pub extern "C" fn say(p: i32, n: i32) -> i32 {
    let b = unsafe { std::slice::from_raw_parts(p as usize as *const u8, n as usize) };
    let len = u32::from_le_bytes(b[0..4].try_into().unwrap()) as usize;
    let mut out = std::io::stdout();
    out.write_all(&b[4..4 + len]).unwrap();
    out.write_all(b"\n").unwrap();
    out.flush().unwrap();
    ret(vec![0, 0, 0, 0])
}

/// called once when the instance is created (spec "Extensions"). Makes count start at 100
#[no_mangle]
pub extern "C" fn _initialize() {
    unsafe { COUNT += 100 }
}

/// return the length of the argument bytes as a Num (checks that a non-function Io Num declaration gets empty arguments)
#[no_mangle]
pub extern "C" fn arglen(_p: i32, n: i32) -> i32 {
    let mut o = vec![0u8];
    o.extend_from_slice(&4u32.to_le_bytes());
    o.extend_from_slice(&(n as u32).to_le_bytes());
    o.extend_from_slice(&1u32.to_le_bytes()); // denominator 1
    o.push(1);
    ret(o)
}

/// exit with code 200 (WASI proc_exit)
#[no_mangle]
pub extern "C" fn quit_mid(_p: i32, _n: i32) -> i32 {
    std::process::exit(200)
}

/// exit with code 300 (outside 0-255)
#[no_mangle]
pub extern "C" fn quit_big(_p: i32, _n: i32) -> i32 {
    std::process::exit(300)
}

fn ret_text(s: &str) -> i32 {
    let mut o = (s.len() as u32).to_le_bytes().to_vec();
    o.extend_from_slice(s.as_bytes());
    ret(o)
}

/// return the WASI arguments (including argv[0]) joined with line feeds as Text (Io Text)
#[no_mangle]
pub extern "C" fn argv(_p: i32, _n: i32) -> i32 {
    let a: Vec<String> = std::env::args_os().map(|a| a.to_string_lossy().into_owned()).collect();
    ret_text(&a.join("\n"))
}

/// return the value of a WASI environment variable, or "<none>" if absent (-> Text (Io Text))
#[no_mangle]
pub extern "C" fn env_of(p: i32, n: i32) -> i32 {
    let b = unsafe { std::slice::from_raw_parts(p as usize as *const u8, n as usize) };
    let len = u32::from_le_bytes(b[0..4].try_into().unwrap()) as usize;
    let name = String::from_utf8_lossy(&b[4..4 + len]).into_owned();
    match std::env::var_os(&name) {
        Some(v) => ret_text(&v.to_string_lossy()),
        None => ret_text("<none>"),
    }
}
