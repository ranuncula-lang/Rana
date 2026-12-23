//! The core: what the checker makes of an expression. Every name is resolved to a local variable, a global slot or a
//! built-in.

use super::arena::ids;
use super::types::Name;
use crate::diag::Pos;
use crate::nest::Drops;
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

thread_local! {
    static DROPS: Drops<Core> = const { Drops::new() };
}

impl Drop for Core {
    fn drop(&mut self) {
        self.each_part_mut(|part| {
            // a part that is used elsewhere stays
            if let Some(part) = Rc::get_mut(part).filter(|p| !p.is_leaf()) {
                let part = std::mem::replace(part, Core::Lit(Literal::Float(0)));
                DROPS.with(|drops| drops.add(part));
            }
        });
    }
}

impl Core {
    fn is_leaf(&self) -> bool {
        !matches!(self, Core::Lam(..) | Core::App(..) | Core::Let(..) | Core::Match(..) | Core::Handle(..))
    }

    fn each_part_mut(&mut self, mut f: impl FnMut(&mut CoreRef)) {
        match self {
            Core::Lam(_, body) => f(body),
            Core::App(head, args, _) | Core::Match(head, args, _) => {
                f(head);
                args.iter_mut().for_each(f);
            }
            Core::Let(bindings, body) => {
                bindings.iter_mut().for_each(|(_, value)| f(value));
                f(body);
            }
            Core::Handle(computation, arms, _) => {
                f(computation);
                arms.iter_mut().for_each(|a| f(&mut a.code));
            }
            _ => (),
        }
    }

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
