package rana.platform.wasi;

import static java.nio.charset.StandardCharsets.UTF_8;

import rana.platform.wasi.Posix.Errno;
import java.util.ArrayDeque;
import java.util.Arrays;

/**
 * Rana: paths are resolved as wasmtime (cap-std) resolves them, so that an extension never leaves the preopened folder:
 * no absolute paths, and ".." stops at the folder of the descriptor. A path is walked one name at a time, from an open
 * folder to the next, and no system call follows a link; what a link holds is walked in the same way, so it must be
 * relative and stay inside. So a folder that another process replaces by a link in the meantime does not lead outside.
 */
final class Folders {
    private Folders() {}

    /** the last name of a path in its open folder ("." for the folder itself); slash: it must be a folder */
    record Place(int dir, String name, boolean slash) {
        Posix.Stat stat() throws Errno {
            return Posix.stat(dir, name);
        }

        boolean isItself() {
            return name.equals(".");
        }

        void folderIfSlash() throws Errno {
            if (slash && !stat().isFolder()) {
                throw new Errno(WasiErrno.ENOTDIR);
            }
        }
    }

    interface Use<T> {
        T at(Place place) throws Errno;
    }

    private static final int LINKS = 40;

    /** use with the place of path below the open folder root; with follow, its last name is not a link */
    static <T> T walk(int root, String path, boolean follow, Use<T> use) throws Errno {
        if (path.isEmpty()) {
            throw new Errno(WasiErrno.ENOENT);
        }
        if (path.indexOf('\0') >= 0) {
            throw new Errno(WasiErrno.EINVAL);
        }
        if (path.startsWith("/")) {
            throw new Errno(WasiErrno.EPERM);
        }
        var parts = new ArrayDeque<String>(Arrays.asList(path.split("/", -1)));
        // the folders below root on the way to the present one
        var way = new ArrayDeque<Integer>();
        int links = 0;
        try {
            while (!parts.isEmpty()) {
                String part = parts.pollFirst();
                int dir = way.isEmpty() ? root : way.peekLast();
                if (part.isEmpty() || part.equals(".")) {
                    continue;
                }
                if (part.equals("..")) {
                    if (way.isEmpty()) {
                        throw new Errno(WasiErrno.EPERM);
                    }
                    Posix.close(way.pollLast());
                    continue;
                }
                boolean last = parts.stream().allMatch(p -> p.isEmpty() || p.equals("."));
                String target;
                if (last) {
                    target = follow ? linkAt(dir, part) : null;
                    if (target == null) {
                        return use.at(new Place(dir, part, !parts.isEmpty()));
                    }
                } else {
                    try {
                        way.addLast(Posix.openat(dir, part, Posix.PATH | Posix.DIRECTORY));
                        continue;
                    } catch (Errno e) {
                        target = e.errno == WasiErrno.ELOOP || e.errno == WasiErrno.ENOTDIR || e.errno == WasiErrno.EMLINK
                                ? linkAt(dir, part) : null;
                        if (target == null) {
                            throw e;
                        }
                    }
                }
                if (++links > LINKS) {
                    throw new Errno(WasiErrno.ELOOP);
                }
                if (target.isEmpty()) {
                    throw new Errno(WasiErrno.ENOENT);
                }
                if (target.startsWith("/")) {
                    throw new Errno(WasiErrno.EPERM);
                }
                String[] more = target.split("/", -1);
                for (int i = more.length - 1; i >= 0; i--) {
                    parts.addFirst(more[i]);
                }
            }
            return use.at(new Place(way.isEmpty() ? root : way.peekLast(), ".", true));
        } finally {
            way.forEach(Posix::close);
        }
    }

    /** what the link of this name holds, or null if it is none */
    private static String linkAt(int dir, String name) throws Errno {
        try {
            return new String(Posix.readlink(dir, name), UTF_8);
        } catch (Errno e) {
            if (e.errno == WasiErrno.EINVAL || e.errno == WasiErrno.ENOENT) {
                return null;
            }
            throw e;
        }
    }
}
