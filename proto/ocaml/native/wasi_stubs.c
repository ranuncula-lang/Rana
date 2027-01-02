/* The system calls that WASI needs and the Unix library does not have: those that take a name in an open folder. None
   of them follows a symbolic link (Wasi.walk in ../host does, one step at a time). The name "" is the descriptor itself. */
#define _GNU_SOURCE
#define CAML_INTERNALS
#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/io.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/unixsupport.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifndef O_PATH
#define O_PATH O_RDONLY
#endif

#define TRY(call) if ((call) == -1) caml_uerror("wasi", Nothing)
static int folder(value fd) { return Int_val(fd) < 0 ? AT_FDCWD : Int_val(fd); }

/* oflags and fdflags: the bits of WASI; access: see only_walk in ../host/wasi.ml */
value rana_wasi_open(value fd, value name, value oflags, value fdflags, value access) {
  static const int accesses[] = {O_PATH, O_RDONLY, O_WRONLY, O_RDWR}, o[] = {O_CREAT, O_DIRECTORY, O_EXCL, O_TRUNC},
    d[] = {O_APPEND, O_DSYNC, O_NONBLOCK, O_SYNC, O_SYNC};
  int f = O_NOFOLLOW | O_CLOEXEC | O_NOCTTY | accesses[Int_val(access)], r;
  for (int i = 0; i < 4; i++) if (Int_val(oflags) >> i & 1) f |= o[i];
  for (int i = 0; i < 5; i++) if (Int_val(fdflags) >> i & 1) f |= d[i];
  TRY(r = openat(folder(fd), String_val(name), f, 0666));
  return Val_int(r);
}

static void put(unsigned char *p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = v >> (8 * i); }
static uint64_t nanoseconds(struct timespec t) { return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec; }
/* __wasi_filetype_t */
static int type(mode_t m) { return S_ISREG(m) ? 4 : S_ISDIR(m) ? 3 : S_ISLNK(m) ? 7 : S_ISCHR(m) ? 2 : S_ISBLK(m) ? 1 : 0; }

#ifdef __APPLE__
#define st_atim st_atimespec
#define st_mtim st_mtimespec
#define st_ctim st_ctimespec
#endif
/* the bytes of a __wasi_filestat_t */
value rana_wasi_stat(value fd, value name) {
  struct stat s;
  TRY(*String_val(name) ? fstatat(folder(fd), String_val(name), &s, AT_SYMLINK_NOFOLLOW) : fstat(Int_val(fd), &s));
  unsigned char b[64] = {0};
  put(b, s.st_dev);
  put(b + 8, s.st_ino);
  b[16] = type(s.st_mode);
  put(b + 24, s.st_nlink);
  put(b + 32, s.st_size);
  put(b + 40, nanoseconds(s.st_atim));
  put(b + 48, nanoseconds(s.st_mtim));
  put(b + 56, nanoseconds(s.st_ctim));
  return caml_alloc_initialized_string(sizeof b, (char *)b);
}

value rana_wasi_readlink(value fd, value name) {
  char b[4097];
  ssize_t n;
  TRY(n = readlinkat(folder(fd), String_val(name), b, sizeof b));
  return caml_alloc_initialized_string(n, b);
}

value rana_wasi_mkdir(value fd, value name) { TRY(mkdirat(folder(fd), String_val(name), 0777)); return Val_unit; }
value rana_wasi_unlink(value fd, value name, value dir) {
  TRY(unlinkat(folder(fd), String_val(name), Bool_val(dir) ? AT_REMOVEDIR : 0));
  return Val_unit;
}
value rana_wasi_rename(value fd, value a, value to, value b) {
  TRY(renameat(folder(fd), String_val(a), folder(to), String_val(b)));
  return Val_unit;
}
value rana_wasi_link(value fd, value a, value to, value b) {
  TRY(linkat(folder(fd), String_val(a), folder(to), String_val(b), 0));
  return Val_unit;
}
value rana_wasi_symlink(value target, value fd, value name) {
  TRY(symlinkat(String_val(target), folder(fd), String_val(name)));
  return Val_unit;
}

/* a time in nanoseconds, or -1: now, -2: as it is */
static struct timespec when(value v) {
  int64_t n = Int64_val(v);
  struct timespec t = {0, n == -1 ? UTIME_NOW : UTIME_OMIT};
  if (n >= 0) { t.tv_sec = n / 1000000000; t.tv_nsec = n % 1000000000; }
  return t;
}
value rana_wasi_utimes(value fd, value name, value atime, value mtime) {
  struct timespec t[2] = {when(atime), when(mtime)};
  TRY(*String_val(name) ? utimensat(folder(fd), String_val(name), t, AT_SYMLINK_NOFOLLOW) : futimens(Int_val(fd), t));
  return Val_unit;
}

/* the entries of a folder: (name, inode, type) */
value rana_wasi_entries(value fd) {
  CAMLparam0();
  CAMLlocal3(l, x, name);
  int own;
  TRY(own = openat(Int_val(fd), ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC));
  DIR *d = fdopendir(own);
  if (!d) { int e = errno; close(own); caml_unix_error(e, "wasi", Nothing); }
  l = Val_emptylist;
  for (struct dirent *e; (e = readdir(d));) {
    int t = e->d_type == DT_REG ? 4 : e->d_type == DT_DIR ? 3 : e->d_type == DT_LNK ? 7 : e->d_type == DT_CHR ? 2 : e->d_type == DT_BLK ? 1 : 0;
    struct stat s;
    if (e->d_type == DT_UNKNOWN && !fstatat(own, e->d_name, &s, AT_SYMLINK_NOFOLLOW)) t = type(s.st_mode);
    uint64_t ino = e->d_ino;
    name = caml_copy_string(e->d_name);
    x = caml_alloc_tuple(3);
    Store_field(x, 0, name);
    Store_field(x, 1, caml_copy_int64(ino));
    Store_field(x, 2, Val_int(t));
    name = x;
    x = caml_alloc(2, 0);
    Store_field(x, 0, name);
    Store_field(x, 1, l);
    l = x;
  }
  closedir(d);
  CAMLreturn(l);
}

/* nanoseconds of the clock 0 (realtime) or 1 (monotonic), or its resolution */
value rana_wasi_clock(value id, value resolution) {
  struct timespec t;
  clockid_t c = Int_val(id) ? CLOCK_MONOTONIC : CLOCK_REALTIME;
  TRY(Bool_val(resolution) ? clock_getres(c, &t) : clock_gettime(c, &t));
  return caml_copy_int64(nanoseconds(t));
}

/* the bytes of a channel that were read from the system and not taken yet */
value rana_wasi_buffered(value channel) {
  struct channel *c = Channel(channel);
  return Val_long(c->max - c->curr);
}
