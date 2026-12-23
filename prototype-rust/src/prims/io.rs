//! The operations of `Io` that the host does. Each returns its value; one that can fail returns a `Result`.

use crate::heap::Id;
use crate::machine::{fail, unsupported, Error, Frame, Host, Machine, Step, Val};
use crate::console::{reason, Console};
use crate::{path, room, text};
use super::add_escaped;
use std::io::ErrorKind;

/// A failure of the system.
enum Sys {
    NotFound,
    Denied,
    Other(String),
}

impl Sys {
    fn of(e: std::io::Error, path: &str) -> Sys {
        match e.kind() {
            ErrorKind::NotFound | ErrorKind::NotADirectory => Sys::NotFound,
            ErrorKind::PermissionDenied => Sys::Denied,
            _ => Sys::Other(format!("{path}: {}", reason(&e))),
        }
    }
}

impl Machine {
    fn give_result(&mut self, r: Result<Id, Id>) -> Step {
        let v = match r {
            Ok(x) => self.con(self.known.ok, &[x])?,
            Err(x) => self.con(self.known.err, &[x])?,
        };
        self.give(Val::Obj(v));
        Ok(())
    }

    fn give_io_error(&mut self, msg: &str) -> Step {
        let t = self.new_text(msg)?;
        let e = self.named("IoError", &[t])?;
        self.give_result(Err(e))
    }

    fn give_sys_error(&mut self, path: &str, e: Sys) -> Step {
        let name = match e {
            Sys::NotFound => "FileNotFound",
            Sys::Denied => "PermissionDenied",
            Sys::Other(msg) => return self.give_io_error(&msg),
        };
        let t = self.new_text(path)?;
        let e = self.named(name, &[t])?;
        self.give_result(Err(e))
    }

    fn give_done(&mut self, path: &str, r: std::io::Result<()>) -> Step {
        match r {
            Ok(()) => self.give_result(Ok(self.consts.unit)),
            Err(e) => self.give_sys_error(path, Sys::of(e, path)),
        }
    }

    pub(crate) fn console(&mut self) -> &mut Console {
        self.consoles.last_mut().unwrap()
    }
}

pub fn print(m: &mut Machine) -> Step {
    let s = m.s(0)?;
    m.console().out(&s)?;
    m.give_unit()
}

pub fn println(m: &mut Machine) -> Step {
    let s = m.s(0)? + "\n";
    m.console().out(&s)?;
    m.give_unit()
}

pub fn eprint(m: &mut Machine) -> Step {
    let s = m.s(0)?;
    m.console().err(&s)?;
    m.give_unit()
}

pub fn eprintln(m: &mut Machine) -> Step {
    let s = m.s(0)? + "\n";
    m.console().err(&s)?;
    m.give_unit()
}

pub fn trace(m: &mut Machine) -> Step {
    let s = m.s(0)? + "\n";
    m.console().err(&s)?;
    m.force_arg(1)
}

pub fn read_line(m: &mut Machine) -> Step {
    let Some(mut line) = m.console().read_line()? else { return m.give_maybe(None) };
    if line.ends_with(b"\n") {
        line.pop();
        if line.ends_with(b"\r") {
            line.pop();
        }
    }
    let t = m.new_text(&String::from_utf8_lossy(&line))?;
    m.give_maybe(Some(t))
}

pub fn read_all(m: &mut Machine) -> Step {
    let all = m.console().read_all()?;
    m.give_text(&String::from_utf8_lossy(&all))
}

pub fn read_all_bytes(m: &mut Machine) -> Step {
    let all = m.console().read_all()?;
    m.give_bytes(&all)
}

pub fn args(m: &mut Machine) -> Step {
    let args = m.program_args.clone();
    m.give_texts(&args)
}

pub fn exit(m: &mut Machine) -> Step {
    let code = match m.arg(0) {
        Val::Int(n @ 0..=255) => n as i32,
        _ => 1,
    };
    Err(Box::new(Error::Exit(code)))
}

/// A `Fail` that nothing handled reached the entry.
pub fn entry_failed(m: &mut Machine) -> Step {
    let s = format!("failed: {}\n", m.s(0)?);
    m.console().err(&s)?;
    Err(Box::new(Error::Exit(1)))
}

pub fn act_failed(m: &mut Machine) -> Step {
    let Val::Int(prim) = m.arg(0) else { unreachable!() };
    let e = m.display(m.heap.slot(m.args, 1))?;
    fail(format!("`{}` failed: {e}", m.prims[prim as usize].name))
}

// ---------------- files ----------------

pub fn read_file(m: &mut Machine) -> Step {
    let p = m.s(0)?;
    match std::fs::read(&p) {
        Err(e) => m.give_sys_error(&p, Sys::of(e, &p)),
        Ok(b) => match String::from_utf8(b) {
            Err(_) => m.give_io_error(&format!("{p}: not valid UTF-8")),
            Ok(s) => {
                let t = m.new_text(&s)?;
                m.give_result(Ok(t))
            }
        },
    }
}

