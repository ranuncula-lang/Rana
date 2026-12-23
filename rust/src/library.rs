//! Built-ins that call functions of the program: comparisons, predicates, folds. The Scala version writes them in
//! Scala and calls the machine from inside (`Coll.scala`). Here they are intermediate code, made from the text
//! below, so that they neither recurse in Rust nor hold objects that the garbage collector cannot see.
//!
//! The text: `(name (parameters) body)`. A parameter `!x` is evaluated before the body, and `*x` is a list whose
//! cells are. An expression is a name, a number, an application, or
//!   (case e (Con x y body)...)  the arm of each constructor (`else`: of the others)
//!   (seq x e body)              x is the value of e, evaluated first
//!   (force e body)              e is evaluated first
//!   (fn (x y) body)
//! `Tip` and `Node key value left right` are the trees of Map and Set.

use crate::code::*;
use std::collections::HashMap;

pub const TIP: &str = "Tip";

const TEXT: &str = "
(#List.map (f !xs) (case xs (Nil Nil) (Cons x t (Cons (f x) (#List.map f t)))))
(#List.filter (!p xs) (case xs (Nil Nil) (Cons x t (case (p x)
  (True (Cons x (#List.filter p t)))
  (False (#List.filter p t))))))
(#List.fold (f a !xs) (#fold f a xs))
(#fold (f a xs) (case xs (Nil a) (Cons x t (seq b (f a x) (#fold f b t)))))
(#List.length (!xs) (#length 0 xs))
(#length (n xs) (case xs (Nil n) (Cons x t (seq m (#Num.add n 1) (#length m t)))))
(#List.reverse (!xs) (#reverse Nil xs))
(#reverse (a xs) (case xs (Nil a) (Cons x t (seq b (Cons x a) (#reverse b t)))))
(List.range (!a !b) (case (#Num.gt? a b) (True Nil) (False (Cons a (List.range (#Num.add a 1) b)))))
(#List.range-until (!a !b) (case (#Num.ge? a b) (True Nil) (False (Cons a (#List.range-until (#Num.add a 1) b)))))
(#List.concat (*xs) (#concat Nil xs))
(#concat (a xs) (case xs (Nil (#reverse Nil a)) (Cons x t (seq b (#prepend-reversed x a) (#concat b t)))))
(#List.unique (!c !seen xs) (case xs (Nil Nil) (Cons x t (case (#find c x seen)
  (Some u (#List.unique c seen t))
  (None (seq s (#insert None c x Unit seen) (Cons x (#List.unique c s t))))))))
(#List.best (!c !o *xs) (case xs (Nil None) (Cons x t (#best c o x t))))
(#best (c o b xs) (case xs (Nil (Some b)) (Cons y t (case (#order-is? (c y b) o)
  (True (#best c o y t))
  (False (#best c o b t))))))

(List.sort-by (!c *xs) (case (#sort-at-once c xs) (Some s s) (None (#sort c (#singletons xs)))))
(#sort (c runs) (case runs (Nil Nil) (Cons r t (case t (Nil r) (else (#sort c (#merge-runs c Nil runs)))))))
(#merge-runs (c a runs) (case runs (Nil (#reverse Nil a)) (Cons x t (case t
  (Nil (#reverse Nil (Cons x a)))
  (Cons y u (seq m (#merge c Nil x y) (seq b (Cons m a) (#merge-runs c b u))))))))
(#merge (c a xs ys) (case xs
  (Nil (#prepend-reversed a ys))
  (Cons x xt (case ys
    (Nil (#prepend-reversed a xs))
    (Cons y yt (case (c y x)
      (Lt (seq b (Cons y a) (#merge c b xs yt)))
      (else (seq b (Cons x a) (#merge c b xt ys)))))))))

(#find (c k t) (case t (Tip None) (Node j v l r (case (c k j)
  (Lt (#find c k l)) (Eq (Some v)) (Gt (#find c k r))))))
(#insert (join c k v t) (case t (Tip (#node k v t t)) (Node j w l r (case (c k j)
  (Lt (#balance j w (#insert join c k v l) r))
  (Eq (case join (None (#node k v l r)) (Some f (#node k (f v w) l r))))
  (Gt (#balance j w l (#insert join c k v r)))))))
(#put (join c k v t) (case join
  (None (seq u (#insert-at-once c k v t) (case u (Tip (#insert join c k v t)) (else u))))
  (Some f (#insert join c k v t))))
(#remove (c k t) (case t (Tip t) (Node j w l r (case (c k j)
  (Lt (#balance j w (#remove c k l) r))
  (Eq (#glue l r))
  (Gt (#balance j w l (#remove c k r)))))))
(#glue (l r) (case l (Tip r) (Node a b c d (case r (Tip l) (Node e f g h
  (case (#Num.gt? (#Map.size l) (#Map.size r))
    (True (case (#last l) (Pair k v (#balance k v (#without-last l) r))))
    (False (case (#first r) (Pair k v (#balance k v l (#without-first r)))))))))))
(#first (t) (case t (Tip None) (Node k v l r (case l (Tip (Pair k v)) (else (#first l))))))
(#last (t) (case t (Tip None) (Node k v l r (case r (Tip (Pair k v)) (else (#last r))))))
(#without-first (t) (case t (Tip t) (Node k v l r (case l (Tip r) (else (#balance k v (#without-first l) r))))))
(#without-last (t) (case t (Tip t) (Node k v l r (case r (Tip l) (else (#balance k v l (#without-last r)))))))

(#Map.get (!c !k !t) (#find c k t))
(#Map.has? (!c !k !t) (case (#find c k t) (None False) (Some v True)))
(#Map.insert (!c !k v !t) (#put None c k v t))
(#Map.insert-with (!c f !k v !t) (#insert (Some f) c k v t))
(#Map.remove (!c !k !t) (#remove c k t))
(#Map.update (!c f !k !t) (seq m (#find c k t) (case (f m) (None (#remove c k t)) (Some v (#put None c k v t)))))
(#Map.map (f !t) (#map-tree (fn (k v) (f v)) t))
(#Map.map-with-key (f !t) (#map-tree f t))
(#map-tree (f t) (case t (Tip t) (Node k v l r (#node k (f k v) (#map-tree f l) (#map-tree f r)))))
(#Map.filter (!p !t) (#map-of-reversed (#keep (fn (k v) (p v)) Nil (Map.to-pairs t))))
(#Map.filter-with-key (!p !t) (#map-of-reversed (#keep p Nil (Map.to-pairs t))))
(#keep (p a xs) (case xs (Nil a) (Cons x t (case x (Pair k v (case (p k v)
  (True (seq b (Cons x a) (#keep p b t)))
  (False (#keep p a t))))))))
(#Map.from-list (!c *xs) (#add-pairs None c xs #empty))
(#Map.from-list-with (!c f *xs) (#add-pairs (Some f) c xs #empty))
(#Map.union-with (!c f !a !b) (#add-pairs (Some (fn (x y) (f y x))) c (Map.to-pairs b) a))
(#add-pairs (join c xs t) (case xs (Nil t) (Cons x rest (case x (Pair k v
  (force k (seq u (#put join c k v t) (#add-pairs join c rest u))))))))

(#Set.from-list (!c *xs) (#add-keys c xs #empty))
(#add-keys (c xs t) (case xs (Nil t) (Cons x rest (force x (seq u (#put None c x Unit t) (#add-keys c rest u))))))
(#Set.insert (!c !x !t) (#put None c x Unit t))
(#Set.remove (!c !x !t) (#remove c x t))
(#Set.has? (!c !x !t) (#Map.has? c x t))
(#Set.filter (!p !t) (#map-of-reversed (#keep (fn (k v) (p k)) Nil (Map.to-pairs t))))
(#Set.fold (f a !t) (#fold f a (#Set.to-list t)))
(#Set.subset? (!c !a !b) (case (#Num.gt? (#Map.size a) (#Map.size b))
  (True False)
  (False (#all-in? c (#Set.to-list a) b))))
(#all-in? (c xs t) (case xs (Nil True) (Cons x rest (case (#find c x t) (None False) (Some u (#all-in? c rest t))))))
(#Set.union (!c !a !b) (#combine c True True True a b))
(#Set.intersection (!c !a !b) (#combine c False False True a b))
(#Set.difference (!c !a !b) (#combine c True False False a b))
(#combine (c in-a in-b in-both a b)
  (#map-of-reversed (#combine-pairs c in-a in-b in-both Nil (Map.to-pairs a) (Map.to-pairs b))))
(#combine-pairs (c in-a in-b in-both r a b) (case a
  (Nil (case in-b (True (#prepend-reversed b r)) (False r)))
  (Cons x at (case b
    (Nil (case in-a (True (#prepend-reversed a r)) (False r)))
    (Cons y bt (case (#compare-keys c x y)
      (Lt (seq s (case in-a (True (Cons x r)) (False r)) (#combine-pairs c in-a in-b in-both s at b)))
      (Gt (seq s (case in-b (True (Cons y r)) (False r)) (#combine-pairs c in-a in-b in-both s a bt)))
      (Eq (seq s (case in-both (True (Cons x r)) (False r)) (#combine-pairs c in-a in-b in-both s at bt)))))))))
(#compare-keys (c x y) (case x (Pair j u (case y (Pair k v (c j k))))))
";

#[derive(Debug)]
enum Expr {
    Atom(&'static str),
    List(Vec<Expr>),
}

impl Expr {
    fn atom(&self) -> &'static str {
        match self {
            Expr::Atom(a) => a,
            Expr::List(_) => panic!("a name was expected in the library: {self:?}"),
        }
    }

    fn list(&self) -> &[Expr] {
        match self {
            Expr::List(l) => l,
            Expr::Atom(a) => panic!("a list was expected in the library: {a}"),
        }
    }
}

fn parse() -> Vec<Expr> {
    let mut open: Vec<Vec<Expr>> = vec![Vec::new()];
    let mut rest = TEXT;
    loop {
        rest = rest.trim_start();
        let Some(c) = rest.chars().next() else { break };
        let n = if c == '(' || c == ')' { 1 } else { rest.find(['(', ')', ' ', '\n']).unwrap() };
        let word = &rest[..n];
        rest = &rest[n..];
        let done = match word {
            "(" => {
                open.push(Vec::new());
                continue;
            }
            ")" => Expr::List(open.pop().unwrap()),
            _ => Expr::Atom(word),
        };
        open.last_mut().unwrap().push(done);
    }
    assert_eq!(open.len(), 1, "a parenthesis is missing in the library");
    open.pop().unwrap()
}

/// The types that `case` takes apart: the constructors in the order of their tags, with their fields.
const TYPES: [&[(&str, u32)]; 6] = [
    &[("True", 0), ("False", 0)],
    &[("Nil", 0), ("Cons", 2)],
    &[("None", 0), ("Some", 1)],
    &[("Lt", 0), ("Eq", 0), ("Gt", 0)],
    &[("Pair", 2)],
    &[(TIP, 0), ("Node", 4)],
];

struct Linker<'a> {
    p: &'a mut Program,
    texts: HashMap<&'static str, Expr>,
    /// The functions of the library that the program uses: their globals.
    globals: HashMap<&'static str, u32>,
    todo: Vec<&'static str>,
}

type Scope = Vec<Vec<&'static str>>;

/// Add the functions of the library that a program uses to its globals.
pub fn link(p: &mut Program) -> HashMap<&'static str, u32> {
    let texts = parse().into_iter().map(|d| (d.list()[0].atom(), d)).collect();
    let mut l = Linker { p, texts, globals: HashMap::new(), todo: Vec::new() };
    let mut seen = 0;
    // `prims` grows by what the functions use
    while seen < l.p.prims.len() {
        let name = l.p.prims[seen].name.clone();
        seen += 1;
        if let Some((&name, _)) = l.texts.get_key_value(name.as_str()) {
            l.function(name);
        }
        while let Some(name) = l.todo.pop() {
            l.define(name);
        }
    }
    l.globals
}

impl Linker<'_> {
    /// The global of a function of the library.
    fn function(&mut self, name: &'static str) -> u32 {
        if let Some(&g) = self.globals.get(name) {
            return g;
        }
        let g = self.p.declare(name);
        self.globals.insert(name, g);
        self.todo.push(name);
        g
    }

    fn define(&mut self, name: &'static str) {
        let def = self.texts.remove(name).unwrap();
        let [_, params, body] = def.list() else { panic!("{name} is malformed") };
        let params: Vec<_> = params.list().iter().map(|p| p.atom()).collect();
        let scope: Scope = vec![params.iter().map(|p| p.trim_start_matches(['!', '*'])).collect()];
        let mut code = self.expr(body, &scope);
        for (i, p) in params.iter().enumerate().rev() {
            let x = self.p.var(0, i as u32);
            let first = match p.as_bytes()[0] {
                b'!' => x,
                b'*' => self.p.prim("#cells", &[x]),
                _ => continue,
            };
            code = self.p.node(Code::Seq { first, then: code });
        }
        let lam = self.p.lam(params.len() as u32, code);
        self.p.define(self.globals[name], lam);
        self.texts.insert(name, def);
    }

    fn name(&mut self, name: &'static str, scope: &Scope) -> CodeId {
        for (depth, frame) in scope.iter().rev().enumerate() {
            if let Some(i) = frame.iter().position(|x| *x == name) {
                return self.p.var(depth as u32, i as u32);
            }
        }
        if let Ok(n) = name.parse::<i64>() {
            return self.p.num(n);
        }
        if name == "#empty" {
            let i = self.p.ctors.iter().position(|c| c.name == TIP).unwrap_or_else(|| self.p.ctor(TIP, 0, 0) as usize);
            return self.p.lit(Lit::Con(i as u32));
        }
        if let Some(&c) = self.p.prelude.get(name) {
            return self.p.lit(Lit::Con(c));
        }
        if self.texts.contains_key(name) || self.globals.contains_key(name) {
            let g = self.function(name);
            return self.p.glob(g);
        }
        let arity = crate::prims::arity(name).unwrap_or_else(|| panic!("{name} is not known in the library"));
        let i = self.p.prim_index(name, arity);
        self.p.lit(Lit::Prim(i))
    }

    fn expr(&mut self, e: &Expr, scope: &Scope) -> CodeId {
        let l = match e {
            Expr::Atom(name) => return self.name(name, scope),
            Expr::List(l) => l,
        };
        let inner = |vars: Vec<&'static str>| scope.iter().cloned().chain([vars]).collect::<Scope>();
        match (&l[0], l.len()) {
            (Expr::Atom("case"), _) => {
                let scrut = self.expr(&l[1], scope);
                let first = l[2].list()[0].atom();
                let ctors = TYPES.iter().find(|t| t.iter().any(|c| c.0 == first)).unwrap();
                let arms: Vec<_> = ctors.iter().map(|&(name, fields)| {
                    let arm = l[2..].iter().map(|a| a.list()).find(|a| a[0].atom() == name);
                    let other = || l[2..].iter().map(|a| a.list()).find(|a| a[0].atom() == "else").unwrap();
                    let arm = arm.unwrap_or_else(other);
                    if fields == 0 {
                        return self.expr(&arm[arm.len() - 1], scope);
                    }
                    let vars = if arm[0].atom() == "else" {
                        vec!["_"; fields as usize]
                    } else {
                        arm[1..arm.len() - 1].iter().map(|v| v.atom()).collect()
                    };
                    assert_eq!(vars.len(), fields as usize, "the arm of {name}: {arm:?}");
                    let body = self.expr(&arm[arm.len() - 1], &inner(vars));
                    self.p.lam(fields, body)
                }).collect();
                self.p.select(scrut, &arms)
            }
            (Expr::Atom("seq"), 4) => {
                let scope = inner(vec![l[1].atom()]);
                let value = self.expr(&l[2], &scope);
                let first = self.p.var(0, 0);
                let then = self.expr(&l[3], &scope);
                let body = self.p.node(Code::Seq { first, then });
                self.p.let_(&[value], body)
            }
            (Expr::Atom("force"), 3) => {
                let (first, then) = (self.expr(&l[1], scope), self.expr(&l[2], scope));
                self.p.node(Code::Seq { first, then })
            }
            (Expr::Atom("fn"), 3) => {
                let vars: Vec<_> = l[1].list().iter().map(|v| v.atom()).collect();
                let n = vars.len() as u32;
                let body = self.expr(&l[2], &inner(vars));
                self.p.lam(n, body)
            }
            _ => {
                let args: Vec<_> = l[1..].iter().map(|a| self.expr(a, scope)).collect();
                if let Expr::Atom(name) = l[0] {
                    if let Some(&c) = self.p.prelude.get(name) {
                        return self.p.con(c, &args);
                    }
                }
                let f = self.expr(&l[0], scope);
                self.p.app(f, &args)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every function of the library compiles, and names only what exists.
    #[test]
    fn every_function_links() {
        let mut p = Program::new();
        for d in parse() {
            let (name, arity) = (d.list()[0].atom(), d.list()[1].list().len());
            p.prim_index(name, arity as u32);
        }
        let n = p.prims.len();
        assert!(link(&mut p).len() >= n - 1);
    }
}
