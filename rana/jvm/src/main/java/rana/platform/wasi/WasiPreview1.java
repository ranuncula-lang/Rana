package rana.platform.wasi;

import static rana.platform.wasi.Descriptors.DataReader;
import static rana.platform.wasi.Descriptors.DataWriter;
import static rana.platform.wasi.Descriptors.Descriptor;
import static rana.platform.wasi.Descriptors.OpenDirectory;
import static rana.platform.wasi.Descriptors.OpenFile;
import static java.lang.Math.max;
import static java.lang.Math.min;
import static java.nio.charset.StandardCharsets.UTF_8;
import static java.util.Objects.requireNonNull;
import static java.util.concurrent.TimeUnit.MILLISECONDS;
import static java.util.concurrent.TimeUnit.NANOSECONDS;
import static java.util.concurrent.TimeUnit.SECONDS;
import static java.util.stream.Collectors.toList;

import com.dylibso.chicory.log.BasicLogger;
import com.dylibso.chicory.log.Logger;
import com.dylibso.chicory.log.SystemLogger;
import com.dylibso.chicory.runtime.ExecutionCompletedException;
import com.dylibso.chicory.runtime.HostFunction;
import com.dylibso.chicory.runtime.Memory;
import com.dylibso.chicory.runtime.WasmRuntimeException;
import rana.platform.wasi.Descriptors.Directory;
import rana.platform.wasi.Descriptors.InStream;
import rana.platform.wasi.Descriptors.OutStream;
import rana.platform.wasi.Descriptors.PreopenedDirectory;
import rana.platform.wasi.Posix.Errno;
import com.dylibso.chicory.wasm.ChicoryException;
import java.io.Closeable;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.channels.NonReadableChannelException;
import java.nio.channels.NonWritableChannelException;
import java.time.Clock;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Map.Entry;
import java.util.Random;

/**
 * <a href="https://github.com/WebAssembly/WASI/blob/v0.2.1/legacy/preview1/docs.md">WASI preview 1</a> implementation
 */

public final class WasiPreview1 implements Closeable {
    private final Logger logger;
    private final Random random;
    private final Clock clock;
    private final List<byte[]> arguments;
    private final List<Entry<byte[], byte[]>> environment;
    private final Descriptors descriptors = new Descriptors();
    private final boolean throwOnExit0;

    private WasiPreview1(Logger logger, WasiOptions opts) {
        // TODO by default everything should by blocked
        // this works now because streams are null.
        // maybe we want a more explicit way of doing this though
        this.logger = requireNonNull(logger);
        this.random = opts.random();
        this.clock = opts.clock();
        this.arguments =
                opts.arguments().stream().map(value -> value.getBytes(UTF_8)).collect(toList());
        this.environment =
                opts.environment().entrySet().stream()
                        .map(
                                x ->
                                        Map.entry(
                                                x.getKey().getBytes(UTF_8),
                                                x.getValue().getBytes(UTF_8)))
                        .collect(toList());
        this.throwOnExit0 = opts.throwOnExit0();

        descriptors.allocate(new InStream(opts.stdin(), opts.stdinIsTty()));
        descriptors.allocate(new OutStream(opts.stdout(), opts.stdoutIsTty()));
        descriptors.allocate(new OutStream(opts.stderr(), opts.stderrIsTty()));

        for (var entry : opts.directories().entrySet()) {
            byte[] name = entry.getKey().getBytes(UTF_8);
            descriptors.allocate(new PreopenedDirectory(name, entry.getValue()));
        }
    }

    public static Builder builder() {
        return new Builder();
    }

    // Rana: the files are used through Posix, and paths are resolved by Folders, so that an extension never leaves the
    // preopened folders, even if something changes them meanwhile.

