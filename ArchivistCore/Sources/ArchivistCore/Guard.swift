import Darwin
import Foundation

enum Guard {
    static func open(_ p: String, _ flags: Int32, _ mode: mode_t = 0) -> Int32 {
        let fd = Darwin.open(p, flags & ~O_NOFOLLOW | O_NOFOLLOW_ANY, mode)
        if fd >= 0 || !refused(errno) || !noLinkAbove(p) { return fd }
        return Darwin.open(p, flags | O_NOFOLLOW, mode)
    }

    @discardableResult static func unlink(_ p: String) -> Int32 {
        if unlinkat(AT_FDCWD, p, AT_SYMLINK_NOFOLLOW_ANY) == 0 { return 0 }
        return retry(p) { Darwin.unlink(p) }
    }

    static func rename(_ from: String, _ to: String, _ flags: UInt32 = 0) -> Int32 {
        if renamex_np(from, to, flags | UInt32(RENAME_NOFOLLOW_ANY)) == 0 { return 0 }
        return retry(from, to) { renamex_np(from, to, flags) }
    }

    static func link(_ existing: String, _ new: String) -> Int32 {
        if linkat(AT_FDCWD, existing, AT_FDCWD, new, AT_SYMLINK_NOFOLLOW_ANY) == 0 { return 0 }
        return retry(existing, new) { Darwin.link(existing, new) }
    }

    @discardableResult static func chmod(_ p: String, _ mode: mode_t) -> Int32 {
        if fchmodat(AT_FDCWD, p, mode, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY) == 0 { return 0 }
        return retry(p) { lchmod(p, mode) }
    }

    @discardableResult static func chflags(_ p: String, _ flags: UInt32) -> Int32 {
        let fd = Darwin.open(p, O_RDONLY | O_SYMLINK | O_NOFOLLOW_ANY)
        if fd >= 0 {
            defer { close(fd) }
            if fchflags(fd, flags) == 0 { return 0 }
        }
        return retry(p) { lchflags(p, flags) }
    }

    static func lstat(_ p: String, _ st: inout stat) -> Int32 {
        if fstatat(AT_FDCWD, p, &st, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY) == 0 { return 0 }
        guard refused(errno), noLinkAbove(p) else { return -1 }
        return Darwin.lstat(p, &st)
    }

    static func mkdir(_ p: String, _ mode: mode_t) -> Int32 {
        let pfd = Darwin.open(parent(p), O_SEARCH | O_NOFOLLOW_ANY)
        if pfd >= 0 {
            defer { close(pfd) }
            return mkdirat(pfd, (p as NSString).lastPathComponent, mode)
        }
        return retry(p) { Darwin.mkdir(p, mode) }
    }

    static func makeDirs(_ p: String) throws {
        var st = stat()
        if lstat(p, &st) == 0 {
            if st.st_mode & S_IFMT == S_IFDIR { return }
            throw ArchivistError.refused("\(p): something other than a folder is here")
        }
        let up = parent(p)
        if up != p && up != "/" { try makeDirs(up) }
        if mkdir(p, 0o777) != 0 && errno != EEXIST { throw ArchivistError.io("mkdir", p, errno) }
    }

