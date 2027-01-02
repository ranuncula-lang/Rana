package rana.platform.wasi;

import static java.lang.foreign.ValueLayout.ADDRESS;
import static java.lang.foreign.ValueLayout.JAVA_BYTE;
import static java.lang.foreign.ValueLayout.JAVA_INT;
import static java.lang.foreign.ValueLayout.JAVA_LONG;
import static java.lang.foreign.ValueLayout.JAVA_SHORT;
import static java.nio.charset.StandardCharsets.UTF_8;

import java.io.IOException;
import java.lang.foreign.Arena;
import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemoryLayout;
import java.lang.foreign.MemoryLayout.PathElement;
import java.lang.foreign.MemorySegment;
import java.lang.foreign.StructLayout;
import java.lang.invoke.MethodHandle;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * Rana: the system calls of WASI's files. java.nio.file names a file by its whole path, which the system walks again at
 * each call; here every call takes a name in an open folder, and none follows a symbolic link (Folders.walk does, one
 * step at a time). The name "" is the descriptor itself.
 *
 * <p>The signatures are also in META-INF/native-image/org.ranuncula/rana/reachability-metadata.json ("foreign"): Native
 * Image makes the code of each when it builds.
 */
@SuppressWarnings("restricted")
final class Posix {
    private Posix() {}

    /** a call failed; the number is that of WASI */
    static final class Errno extends IOException {
        final WasiErrno errno;

        Errno(WasiErrno errno) {
            super(errno.name());
            this.errno = errno;
        }

        @Override
        public Throwable fillInStackTrace() {
            return this;
        }
    }

    // ---- the numbers of the system: Linux, and macOS (which no test has run on) ----

    private static final String OS = System.getProperty("os.name").toLowerCase(Locale.ROOT);
    private static final String ARCH = System.getProperty("os.arch");
    private static final boolean MAC = OS.startsWith("mac");
    private static final boolean SUPPORTED = (MAC || OS.equals("linux")) && ADDRESS.byteSize() == 8;
    /** these two have other numbers on Arm and PowerPC */
    private static final boolean ARM = ARCH.equals("aarch64") || ARCH.startsWith("ppc");

    static final int RDONLY = 0;
    static final int WRONLY = 1;
    static final int RDWR = 2;
    static final int CREAT = MAC ? 0x200 : 0x40;
    static final int EXCL = MAC ? 0x800 : 0x80;
    static final int TRUNC = MAC ? 0x400 : 0x200;
    static final int APPEND = MAC ? 0x8 : 0x400;
    static final int DSYNC = MAC ? 0x400000 : 0x1000;
    static final int SYNC = MAC ? 0x80 : 0x101000;
    static final int DIRECTORY = MAC ? 0x100000 : ARM ? 0x4000 : 0x10000;
    /** only to walk through a folder: that needs no right to list it */
    static final int PATH = MAC ? 0 : 0x200000;

    private static final int NOFOLLOW = MAC ? 0x100 : ARM ? 0x8000 : 0x20000;
    private static final int CLOEXEC = MAC ? 0x1000000 : 0x80000;
    private static final int NOCTTY = MAC ? 0x20000 : 0x100;
    private static final int AT_FDCWD = MAC ? -2 : -100;
    private static final int AT_SYMLINK_NOFOLLOW = MAC ? 0x20 : 0x100;
    private static final int AT_REMOVEDIR = MAC ? 0x80 : 0x200;
    private static final int AT_EMPTY_PATH = 0x1000;
    private static final long UTIME_NOW = MAC ? -1 : (1L << 30) - 1;
    private static final long UTIME_OMIT = MAC ? -2 : (1L << 30) - 2;

