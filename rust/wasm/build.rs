//! The stack in the memory of the module, for values that WebAssembly cannot keep in local variables. The host has
//! another one for the calls, which is smaller: that one decides the limit of `src/nest.rs`.

fn main() {
    println!("cargo::rerun-if-changed=build.rs");
    println!("cargo::rustc-link-arg-cdylib=-zstack-size={}", 8 << 20);
}
