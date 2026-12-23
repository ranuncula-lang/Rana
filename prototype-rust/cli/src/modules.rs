//! Runs the wasm modules of `extern` with the interpreter wasmi (`platform/ChicoryInstance.scala`). Nothing here runs
//! before the first call.
//!
//! The arguments go to memory that the module gives with `alloc`. The function returns the place of two numbers, the
//! place and the length of the result. `dealloc`, if there is one, gets both areas back.

use rana_machine::console::{Console, WriteError};
use rana_machine::external::{Answer, Host, Request};
use std::collections::{hash_map::Entry, HashMap};
use std::io::{self, Read, Write};
use std::sync::{Arc, Mutex};
use wasmi::{Caller, CompilationMode, Config, Engine, Instance, Linker, Memory, Module, Store, WasmParams, WasmResults};
use wasmi_wasi::wasi_common::pipe::{ReadPipe, WritePipe};
use wasmi_wasi::wasi_common::snapshots::preview_1::types::{Errno, Fd, Filetype, Lookupflags};
use wasmi_wasi::wasi_common::snapshots::preview_1::wasi_snapshot_preview1::{self as wasi, WasiSnapshotPreview1};
use wasmi_wasi::{ambient_authority, Dir, WasiCtx, WasiCtxBuilder};
use wiggle::{run_in_dummy_executor, GuestMemory, GuestPtr};

const WASI: &str = "wasi_snapshot_preview1";

#[derive(Default)]
pub struct WasmModules {
    /// made for the first call
    engine: Option<Engine>,
    /// by the numbers of the modules
    loaded: HashMap<usize, Loaded>,
}

struct Loaded {
    module: Module,
    has_imports: bool,
    /// for the functions that return computations, and for all functions of a module with imports
    kept: Option<Running>,
}

/// An instance of a module.
struct Running {
    store: Store<WasiCtx>,
    instance: Instance,
    console: SharedConsole,
}

impl Host for WasmModules {
    fn call(&mut self, request: Request, console: &mut Console) -> Answer {
        match self.run(&request, console) {
            Ok(bytes) => Answer::Bytes(bytes),
            Err(e) => match e.i32_exit_status() {
                Some(code) => Answer::Exit(code),
                None => Answer::Trap(e.to_string()),
            },
        }
    }
}

impl WasmModules {
    fn run(&mut self, request: &Request, console: &mut Console) -> Result<Vec<u8>, wasmi::Error> {
        let engine = self.engine.get_or_insert_with(|| {
            let mut config = Config::default();
            // a function is translated when it is called first
            config.compilation_mode(CompilationMode::LazyTranslation);
            Engine::new(&config)
        });
        let loaded = match self.loaded.entry(request.module) {
            Entry::Occupied(known) => known.into_mut(),
            Entry::Vacant(new) => {
                let module = Module::new(engine, &request.file.bytes)?;
                let has_imports = module.imports().len() > 0;
                new.insert(Loaded { module, has_imports, kept: None })
            }
        };
        if !request.is_io && !loaded.has_imports {
            return Running::start(&loaded.module, request, console)?.call(request, console);
        }
        if loaded.kept.is_none() {
            loaded.kept = Some(Running::start(&loaded.module, request, console)?);
        }
        loaded.kept.as_mut().expect("the instance").call(request, console)
    }
}

impl Running {
    /// Makes an instance and calls `_initialize`, if the module has it.
    fn start(module: &Module, request: &Request, console: &mut Console) -> Result<Running, wasmi::Error> {
        let mut linker = Linker::new(module.engine());
        let shared = SharedConsole::default();
        let mut context = WasiCtxBuilder::new();
        if module.imports().any(|i| i.module() == WASI) {
            wasmi_wasi::add_to_linker(&mut linker, |context: &mut WasiCtx| context).map_err(other)?;
            // the one of the library refuses numbers from 126
            linker.allow_shadowing(true);
            linker.func_wrap(WASI, "proc_exit", |code: i32| Err::<(), _>(wasmi::Error::i32_exit(code)))?;
            linker.func_wrap(WASI, "path_unlink_file", remove_file)?;
            shared.give_streams(&mut context);
            add_environment(&mut context, request).map_err(other)?;
        }
        let mut store = Store::new(module.engine(), context.build());
        let instance = linker.instantiate_and_start(&mut store, module)?;
        let mut running = Running { store, instance, console: shared };
        if running.instance.get_func(&running.store, "_initialize").is_some() {
            running.with_console(console, |r| r.function::<(), ()>("_initialize", ()))?;
        }
        Ok(running)
    }

    fn call(&mut self, request: &Request, console: &mut Console) -> Result<Vec<u8>, wasmi::Error> {
        self.with_console(console, |r| r.pass(request.function, request.bytes))
    }

    /// Lends the console of the program to the module.
    fn with_console<T>(&mut self, console: &mut Console, run: impl FnOnce(&mut Self) -> T) -> T {
        *self.console.lock() = std::mem::take(console);
        let result = run(self);
        *console = std::mem::take(&mut *self.console.lock());
        result
    }

