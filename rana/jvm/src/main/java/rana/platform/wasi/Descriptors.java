package rana.platform.wasi;

import static java.util.Objects.requireNonNull;

import java.io.Closeable;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.lang.ref.Cleaner;
import java.nio.channels.NonReadableChannelException;
import java.nio.channels.NonWritableChannelException;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.NavigableSet;
import java.util.TreeSet;

final class Descriptors {
    private final List<Descriptor> descriptors = new ArrayList<>();
    private final NavigableSet<Integer> freeFds = new TreeSet<>();

    public Descriptor get(int fd) {
        if (fd < 0 || fd >= descriptors.size()) {
            return null;
        }
        return descriptors.get(fd);
    }

    public int allocate(Descriptor descriptor) {
        Integer fd = freeFds.pollFirst();
        if (fd != null) {
            descriptors.set(fd, descriptor);
            return fd;
        }
        descriptors.add(descriptor);
        return descriptors.size() - 1;
    }

    public void free(int fd) {
        descriptors.set(fd, null);
        freeFds.add(fd);
    }

    public void set(int fd, Descriptor descriptor) {
        descriptors.set(fd, descriptor);
    }

    public void closeAll() {
        RuntimeException exception = null;
        for (var descriptor : descriptors) {
            try {
                if (descriptor instanceof Closeable) {
                    ((Closeable) descriptor).close();
                }
            } catch (Throwable t) {
                if (exception == null) {
                    exception = new RuntimeException();
                }
                exception.addSuppressed(t);
            }
        }
        if (exception != null) {
            throw exception;
        }
    }

    interface Descriptor {}

    interface DataReader {
        int read(byte[] data) throws IOException;
    }

    interface DataWriter {
        int write(byte[] data) throws IOException;
    }

    interface Directory {
        /** the open folder */
        int fd() throws Posix.Errno;

        /** what fd_readdir lists, from its first call on */
        List<Posix.Entry> entries();

        void entries(List<Posix.Entry> found);
    }

    /** Rana: a descriptor of the system; closed at the latest when nothing uses it any more */
    static final class Fd implements Closeable {
        private static final Cleaner CLEANER = Cleaner.create();
        private final int number;
        private final Cleaner.Cleanable closing;

        Fd(int number) {
            this.number = number;
            this.closing = CLEANER.register(this, () -> Posix.close(number));
        }

        int number() {
            return number;
        }

        @Override
        public void close() {
            closing.clean();
        }
    }

    static final class InStream implements Descriptor, DataReader {
        private final InputStream in;
        private final boolean tty;

        public InStream(InputStream in) {
            this(in, true);
        }

        public InStream(InputStream in, boolean tty) {
            this.in = requireNonNull(in);
            this.tty = tty;
        }

        public boolean isTty() {
            return tty;
        }

        @Override
        public int read(byte[] data) throws IOException {
            return in.read(data);
        }

        public int available() throws IOException {
            return in.available();
        }
    }

    static final class OutStream implements Descriptor, DataWriter {
        private final OutputStream out;
        private final boolean tty;

        public OutStream(OutputStream out) {
            this(out, true);
        }

        public OutStream(OutputStream out, boolean tty) {
            this.out = requireNonNull(out);
            this.tty = tty;
        }

        public boolean isTty() {
            return tty;
        }

        @Override
        public int write(byte[] data) throws IOException {
            out.write(data);
            return data.length;
        }
    }

    private abstract static class Listed implements Descriptor, Directory, Closeable {
        private List<Posix.Entry> entries;

        @Override
        public List<Posix.Entry> entries() {
            return entries;
        }

        @Override
        public void entries(List<Posix.Entry> found) {
            entries = found;
        }
    }

    static final class PreopenedDirectory extends Listed {
        private final byte[] name;
        private final Path path;
        private Fd open;

        public PreopenedDirectory(byte[] name, Path path) {
            this.name = requireNonNull(name);
            this.path = requireNonNull(path);
        }

        public byte[] name() {
            return name;
        }

        /** opened when it is first used: most extensions use no files */
        @Override
        public int fd() throws Posix.Errno {
            if (open == null) {
                open = new Fd(Posix.openat(Posix.CURRENT, path.toString(), Posix.RDONLY | Posix.DIRECTORY));
            }
            return open.number();
        }

        @Override
        public void close() {
            if (open != null) {
                open.close();
            }
        }
    }

    static final class OpenDirectory extends Listed {
        private final Fd open;

        public OpenDirectory(Fd open) {
            this.open = requireNonNull(open);
        }

        @Override
        public int fd() {
            return open.number();
        }

        @Override
        public void close() {
            open.close();
        }
    }

    static final class OpenFile implements Descriptor, Closeable, DataReader, DataWriter {
        private final Fd open;
        private final int fdFlags;
        private final long rights;
        private final boolean readable;
        private final boolean writable;

        public OpenFile(Fd open, int fdFlags, long rights, boolean readable, boolean writable) {
            this.open = requireNonNull(open);
            this.fdFlags = fdFlags;
            this.rights = rights;
            this.readable = readable;
            this.writable = writable;
        }

        public int fd() {
            return open.number();
        }

        public int fdFlags() {
            return fdFlags;
        }

        public long rights() {
            return rights;
        }

        @Override
        public int read(byte[] data) throws IOException {
            return read(data, -1);
        }

        public int read(byte[] data, long position) throws IOException {
            if (!readable) {
                throw new NonReadableChannelException();
            }
            return Posix.read(fd(), data, position);
        }

        @Override
        public int write(byte[] data) throws IOException {
            return write(data, -1);
        }

        public int write(byte[] data, long position) throws IOException {
            if (!writable) {
                throw new NonWritableChannelException();
            }
            return Posix.write(fd(), data, position);
        }

        @Override
        public void close() {
            open.close();
        }
    }
}
