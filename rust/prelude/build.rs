//! Checks and optimizes the prelude, and writes it for `src/lib.rs`. Cargo runs this again when the prelude or the
//! checker changes, because this program is built from them.

use rana_machine::driver::{self, Prelude};
use rana_machine::nest;
use std::path::Path;

fn main() {
    let build = std::thread::Builder::new().stack_size(nest::STACK).spawn(Prelude::build).expect("a thread");
    let bytes = match build.join().expect("the prelude is checked") {
        Ok(bytes) => bytes,
        Err(e) => panic!("the prelude has an error: {}", e.render(&driver::sources())),
    };
    let folder = std::env::var("OUT_DIR").expect("Cargo sets OUT_DIR");
    std::fs::write(Path::new(&folder).join("prelude.bin"), bytes).expect("the prelude is written");
}
