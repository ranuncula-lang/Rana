# WASI 0.1 (preview1) for extensions

These files come from Chicory's WASI module, com.dylibso.chicory:wasi 1.7.5
(https://github.com/dylibso/chicory, the sources jar on Maven Central), under the Apache License 2.0 (`LICENSE`).

Changes made for Rana:

- The package is `rana.platform.wasi`; the annotations for Chicory's annotation processor are removed (the
  generated `WasiPreview1_ModuleFactory` is kept as it was generated) and `module-info.java` is left out.
- Files are used through the C library (`Posix`, with `java.lang.foreign`; `java.nio.file` has no calls that start from
  an open folder). Linux and macOS; elsewhere these calls give ENOTSUP. macOS has not been tested.
- Paths are resolved as wasmtime (cap-std) resolves them (`Folders`): a path is walked one name at a time, from an open
  folder to the next, and no system call follows a link. Absolute paths are refused, `..` stops at the folder of the
  descriptor, and symbolic links met on the way, or at the end when followed, must hold a relative path that stays
  inside. A path that would leave the folder gives EPERM, also if something replaces a folder by a link meanwhile.
  Chicory resolved a link's target against the process's folder and did not check where it led.
- An error of the system has its own number (Chicory: EIO for most).
- `path_rename` uses renameat(2) (Chicory's options are refused by the default file system).
- `path_symlink` stores the path as given; an absolute one is refused (EPERM).
- `path_readlink` returns the whole path the link holds (Chicory returned its last part); an absolute one gives
  EPERM.
- `fd_readdir` gives the type of a link, not of what it names, and lists the folder once, at its first call.

`Posix` and `Folders` are new; every other change is marked with a comment starting `Rana:`.
