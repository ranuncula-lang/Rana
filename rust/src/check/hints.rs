//! What an error about a name that is not defined can add: a similar name, or what to write instead.

use super::names::*;
use super::state::*;
use super::types::Name;
use std::collections::HashSet;

/// How many letters (UTF-16 units, as in the Scala version) have to be changed, added or left out to make `b` of `a`. `swaps`: two letters that change
/// places count as one change.
fn edit_distance(a: &str, b: &str, swaps: bool) -> usize {
    let (a, b): (Vec<u16>, Vec<u16>) = (a.encode_utf16().collect(), b.encode_utf16().collect());
    let mut d = vec![vec![0; b.len() + 1]; a.len() + 1];
    for (i, row) in d.iter_mut().enumerate() {
        row[0] = i;
    }
    d[0] = (0..=b.len()).collect();
    for i in 1..=a.len() {
        for j in 1..=b.len() {
            let changed = usize::from(a[i - 1] != b[j - 1]);
            d[i][j] = (d[i - 1][j] + 1).min(d[i][j - 1] + 1).min(d[i - 1][j - 1] + changed);
            if swaps && i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                d[i][j] = d[i][j].min(d[i - 2][j - 2] + 1);
            }
        }
    }
    d[a.len()][b.len()]
}

fn namespace_of(name: &str) -> &str {
    name.rsplit_once('.').map_or("", |(ns, _)| ns)
}

fn is_word(name: &str) -> bool {
    name.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_')
}

impl Checker {
    /// The defined name that is the most like `name`, if one is close.
    pub fn similar_name(&self, name: &str) -> Option<Name> {
        let length = name.encode_utf16().count();
        if length < 3 || !is_word(name) {
            return None;
        }
        let mut names: HashSet<Name> = self.values.keys().chain(self.builtins.keys()).cloned().collect();
        for space in self.spaces.iter() {
            names.extend(space.values.keys().filter(|n| !n.starts_with('_')).map(|n| full_name(&space.path, n)));
        }
        let mut around = self.space;
        while let Some(s) = around {
            names.extend(self.spaces[s].values.keys().cloned());
            around = self.spaces[s].parent;
        }
        names.retain(|n| !n.contains('#') && **n != *name);

        let limit = if last_part(name).chars().count() <= 4 { 1 } else { 2 };
        let space = namespace_of(name);
        let same_space = !space.is_empty() && names.iter().any(|n| namespace_of(n) == space);
        let close = names.into_iter().filter_map(|n| {
            let n_length = n.chars().count();
            let other_space = same_space && namespace_of(&n) != space;
            if n_length.abs_diff(length) > limit || !is_word(&n) || self.hidden_prelude(&n) || other_space {
                return None;
            }
            let distance = edit_distance(name, &n, true);
            let extends = n_length > length && n.starts_with(name);
            (distance <= limit).then_some((distance, !extends, n))
        });
        close.min().map(|(_, _, n)| n)
    }

    /// The end of the error that a type is not defined.
    pub fn similar_type(&self, name: &str) -> String {
        let short = last_part(name);
        let mut names: Vec<_> = self.type_names.keys().cloned().collect();
        let mut around = self.space;
        while let Some(s) = around {
            names.extend(self.spaces[s].types.keys().cloned());
            around = self.spaces[s].parent;
        }
        names.retain(|n| !n.starts_with('#'));
        let lower = short.to_lowercase();
        let nearest = names.into_iter().map(|n| (edit_distance(&lower, &n.to_lowercase(), false), n)).min();
        match nearest {
            Some((d, n)) if d <= (short.chars().count() / 3).max(1) && *n != *short => format!(" (did you mean `{n}`?)"),
            _ => String::new(),
        }
    }
}

/// What to write instead of a name that earlier versions of the language had.
pub fn removed_name(name: &str) -> Option<String> {
    let instead = |x: &str| Some(format!("use `{x}`"));
    let (space, base) = name.rsplit_once('.').unwrap_or(("", name));
    match name {
        "List.filter" | "Array.filter" | "Set.filter" => instead("filter"),
        "Map.filter" => Some(
            "use `filter`, which keeps the pairs whose values satisfy the predicate, or `Map.filter-with-key`".into(),
        ),
        "List.length" | "Array.length" | "Text.length" | "Set.size" | "Map.size" | "Bytes.length" => instead("length"),
        "Array.to-list" | "Set.to-list" => instead("to-list"),
        "Map.values" => Some("use `to-list`, which gives the values in the order of the keys".into()),
        "Text.chars" => instead("Text.graphemes"),
        "List.concat-map" => Some("use `then`, or `flatten (map f xs)`".into()),
        "Array.concat-map" => Some("use `flatten (map f xs)`".into()),
        "List.concat" | "Array.concat" | "Maybe.flatten" | "Result.flatten" => instead("flatten"),
        "List.append" | "Array.append" | "Text.concat" | "Bytes.concat" => instead("cat"),
        "List.empty?" | "Array.empty?" | "Text.empty?" => instead("empty?"),
        "List.reverse" | "Array.reverse" | "Text.reverse" => instead("reverse"),
        "List.of" => Some("a list is already a list: use it as it is".into()),
        "Maybe.get-or" | "Result.get-or" => instead("get-or"),
        "Io.all" => instead("collect"),
        "Io.seed" => {
            Some("random numbers are the effect `Random`: use `Random.with-io` or `Random.with-seed`".into())
        }
        "Num.to-text" | "Float.to-text" => instead("display"),
        "inf" => instead("Float.inf"),
        "-inf" => instead("~ Float.inf"),
        "nan" => instead("Float.nan"),
        "List.has?" | "Array.has?" | "Set.has?" => instead(&format!("{space}.contains?")),
        "Map.has?" => instead("Map.contains-key?"),
        "List.map-index" | "Array.map-index" => instead(&format!("{space}.map-with-index")),
        "Map.to-list" => instead("Map.to-pairs"),
        "Pair.fst" => instead("Pair.first"),
        "Pair.snd" => instead("Pair.second"),
        "Bytes.to-list" => instead("Bytes.to-nums"),
        _ => {
            let is_number = space == "Num" || space == "Float";
            let operator = match base {
                "add" if is_number => "+",
                "sub" if is_number => "-",
                "mul" if is_number => "*",
                "div" if is_number => "/",
                "mod" if is_number => "mod",
                "pow" if is_number => "^",
                "neg" if is_number => "~",
                _ if !is_number && space != "Text" => return None,
                "eq?" | "eq" => "=",
                "lt?" | "lt" => "<",
                "gt?" | "gt" => ">",
                "le?" | "le" => "<=",
                "ge?" | "ge" => ">=",
                _ => return None,
            };
            instead(operator)
        }
    }
}

/// What to write for a word that means something in other languages.
pub fn foreign_word(name: &str) -> Option<&'static str> {
    Some(match name {
        "let" | "var" | "val" | "const" => "to bind a name, use a block: `{ x: 1, + x x, }`",
        "fn" | "fun" | "func" | "function" | "lambda" | "def" => "write a function as `\\x. body`",
        "return" => "the value of a function is its body; there is no `return`",
        "then" | "else" => "to choose between two values, write `case condition | True -> a | False -> b`",
        "true" | "false" => "the values of Bool are `True` and `False`",
        "null" | "nil" | "none" | "undefined" => "an optional value is a `Maybe`: `Some x` or `None`",
        "print" | "println" | "puts" | "printf" => "print with `Io.print`, in an entry of type `Eff {Io} a`",
        _ => return None,
    })
}
