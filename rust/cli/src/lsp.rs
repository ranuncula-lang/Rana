//! `rana lsp`: a server for editors, which speaks the Language Server Protocol over standard input and output. It
//! has messages about errors, hover, go to definition, completion, formatting, and a fix for a missing `,`.
//!
//! - All sources of a folder are checked as one program, as `rana FOLDER` does. A source that is alone in its folder,
//!   or whose name starts with `_`, is a program of its own.
//! - Files that the editor has open are read as they are there.
//! - A check waits until no message has come for some time (`--delay SECONDS`), or until its result is asked for.

mod names;
mod text;
mod unit;

use crate::output::{eprintln, print};
use crate::Done;
use names::{Initial, Names};
use rana_machine::message::Json;
use rana_machine::object;
use rana_machine::driver::Prelude;
use rana_machine::project::{self, VERSION};
use rana_machine::source::{Source, Sources};
use rana_machine::fmt;
use std::cell::OnceCell;
use std::collections::{BTreeSet, HashMap};
use std::io::{BufRead, Read};
use std::ops::ControlFlow;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::rc::Rc;
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, Instant};
use text::{path_of, uri_of, Encoding};
use unit::Unit;

const PARSE_ERROR: i32 = -32700;
const UNKNOWN_METHOD: i32 = -32601;
const INTERNAL_ERROR: i32 = -32603;

pub fn serve(args: &[String]) -> Done {
    let delay = match args {
        [option, seconds, ..] if option == "--delay" => seconds.parse().ok().and_then(|s| Duration::try_from_secs_f64(s).ok()),
        _ => None,
    };
    let delay = delay.unwrap_or(Duration::from_millis(300));
    let (sender, inputs) = channel();
    std::thread::spawn(move || receive(&mut std::io::stdin().lock(), &sender));
    let prelude = rana_prelude::prelude();
    let mut server = Server {
        prelude: &prelude,
        initial: OnceCell::new(),
        files: Files::default(),
        changed: BTreeSet::new(),
        units: HashMap::new(),
        published: HashMap::new(),
        encoding: Encoding::Utf16,
        is_shut_down: false,
    };
    loop {
        match next(&inputs, delay, !server.changed.is_empty()) {
            Next::Input(Input::Message(body)) => {
                if let ControlFlow::Break(code) = server.receive(&body) {
                    return Ok(code);
                }
            }
            Next::Input(Input::Invalid) => {
                respond_error(&Json::Null, PARSE_ERROR, "parse error: missing or invalid Content-Length");
            }
            Next::Pause => server.check_changed(),
            Next::End => return Ok(server.exit_code()),
        }
    }
}

// ---------------- messages ----------------

enum Input {
    Message(String),
    /// headers without a valid `Content-Length`
    Invalid,
}

enum Next {
    Input(Input),
    /// nothing came for the time of the delay
    Pause,
    End,
}

fn next(inputs: &Receiver<Input>, delay: Duration, is_waiting: bool) -> Next {
    if !is_waiting {
        return inputs.recv().map_or(Next::End, Next::Input);
    }
    match inputs.recv_timeout(delay) {
        Ok(input) => Next::Input(input),
        Err(RecvTimeoutError::Timeout) => Next::Pause,
        Err(RecvTimeoutError::Disconnected) => Next::End,
    }
}

/// Reads messages until the end of the input: headers, an empty line, and as many bytes as `Content-Length` says.
fn receive(input: &mut impl BufRead, sender: &Sender<Input>) -> Option<()> {
    loop {
        let mut length = None;
        loop {
            let mut line = Vec::new();
            input.read_until(b'\n', &mut line).ok().filter(|n| *n > 0)?;
            let line = String::from_utf8_lossy(&line);
            match line.trim_end().split_once(':') {
                Some((name, value)) if name.trim().eq_ignore_ascii_case("content-length") => {
                    length = length.or(Some(value.trim().parse::<u32>().ok()));
                }
                None if line.trim_end().is_empty() => break,
                _ => (),
            }
        }
        let Some(length) = length.flatten() else {
            sender.send(Input::Invalid).ok()?;
            continue;
        };
        let mut body = Vec::new();
        input.take(length.into()).read_to_end(&mut body).ok().filter(|n| *n == length as usize)?;
        sender.send(Input::Message(String::from_utf8_lossy(&body).into_owned())).ok()?;
    }
}

fn send(message: &Json) {
    let body = message.to_string();
    print(&format!("Content-Length: {}\r\n\r\n{body}", body.len()));
}