    static func copy(_ s: String, to t: String, kind: EntryKind, state: copyfile_state_t?, flags: Int32, created: inout Bool) -> Int32 {
        created = false
        if kind == .symlink {
            guard noLinkAbove(t) else { errno = ELOOP; return -1 }
            let r = copyfile(s, t, state, copyfile_flags_t(flags | COPYFILE_EXCL | COPYFILE_NOFOLLOW))
            if r != 0 { let e = errno; var st = stat(); created = e != EEXIST && Darwin.lstat(t, &st) == 0; errno = e }
            return r
        }
        if flags & COPYFILE_CLONE != 0 {
            if clonefile(s, t, UInt32(CLONE_NOFOLLOW | CLONE_NOFOLLOW_ANY)) == 0 { return 0 }
            if [EEXIST, ELOOP, ENOSPC, EDQUOT].contains(errno) { return -1 }
        }
        let a = Darwin.open(s, O_RDONLY | O_NOFOLLOW)
        guard a >= 0 else { return -1 }
        defer { close(a) }
        let b = open(t, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard b >= 0 else { return -1 }
        created = true
        let r = fcopyfile(a, b, state, copyfile_flags_t(flags & ~(COPYFILE_CLONE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)))
        let e = errno
        if close(b) != 0 && r == 0 { return -1 }
        errno = e
        return r
    }

    static func copyMetadata(from s: String, to t: String, _ flags: Int32) -> Int32 {
        let byPath = { () -> Int32 in
            guard noLinkAbove(t) else { errno = ELOOP; return -1 }
            return copyfile(s, t, nil, copyfile_flags_t(flags | COPYFILE_NOFOLLOW))
        }
        var st = stat()
        guard lstat(t, &st) == 0 else { return -1 }
        if st.st_mode & S_IFMT == S_IFLNK { return byPath() }
        let b = Darwin.open(t, O_RDONLY | O_NOFOLLOW_ANY)
        guard b >= 0 else { return errno == ELOOP ? -1 : byPath() }
        defer { close(b) }
        let a = Darwin.open(s, O_RDONLY | O_NOFOLLOW)
        guard a >= 0 else { return byPath() }
        defer { close(a) }
        if fcopyfile(a, b, nil, copyfile_flags_t(flags)) == 0 { return 0 }
        return refused(errno) || errno == EPERM ? byPath() : -1
    }

    static func removeTree(_ p: String) -> Int32 {
        let dfd = Darwin.open(parent(p), O_SEARCH | O_NOFOLLOW_ANY)
        guard dfd >= 0 else {
            let e = errno
            guard refused(e), noLinkAbove(p) else { return e }
            do { try FileManager.default.removeItem(atPath: p); return 0 } catch { return (error as NSError).code == NSFileNoSuchFileError ? ENOENT : EIO }
        }
        defer { close(dfd) }
        return Array((p as NSString).lastPathComponent.utf8CString).withUnsafeBufferPointer { removeAt(dfd, $0.baseAddress!) }
    }

    private static func removeAt(_ dfd: Int32, _ name: UnsafePointer<CChar>) -> Int32 {
        var st = stat()
        guard fstatat(dfd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno }
        guard st.st_mode & S_IFMT == S_IFDIR else { return unlinkat(dfd, name, 0) == 0 ? 0 : errno }
        let cfd = openat(dfd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard cfd >= 0 else { return errno }
        guard let dir = fdopendir(cfd) else { let e = errno; close(cfd); return e }
        var names: [[CChar]] = []
        while let ent = readdir(dir) {
            let n = withUnsafeBytes(of: ent.pointee.d_name) { raw in
                Array(raw.bindMemory(to: CChar.self).prefix(Int(ent.pointee.d_namlen))) + [0]
            }
            if n != [46, 0] && n != [46, 46, 0] { names.append(n) }
        }
        var failed: Int32 = 0
        for n in names {
            let e = n.withUnsafeBufferPointer { removeAt(dirfd(dir), $0.baseAddress!) }
            if e != 0 && e != ENOENT { failed = e; break }
        }
        closedir(dir)
        if failed != 0 { return failed }
        return unlinkat(dfd, name, AT_REMOVEDIR) == 0 ? 0 : errno
    }


    private static func parent(_ p: String) -> String { (p as NSString).deletingLastPathComponent }

    private static func refused(_ e: Int32) -> Bool { e == ENOTSUP || e == EINVAL || e == EACCES }

    static func noLinkAbove(_ p: String) -> Bool {
        var path = ""
        for part in parent(p).split(separator: "/") {
            path += "/" + part
            var st = stat()
            if Darwin.lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFLNK { return false }
        }
        return true
    }

    private static func retry(_ paths: String..., then plain: () -> Int32) -> Int32 {
        let e = errno
        guard refused(e), paths.allSatisfy(noLinkAbove) else { errno = e; return -1 }
        return plain()
    }
}