pub fn read_bytes(m: &mut Machine) -> Step {
    let p = m.s(0)?;
    match std::fs::read(&p) {
        Err(e) => m.give_sys_error(&p, Sys::of(e, &p)),
        Ok(b) => {
            let b = m.new_bytes(&b)?;
            m.give_result(Ok(b))
        }
    }
}

pub fn write_file(m: &mut Machine) -> Step {
    let p = m.s(0)?;
    let r = std::fs::write(&p, m.s(1)?);
    m.give_done(&p, r)
}

pub fn write_bytes(m: &mut Machine) -> Step {
    let p = m.s(0)?;
    let r = std::fs::write(&p, m.b(1)?);
    m.give_done(&p, r)
}

pub fn remove_file(m: &mut Machine) -> Step {
    let p = m.s(0)?;
    if path::is_dir(&p) {
        return m.give_io_error(&format!("{p}: is a folder (io.remove-file only removes files)"));
    }
    let r = std::fs::remove_file(&p);
    m.give_done(&p, r)
}

pub fn make_dir(m: &mut Machine) -> Step {
    let p = m.s(0)?;
    match std::fs::create_dir(&p) {
        Err(e) if e.kind() == ErrorKind::AlreadyExists => {
            if path::is_dir(&p) {
                m.give_result(Ok(m.consts.unit))
            } else {
                m.give_io_error(&format!("{p}: a file with the same name exists"))
            }
        }
        r => m.give_done(&p, r),
    }
}

fn names(p: &str) -> Result<Vec<String>, Sys> {
    if path::exists(p) && !path::is_dir(p) {
        return Err(Sys::Other(format!("{p}: not a folder")));
    }
    let mut out = Vec::new();
    for e in std::fs::read_dir(p).map_err(|e| Sys::of(e, p))? {
        let name = e.map_err(|e| Sys::of(e, p))?.file_name();
        out.push(name.into_string().map_err(|_| Sys::Other(format!("{p}: contains a name that is not valid UTF-8")))?);
    }
    out.sort();
    Ok(out)
}

pub fn list_dir(m: &mut Machine) -> Step {
    let p = m.s(0)?;
    match names(&p) {
        Err(e) => m.give_sys_error(&p, e),
        Ok(names) => {
            let l = m.texts(&names)?;
            m.give_result(Ok(l))
        }
    }
}

pub fn exists(m: &mut Machine) -> Step {
    let r = path::exists(&m.s(0)?);
    m.give_bool(r)
}

pub fn is_file(m: &mut Machine) -> Step {
    let r = std::path::Path::new(&m.s(0)?).is_file();
    m.give_bool(r)
}

pub fn is_dir(m: &mut Machine) -> Step {
    let r = path::is_dir(&m.s(0)?);
    m.give_bool(r)
}

pub fn current_dir(m: &mut Machine) -> Step {
    match std::env::current_dir() {
        Ok(p) => m.give_text(&p.to_string_lossy()),
        Err(_) => unsupported("Io.current-dir on this host"),
    }
}

pub fn real_path(m: &mut Machine) -> Step {
    let p = m.s(0)?;
    match std::fs::canonicalize(&p).map(|p| p.into_os_string().into_string()) {
        Err(e) => m.give_sys_error(&p, Sys::of(e, &p)),
        Ok(Err(_)) => m.give_io_error(&format!("{p}: contains a name that is not valid UTF-8")),
        Ok(Ok(r)) => {
            let t = m.new_text(&r)?;
            m.give_result(Ok(t))
        }
    }
}

pub fn glob(m: &mut Machine) -> Step {
    let p = m.s(0)?;
    match path::glob(&p) {
        Ok(l) => {
            let l = m.texts(&l)?;
            m.give_result(Ok(l))
        }
        Err(dir) => match names(&dir) {
            Err(e) => m.give_sys_error(&dir, e),
            Ok(_) => m.give_io_error(&dir),
        },
    }
}

// ---------------- the system ----------------

pub fn env(m: &mut Machine) -> Step {
    let name = m.s(0)?;
    // `var_os` panics on such names
    let value = if name.is_empty() || name.contains(['=', '\0']) { None } else { std::env::var(name).ok() };
    m.give_maybe_text(value)
}

pub fn run(m: &mut Machine) -> Step {
    use std::process::{Command, Stdio};
    let (prog, args, input) = (m.s(0)?, m.list_of_texts(1)?, m.s(2)?);
    m.console().flush()?;
    let mut command = Command::new(&prog);
    command.args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = match command.spawn() {
        Ok(c) => c,
        Err(e) => return m.give_sys_error(&prog, Sys::of(e, &prog)),
    };
    let mut stdin = child.stdin.take().unwrap();
    let writer = std::thread::spawn(move || std::io::Write::write_all(&mut stdin, input.as_bytes()));
    let out = child.wait_with_output();
    let _ = writer.join();
    match out {
        Err(e) => m.give_sys_error(&prog, Sys::of(e, &prog)),
        Ok(o) => {
            #[cfg(unix)]
            let signal = std::os::unix::process::ExitStatusExt::signal(&o.status);
            #[cfg(not(unix))]
            let signal: Option<i32> = None;
            let code = m.new_int(o.status.code().unwrap_or(128 + signal.unwrap_or(0)) as i64)?;
            let out = m.new_text(&String::from_utf8_lossy(&o.stdout))?;
            let err = m.new_text(&String::from_utf8_lossy(&o.stderr))?;
            let r = m.named("Run", &[code, out, err])?;
            m.give_result(Ok(r))
        }
    }
}