fn respond(id: &Json, result: Json) {
    send(&object! { "jsonrpc": "2.0", "id": id.clone(), "result": result });
}

fn respond_error(id: &Json, code: i32, msg: &str) {
    let error = object! { "code": Json::Num(code.to_string()), "message": msg };
    send(&object! { "jsonrpc": "2.0", "id": id.clone(), "error": error });
}

fn publish(path: &str, messages: Vec<Json>) {
    let params = object! { "uri": uri_of(path), "diagnostics": messages };
    send(&object! { "jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": params });
}

// ---------------- the server ----------------

#[derive(Default)]
pub struct Files {
    /// the texts of the files that the editor has open, by path
    pub open: HashMap<String, String>,
}

impl Files {
    /// The text of a file as the editor has it. A file that cannot be read is empty.
    pub fn text(&self, path: &str) -> String {
        let read = || String::from_utf8_lossy(&std::fs::read(path).unwrap_or_default()).into_owned();
        self.open.get(path).cloned().unwrap_or_else(read)
    }
}

struct Server<'a> {
    prelude: &'a Prelude,
    /// made when it is first used
    initial: OnceCell<Initial>,
    files: Files,
    /// the files that changed since their last check
    changed: BTreeSet<String>,
    /// the result of the last check of each file
    units: HashMap<String, Rc<Unit>>,
    /// the files that got messages when a file was checked
    published: HashMap<String, Vec<String>>,
    encoding: Encoding,
    is_shut_down: bool,
}

/// The path of the file that a request is about.
fn file_of(params: &Json) -> String {
    path_of(params.at(&["textDocument", "uri"]).text().unwrap_or_default())
}

