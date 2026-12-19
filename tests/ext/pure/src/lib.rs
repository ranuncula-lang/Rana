//! A test module without imports (spec "Passing format")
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

fn bytes<'a>(p: i32, n: i32) -> &'a [u8] {
    unsafe { std::slice::from_raw_parts(p as usize as *const u8, n as usize) }
}

/// return the received bytes as is (-> T T)
#[no_mangle]
pub extern "C" fn echo(p: i32, n: i32) -> i32 {
    ret(bytes(p, n).to_vec())
}

/// return the first of two Texts (-> Text Text Text)
#[no_mangle]
pub extern "C" fn first(p: i32, n: i32) -> i32 {
    let b = bytes(p, n);
    let len = u32::from_le_bytes(b[0..4].try_into().unwrap()) as usize;
    ret(b[0..4 + len].to_vec())
}

/// return the number of calls as a Num. The state is reset on every call, so it is always 1 (-> Unit Num)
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

/// stops execution (trap)
#[no_mangle]
pub extern "C" fn boom(_p: i32, _n: i32) -> i32 {
    core::arch::wasm32::unreachable()
}

/// return bytes that do not match the declared type
#[no_mangle]
pub extern "C" fn junk(_p: i32, _n: i32) -> i32 {
    ret(vec![9, 9])
}
