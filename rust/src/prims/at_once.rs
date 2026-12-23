//! Inserting into a tree and sorting a list in one step of the machine. `library.rs` can do both with any comparison,
//! but takes about 25 steps for each. Here the comparison has to be that of `Num` or `Text`, and the keys small
//! integers or texts that are evaluated: then no function of the program has to run. The library does all else.

use super::*;

/// The comparisons that need no call.
#[derive(Clone, Copy)]
enum Known {
    Num,
    Text,
}

impl Machine {
    fn known_comparison(&self, f: Id) -> Option<Known> {
        if self.heap.kind(f) != kind::PRIM || self.heap.len(f) > 0 {
            return None;
        }
        match self.prims[self.heap.aux(f) as usize].name {
            "#Num.compare" => Some(Known::Num),
            "#Text.compare" => Some(Known::Text),
            _ => None,
        }
    }

    /// Whether `compare_at_once` can compare this key.
    fn is_simple(&self, by: Known, key: Id) -> bool {
        self.heap.kind(key) == match by {
            Known::Num => kind::INT,
            Known::Text => kind::TEXT,
        }
    }

    fn compare_at_once(&self, by: Known, a: Id, b: Id) -> Ordering {
        let word = |id, i| self.heap.word(id, i);
        match by {
            Known::Num => (word(a, 0) as i64).cmp(&(word(b, 0) as i64)),
            // the first byte is the lowest of a word, and the bytes after the end are 0
            Known::Text => {
                let words = self.heap.len(a).min(self.heap.len(b));
                let differs = (0..words).map(|i| word(a, i).swap_bytes().cmp(&word(b, i).swap_bytes())).find(|o| o.is_ne());
                differs.unwrap_or_else(|| self.heap.aux(a).cmp(&self.heap.aux(b)))
            }
        }
    }

    /// The tree with the key and the value, or `None` if this needs the library.
    fn insert_at_once(&mut self, f: Id, k: Id, v: Id, tree: Id) -> Result<Option<Id>, Box<Error>> {
        let Some(by) = self.known_comparison(f).filter(|&by| self.is_simple(by, k)) else { return Ok(None) };
        // the nodes above the place of the key, and whether it is on their left
        let mut above = Vec::new();
        let mut t = tree;
        let mut new = loop {
            if self.size(t) == 0 {
                break self.node(k, v, t, t)?;
            }
            let [j, _, l, r] = self.parts(t);
            if !self.is_simple(by, j) {
                return Ok(None);
            }
            match self.compare_at_once(by, k, j) {
                Ordering::Less => above.push((t, true)),
                Ordering::Greater => above.push((t, false)),
                Ordering::Equal => break self.node(k, v, l, r)?,
            }
            t = if above[above.len() - 1].1 { l } else { r };
        };
        for (t, is_left) in above.into_iter().rev() {
            let [j, w, l, r] = self.parts(t);
            new = if is_left { self.balanced([j, w, new, r])? } else { self.balanced([j, w, l, new])? };
        }
        Ok(Some(new))
    }
}

/// `compare key value tree`: the new tree, or an empty one if this needs the library.
pub fn insert(m: &mut Machine) -> Step {
    let [f, k, v, t] = m.parts(m.args);
    let new = m.insert_at_once(f, k, v, t)?;
    m.give_object(new.unwrap_or(m.consts.tip))
}

/// `compare list`: `Some` sorted list, or `None` if this needs the library.
pub fn sort(m: &mut Machine) -> Step {
    let list = m.child(m.args, 1);
    let known = m.known_comparison(m.child(m.args, 0));
    let Some(by) = known.filter(|&by| m.elements(list).all(|x| m.is_simple(by, x))) else {
        return m.give_maybe(None);
    };
    let mut items = m.items(list)?;
    // for the copy that sorting makes
    room::check(items.len() * size_of::<Id>())?;
    items.sort_by(|&a, &b| m.compare_at_once(by, a, b));
    let sorted = m.list(&items)?;
    m.give_maybe(Some(sorted))
}
