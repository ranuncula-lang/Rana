//! Prototype: the abstract machine and garbage collector of Rana in Rust.
#![forbid(unsafe_code)]

pub mod builtins;
pub mod check;
pub mod code;
pub mod compile;
pub mod console;
pub mod diag;
pub mod effects;
pub mod gc;
pub mod heap;
mod library;
pub mod load;
pub mod machine;
pub mod nest;
pub mod num;
pub mod opt;
mod path;
mod prims;
pub mod programs;
pub mod run;
pub mod text;
mod unicode;