    private static WasiErrno number(int e) {
        switch (e) {
            case 1: return WasiErrno.EPERM;
            case 2: return WasiErrno.ENOENT;
            case 6: return WasiErrno.ENXIO;
            case 7: return WasiErrno.E2BIG;
            case 9: return WasiErrno.EBADF;
            case 12: return WasiErrno.ENOMEM;
            case 13: return WasiErrno.EACCES;
            case 16: return WasiErrno.EBUSY;
            case 17: return WasiErrno.EEXIST;
            case 18: return WasiErrno.EXDEV;
            case 19: return WasiErrno.ENODEV;
            case 20: return WasiErrno.ENOTDIR;
            case 21: return WasiErrno.EISDIR;
            case 22: return WasiErrno.EINVAL;
            case 23: return WasiErrno.ENFILE;
            case 24: return WasiErrno.EMFILE;
            case 25: return WasiErrno.ENOTTY;
            case 26: return WasiErrno.ETXTBSY;
            case 27: return WasiErrno.EFBIG;
            case 28: return WasiErrno.ENOSPC;
            case 29: return WasiErrno.ESPIPE;
            case 30: return WasiErrno.EROFS;
            case 31: return WasiErrno.EMLINK;
            case 32: return WasiErrno.EPIPE;
            default: break;
        }
        if (e == (MAC ? 35 : 11)) return WasiErrno.EAGAIN;
        if (e == (MAC ? 62 : 40)) return WasiErrno.ELOOP;
        if (e == (MAC ? 63 : 36)) return WasiErrno.ENAMETOOLONG;
        if (e == (MAC ? 66 : 39)) return WasiErrno.ENOTEMPTY;
        if (e == (MAC ? 69 : 122)) return WasiErrno.EDQUOT;
        if (e == (MAC ? 84 : 75)) return WasiErrno.EOVERFLOW;
        if (e == (MAC ? 45 : 95)) return WasiErrno.ENOTSUP;
        return WasiErrno.EIO;
    }

    // ---- calls ----

    private static final Linker LINKER = Linker.nativeLinker();
    private static final StructLayout STATE = Linker.Option.captureStateLayout();
    private static final long ERRNO = STATE.byteOffset(PathElement.groupElement("errno"));

    private static MethodHandle fn(String name, MemoryLayout result, MemoryLayout... args) {
        return make(name, FunctionDescriptor.of(result, args), Linker.Option.captureCallState("errno"));
    }

    private static MethodHandle make(String name, FunctionDescriptor type, Linker.Option... options) {
        var found = LINKER.defaultLookup().find(name);
        return found.isPresent() ? LINKER.downcallHandle(found.get(), type, options) : null;
    }

    /** a class of its own, so that an unknown system gets ENOTSUP and not an error of the class */
    private static final class C {
        static final MethodHandle openat =
                make("openat", FunctionDescriptor.of(JAVA_INT, JAVA_INT, ADDRESS, JAVA_INT, JAVA_INT),
                        Linker.Option.captureCallState("errno"), Linker.Option.firstVariadicArg(3));
        static final MethodHandle close = fn("close", JAVA_INT, JAVA_INT);
        static final MethodHandle read = fn("read", JAVA_LONG, JAVA_INT, ADDRESS, JAVA_LONG);
        static final MethodHandle write = fn("write", JAVA_LONG, JAVA_INT, ADDRESS, JAVA_LONG);
        static final MethodHandle pread = fn("pread", JAVA_LONG, JAVA_INT, ADDRESS, JAVA_LONG, JAVA_LONG);
        static final MethodHandle pwrite = fn("pwrite", JAVA_LONG, JAVA_INT, ADDRESS, JAVA_LONG, JAVA_LONG);
        static final MethodHandle lseek = fn("lseek", JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT);
        static final MethodHandle ftruncate = fn("ftruncate", JAVA_INT, JAVA_INT, JAVA_LONG);
        static final MethodHandle fsync = fn("fsync", JAVA_INT, JAVA_INT);
        static final MethodHandle fdatasync = fn(MAC ? "fsync" : "fdatasync", JAVA_INT, JAVA_INT);
        static final MethodHandle mkdirat = fn("mkdirat", JAVA_INT, JAVA_INT, ADDRESS, JAVA_INT);
        static final MethodHandle unlinkat = fn("unlinkat", JAVA_INT, JAVA_INT, ADDRESS, JAVA_INT);
        static final MethodHandle renameat = fn("renameat", JAVA_INT, JAVA_INT, ADDRESS, JAVA_INT, ADDRESS);
        static final MethodHandle linkat = fn("linkat", JAVA_INT, JAVA_INT, ADDRESS, JAVA_INT, ADDRESS, JAVA_INT);
        static final MethodHandle symlinkat = fn("symlinkat", JAVA_INT, ADDRESS, JAVA_INT, ADDRESS);
        static final MethodHandle readlinkat = fn("readlinkat", JAVA_LONG, JAVA_INT, ADDRESS, ADDRESS, JAVA_LONG);
        static final MethodHandle utimensat = fn("utimensat", JAVA_INT, JAVA_INT, ADDRESS, ADDRESS, JAVA_INT);
        static final MethodHandle futimens = fn("futimens", JAVA_INT, JAVA_INT, ADDRESS);
        static final MethodHandle fdopendir = fn(inode64("fdopendir"), ADDRESS, JAVA_INT);
        static final MethodHandle readdir = fn(inode64("readdir"), ADDRESS, ADDRESS);
        static final MethodHandle closedir = fn("closedir", JAVA_INT, ADDRESS);
        /** statx has the same struct on every architecture */
        static final MethodHandle statx =
                MAC ? null : fn("statx", JAVA_INT, JAVA_INT, ADDRESS, JAVA_INT, JAVA_INT, ADDRESS);
        static final MethodHandle fstatat =
                MAC ? fn(inode64("fstatat"), JAVA_INT, JAVA_INT, ADDRESS, ADDRESS, JAVA_INT) : null;
        static final MethodHandle fstat = MAC ? fn(inode64("fstat"), JAVA_INT, JAVA_INT, ADDRESS) : null;

