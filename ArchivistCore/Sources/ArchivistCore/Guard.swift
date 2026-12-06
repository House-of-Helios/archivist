import Darwin
import Foundation

/// Every change at the destination refuses a symbolic link anywhere in its path, checked by the
/// kernel inside the same call (the *_NOFOLLOW_ANY flags, macOS 11 and later). A folder swapped
/// for a link while a run goes on makes the call fail with ELOOP: it can't steer a write, a
/// delete, a move or a permission change outside the backup. A link that is itself a backed-up
/// item (the last part of the path) is still made, moved, changed and removed as before
/// (probe, 2026-12-06, APFS and HFS+).
///
/// The destination's own path is resolved once when the engine starts (`Engine.resolved`), so
/// below it no part of a path is ever a link. Where a file system or a permission refuses the
/// guarded call itself (ENOTSUP, EINVAL, EACCES), the path is looked at part by part first and
/// the plain call follows: a gap of one call, never worse than before the guard.
enum Guard {
    /// O_NOFOLLOW_ANY covers O_NOFOLLOW (a link at the end fails too); the kernel refuses both at once (EINVAL).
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
        // With EXCL the caller reads ENOTSUP as "no exclusive rename here": the plain call's own errno goes back.
        return retry(from, to) { renamex_np(from, to, flags) }
    }

    static func link(_ existing: String, _ new: String) -> Int32 {
        if linkat(AT_FDCWD, existing, AT_FDCWD, new, AT_SYMLINK_NOFOLLOW_ANY) == 0 { return 0 }
        return retry(existing, new) { Darwin.link(existing, new) }
    }

    /// The item itself (a link's own mode, never its target's).
    @discardableResult static func chmod(_ p: String, _ mode: mode_t) -> Int32 {
        if fchmodat(AT_FDCWD, p, mode, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY) == 0 { return 0 }
        return retry(p) { lchmod(p, mode) }
    }

    /// The item itself. Through a descriptor opened without following any link; an item its
    /// owner may not read (mode 000) can't be opened, and goes by path after a look.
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

    /// A new folder, made inside its parent opened without following any link.
    static func mkdir(_ p: String, _ mode: mode_t) -> Int32 {
        let pfd = Darwin.open(parent(p), O_SEARCH | O_NOFOLLOW_ANY)
        if pfd >= 0 {
            defer { close(pfd) }
            return mkdirat(pfd, (p as NSString).lastPathComponent, mode)
        }
        return retry(p) { Darwin.mkdir(p, mode) }
    }

    /// A folder and any missing folders above it, each made with `mkdir` above.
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

    /// One file or link from the source to a new destination name (`EXCL`: never over anything
    /// there). A file is cloned or copied into a descriptor the guard opened; a link goes by
    /// path after a look (links are few). `created`: whether a failed call left something at
    /// `t` (then it is the caller's to remove). 0, or -1 with errno set.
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
            // Not clonable here (another volume, a file system without clones): copied below.
        }
        let a = Darwin.open(s, O_RDONLY | O_NOFOLLOW)
        guard a >= 0 else { return -1 }
        defer { close(a) }
        let b = open(t, O_WRONLY | O_CREAT | O_EXCL, 0o600)   // its real mode comes with COPYFILE_STAT
        guard b >= 0 else { return -1 }
        created = true
        let r = fcopyfile(a, b, state, copyfile_flags_t(flags & ~(COPYFILE_CLONE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)))
        let e = errno
        // A server may report a failed write only at close (write-behind): then the file is not whole.
        if close(b) != 0 && r == 0 { return -1 }
        errno = e
        return r
    }

    /// copyfile's metadata (dates, mode, flags, ACL, attributes, as `flags` says) from a source
    /// item onto a destination item, through descriptors: the destination is opened without
    /// following any link. 0, or -1 with errno set.
    static func copyMetadata(from s: String, to t: String, _ flags: Int32) -> Int32 {
        let byPath = { () -> Int32 in
            guard noLinkAbove(t) else { errno = ELOOP; return -1 }
            return copyfile(s, t, nil, copyfile_flags_t(flags | COPYFILE_NOFOLLOW))
        }
        var st = stat()
        guard lstat(t, &st) == 0 else { return -1 }
        if st.st_mode & S_IFMT == S_IFLNK { return byPath() }   // a backed-up link: copyfile knows links
        let b = Darwin.open(t, O_RDONLY | O_NOFOLLOW_ANY)
        guard b >= 0 else { return errno == ELOOP ? -1 : byPath() }   // mode 000: not openable, even to change it
        defer { close(b) }
        let a = Darwin.open(s, O_RDONLY | O_NOFOLLOW)
        guard a >= 0 else { return byPath() }
        defer { close(a) }
        if fcopyfile(a, b, nil, copyfile_flags_t(flags)) == 0 { return 0 }
        // A share that won't change attributes through a read-only handle: by path, after the look.
        return refused(errno) || errno == EPERM ? byPath() : -1
    }

    /// Remove a file, a link or a whole folder. A link above it is refused; a link met on the
    /// way down is removed itself, never followed. 0 or an errno (ENOENT: nothing there).
    /// shortcut: one open folder per level, so a tree deeper than the open-file limit (~250) fails safe (kept); walk by name if one ever is.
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
        guard let dir = fdopendir(cfd) else { let e = errno; close(cfd); return e }   // owns cfd from here
        var names: [[CChar]] = []   // raw bytes: a name that is not UTF-8 (exFAT, SMB) must reach unlinkat as it is
        while let ent = readdir(dir) {
            let n = withUnsafeBytes(of: ent.pointee.d_name) { raw in
                Array(raw.bindMemory(to: CChar.self).prefix(Int(ent.pointee.d_namlen))) + [0]
            }
            if n != [46, 0] && n != [46, 46, 0] { names.append(n) }   // "." and ".."
        }
        var failed: Int32 = 0
        for n in names {
            let e = n.withUnsafeBufferPointer { removeAt(dirfd(dir), $0.baseAddress!) }
            if e != 0 && e != ENOENT { failed = e; break }
        }
        closedir(dir)   // before removing it: some servers refuse to remove a folder still open
        if failed != 0 { return failed }
        return unlinkat(dfd, name, AT_REMOVEDIR) == 0 ? 0 : errno
    }

    // MARK: the fallback

    private static func parent(_ p: String) -> String { (p as NSString).deletingLastPathComponent }

    /// The guarded call itself refused, not the change: a file system without the flag, or a
    /// permission the guard's own open needs and the plain call does not.
    private static func refused(_ e: Int32) -> Bool { e == ENOTSUP || e == EINVAL || e == EACCES }

    /// No part of `p` above its last one is a link, looked at part by part.
    static func noLinkAbove(_ p: String) -> Bool {
        var path = ""
        for part in parent(p).split(separator: "/") {
            path += "/" + part
            var st = stat()
            if Darwin.lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFLNK { return false }
        }
        return true
    }

    /// The plain call, when the guarded one was refused and every path still holds no link above.
    private static func retry(_ paths: String..., then plain: () -> Int32) -> Int32 {
        let e = errno
        guard refused(e), paths.allSatisfy(noLinkAbove) else { errno = e; return -1 }
        return plain()
    }
}
