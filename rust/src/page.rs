//! What `Io` does when Rana runs in a page. There are no files, no environment and no other programs. The clock and random
//! bytes are outside of the wasm module, which has no imports: the machine stops and says what it needs (`Machine::ask`).

use crate::external::{Answer, Waiting};
use crate::machine::{fail, Machine, Mode, Step, Val};
use crate::num::Q;
use crate::prims::rng;

/// What the machine asks for. The answer to the first three is a `f64` in 8 bytes, the lowest first.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Ask {
    /// the milliseconds since 1970
    Now,
    /// the milliseconds since some moment
    Monotonic,
    /// the offset of the time zone now, in minutes
    UtcOffset,
    /// `RANDOM_BYTES` bytes
    Random,
    /// to go on after so many milliseconds; the answer is empty
    Sleep(f64),
}

pub const RANDOM_BYTES: usize = 32;

fn ask(m: &mut Machine, ask: Ask) -> Step {
    m.waiting = Some(Waiting::Ask(ask));
    m.mode = Mode::Wait;
    Ok(())
}

impl Machine {
    /// The program runs in a page.
    pub fn use_page(&mut self) {
        self.is_page = true;
        for prim in &mut self.prims {
            prim.call = match prim.name {
                "Io.now" => |m| ask(m, Ask::Now),
                "Io.monotonic" => |m| ask(m, Ask::Monotonic),
                "Io.utc-offset" => |m| ask(m, Ask::UtcOffset),
                "#Io.seed" => |m| ask(m, Ask::Random),
                "#Io.sleep" => |m| {
                    let ms = m.q(0)?.trunc().max(0.into());
                    ask(m, Ask::Sleep(u32::try_from(ms).unwrap_or(u32::MAX).into()))
                },
                "Io.current-dir" => |m| m.give_text("/"),
                "Io.env" => |m| m.give_maybe(None),
                "Io.exists?" | "Io.file?" | "Io.dir?" => |m| m.give_bool(false),
                "Io.read-file" | "Io.read-bytes" | "Io.write-file" | "Io.write-bytes" | "Io.remove-file"
                | "Io.make-dir" | "Io.list-dir" | "Io.real-path" | "Io.glob" | "Io.run" => |m| {
                    let path = m.s(0)?;
                    m.give_io_error(&format!("{path}: not available in the browser version"))
                },
                _ => continue,
            };
        }
    }

    /// What the run waits for, if it is not the call of `Machine::request`.
    pub fn ask(&self) -> Option<Ask> {
        match self.waiting {
            Some(Waiting::Ask(ask)) => Some(ask),
            _ => None,
        }
    }

    pub(crate) fn take_page_answer(&mut self, ask: Ask, answer: Answer) -> Step {
        let bytes = match answer {
            Answer::Bytes(bytes) => bytes,
            Answer::Trap(why) => return fail(why),
            Answer::Exit(_) => unreachable!("only a module ends the program"),
        };
        let number = || f64::from_le_bytes(bytes[..].try_into().expect("a number"));
        match ask {
            Ask::Now | Ask::UtcOffset => {
                self.give(Val::Int(number().floor() as i64));
                Ok(())
            }
            Ask::Monotonic => {
                let ns = (number() * 1e6) as i64;
                self.give_q(&Q::new(ns.into(), 1_000_000.into()))
            }
            Ask::Random => {
                let bytes: [u8; RANDOM_BYTES] = bytes[..].try_into().expect("random bytes");
                self.give_seed(rng::seed_from(&bytes))
            }
            Ask::Sleep(_) => self.give_unit(),
        }
    }
}