        /** macOS on Intel keeps the old names for 32-bit inodes */
        private static String inode64(String name) {
            return MAC && !ARM ? name + "$INODE64" : name;
        }
    }

    private interface Call {
        long run(Arena arena, MemorySegment state) throws Throwable;
    }

    /** the result of a call; -1 is an error */
    private static long call(Call c) throws Errno {
        if (!SUPPORTED) {
            throw new Errno(WasiErrno.ENOTSUP);
        }
        try (Arena arena = Arena.ofConfined()) {
            MemorySegment state = arena.allocate(STATE);
            while (true) {
                long r = c.run(arena, state);
                if (r != -1) {
                    return r;
                }
                int e = state.get(JAVA_INT, ERRNO);
                if (e != 4 /* EINTR */) {
                    throw new Errno(number(e));
                }
            }
        } catch (Errno | RuntimeException | Error e) {
            throw e;
        } catch (Throwable e) {
            throw new IllegalStateException(e);
        }
    }

    /** the current folder of the process, for openat */
    static final int CURRENT = AT_FDCWD;

    static int openat(int dir, String name, int flags) throws Errno {
        return (int) call((a, s) ->
                (int) C.openat.invokeExact(s, dir, a.allocateFrom(name), flags | NOFOLLOW | CLOEXEC | NOCTTY, 0666));
    }

    /** the number is free after this, whatever the system says */
    static void close(int fd) {
        try (Arena arena = Arena.ofConfined()) {
            int ignored = (int) C.close.invokeExact(arena.allocate(STATE), fd);
        } catch (Throwable e) {
            throw new IllegalStateException(e);
        }
    }

    // the most that is given to one call, as its bytes are copied
    private static final int STEP = 1 << 20;

    /** up to data.length bytes, at position, or where the descriptor is (-1); less only at the end, or from a device */
    static int read(int fd, byte[] data, long position) throws Errno {
        if (data.length == 0) {
            return 0;
        }
        int done = 0;
        while (done < data.length) {
            int from = done;
            int want = Math.min(data.length - from, STEP);
            int n = (int) call((a, s) -> {
                MemorySegment b = a.allocate(want);
                long r = position < 0
                        ? (long) C.read.invokeExact(s, fd, b, (long) want)
                        : (long) C.pread.invokeExact(s, fd, b, (long) want, position + from);
                if (r > 0) {
                    MemorySegment.copy(b, JAVA_BYTE, 0, data, from, (int) r);
                }
                return r;
            });
            done += n;
            if (n < want) {
                break;
            }
        }
        return done == 0 ? -1 : done;
    }

    static int write(int fd, byte[] data, long position) throws Errno {
        int done = 0;
        while (done < data.length) {
            int from = done;
            int want = Math.min(data.length - from, STEP);
            done += (int) call((a, s) -> {
                MemorySegment b = a.allocate(want);
                MemorySegment.copy(data, from, b, JAVA_BYTE, 0, want);
                return position < 0
                        ? (long) C.write.invokeExact(s, fd, b, (long) want)
                        : (long) C.pwrite.invokeExact(s, fd, b, (long) want, position + from);
            });
        }
        return done;
    }

