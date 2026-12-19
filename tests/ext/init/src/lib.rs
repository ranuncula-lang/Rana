//! A test module without imports that exports _initialize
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


/// called once first even on instances recreated for every call
#[no_mangle]
pub extern "C" fn _initialize() {
    unsafe { COUNT += 10 }
}

/// increment COUNT and return it as an Int. Without imports it is reset on every call, so it is always 11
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

static mut FREED: u32 = 0;

/// called when the implementation releases the argument and result areas (0.26, D-3). Counts the calls
#[no_mangle]
pub extern "C" fn dealloc(_p: i32, _n: i32) {
    unsafe { FREED += 1 }
}

/// return the number of dealloc calls as a Num
#[no_mangle]
pub extern "C" fn freed(_p: i32, _n: i32) -> i32 {
    unsafe {
        let mut o = vec![0u8];
        o.extend_from_slice(&4u32.to_le_bytes());
        o.extend_from_slice(&FREED.to_le_bytes());
        o.extend_from_slice(&1u32.to_le_bytes());
        o.push(1);
        ret(o)
    }
}