impl Server<'_> {
    fn exit_code(&self) -> i32 {
        i32::from(!self.is_shut_down)
    }

    /// Handles a message. `Break`: the server ends with this exit code. No other message ends it.
    fn receive(&mut self, body: &str) -> ControlFlow<i32> {
        let message = match Json::parse(body) {
            Ok(message) => message,
            Err(e) => {
                respond_error(&Json::Null, PARSE_ERROR, &format!("parse error: {e}"));
                return ControlFlow::Continue(());
            }
        };
        catch_unwind(AssertUnwindSafe(|| self.handle(&message))).unwrap_or_else(|_| {
            if *message.get("id") != Json::Null {
                respond_error(message.get("id"), INTERNAL_ERROR, "internal error");
            }
            ControlFlow::Continue(())
        })
    }

    fn handle(&mut self, message: &Json) -> ControlFlow<i32> {
        let (id, params) = (message.get("id"), message.get("params"));
        match message.get("method").text().unwrap_or_default() {
            "initialize" => {
                let offered = params.at(&["capabilities", "general", "positionEncodings"]).items();
                let has_utf8 = offered.iter().any(|e| e.text() == Some("utf-8"));
                self.encoding = if has_utf8 { Encoding::Utf8 } else { Encoding::Utf16 };
                respond(id, self.capabilities());
            }
            "initialized" => (),
            "shutdown" => {
                self.is_shut_down = true;
                respond(id, Json::Null);
            }
            "exit" => return ControlFlow::Break(self.exit_code()),
            "textDocument/didOpen" => {
                let path = file_of(params);
                let text = params.at(&["textDocument", "text"]).text().unwrap_or_default();
                self.files.open.insert(path.clone(), text.to_string());
                self.changed.remove(&path);
                self.check(&path);
            }
            "textDocument/didChange" => {
                let last = params.get("contentChanges").items().last();
                if let Some(text) = last.and_then(|change| change.get("text").text()) {
                    self.files.open.insert(file_of(params), text.to_string());
                    self.changed.insert(file_of(params));
                }
            }
            "textDocument/didSave" => {
                self.changed.insert(file_of(params));
            }
            "textDocument/didClose" => {
                self.files.open.remove(&file_of(params));
                self.changed.remove(&file_of(params));
            }
            "textDocument/hover" => respond(id, self.about_name(params, |names, unit, path, at| names.hover(unit, path, at))),
            "textDocument/definition" => {
                respond(id, self.about_name(params, |names, unit, path, at| names.definition(unit, path, at)));
            }
            "textDocument/completion" => {
                respond(id, self.about_name(params, |names, unit, path, at| names.completion(unit, path, at)));
            }
            "textDocument/formatting" => respond(id, self.formatting(&file_of(params))),
            "textDocument/codeAction" => respond(id, code_actions(params)),
            _ if *id == Json::Null => (),
            method => respond_error(id, UNKNOWN_METHOD, &format!("method not found: {method}")),
        }
        ControlFlow::Continue(())
    }

    fn capabilities(&self) -> Json {
        let encoding = if self.encoding == Encoding::Utf8 { "utf-8" } else { "utf-16" };
        object! {
            "capabilities": object! {
                "positionEncoding": encoding,
                // each change has the whole text
                "textDocumentSync": object! { "openClose": true, "change": 1, "save": true },
                "hoverProvider": true,
                "definitionProvider": true,
                "completionProvider": object! { "triggerCharacters": vec![".".into()] },
                "documentFormattingProvider": true,
                "codeActionProvider": object! { "codeActionKinds": vec!["quickfix".into()] },
            },
            "serverInfo": object! { "name": "rana", "version": VERSION },
        }
    }

    // ---- checks ----

    fn check_changed(&mut self) {
        for path in std::mem::take(&mut self.changed) {
            self.check(&path);
        }
    }

    /// Checks the program that a file belongs to, and sends the messages for all its files.
    fn check(&mut self, path: &str) {
        let start = Instant::now();
        let unit::Checked { messages, unit } = unit::check(self.prelude, &self.files, path, self.encoding);
        // after a syntax error, the names are those of the check before
        if let Some(mut unit) = unit {
            let is_error = |m: &Json| *m.get("severity") == Json::from(1);
            if messages.iter().any(|(_, messages)| messages.iter().any(is_error)) {
                if let Some(old) = self.units.get(path) {
                    unit.keep_types_of(old);
                }
            }
            let unit = Rc::new(unit);
            for path in unit.paths() {
                self.units.insert(path.clone(), unit.clone());
            }
        }
        let paths = messages.iter().map(|(path, _)| path.clone()).collect();
        let before = self.published.insert(path.to_string(), paths).unwrap_or_default();
        for old in before.iter().filter(|old| !messages.iter().any(|(path, _)| path == *old)) {
            publish(old, Vec::new());
        }
        for (path, messages) in messages {
            publish(&path, messages);
        }
        if std::env::var_os("RANA_LSP_LOG").is_some() {
            eprintln(&format!("rana lsp: checked {path} in {:.1} ms", start.elapsed().as_secs_f64() * 1e3));
        }
    }

    // ---- answers ----

    /// Answers a request about a place in a file, from the result of a check of the file as it is now.
    fn about_name(&mut self, params: &Json, answer: impl Fn(&Names, Option<&Unit>, &str, usize) -> Json) -> Json {
        self.check_changed();
        let path = file_of(params);
        let offset = self.encoding.offset(&Source::new(&path, &self.files.text(&path)), params.get("position"));
        let initial = self.initial.get_or_init(|| Initial::new(self.prelude));
        let names = Names { files: &self.files, initial, encoding: self.encoding };
        answer(&names, self.units.get(&path).map(|unit| &**unit), &path, offset)
    }

    /// As `rana fmt`. A text with a syntax error is not formatted.
    fn formatting(&self, path: &str) -> Json {
        let text = self.files.text(path);
        let mut sources = Sources::default();
        let number = sources.add(Source::new(path, &text));
        if project::parse_alone(&sources, number, false).is_err() {
            return Json::Null;
        }
        let new = fmt::format(&text);
        if new == text {
            return Json::List(Vec::new());
        }
        let source = sources.get(number);
        vec![object! { "range": self.encoding.range(source, 0, source.len()), "newText": new }].into()
    }
}

/// The fix for a missing `,` (E0119): it is inserted where the error is.
fn code_actions(params: &Json) -> Json {
    let uri = params.at(&["textDocument", "uri"]).text().unwrap_or_default();
    let is_fixable = |error: &&Json| error.get("code").text() == Some("E0119");
    let action = |error: &Json| {
        let place = error.at(&["range", "start"]);
        let edit = object! { "range": object! { "start": place.clone(), "end": place.clone() }, "newText": "," };
        object! {
            "title": "Insert `,`",
            "kind": "quickfix",
            "diagnostics": vec![error.clone()],
            "isPreferred": true,
            "edit": object! { "changes": Json::Object(vec![(uri.to_string(), vec![edit].into())]) },
        }
    };
    let errors = params.at(&["context", "diagnostics"]).items();
    errors.iter().filter(is_fixable).map(action).collect::<Vec<_>>().into()
}
