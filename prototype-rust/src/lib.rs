//! Prototype: the abstract machine and garbage collector of Rana in Rust.
#![forbid(unsafe_code)]

pub mod builtins;
pub mod cases;
pub mod check;
pub mod code;
pub mod compile;
pub mod console;
pub mod diag;
pub mod doc;
pub mod driver;
pub mod effects;
pub mod external;
pub mod fmt;
pub mod gc;
pub mod heap;
pub mod json;
mod library;
pub mod load;
pub mod lower;
pub mod machine;
pub mod nest;
pub mod num;
pub mod once;
pub mod opt;
mod path;
mod prims;
pub mod programs;
pub mod project;
pub mod regex;
pub mod run;
pub mod source;
pub mod stored;
pub mod syntax;
pub mod text;
pub mod time;
pub mod url;
mod unicode;