#[cfg(target_arch = "wasm32")]
mod clock {
    use super::*;
    /// Without imports a wasm module has neither a clock nor random bytes.
    pub fn now(_: &mut Machine) -> Step {
        unsupported("Io.now on this host")
    }
    pub fn monotonic(_: &mut Machine) -> Step {
        unsupported("Io.monotonic on this host")
    }
    pub fn utc_offset(_: &mut Machine) -> Step {
        unsupported("Io.utc-offset on this host")
    }
    pub fn sleep(_: &mut Machine) -> Step {
        unsupported("Io.sleep on this host")
    }
    pub fn seed(_: &mut Machine) -> Step {
        unsupported("a random seed on this host")
    }
}

#[cfg(not(target_arch = "wasm32"))]
mod clock {
    use super::*;
    use crate::num::Q;
    use crate::prims::rng;
    use std::sync::OnceLock;
    use std::time::{Duration, Instant, SystemTime};

    pub fn now(m: &mut Machine) -> Step {
        let ms = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_millis());
        m.give(Val::Int(ms as i64));
        Ok(())
    }

    pub fn monotonic(m: &mut Machine) -> Step {
        static START: OnceLock<Instant> = OnceLock::new();
        let ns = START.get_or_init(Instant::now).elapsed().as_nanos();
        m.give_q(&Q::new(ns.into(), 1_000_000.into()))
    }

    /// The offset of the time zone of the environment now, in minutes; 0 if there is no such time zone.
    pub fn utc_offset(m: &mut Machine) -> Step {
        let zone = match std::env::var("TZ") {
            Ok(name) if !name.is_empty() => tz::TimeZone::from_posix_tz(&name),
            _ => tz::TimeZone::local(),
        };
        let seconds = zone.and_then(|z| Ok(z.find_current_local_time_type()?.ut_offset())).unwrap_or(0);
        m.give(Val::Int(seconds.div_euclid(60).into()));
        Ok(())
    }

    pub fn sleep(m: &mut Machine) -> Step {
        let ms = u64::try_from(m.q(0)?.trunc().max(0.into())).unwrap_or(u64::MAX);
        m.console().flush()?;
        std::thread::sleep(Duration::from_millis(ms));
        m.give_unit()
    }

    pub fn seed(m: &mut Machine) -> Step {
        use std::io::Read;
        let mut b = [0; 32];
        match std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b)) {
            Err(_) => unsupported("a random seed on this host"),
            Ok(()) => {
                let s = std::array::from_fn(|i| u64::from_le_bytes(b[8 * i..8 * i + 8].try_into().unwrap()));
                m.give_seed(if s == [0; 4] { rng::seed_of(0) } else { s })
            }
        }
    }
}
pub use clock::*;

// ---------------- Test.run-io ----------------

/// Run a computation whose standard input is a list of lines, and whose output is collected.
pub fn run_io(m: &mut Machine) -> Step {
    let mut input = m.join_texts(0, "\n")?;
    if m.elements(m.child(m.args, 0)).next().is_some() {
        input += "\n";
    }
    m.consoles.push(Console::captured(input.into_bytes(), true));
    m.push(Frame::Console)?;
    m.push_base(Host::Stdio)?;
    m.push(Frame::Exec)?;
    m.force_arg(1)
}

/// The value `v` is the result of the computation: give the lines of the output and the result.
pub fn end_run_io(m: &mut Machine) -> Step {
    let out = m.consoles.pop().unwrap().captured.unwrap();
    let v = m.object(m.v)?;
    let lines = m.texts(out.split_terminator('\n'))?;
    let pair = m.con(m.known.pair, &[lines, v])?;
    m.give(Val::Obj(pair));
    m.tmp.clear();
    Ok(())
}

/// The bytes of a text are UTF-8 already.
pub fn bytes_of_text(m: &mut Machine) -> Step {
    let s = m.s(0)?;
    m.give_bytes(s.as_bytes())
}

pub fn quote(m: &mut Machine) -> Step {
    let s = m.s(0)?;
    let mut out = "\"".to_string();
    add_escaped(&mut out, &s, |piece| {
        let quoted = text::quote(piece);
        quoted[1..quoted.len() - 1].to_string()
    })?;
    room::add(&mut out, "\"")?;
    m.give_text(&out)
}

