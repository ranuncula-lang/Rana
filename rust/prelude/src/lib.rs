//! The checked prelude inside the program, so that a start of Rana does not check it again.
#![forbid(unsafe_code)]

use rana_machine::driver::Prelude;

static BYTES: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/prelude.bin"));

pub fn prelude() -> Prelude {
    Prelude::read(BYTES)
}
