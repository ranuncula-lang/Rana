//! For tests: a module whose ranuncula_abi_version returns the old version 1 (version 2 since 0.23; an error at load time)
#[no_mangle]
pub extern "C" fn ranuncula_abi_version() -> i32 {
    1
}

#[no_mangle]
pub extern "C" fn alloc(n: i32) -> i32 {
    let mut v: Vec<u8> = Vec::with_capacity(n.max(1) as usize);
    let p = v.as_mut_ptr();
    std::mem::forget(v);
    p as i32
}

#[no_mangle]
pub extern "C" fn answer(_p: i32, _n: i32) -> i32 {
    0
}