    private Descriptor descriptor(int fd) throws Errno {
        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            throw new Errno(WasiErrno.EBADF);
        }
        return descriptor;
    }

    /** the open folder that paths start from */
    private int folder(int fd) throws Errno {
        var descriptor = descriptor(fd);
        if (!(descriptor instanceof Directory)) {
            throw new Errno(WasiErrno.ENOTDIR);
        }
        return ((Directory) descriptor).fd();
    }

    private interface Body {
        void run() throws Errno;
    }

    private int result(Body body) {
        try {
            body.run();
        } catch (Errno e) {
            return wasiResult(e.errno);
        }
        return wasiResult(WasiErrno.ESUCCESS);
    }

    public static final class Builder {
        private Logger logger;
        private WasiOptions opts;

        private Builder() {}

        public Builder withLogger(Logger logger) {
            this.logger = logger;
            return this;
        }

        public Builder withOptions(WasiOptions opts) {
            this.opts = opts;
            return this;
        }

        private static boolean isAndroid() {
            try {
                Class.forName("android.os.Build");
                return true;
            } catch (ClassNotFoundException e) {
                // Fallback: check known system property
                String runtime = System.getProperty("java.runtime.name");
                return runtime != null && runtime.toLowerCase(Locale.ENGLISH).contains("android");
            }
        }

        public WasiPreview1 build() {
            if (logger == null && isAndroid()) {
                logger = new BasicLogger();
            } else if (logger == null) {
                logger = new SystemLogger();
            }
            if (opts == null) {
                opts = WasiOptions.builder().build();
            }
            return new WasiPreview1(logger, opts);
        }
    }

    @Override
    public void close() {
        descriptors.closeAll();
    }

    
    public int adapterCloseBadfd(int fd) {
        logger.tracef("adapter_close_badfd: [%s]", fd);
        throw new WasmRuntimeException("We don't yet support this WASI call: adapter_close_badfd");
    }

    
    public int adapterOpenBadfd(int fd) {
        logger.tracef("adapter_open_badfd: [%s]", fd);
        throw new WasmRuntimeException("We don't yet support this WASI call: adapter_open_badfd");
    }

    
    public int argsGet(Memory memory, int argv, int argvBuf) {
        logger.tracef("args_get: [%s, %s]", argv, argvBuf);
        for (byte[] argument : arguments) {
            memory.writeI32(argv, argvBuf);
            argv += 4;
            memory.write(argvBuf, argument);
            argvBuf += argument.length;
            memory.writeByte(argvBuf, (byte) 0);
            argvBuf++;
        }
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int argsSizesGet(Memory memory, int argc, int argvBufSize) {
        logger.tracef("args_sizes_get: [%s, %s]", argc, argvBufSize);
        int bufSize = arguments.stream().mapToInt(x -> x.length + 1).sum();
        memory.writeI32(argc, arguments.size());
        memory.writeI32(argvBufSize, bufSize);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int clockResGet(Memory memory, int clockId, int resultPtr) {
        logger.tracef("clock_res_get: [%s, %s]", clockId, resultPtr);
        switch (clockId) {
            case WasiClockId.REALTIME:
            case WasiClockId.MONOTONIC:
                memory.writeLong(resultPtr, 1L);
                return wasiResult(WasiErrno.ESUCCESS);
            case WasiClockId.PROCESS_CPUTIME_ID:
            case WasiClockId.THREAD_CPUTIME_ID:
                return wasiResult(WasiErrno.ENOTSUP);
            default:
                return wasiResult(WasiErrno.EINVAL);
        }
    }

    
    public int clockTimeGet(Memory memory, int clockId, long precision, int resultPtr) {
        logger.tracef("clock_time_get: [%s, %s, %s]", clockId, precision, resultPtr);
        switch (clockId) {
            case WasiClockId.REALTIME:
            case WasiClockId.MONOTONIC:
                memory.writeLong(resultPtr, clockTime(clockId));
                return wasiResult(WasiErrno.ESUCCESS);
            case WasiClockId.PROCESS_CPUTIME_ID:
            case WasiClockId.THREAD_CPUTIME_ID:
                return wasiResult(WasiErrno.ENOTSUP);
            default:
                return wasiResult(WasiErrno.EINVAL);
        }
    }

    
    public int environGet(Memory memory, int environ, int environBuf) {
        logger.tracef("environ_get: [%s, %s]", environ, environBuf);
        for (Entry<byte[], byte[]> entry : environment) {
            byte[] name = entry.getKey();
            byte[] value = entry.getValue();
            byte[] data = new byte[name.length + value.length + 2];
            System.arraycopy(name, 0, data, 0, name.length);
            data[name.length] = '=';
            System.arraycopy(value, 0, data, name.length + 1, value.length);
            data[data.length - 1] = '\0';

            memory.writeI32(environ, environBuf);
            environ += 4;
            memory.write(environBuf, data);
            environBuf += data.length;
        }
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int environSizesGet(Memory memory, int environCount, int environBufSize) {
        logger.tracef("environ_sizes_get: [%s, %s]", environCount, environBufSize);
        int bufSize =
                environment.stream()
                        .mapToInt(x -> x.getKey().length + x.getValue().length + 2)
                        .sum();
        memory.writeI32(environCount, environment.size());
        memory.writeI32(environBufSize, bufSize);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdAdvise(int fd, long offset, long len, int advice) {
        logger.tracef("fd_advise: [%s, %s, %s, %s]", fd, offset, len, advice);

        if (len < 0 || offset < 0) {
            return wasiResult(WasiErrno.EINVAL);
        }

        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if ((descriptor instanceof InStream) || (descriptor instanceof OutStream)) {
            return wasiResult(WasiErrno.ESPIPE);
        }
        if (descriptor instanceof Directory) {
            return wasiResult(WasiErrno.EISDIR);
        }
        if (!(descriptor instanceof OpenFile)) {
            throw unhandledDescriptor(descriptor);
        }

        // do nothing: advise is optional, and Java does not support it
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdAllocate(int fd, long offset, long len) {
        logger.tracef("fd_allocate: [%s, %s, %s]", fd, offset, len);

        if (len <= 0 || offset < 0) {
            return wasiResult(WasiErrno.EINVAL);
        }

        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if ((descriptor instanceof InStream) || (descriptor instanceof OutStream)) {
            return wasiResult(WasiErrno.EINVAL);
        }
        if (descriptor instanceof Directory) {
            return wasiResult(WasiErrno.EISDIR);
        }
        if (!(descriptor instanceof OpenFile)) {
            throw unhandledDescriptor(descriptor);
        }

        int file = ((OpenFile) descriptor).fd();
        return result(() -> {
            long size = offset + len;
            if (size < 0) {
                throw new Errno(WasiErrno.EFBIG);
            }
            if (size > Posix.stat(file, "").size()) {
                Posix.truncate(file, size);
            }
        });
    }

    
    public int fdClose(int fd) {
        logger.tracef("fd_close: [%s]", fd);
        Descriptor descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }
        descriptors.free(fd);
        try {
            if (descriptor instanceof Closeable) {
                ((Closeable) descriptor).close();
            }
        } catch (IOException e) {
            return wasiResult(WasiErrno.EIO);
        }
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdDatasync(int fd) {
        logger.tracef("fd_datasync: [%s]", fd);
        return wasiResult(fileSync(fd, false));
    }

    
    public int fdFdstatGet(Memory memory, int fd, int buf) {
        logger.tracef("fd_fdstat_get: [%s, %s]", fd, buf);
        int flags = 0;
        long rightsBase;
        long rightsInheriting = 0;

        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        WasiFileType fileType;
        if (descriptor instanceof InStream) {
            var inStream = (InStream) descriptor;
            fileType = inStream.isTty() ? WasiFileType.CHARACTER_DEVICE : WasiFileType.UNKNOWN;
            rightsBase = WasiRights.FD_READ;
        } else if (descriptor instanceof OutStream) {
            var outStream = (OutStream) descriptor;
            fileType = outStream.isTty() ? WasiFileType.CHARACTER_DEVICE : WasiFileType.UNKNOWN;
            rightsBase = WasiRights.FD_WRITE;
        } else if (descriptor instanceof Directory) {
            fileType = WasiFileType.DIRECTORY;
            rightsBase = WasiRights.DIRECTORY_RIGHTS_BASE;
            rightsInheriting = rightsBase | WasiRights.FILE_RIGHTS_BASE;
        } else if (descriptor instanceof OpenFile) {
            var file = (OpenFile) descriptor;
            try {
                fileType = Posix.stat(file.fd(), "").type();
            } catch (Errno e) {
                return wasiResult(e.errno);
            }
            rightsBase = file.rights() & WasiRights.FILE_RIGHTS_BASE;
            flags = file.fdFlags();
        } else {
            throw unhandledDescriptor(descriptor);
        }

        memory.write(buf, new byte[8]);
        memory.writeByte(buf, (byte) fileType.value());
        memory.writeShort(buf + 2, (short) flags);
        memory.writeLong(buf + 8, rightsBase);
        memory.writeLong(buf + 16, rightsInheriting);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdFdstatSetFlags(int fd, int flags) {
        logger.tracef("fd_fdstat_set_flags: [%s, %s]", fd, flags);

        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if ((descriptor instanceof InStream) || (descriptor instanceof OutStream)) {
            return wasiResult(WasiErrno.EINVAL);
        }
        if ((descriptor instanceof OpenDirectory) || (descriptor instanceof PreopenedDirectory)) {
            return wasiResult(WasiErrno.ESUCCESS);
        }
        if (!(descriptor instanceof OpenFile)) {
            throw unhandledDescriptor(descriptor);
        }

        // we don't support changing flags
        if (flags != ((OpenFile) descriptor).fdFlags()) {
            return wasiResult(WasiErrno.ENOTSUP);
        }

        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdFdstatSetRights(int fd, long rightsBase, long rightsInheriting) {
        logger.errorf(
                "fd_fdstat_set_rights operation not supported: [%s, %s, %s]",
                fd, rightsBase, rightsInheriting);
        return wasiResult(WasiErrno.ENOTSUP);
    }

    
    public int fdFilestatGet(Memory memory, int fd, int buf) {
        logger.tracef("fd_filestat_get: [%s, %s]", fd, buf);

        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if ((descriptor instanceof InStream) || (descriptor instanceof OutStream)) {
            writeFileStat(memory, buf, new Posix.Stat(0, 0, WasiFileType.CHARACTER_DEVICE, 1, 0, 0, 0, 0));
            return wasiResult(WasiErrno.ESUCCESS);
        }

        return result(() -> writeFileStat(memory, buf, Posix.stat(hostFd(descriptor), "")));
    }

    private static int hostFd(Descriptor descriptor) throws Errno {
        if (descriptor instanceof OpenFile) {
            return ((OpenFile) descriptor).fd();
        }
        if (descriptor instanceof Directory) {
            return ((Directory) descriptor).fd();
        }
        throw unhandledDescriptor(descriptor);
    }

    
    public int fdFilestatSetSize(int fd, long size) {
        logger.tracef("fd_filestat_set_size: [%s, %s]", fd, size);

        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if ((descriptor instanceof InStream) || (descriptor instanceof OutStream)) {
            return wasiResult(WasiErrno.EINVAL);
        }
        if (descriptor instanceof Directory) {
            return wasiResult(WasiErrno.EISDIR);
        }
        if (!(descriptor instanceof OpenFile)) {
            throw unhandledDescriptor(descriptor);
        }

        int file = ((OpenFile) descriptor).fd();
        return result(() -> Posix.truncate(file, size));
    }

    
    public int fdFilestatSetTimes(int fd, long accessTime, long modifiedTime, int fstFlags) {
        logger.tracef(
                "fd_filestat_set_times: [%s, %s, %s, %s]", fd, accessTime, modifiedTime, fstFlags);

        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if ((descriptor instanceof InStream) || (descriptor instanceof OutStream)) {
            return wasiResult(WasiErrno.EINVAL);
        }

        return result(() -> {
            var access = time(accessTime, fstFlags, WasiFstFlags.ATIM, WasiFstFlags.ATIM_NOW);
            var modified = time(modifiedTime, fstFlags, WasiFstFlags.MTIM, WasiFstFlags.MTIM_NOW);
            Posix.utimes(hostFd(descriptor), "", access, modified);
        });
    }

    
    public int fdPread(Memory memory, int fd, int iovs, int iovsLen, long offset, int nreadPtr) {
        logger.tracef("fd_pread: [%s, %s, %s, %s, %s]", fd, iovs, iovsLen, offset, nreadPtr);

        if (offset < 0) {
            return wasiResult(WasiErrno.EINVAL);
        }

        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if (descriptor instanceof InStream) {
            return wasiResult(WasiErrno.ESPIPE);
        }
        if (descriptor instanceof OutStream) {
            return wasiResult(WasiErrno.EBADF);
        }
        if (descriptor instanceof Directory) {
            return wasiResult(WasiErrno.EISDIR);
        }
        if (!(descriptor instanceof OpenFile)) {
            throw unhandledDescriptor(descriptor);
        }
        var file = (OpenFile) descriptor;

        int totalRead = 0;
        for (var i = 0; i < iovsLen; i++) {
            int base = iovs + (i * 8);
            int iovBase = memory.readInt(base);
            var iovLen = memory.readInt(base + 4);
            try {
                byte[] data = new byte[iovLen];
                int read = file.read(data, offset);
                if (read < 0) {
                    break;
                }
                memory.write(iovBase, data, 0, read);
                offset += read;
                totalRead += read;
                if (read < iovLen) {
                    break;
                }
            } catch (NonReadableChannelException e) {
                return wasiResult(WasiErrno.ENOTCAPABLE);
            } catch (IOException e) {
                return wasiResult(e instanceof Errno ? ((Errno) e).errno : WasiErrno.EIO);
            }
        }

        memory.writeI32(nreadPtr, totalRead);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdPrestatDirName(Memory memory, int fd, int path, int pathLen) {
        logger.tracef("fd_prestat_dir_name: [%s, %s, %s]", fd, path, pathLen);
        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if (!(descriptor instanceof PreopenedDirectory)) {
            return wasiResult(WasiErrno.EBADF);
        }
        byte[] name = ((PreopenedDirectory) descriptor).name();

        if (pathLen < name.length) {
            return wasiResult(WasiErrno.ENAMETOOLONG);
        }

        memory.write(path, name);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdPrestatGet(Memory memory, int fd, int buf) {
        logger.tracef("fd_prestat_get: [%s, %s]", fd, buf);
        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if (!(descriptor instanceof PreopenedDirectory)) {
            return wasiResult(WasiErrno.EBADF);
        }
        int length = ((PreopenedDirectory) descriptor).name().length;

        memory.writeI32(buf, 0); // preopentype::dir
        memory.writeI32(buf + 4, length);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdPwrite(
            Memory memory, int fd, int iovs, int iovsLen, long offset, int nwrittenPtr) {
        logger.tracef("fd_pwrite: [%s, %s, %s, %s, %s]", fd, iovs, iovsLen, offset, nwrittenPtr);

        if (offset < 0) {
            return wasiResult(WasiErrno.EINVAL);
        }

        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if (descriptor instanceof InStream) {
            return wasiResult(WasiErrno.EBADF);
        }
        if (descriptor instanceof OutStream) {
            return wasiResult(WasiErrno.ESPIPE);
        }
        if (descriptor instanceof Directory) {
            return wasiResult(WasiErrno.EISDIR);
        }

        if (!(descriptor instanceof OpenFile)) {
            throw unhandledDescriptor(descriptor);
        }
        var file = (OpenFile) descriptor;

        if (flagSet(file.fdFlags(), WasiFdFlags.APPEND)) {
            return wasiResult(WasiErrno.ENOTSUP);
        }

        var totalWritten = 0;
        for (var i = 0; i < iovsLen; i++) {
            var base = iovs + (i * 8);
            var iovBase = memory.readInt(base);
            var iovLen = memory.readInt(base + 4);
            var data = memory.readBytes(iovBase, iovLen);
            try {
                int written = file.write(data, offset);
                offset += written;
                totalWritten += written;
                if (written < iovLen) {
                    break;
                }
            } catch (NonWritableChannelException e) {
                return wasiResult(WasiErrno.ENOTCAPABLE);
            } catch (IOException e) {
                return wasiResult(e instanceof Errno ? ((Errno) e).errno : WasiErrno.EIO);
            }
        }

        memory.writeI32(nwrittenPtr, totalWritten);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdRead(Memory memory, int fd, int iovs, int iovsLen, int nreadPtr) {
        logger.tracef("fd_read: [%s, %s, %s, %s]", fd, iovs, iovsLen, nreadPtr);
        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if (descriptor instanceof OutStream) {
            return wasiResult(WasiErrno.EBADF);
        }
        if (descriptor instanceof Directory) {
            return wasiResult(WasiErrno.EISDIR);
        }
        if (!(descriptor instanceof DataReader)) {
            throw unhandledDescriptor(descriptor);
        }
        DataReader reader = (DataReader) descriptor;

        int totalRead = 0;
        for (var i = 0; i < iovsLen; i++) {
            int base = iovs + (i * 8);
            int iovBase = memory.readInt(base);
            var iovLen = memory.readInt(base + 4);
            try {
                byte[] data = new byte[iovLen];
                int read = reader.read(data);
                if (read < 0) {
                    break;
                }
                memory.write(iovBase, data, 0, read);
                totalRead += read;
                if (read < iovLen) {
                    break;
                }
            } catch (NonReadableChannelException e) {
                return wasiResult(WasiErrno.ENOTCAPABLE);
            } catch (IOException e) {
                return wasiResult(e instanceof Errno ? ((Errno) e).errno : WasiErrno.EIO);
            }
        }

        memory.writeI32(nreadPtr, totalRead);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdReaddir(
            Memory memory, int dirFd, int buf, int bufLen, long cookie, int bufUsedPtr) {
        logger.tracef("fd_readdir: [%s, %s, %s, %s, %s]", dirFd, buf, bufLen, cookie, bufUsedPtr);
        if (cookie < 0) {
            return wasiResult(WasiErrno.EINVAL);
        }

        var descriptor = descriptors.get(dirFd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if (!(descriptor instanceof Directory)) {
            return wasiResult(WasiErrno.ENOTDIR);
        }
        var directory = (Directory) descriptor;

        return result(() -> {
            // listed once for all calls, as the extension may remove entries between them
            if (cookie == 0 || directory.entries() == null) {
                directory.entries(Posix.entries(directory.fd()));
            }
            var entries = directory.entries();
            int used = 0;
            for (long next = cookie; next < entries.size() && used < bufLen; next++) {
                var found = entries.get((int) next);
                byte[] name = found.name();
                ByteBuffer entry =
                        ByteBuffer.allocate(24 + name.length).order(ByteOrder.LITTLE_ENDIAN);
                entry.putLong(0, next + 1);
                entry.putLong(8, found.ino());
                entry.putInt(16, name.length);
                entry.put(20, (byte) found.type().value());
                entry.position(24);
                entry.put(name);

                int writeSize = min(entry.capacity(), bufLen - used);
                memory.write(buf + used, entry.array(), 0, writeSize);
                used += writeSize;
            }
            memory.writeI32(bufUsedPtr, used);
        });
    }

    
    public int fdRenumber(int from, int to) {
        logger.tracef("fd_renumber: [%s, %s]", from, to);

        var fromDescriptor = descriptors.get(from);
        if (fromDescriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if (from == to) {
            return wasiResult(WasiErrno.ESUCCESS);
        }

        var toDescriptor = descriptors.get(to);
        if (toDescriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        try {
            if (toDescriptor instanceof Closeable) {
                ((Closeable) toDescriptor).close();
            }
        } catch (IOException e) {
            // ignored
        }

        descriptors.free(from);
        descriptors.set(to, fromDescriptor);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int fdSeek(Memory memory, int fd, long offset, int whence, int newOffsetPtr) {
        logger.tracef("fd_seek: [%s, %s, %s, %s]", fd, offset, whence, newOffsetPtr);
        if (whence < 0 || whence > 2) {
            return wasiResult(WasiErrno.EINVAL);
        }

        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if ((descriptor instanceof InStream) || (descriptor instanceof OutStream)) {
            return wasiResult(WasiErrno.ESPIPE);
        }
        if (descriptor instanceof Directory) {
            return wasiResult(WasiErrno.EISDIR);
        }
        if (!(descriptor instanceof OpenFile)) {
            throw unhandledDescriptor(descriptor);
        }
        int file = ((OpenFile) descriptor).fd();
        return result(() -> memory.writeLong(newOffsetPtr, Posix.seek(file, offset, whence)));
    }

    
    public int fdSync(int fd) {
        logger.tracef("fd_sync: [%s]", fd);
        return wasiResult(fileSync(fd, true));
    }

    
    public int fdTell(Memory memory, int fd, int offsetPtr) {
        logger.tracef("fd_tell: [%s, %s]", fd, offsetPtr);
        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if ((descriptor instanceof InStream) || (descriptor instanceof OutStream)) {
            return wasiResult(WasiErrno.ESPIPE);
        }
        if (descriptor instanceof Directory) {
            return wasiResult(WasiErrno.EISDIR);
        }
        if (!(descriptor instanceof OpenFile)) {
            throw unhandledDescriptor(descriptor);
        }
        int file = ((OpenFile) descriptor).fd();
        return result(() -> memory.writeLong(offsetPtr, Posix.seek(file, 0, WasiWhence.CUR)));
    }

    
    public int fdWrite(Memory memory, int fd, int iovs, int iovsLen, int nwrittenPtr) {
        logger.tracef("fd_write: [%s, %s, %s, %s]", fd, iovs, iovsLen, nwrittenPtr);
        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }

        if (descriptor instanceof InStream) {
            return wasiResult(WasiErrno.EBADF);
        }
        if (descriptor instanceof Directory) {
            return wasiResult(WasiErrno.EISDIR);
        }
        if (!(descriptor instanceof DataWriter)) {
            throw unhandledDescriptor(descriptor);
        }
        DataWriter writer = (DataWriter) descriptor;

        var totalWritten = 0;
        for (var i = 0; i < iovsLen; i++) {
            var base = iovs + (i * 8);
            var iovBase = memory.readInt(base);
            var iovLen = memory.readInt(base + 4);
            var data = memory.readBytes(iovBase, iovLen);
            try {
                int written = writer.write(data);
                totalWritten += written;
                if (written < iovLen) {
                    break;
                }
            } catch (NonWritableChannelException e) {
                return wasiResult(WasiErrno.ENOTCAPABLE);
            } catch (IOException e) {
                return wasiResult(e instanceof Errno ? ((Errno) e).errno : WasiErrno.EIO);
            }
        }

        memory.writeI32(nwrittenPtr, totalWritten);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int pathCreateDirectory(int dirFd, String rawPath) {
        logger.tracef("path_create_directory: [%s, \"%s\"]", dirFd, rawPath);
        return result(() -> Folders.walk(folder(dirFd), rawPath, false, p -> {
            if (p.isItself()) {
                throw new Errno(WasiErrno.EEXIST);
            }
            Posix.mkdir(p.dir(), p.name());
            return null;
        }));
    }

    
    public int pathFilestatGet(
            Memory memory, int dirFd, int lookupFlags, String rawPath, int buf) {
        logger.tracef("path_filestat_get: [%s, %s, \"%s\", %s]", dirFd, lookupFlags, rawPath, buf);
        boolean follow = flagSet(lookupFlags, WasiLookupFlags.SYMLINK_FOLLOW) || rawPath.endsWith("/");
        return result(() -> writeFileStat(memory, buf, Folders.walk(folder(dirFd), rawPath, follow, p -> {
            p.folderIfSlash();
            return p.stat();
        })));
    }

    
    public int pathFilestatSetTimes(
            int fd,
            int lookupFlags,
            String rawPath,
            long accessTime,
            long modifiedTime,
            int fstFlags) {
        logger.tracef(
                "path_filestat_set_times: [%s, %s, \"%s\", %s, %s, %s]",
                fd, lookupFlags, rawPath, accessTime, modifiedTime, fstFlags);
        boolean follow = flagSet(lookupFlags, WasiLookupFlags.SYMLINK_FOLLOW);
        return result(() -> {
            int folder = folder(fd);
            var access = time(accessTime, fstFlags, WasiFstFlags.ATIM, WasiFstFlags.ATIM_NOW);
            var modified = time(modifiedTime, fstFlags, WasiFstFlags.MTIM, WasiFstFlags.MTIM_NOW);
            Folders.walk(folder, rawPath, follow, p -> {
                p.folderIfSlash();
                Posix.utimes(p.dir(), p.name(), access, modified);
                return null;
            });
        });
    }

    
    public int pathLink(
            int oldFd,
            int oldFlags,
            String rawOldPath,
            int newFd,
            String rawNewPath) {
        logger.tracef(
                "path_link: [%s, %s, \"%s\", %s, \"%s\"]",
                oldFd, oldFlags, rawOldPath, newFd, rawNewPath);
        boolean follow = flagSet(oldFlags, WasiLookupFlags.SYMLINK_FOLLOW);
        return result(() -> {
            int from = folder(oldFd);
            int into = folder(newFd);
            Folders.walk(from, rawOldPath, follow, p -> {
                p.folderIfSlash();
                if (p.stat().isFolder()) {
                    throw new Errno(WasiErrno.EACCES);
                }
                return Folders.walk(into, rawNewPath, false, q -> {
                    if (q.isItself()) {
                        throw new Errno(WasiErrno.EEXIST);
                    }
                    if (q.slash()) {
                        throw new Errno(WasiErrno.ENOENT);
                    }
                    Posix.link(p.dir(), p.name(), q.dir(), q.name());
                    return null;
                });
            });
        });
    }

    
    public int pathOpen(
            Memory memory,
            int dirFd,
            int lookupFlags,
            String rawPath,
            int openFlags,
            long rightsBase,
            long rightsInheriting,
            int fdFlags,
            int fdPtr) {
        logger.tracef(
                "path_open: [%s, %s, \"%s\", %s, %s, %s, %s, %s]",
                dirFd,
                lookupFlags,
                rawPath,
                openFlags,
                rightsBase,
                rightsInheriting,
                fdFlags,
                fdPtr);
        boolean append = flagSet(fdFlags, WasiFdFlags.APPEND);
        boolean truncate = flagSet(openFlags, WasiOpenFlags.TRUNC);
        boolean create = flagSet(openFlags, WasiOpenFlags.CREAT);
        boolean exclusive = create && flagSet(openFlags, WasiOpenFlags.EXCL);
        boolean asFolder = flagSet(openFlags, WasiOpenFlags.DIRECTORY);
        boolean mayWrite = flagSet(rightsBase, WasiRights.FD_WRITE);
        boolean writes = mayWrite || create || append;
        boolean reads = flagSet(rightsBase, WasiRights.FD_READ) || !writes;
        // O_EXCL does not follow a link, even one to nothing
        boolean follow = flagSet(lookupFlags, WasiLookupFlags.SYMLINK_FOLLOW) && !exclusive;

        return result(() -> {
            int folder = folder(dirFd);
            if (append && truncate) {
                throw new Errno(WasiErrno.ENOTSUP);
            }
            int opened = Folders.walk(folder, rawPath, follow, p -> {
                boolean mustBeFolder = asFolder || p.slash();
                if (!mayWrite && !exclusive) {
                    try {
                        return Posix.openat(p.dir(), p.name(), Posix.RDONLY | Posix.DIRECTORY);
                    } catch (Errno e) {
                        boolean other = e.errno == WasiErrno.ENOTDIR || e.errno == WasiErrno.ENOENT && create;
                        if (!other || mustBeFolder) {
                            throw e;
                        }
                    }
                }
                int flags = writes ? reads ? Posix.RDWR : Posix.WRONLY : Posix.RDONLY;
                if (mustBeFolder) {
                    flags |= Posix.DIRECTORY;
                } else {
                    flags |= (create ? Posix.CREAT : 0) | (exclusive ? Posix.EXCL : 0);
                }
                // ignore WasiFdFlags.RSYNC and WasiFdFlags.NONBLOCK
                flags |= (truncate && writes ? Posix.TRUNC : 0)
                        | (append ? Posix.APPEND : 0)
                        | (flagSet(fdFlags, WasiFdFlags.SYNC) ? Posix.SYNC : 0)
                        | (flagSet(fdFlags, WasiFdFlags.DSYNC) ? Posix.DSYNC : 0);
                return Posix.openat(p.dir(), p.name(), flags);
            });
            var open = new Descriptors.Fd(opened);
            Descriptor descriptor = Posix.stat(opened, "").isFolder()
                    ? new OpenDirectory(open)
                    : new OpenFile(open, fdFlags, rightsBase, reads, writes);
            memory.writeI32(fdPtr, descriptors.allocate(descriptor));
        });
    }

    
    public int pathReadlink(
            Memory memory, int dirFd, String rawPath, int buf, int bufLen, int bufUsedPtr) {
        logger.tracef(
                "path_readlink: [%s, \"%s\", %s, %s, %s]", dirFd, rawPath, buf, bufLen, bufUsedPtr);
        return result(() -> {
            byte[] link = Folders.walk(folder(dirFd), rawPath, false, p -> Posix.readlink(p.dir(), p.name()));
            // Rana: the whole path the link holds (not only its last part); an absolute one is not shown (as wasmtime)
            if (link.length > 0 && link[0] == '/') {
                throw new Errno(WasiErrno.EPERM);
            }
            int used = min(link.length, bufLen);
            memory.write(buf, link, 0, used);
            memory.writeI32(bufUsedPtr, used);
        });
    }

    
    public int pathRemoveDirectory(int dirFd, String rawPath) {
        logger.tracef("path_remove_directory: [%s, \"%s\"]", dirFd, rawPath);
        return result(() -> Folders.walk(folder(dirFd), rawPath, false, p -> {
            Posix.unlink(p.dir(), p.name(), true);
            return null;
        }));
    }

    
    public int pathRename(
            int oldFd, String oldRawPath, int newFd, String newRawPath) {
        logger.tracef(
                "path_rename: [%s, \"%s\", %s, \"%s\"]", oldFd, oldRawPath, newFd, newRawPath);
        return result(() -> {
            int from = folder(oldFd);
            int into = folder(newFd);
            Folders.walk(from, oldRawPath, false, p -> {
                p.folderIfSlash();
                boolean isFolder = p.stat().isFolder();
                return Folders.walk(into, newRawPath, false, q -> {
                    if (q.slash() && !isFolder) {
                        throw new Errno(WasiErrno.ENOTDIR);
                    }
                    Posix.rename(p.dir(), p.name(), q.dir(), q.name());
                    return null;
                });
            });
        });
    }

    
    public int pathSymlink(String oldRawPath, int dirFd, String newRawPath) {
        logger.tracef("path_symlink: [\"%s\", %s, \"%s\"]", oldRawPath, dirFd, newRawPath);
        return result(() -> {
            int folder = folder(dirFd);
            // Rana: the link holds the path as given (as wasmtime); an absolute one is refused, a relative one
            // that leads outside is made but cannot be followed
            if (oldRawPath.startsWith("/")) {
                throw new Errno(WasiErrno.EPERM);
            }
            if (oldRawPath.indexOf('\0') >= 0) {
                throw new Errno(WasiErrno.EINVAL);
            }
            Folders.walk(folder, newRawPath, false, p -> {
                if (p.slash()) {
                    throw new Errno(WasiErrno.EEXIST);
                }
                Posix.symlink(oldRawPath, p.dir(), p.name());
                return null;
            });
        });
    }

    
    public int pathUnlinkFile(int dirFd, String rawPath) {
        logger.tracef("path_unlink_file: [%s, \"%s\"]", dirFd, rawPath);
        return result(() -> Folders.walk(folder(dirFd), rawPath, false, p -> {
            if (p.stat().isFolder()) {
                throw new Errno(WasiErrno.EISDIR);
            }
            if (p.slash()) {
                throw new Errno(WasiErrno.ENOTDIR);
            }
            Posix.unlink(p.dir(), p.name(), false);
            return null;
        }));
    }

    
    public int pollOneoff(
            Memory memory, int inPtr, int outPtr, int nsubscriptions, int neventsPtr) {
        logger.tracef("poll_oneoff: [%s, %s, %s, %s]", inPtr, outPtr, nsubscriptions, neventsPtr);
        if (nsubscriptions <= 0) {
            return wasiResult(WasiErrno.EINVAL);
        }

        int nevents = 0;
        List<Entry<Long, Long>> clockSubs = new ArrayList<>();
        List<Entry<InStream, Long>> readSubs = new ArrayList<>();

        // collect clock and read subscriptions
        for (int i = 0; i < nsubscriptions; i++) {
            long userData = memory.readLong(inPtr);
            byte eventType = memory.read(inPtr + 8);
            inPtr += 16;
            switch (eventType) {
                case WasiEventType.CLOCK:
                    int clockId = memory.readInt(inPtr);
                    long timeout = memory.readLong(inPtr + 8);
                    short flags = memory.readShort(inPtr + 24);
                    if (clockId != WasiClockId.REALTIME && clockId != WasiClockId.MONOTONIC) {
                        return wasiResult(WasiErrno.EINVAL);
                    }
                    if (flagSet(flags, WasiSubClockFlags.SUBSCRIPTION_CLOCK_ABSTIME)) {
                        timeout -= clockTime(clockId);
                    }
                    clockSubs.add(Map.entry(timeout, userData));
                    break;
                case WasiEventType.FD_READ:
                case WasiEventType.FD_WRITE:
                    int fd = memory.readInt(inPtr);
                    if (fd < 0) {
                        return wasiResult(WasiErrno.EBADF);
                    }
                    var descriptor = descriptors.get(fd);
                    if (descriptor instanceof InStream && eventType == WasiEventType.FD_READ) {
                        readSubs.add(Map.entry((InStream) descriptor, userData));
                    } else if (descriptor instanceof OutStream
                            && eventType == WasiEventType.FD_WRITE) {
                        // assume output streams are always writable
                        writeEvent(memory, outPtr, userData, eventType, WasiErrno.ESUCCESS);
                        outPtr += 32;
                        nevents++;
                    } else {
                        WasiErrno errno;
                        if (descriptor == null) {
                            errno = WasiErrno.EBADF;
                        } else if (descriptor instanceof OpenFile) {
                            // per specification: this event always triggers for regular files
                            errno = WasiErrno.ESUCCESS;
                        } else {
                            errno = WasiErrno.ENOTSUP;
                        }
                        writeEvent(memory, outPtr, userData, eventType, errno);
                        outPtr += 32;
                        nevents++;
                    }
                    break;
                default:
                    return wasiResult(WasiErrno.EINVAL);
            }
            inPtr += 32;
        }

        // sleep until the earliest clock sub, or forever if we only have read subs
        long minTimeout = clockSubs.stream().mapToLong(Entry::getKey).min().orElse(Long.MAX_VALUE);

        // loop until at least one event is triggered
        long start = System.nanoTime();
        do {
            // process available read events
            for (var entry : readSubs) {
                InStream stream = entry.getKey();
                long userData = entry.getValue();
                try {
                    int available = stream.available();
                    if (available <= 0) {
                        continue;
                    }
                    writeEvent(memory, outPtr, userData, WasiEventType.FD_READ, WasiErrno.ESUCCESS);
                    memory.writeLong(outPtr + 16, available);
                    outPtr += 32;
                    nevents++;
                } catch (IOException e) {
                    writeEvent(memory, outPtr, userData, WasiEventType.FD_READ, WasiErrno.EIO);
                    outPtr += 32;
                    nevents++;
                }
            }

            // sleep if no events have triggered
            long elapsed = System.nanoTime() - start;
            if (nevents == 0) {
                long duration = max(minTimeout, 0) - elapsed;
                // poll if we have read subs, rather than waiting for the full clock timeout
                if (!readSubs.isEmpty()) {
                    duration = min(duration, MILLISECONDS.toNanos(100));
                }
                try {
                    NANOSECONDS.sleep(duration);
                } catch (InterruptedException e) {
                    throw new ChicoryException("Thread interrupted", e);
                }
            }

            // process available clock events
            for (var entry : clockSubs) {
                long timeout = entry.getKey();
                long userData = entry.getValue();
                if (timeout <= elapsed) {
                    writeEvent(memory, outPtr, userData, WasiEventType.CLOCK, WasiErrno.ESUCCESS);
                    outPtr += 32;
                    nevents++;
                }
            }
        } while (nevents == 0);

        memory.writeI32(neventsPtr, nevents);
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public void procExit(int code) {
        logger.tracef("proc_exit: [%s]", code);
        if (code == 0 && !throwOnExit0) {
            throw new ExecutionCompletedException("proc_exit: 0");
        }
        throw new WasiExitException(code);
    }

    
    public int procRaise(int sig) {
        logger.tracef("proc_raise: [%s]", sig);
        throw new WasmRuntimeException("We don't yet support this WASI call: proc_raise");
    }

    
    public int randomGet(Memory memory, int buf, int bufLen) {
        logger.tracef("random_get: [%s, %s]", buf, bufLen);
        if (bufLen < 0) {
            return wasiResult(WasiErrno.EINVAL);
        }

        byte[] data = new byte[min(bufLen, 4096)];
        int written = 0;
        while (written < bufLen) {
            if (Thread.currentThread().isInterrupted()) {
                throw new ChicoryException("Thread interrupted");
            }
            int size = min(data.length, bufLen - written);
            if (size < data.length) {
                data = new byte[size];
            }
            random.nextBytes(data);
            memory.write(buf + written, data, 0, size);
            written += size;
        }
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int schedYield() {
        logger.trace("sched_yield");
        // do nothing here
        return wasiResult(WasiErrno.ESUCCESS);
    }

    
    public int sockAccept(int sock, int fdFlags, int roFdPtr) {
        logger.tracef("sock_accept: [%s, %s, %s]", sock, fdFlags, roFdPtr);
        throw new WasmRuntimeException("We don't yet support this WASI call: sock_accept");
    }

    
    public int sockRecv(
            int sock, int riDataPtr, int riDataLen, int riFlags, int roDataLenPtr, int roFlagsPtr) {
        logger.tracef(
                "sock_recv: [%s, %s, %s, %s, %s, %s]",
                sock, riDataPtr, riDataLen, riFlags, roDataLenPtr, roFlagsPtr);
        throw new WasmRuntimeException("We don't yet support this WASI call: sock_recv");
    }

    
    public int sockSend(int sock, int siDataPtr, int siDataLen, int siFlags, int retDataLenPtr) {
        logger.tracef(
                "sock_send: [%s, %s, %s, %s, %s]",
                sock, siDataPtr, siDataLen, siFlags, retDataLenPtr);
        throw new WasmRuntimeException("We don't yet support this WASI call: sock_send");
    }

    
    public int sockShutdown(int sock, int how) {
        logger.tracef("sock_shutdown: [%s, %s]", sock, how);
        Descriptor descriptor = descriptors.get(sock);
        if (descriptor == null) {
            return wasiResult(WasiErrno.EBADF);
        }
        // sockets are not supported, so this cannot be a socket
        return wasiResult(WasiErrno.ENOTSOCK);
    }

    public HostFunction[] toHostFunctions() {
        return WasiPreview1_ModuleFactory.toHostFunctions(this);
    }

    private int wasiResult(WasiErrno errno) {
        if (errno != WasiErrno.ESUCCESS) {
            logger.tracef("result = %s", errno.name());
        }
        return errno.value();
    }

    private static void writeEvent(
            Memory memory, int index, long userData, byte eventType, WasiErrno errno) {
        memory.fill((byte) 0, index, index + 32);
        memory.writeLong(index, userData);
        memory.writeShort(index + 8, (short) errno.value());
        memory.writeByte(index + 10, eventType);
    }

    private long clockTime(int clockId) {
        switch (clockId) {
            case WasiClockId.REALTIME:
                Instant now = clock.instant();
                return SECONDS.toNanos(now.getEpochSecond()) + now.getNano();
            case WasiClockId.MONOTONIC:
                return System.nanoTime();
            default:
                throw new IllegalArgumentException("Invalid clockId: " + clockId);
        }
    }

    private static Posix.Time time(long nanos, int flags, int setFlag, int nowFlag) throws Errno {
        boolean set = flagSet(flags, setFlag);
        boolean now = flagSet(flags, nowFlag);
        if (set && now) {
            throw new Errno(WasiErrno.EINVAL);
        }
        return new Posix.Time(set || now, set ? (Long) nanos : null);
    }

    private WasiErrno fileSync(int fd, boolean metadata) {
        var descriptor = descriptors.get(fd);
        if (descriptor == null) {
            return WasiErrno.EBADF;
        }

        if ((descriptor instanceof InStream)
                || (descriptor instanceof OutStream)
                || (descriptor instanceof Directory)) {
            return WasiErrno.EINVAL;
        }

        if (!(descriptor instanceof OpenFile)) {
            throw unhandledDescriptor(descriptor);
        }
        try {
            Posix.sync(((OpenFile) descriptor).fd(), metadata);
        } catch (Errno e) {
            return e.errno;
        }
        return WasiErrno.ESUCCESS;
    }

    private static void writeFileStat(Memory memory, int buf, Posix.Stat stat) {
        memory.writeLong(buf, stat.dev());
        memory.writeLong(buf + 8, stat.ino());
        memory.write(buf + 16, new byte[8]);
        memory.writeByte(buf + 16, (byte) stat.type().value());
        memory.writeLong(buf + 24, stat.nlink());
        memory.writeLong(buf + 32, stat.size());
        memory.writeLong(buf + 40, stat.atime());
        memory.writeLong(buf + 48, stat.mtime());
        memory.writeLong(buf + 56, stat.ctime());
    }

    private static boolean flagSet(long flags, long mask) {
        if (Long.bitCount(mask) != 1) {
            throw new IllegalArgumentException("mask must be a single bit");
        }
        return (flags & mask) != 0;
    }

    private static RuntimeException unhandledDescriptor(Descriptor descriptor) {
        return new WasmRuntimeException("Unhandled descriptor: " + descriptor.getClass().getName());
    }
}
