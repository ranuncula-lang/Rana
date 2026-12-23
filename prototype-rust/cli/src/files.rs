//! Reading the files that the command line names.

use crate::output::eprintln;
use crate::{refuse, Stop, USAGE};
use rana_machine::project;
use rana_machine::source::Sources;
use std::path::Path;

/// The names and the texts of files.
pub type Texts = Vec<(String, String)>;

pub fn read(files: Vec<String>, sources: &mut Sources) -> Result<Texts, Stop> {
    files.into_iter().map(|f| read_file(&f, sources).map(|text| (f, text))).collect()
}

pub fn read_file(file: &str, sources: &mut Sources) -> Result<String, Stop> {
    let bytes = std::fs::read(file).map_err(|e| {
        let reason = match e.kind() {
            std::io::ErrorKind::NotFound => "No such file or directory".to_string(),
            std::io::ErrorKind::PermissionDenied => "Permission denied".to_string(),
            _ => e.to_string(),
        };
        refuse("E0803", &format!("cannot read the file: {file}: {reason}"), None)
    })?;
    project::decode(file, &bytes, sources).map_err(|e| Stop::error(&e, sources))
}

/// The folder where the paths in a file start.
pub fn folder_of(file: &str) -> String {
    let folder = Path::new(file).parent().and_then(|p| p.to_str()).filter(|p| !p.is_empty());
    folder.unwrap_or(".").to_string()
}

/// The sources of a program, which is a file or a folder, and the folder where the paths in them start.
pub fn read_program(target: Option<&str>, sources: &mut Sources) -> Result<(Texts, String), Stop> {
    let target = target.unwrap_or(".");
    let is_folder = Path::new(target).is_dir();
    if let Some(warning) = project::old_extension(target, is_folder) {
        eprintln(&warning);
    }
    if !is_folder {
        return Ok((read(vec![target.to_string()], sources)?, folder_of(target)));
    }
    let texts = read(project::files_in(target, ".rana"), sources)?;
    if texts.is_empty() {
        return Err(refuse("E0804", "no .rana files to load", Some(USAGE)));
    }
    Ok((texts, target.to_string()))
}
