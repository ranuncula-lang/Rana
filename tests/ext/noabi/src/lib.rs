//! For tests: a module that does not export ranuncula_abi_version (D55; an error at load time)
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