    /** whence: 0 from the start, 1 from where it is, 2 from the end, as in WASI */
    static long seek(int fd, long offset, int whence) throws Errno {
        return call((a, s) -> (long) C.lseek.invokeExact(s, fd, offset, whence));
    }

    static void truncate(int fd, long size) throws Errno {
        call((a, s) -> (int) C.ftruncate.invokeExact(s, fd, size));
    }

    static void sync(int fd, boolean metadata) throws Errno {
        call((a, s) -> metadata ? (int) C.fsync.invokeExact(s, fd) : (int) C.fdatasync.invokeExact(s, fd));
    }

    static void mkdir(int dir, String name) throws Errno {
        call((a, s) -> (int) C.mkdirat.invokeExact(s, dir, a.allocateFrom(name), 0777));
    }

    static void unlink(int dir, String name, boolean folder) throws Errno {
        call((a, s) -> (int) C.unlinkat.invokeExact(s, dir, a.allocateFrom(name), folder ? AT_REMOVEDIR : 0));
    }

    static void rename(int dir, String name, int toDir, String toName) throws Errno {
        call((a, s) -> (int) C.renameat.invokeExact(s, dir, a.allocateFrom(name), toDir, a.allocateFrom(toName)));
    }

    /** a link itself gets the new name, not what it names */
    static void link(int dir, String name, int toDir, String toName) throws Errno {
        call((a, s) -> (int) C.linkat.invokeExact(s, dir, a.allocateFrom(name), toDir, a.allocateFrom(toName), 0));
    }

    static void symlink(String target, int dir, String name) throws Errno {
        call((a, s) -> (int) C.symlinkat.invokeExact(s, a.allocateFrom(target), dir, a.allocateFrom(name)));
    }

    /** what a link holds; EINVAL if it is none */
    static byte[] readlink(int dir, String name) throws Errno {
        byte[][] found = new byte[1][];
        call((a, s) -> {
            MemorySegment b = a.allocate(4097);
            long n = (long) C.readlinkat.invokeExact(s, dir, a.allocateFrom(name), b, b.byteSize());
            if (n >= 0) {
                found[0] = b.asSlice(0, n).toArray(JAVA_BYTE);
            }
            return n;
        });
        return found[0];
    }

    /** a time to set: nanoseconds, or null for the present one; `set` is false to leave it as it is */
    record Time(boolean set, Long nanos) {}

    static void utimes(int fd, String name, Time access, Time modified) throws Errno {
        call((a, s) -> {
            MemorySegment t = a.allocate(32, 8);
            int at = 0;
            for (Time x : new Time[] {access, modified}) {
                boolean given = x.set() && x.nanos() != null;
                t.set(JAVA_LONG, at, given ? Math.floorDiv(x.nanos(), 1_000_000_000L) : 0);
                t.set(JAVA_LONG, at + 8,
                        given ? Math.floorMod(x.nanos(), 1_000_000_000L) : x.set() ? UTIME_NOW : UTIME_OMIT);
                at += 16;
            }
            return name.isEmpty()
                    ? (int) C.futimens.invokeExact(s, fd, t)
                    : (int) C.utimensat.invokeExact(s, fd, a.allocateFrom(name), t, AT_SYMLINK_NOFOLLOW);
        });
    }

    record Stat(long dev, long ino, WasiFileType type, long nlink, long size, long atime, long mtime, long ctime) {
        boolean isFolder() {
            return type == WasiFileType.DIRECTORY;
        }
    }

    /** the type in a mode, or in an entry of a folder (its upper 4 bits) */
    private static WasiFileType type(int bits) {
        switch (bits) {
            case 2: return WasiFileType.CHARACTER_DEVICE;
            case 4: return WasiFileType.DIRECTORY;
            case 6: return WasiFileType.BLOCK_DEVICE;
            case 8: return WasiFileType.REGULAR_FILE;
            case 10: return WasiFileType.SYMBOLIC_LINK;
            default: return WasiFileType.UNKNOWN;
        }
    }

