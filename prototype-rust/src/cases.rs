//! Reads the tests in `tests/cases`: a file, or a folder with several. Lines that start with `;; ` say how to run it.

use crate::diag::Error;
use crate::driver::Mode;
use crate::project::{decode, files_in, VERSION};
use crate::source::Sources;
use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;

pub struct Case {
    /// the names of the sources and their texts
    pub texts: Vec<(String, String)>,
    /// the folder where paths start
    pub base: String,
    pub mode: Mode,
    /// The wasm modules by path, from a host without files. Else they are read from files.
    pub modules: Option<GivenFiles>,
    /// The texts of files that an editor has open, by absolute path. Libraries are read from them first.
    pub open: HashMap<String, String>,
}

pub type GivenFiles = HashMap<String, Arc<[u8]>>;

impl Case {
    pub fn new(texts: Vec<(String, String)>, base: &str, mode: Mode) -> Self {
        Case { texts, base: base.to_string(), mode, modules: None, open: HashMap::new() }
    }
}

/// Reads the test at `path`. Sources get the version of Rana in place of `{VERSION}`.
pub fn read(path: &str, sources: &mut Sources) -> Result<Case, Error> {
    let is_folder = Path::new(path).is_dir();
    let files = if is_folder { files_in(path, ".rana") } else { vec![path.to_string()] };
    let short = VERSION.rsplit_once('.').map_or(VERSION, |(short, _)| short);
    let mut texts = Vec::new();
    for file in files {
        let bytes = std::fs::read(&file).map_err(|e| Error::internal(format!("{file}: {e}")))?;
        let text = decode(&file, &bytes, sources)?.replace("{VERSION}", VERSION).replace("{LANGUAGE_VERSION}", short);
        let name = Path::new(&file).file_name().map_or(file.clone(), |n| n.to_string_lossy().into_owned());
        texts.push((name, text));
    }
    let has = |line: &str| {
        let is_it = |l: &str| l.strip_prefix(";;; ").map_or(l, |_| &l[1..]) == line;
        texts.iter().any(|(_, text)| text.split('\n').any(is_it))
    };
    let mode = match () {
        () if has(";; mode: test") => Mode::Test,
        () if has(";; mode: check") => Mode::Check,
        () => Mode::Run,
    };
    let folder = Path::new(path).parent().map_or(".", |p| p.to_str().unwrap_or("."));
    let base = match folder {
        _ if is_folder => path,
        "" => ".",
        folder => folder,
    };
    Ok(Case::new(texts, base, mode))
}
