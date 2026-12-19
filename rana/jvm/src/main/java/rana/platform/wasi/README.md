# WASI 0.1 (preview1) for extensions

These files come from Chicory's WASI module, com.dylibso.chicory:wasi 1.7.5
(https://github.com/dylibso/chicory, the sources jar on Maven Central), under the Apache License 2.0 (`LICENSE`).

Changes made in Rana-Scala:

- The package is `rana.platform.wasi`; the annotations for Chicory's annotation processor are removed (the
  generated `WasiPreview1_ModuleFactory` is kept as it was generated) and `module-info.java` is left out.
- Paths are resolved as wasmtime (cap-std) resolves them (`resolveIn`): absolute paths are refused, `..` stops at
  the preopened folder, and symbolic links met on the way, or at the end when followed, must hold a relative
  path that stays inside the folder. A path that would leave it gives EPERM. Chicory resolved a link's target
  against the process's folder and did not check where it led.
- `path_rename` uses rename(2) (Chicory's options are refused by the default file system).
- `path_symlink` stores the path as given; an absolute one is refused (EPERM).
- `path_readlink` returns the whole path the link holds (Chicory returned its last part); an absolute one gives
  EPERM.

Every change is marked with a comment starting `Rana-Scala:`.