    static Stat stat(int fd, String name) throws Errno {
        Stat[] found = new Stat[1];
        call((a, s) -> {
            MemorySegment b = a.allocate(256, 8);
            int r;
            if (MAC) {
                r = name.isEmpty()
                        ? (int) C.fstat.invokeExact(s, fd, b)
                        : (int) C.fstatat.invokeExact(s, fd, a.allocateFrom(name), b, AT_SYMLINK_NOFOLLOW);
                if (r == 0) {
                    found[0] = new Stat(b.get(JAVA_INT, 0), b.get(JAVA_LONG, 8),
                            type((b.get(JAVA_SHORT, 4) & 0xffff) >> 12), b.get(JAVA_SHORT, 6) & 0xffff,
                            b.get(JAVA_LONG, 96), time(b, 32), time(b, 48), time(b, 64));
                }
            } else {
                // 0x7ff: STATX_BASIC_STATS
                r = (int) C.statx.invokeExact(s, fd, a.allocateFrom(name), AT_SYMLINK_NOFOLLOW | AT_EMPTY_PATH, 0x7ff, b);
                if (r == 0) {
                    long major = b.get(JAVA_INT, 136) & 0xffffffffL;
                    long minor = b.get(JAVA_INT, 140) & 0xffffffffL;
                    long dev = (major & 0xfffff000L) << 32 | (major & 0xfff) << 8 | (minor & 0xffffff00L) << 12 | minor & 0xff;
                    found[0] = new Stat(dev, b.get(JAVA_LONG, 32), type((b.get(JAVA_SHORT, 28) & 0xffff) >> 12),
                            b.get(JAVA_INT, 16) & 0xffffffffL, b.get(JAVA_LONG, 40), time(b, 64), time(b, 112), time(b, 96));
                }
            }
            return r;
        });
        return found[0];
    }

    private static long time(MemorySegment b, long at) {
        return b.get(JAVA_LONG, at) * 1_000_000_000L + b.get(JAVA_INT, at + 8);
    }

    record Entry(byte[] name, long ino, WasiFileType type) {}

    /** the entries of an open folder, "." and ".." first */
    static List<Entry> entries(int fd) throws Errno {
        // its own descriptor, for its own position
        int own = openat(fd, ".", RDONLY | DIRECTORY);
        List<Entry> found = new ArrayList<>();
        MemorySegment dir;
        try {
            dir = MemorySegment.ofAddress(call((a, s) -> {
                long p = ((MemorySegment) C.fdopendir.invokeExact(s, own)).address();
                return p == 0 ? -1 : p;
            }));
        } catch (Errno e) {
            close(own);
            throw e;
        }
        try {
            while (true) {
                Entry[] next = new Entry[1];
                call((a, s) -> {
                    MemorySegment e = (MemorySegment) C.readdir.invokeExact(s, dir);
                    if (e.address() != 0) {
                        // ino, offset, the length of the entry, (macOS: of the name), type, name
                        int length = e.reinterpret(18).get(JAVA_SHORT, 16) & 0xffff;
                        MemorySegment entry = e.reinterpret(length);
                        int start = MAC ? 21 : 19;
                        int end = start;
                        while (entry.get(JAVA_BYTE, end) != 0) {
                            end++;
                        }
                        next[0] = new Entry(entry.asSlice(start, end - start).toArray(JAVA_BYTE),
                                entry.get(JAVA_LONG, 0), type(entry.get(JAVA_BYTE, start - 1)));
                    }
                    return 0;
                });
                if (next[0] == null) {
                    break;
                }
                found.add(known(own, next[0]));
            }
        } finally {
            call((a, s) -> (int) C.closedir.invokeExact(s, dir));
        }
        found.sort((x, y) -> Boolean.compare(!dots(x), !dots(y)));
        return found;
    }

    private static boolean dots(Entry e) {
        String n = new String(e.name(), UTF_8);
        return n.equals(".") || n.equals("..");
    }

    /** some file systems do not tell the type with the name */
    private static Entry known(int dir, Entry e) {
        String name = new String(e.name(), UTF_8);
        if (e.type() != WasiFileType.UNKNOWN) {
            return e;
        }
        try {
            return new Entry(e.name(), e.ino(), stat(dir, name).type());
        } catch (Errno gone) {
            return e;
        }
    }
}
