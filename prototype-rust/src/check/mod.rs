//! The type checker: Hindley-Milner inference with levels, implementations chosen by type (with dictionary passing
//! where type variables remain), effect rows, and the translation into the core.
//!
//! `docs/implementation.md`, "4. Lowering and checking", describes the steps for each group of definitions that use
//! each other. They are here in that order:
//!
//! 1. types are inferred with unification: `infer.rs` (with `handle.rs` for handlers), `types.rs`;
//! 2. every use of a name with implementations is a placeholder, which is resolved at the end of the group to an
//!    implementation, or becomes a dictionary argument: `select.rs`;
//! 3. the result is the core (`core.rs`), where every name is resolved.
//!
//! `late.rs` has the decisions that wait for types found later, `annotate.rs` reads types, `expand.rs` expands `case`
//! and the other forms that need constructors, `names.rs` looks names up. `define.rs` checks one definition,
//! `prelude.rs` and `program.rs` the whole. `cover.rs` looks for missing and unreachable arms of a `case`,
//! `external.rs` checks declarations with `extern`, `hints.rs` finds what an error about a name can suggest, and
//! `record.rs` keeps for an editor where names are used.
//!
//! `read.rs` reads trees that the Scala version writes, and `result.rs` writes what is found, to compare the two.

mod annotate;
pub(crate) mod arena;
pub mod core;
mod cover;
mod define;
mod depend;
mod expand;
pub mod external;
mod handle;
mod hints;
mod infer;
mod late;
pub(crate) mod names;
mod prelude;
pub mod program;
pub mod read;
pub mod record;
mod result;
mod select;
pub mod state;
pub mod tree;
pub mod types;

pub use state::Checker;