    fn pass(&mut self, function: &str, args: &[u8]) -> Result<Vec<u8>, wasmi::Error> {
        let memory = self.instance.get_memory(&self.store, "memory").ok_or_else(|| wasmi::Error::new("the module does not export memory"))?;
        let len = args.len() as i32;
        let place: i32 = self.function("alloc", len)?;
        let outside = |what: &str| wasmi::Error::new(format!("{what} outside the memory"));
        memory.write(&mut self.store, address(place), args).map_err(|_| outside("the argument location is"))?;
        let result: i32 = self.function(function, (place, len))?;
        let mut numbers = [0; 8];
        memory.read(&self.store, address(result), &mut numbers).map_err(|_| outside("the result location is"))?;
        let [at, count] = [0, 4].map(|i| i32::from_le_bytes(numbers[i..i + 4].try_into().expect("4 bytes")));
        let bytes = self.bytes(memory, at, count).ok_or_else(|| outside("the result bytes are"))?;
        if self.instance.get_func(&self.store, "dealloc").is_some() {
            self.function::<_, ()>("dealloc", (place, len))?;
            self.function::<_, ()>("dealloc", (at, count))?;
        }
        Ok(bytes)
    }

    fn bytes(&self, memory: Memory, at: i32, count: i32) -> Option<Vec<u8>> {
        let end = address(at).checked_add(address(count))?;
        memory.data(&self.store).get(address(at)..end).map(<[u8]>::to_vec)
    }

    fn function<P: WasmParams, R: WasmResults>(&mut self, name: &str, params: P) -> Result<R, wasmi::Error> {
        self.instance.get_typed_func::<P, R>(&self.store, name)?.call(&mut self.store, params)
    }
}

/// An address is a number without a sign.
fn address(n: i32) -> usize {
    n as u32 as usize
}

fn other(e: impl std::fmt::Display) -> wasmi::Error {
    wasmi::Error::new(e.to_string())
}

/// `path_unlink_file` of the library, with one error for a folder on every system: macOS gives "not permitted" where
/// Linux gives "is a directory".
fn remove_file(mut caller: Caller<WasiCtx>, folder: i32, path: i32, len: i32) -> Result<i32, wasmi::Error> {
    let memory = caller.get_export("memory").and_then(|e| e.into_memory());
    let memory = memory.ok_or_else(|| wasmi::Error::new("the module does not export memory"))?;
    let (bytes, context) = memory.data_and_store_mut(&mut caller);
    let mut bytes = GuestMemory::Unshared(bytes);
    let removed = wasi::path_unlink_file(context, &mut bytes, folder, path, len);
    let result = run_in_dummy_executor(removed).map_err(other)?.map_err(other)?;
    if result != Errno::Perm as i32 {
        return Ok(result);
    }
    let path = GuestPtr::new((path as u32, len as u32));
    let status = context.path_filestat_get(&mut bytes, Fd::from(folder as u32), Lookupflags::empty(), path);
    let is_folder = run_in_dummy_executor(status).map_err(other)?.is_ok_and(|s| s.filetype == Filetype::Directory);
    Ok(if is_folder { Errno::Isdir as i32 } else { result })
}

/// The arguments and the variables that `Io.args` and `Io.env` give, and the current folder as `.`.
fn add_environment(context: &mut WasiCtxBuilder, request: &Request) -> Result<(), Box<dyn std::error::Error>> {
    context.arg(&request.file.name)?.args(request.args)?;
    for (name, value) in std::env::vars_os() {
        if let (Some(name), Some(value)) = (name.to_str(), value.to_str()) {
            context.env(name, value)?;
        }
    }
    context.preopened_dir(Dir::open_ambient_dir(".", ambient_authority())?, ".")?;
    Ok(())
}

/// The console of the program while a module runs. The library for WASI needs streams that it can share.
#[derive(Clone, Default)]
struct SharedConsole(Arc<Mutex<Console>>);

impl SharedConsole {
    fn lock(&self) -> std::sync::MutexGuard<'_, Console> {
        self.0.lock().expect("a console in use")
    }

    fn give_streams(&self, context: &mut WasiCtxBuilder) {
        let output = |to_error| Box::new(WritePipe::new(Output { console: self.clone(), to_error }));
        context.stdin(Box::new(ReadPipe::new(Input(self.clone())))).stdout(output(false)).stderr(output(true));
    }
}

struct Input(SharedConsole);

impl Read for Input {
    fn read(&mut self, to: &mut [u8]) -> io::Result<usize> {
        self.0.lock().read(to)
    }
}

struct Output {
    console: SharedConsole,
    to_error: bool,
}

impl Write for Output {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.console.lock().write(self.to_error, bytes).map(|()| bytes.len()).map_err(|e| match e {
            WriteError::BrokenPipe => io::ErrorKind::BrokenPipe.into(),
            WriteError::Other { msg, .. } => io::Error::other(msg),
            WriteError::NoRoom => io::ErrorKind::OutOfMemory.into(),
        })
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
