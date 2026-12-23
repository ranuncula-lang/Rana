//! `rana fmt` and `rana doc`.

use crate::files::{self, folder_of};
use crate::output::{eprintln, print, println};
use crate::{refuse, Done, Stop};
use rana_machine::cases::Case;
use rana_machine::console::reason;
use rana_machine::driver::{self, Mode};
use rana_machine::source::{Source, Sources};
use rana_machine::{doc, fmt, project};
use std::io::Read;

/// Takes the options that are in `known` from the arguments. Returns which of them were there, and the files.
fn options<const N: usize>(args: Vec<String>, known: [&str; N], usage: &str) -> Result<([bool; N], Vec<String>), Stop> {
    let given = known.map(|o| args.iter().any(|a| a == o));
    let files: Vec<String> = args.into_iter().filter(|a| !known.contains(&a.as_str())).collect();
    match files.iter().find(|f| f.starts_with('-')) {
        Some(f) => Err(refuse("E0801", &format!("unknown option: {f}"), Some(usage))),
        None => Ok((given, files)),
    }
}

/// Rewrites the files, or formats standard input to standard output. `--check` prints the names of the files that need
/// formatting, and the exit code is 1 if there are any.
pub fn format(args: Vec<String>) -> Done {
    let ([check], files) = options(args, ["--check"], "usage: rana fmt [--check] [FILE...]")?;
    let mut sources = Sources::default();
    let mut formatted = |name: &str, text: &str| {
        let number = sources.add(Source::new(name, text));
        project::parse_alone(&sources, number, false).map_err(|e| Stop::error(&e, &sources))?;
        Ok(fmt::format(text))
    };
    let mut is_needed = false;
    if files.is_empty() {
        let mut bytes = Vec::new();
        let _ = std::io::stdin().read_to_end(&mut bytes);
        let mut sources = Sources::default();
        let text = project::decode("<stdin>", &bytes, &mut sources).map_err(|e| Stop::error(&e, &sources))?;
        let new = formatted("<stdin>", &text)?;
        if !check {
            print(&new);
        } else if new != text {
            is_needed = true;
            println("<stdin>");
        }
    }
    for file in files {
        let text = files::read_file(&file, &mut Sources::default())?;
        let new = formatted(&file, &text)?;
        if new == text {
            continue;
        }
        if check {
            is_needed = true;
            println(&file);
        } else if let Err(e) = std::fs::write(&file, new) {
            return Err(refuse("E0803", &format!("cannot write the file: {file}: {}", reason(&e)), None));
        }
    }
    Ok(i32::from(is_needed))
}

pub fn document(args: Vec<String>) -> Done {
    let usage = "usage: rana doc [--prelude] [--with-private] [FILE...]";
    let ([of_prelude, with_private], files) = options(args, ["--prelude", "--with-private"], usage)?;
    let prelude = rana_prelude::prelude();
    if of_prelude {
        let text = doc::of_prelude(&prelude, with_private).map_err(|e| Stop::error(&e, &driver::sources()))?;
        print(&text);
        return Ok(0);
    }
    let mut sources = driver::sources();
    let base = files.first().map_or(".".to_string(), |f| folder_of(f));
    let files = if files.is_empty() {
        if let Some(warning) = project::old_extension(".", true) {
            eprintln(&warning);
        }
        project::files_in(".", ".rana")
    } else {
        files
    };
    let case = Case::new(files::read(files, &mut sources)?, &base, Mode::Check);
    // only the error is shown, without the warnings
    let text = doc::of_program(&prelude, &case, with_private, &mut sources).map_err(|f| Stop::error(&f.error, &sources))?;
    print(&text);
    Ok(0)
}
