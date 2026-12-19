//! A test module with a non-WASI import
#[link(wasm_import_module = "env")]
extern "C" {
    fn host_thing() -> i32;
}

/// version of the passing format (spec "Extensions" D55). Rana does not load modules where this is not 2 (version 2 since 0.23)
#[no_mangle]
pub extern "C" fn ranuncula_abi_version() -> i32 {
    2
}

#[no_mangle]
pub extern "C" fn alloc(n: i32) -> i32 {
    unsafe { host_thing() + n }
}

#[no_mangle]
pub extern "C" fn f(_p: i32, _n: i32) -> i32 {
    0
}
