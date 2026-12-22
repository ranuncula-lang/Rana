//! The core: what the checker makes of an expression. Every name is resolved to a local variable, a global slot or a
//! built-in.

use super::arena::ids;
use super::types::Name;
use crate::diag::Pos;
use std::rc::Rc;

ids! {
    /// a local variable
    LocalId,
    /// a place in the code that is filled in later, once a type is known
    HoleId,
}

pub type CoreRef = Rc<Core>;

#[derive(Clone, PartialEq, Debug)]
pub enum Literal {
    /// an exact number as text: `12`, `-1/3`
    Num(Name),
    /// the bits of a float
    Float(u64),
    Text(Name),
}

#[derive(Debug)]
pub enum Core {
    Local(LocalId, Pos),
    /// a definition or an implementation, by its slot
    Global(Name, Pos),
    Prim(Name, Pos),
    Lit(Literal),
    /// a constructor, by its full name
    Con(Name, Pos),
    Lam(Vec<LocalId>, CoreRef),
    App(CoreRef, Vec<CoreRef>, Pos),
    /// bindings that see each other
    Let(Vec<(LocalId, CoreRef)>, CoreRef),
    /// a sum type value applied to its arms: arm i takes the fields of constructor i
    Match(CoreRef, Vec<CoreRef>, Pos),
    Handle(CoreRef, Vec<HandlerArm>, Pos),
    /// an operation of an effect with its number of arguments
    Perform(Name, usize),
    Hole(HoleId),
}

#[derive(Debug)]
pub struct HandlerArm {
    /// the full name of the operation, or `pure`
    pub key: Name,
    pub code: CoreRef,
    /// the value of the arm is not a computation: it is wrapped in `pure`
    pub wrap: bool,
}

impl Core {
    /// The application of a built-in.
    pub fn prim(name: impl Into<Name>, args: Vec<CoreRef>, pos: Pos) -> CoreRef {
        Core::App(Core::Prim(name.into(), pos).into(), args, pos).into()
    }

    /// `f args`, or `f` alone without arguments.
    pub fn apply(f: Core, args: Vec<CoreRef>, pos: Pos) -> CoreRef {
        if args.is_empty() {
            f.into()
        } else {
            Core::App(f.into(), args, pos).into()
        }
    }
}
