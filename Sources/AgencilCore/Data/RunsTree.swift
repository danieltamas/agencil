import Darwin
import Foundation

/// A directory walked by file descriptor: every step is relative to a directory that is already open and never follows
/// a symlink, so a link swapped in while the walk runs cannot send it somewhere else.
enum RunsTree {
    struct Entry {
        let name: String
        let mode: mode_t
        let size: Int64
        let modified: Date

        var isDirectory: Bool { mode & S_IFMT == S_IFDIR }
        var isFile: Bool { mode & S_IFMT == S_IFREG }
    }

    static func failure(_ what: String) -> DataError { DataError(message: "\(what): \(String(cString: strerror(errno)))") }

    /// The directory at `path` opened without following a symlink at its end; nil when it does not exist.
    static func open(_ path: String) throws -> Int32? {
        let descriptor = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if descriptor >= 0 { return descriptor }
        if errno == ENOENT { return nil }
        throw failure("cannot open \(path)")
    }

    /// The child directory `name` of `parent`; nil when it was replaced by something that is not a plain directory.
    static func openChild(_ parent: Int32, _ name: String) throws -> Int32? {
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if descriptor >= 0 { return descriptor }
        if errno == ENOENT || errno == ELOOP || errno == ENOTDIR { return nil }
        throw failure("cannot open \(name)")
    }

    /// The names in `directory`, sorted, without reading any entry's metadata.
    static func names(of directory: Int32) throws -> [String] {
        let copy = dup(directory)
        guard copy >= 0 else { throw failure("cannot read a directory") }
        guard let stream = fdopendir(copy) else {
            let error = failure("cannot read a directory")
            close(copy)
            throw error
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let item = readdir(stream) {
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names.sorted()
    }

    static func entries(of directory: Int32) throws -> [Entry] {
        return try names(of: directory).compactMap { name in
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw failure("cannot inspect \(name)")
            }
            let seconds = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
            return Entry(name: name, mode: info.st_mode, size: Int64(info.st_size), modified: Date(timeIntervalSince1970: seconds))
        }
    }

    /// Total size of the regular files below `directory`.
    static func size(of directory: Int32) throws -> Int64 {
        var total: Int64 = 0
        for entry in try entries(of: directory) {
            if entry.isFile { total += entry.size }
            else if entry.isDirectory, let child = try openChild(directory, entry.name) {
                defer { close(child) }
                total += try size(of: child)
            }
        }
        return total
    }

    /// Deeper than any repo export or harness home; a seat-built tree past it is left, and reported, rather than
    /// letting it spend one broker descriptor and stack frame per level.
    static let removalDepth = 64

    /// One path component: never empty, `.`, `..`, or holding a slash or NUL, so `openat` cannot leave its folder.
    static func isComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    /// Deletes `name` in `parent` and everything below it, returning how many entries or subtrees it had to leave (a count of failures, not of files). A symlink,
    /// at any depth, is unlinked itself and never followed, so a seat that swaps an entry for a link cannot point the
    /// delete at an owner folder. A folder the seat locked (mode 000, not writable) is opened up by descriptor first, and
    /// one entry that resists does not stop its siblings from going.
    static func removeTree(_ parent: Int32, _ name: String, depth: Int = 0) -> Int {
        guard isComponent(name) else { return 1 }
        if unlinkat(parent, name, 0) == 0 || errno == ENOENT { return 0 }
        guard errno == EPERM || errno == EISDIR, depth < removalDepth else { return 1 }
        // Chmods the entry itself, never a link's target: a link swapped in here gets its own mode changed, harmlessly.
        _ = fchmodat(parent, name, 0o700, AT_SYMLINK_NOFOLLOW)
        guard let child = try? openChild(parent, name) else { return unlinkat(parent, name, 0) == 0 || errno == ENOENT ? 0 : 1 }
        var left = 0
        do {
            defer { close(child) }
            // Names only: an entry whose metadata the seat hid must not keep its siblings (the login copy) from going.
            if let below = try? names(of: child) {
                for name in below { left += removeTree(child, name, depth: depth + 1) }
            } else {
                left += 1
            }
        }
        if unlinkat(parent, name, AT_REMOVEDIR) == 0 || errno == ENOENT { return left }
        return left + 1
    }

    /// Deletes the children `names` (each one path component) of the run directory `run` under `runs`, returning how
    /// many entries or subtrees were left (0 when the run or `runs` is missing; all of `names` when either cannot be
    /// opened). A run directory replaced by a link, or by anything but a plain directory, is left alone:
    /// what it points to is not the seat's to have cleaned.
    @discardableResult
    static func removeRunChildren(runs: URL, run: String, _ names: [String]) -> Int {
        guard isComponent(run), names.allSatisfy(isComponent) else { return names.count }
        // Missing (or swapped for a link) is nothing to clean; failing to open is reported as left, never as done.
        do {
            guard let root = try open(runs.path) else { return 0 }
            defer { close(root) }
            guard let folder = try openChild(root, run) else { return 0 }
            defer { close(folder) }
            return names.reduce(0) { $0 + removeTree(folder, $1) }
        } catch {
            return names.count
        }
    }

    /// Deletes the regular files of `entries` (and of the directories below) last modified before `cutoff`, and removes
    /// the directories that deleting emptied. Names in `protected` are left alone. Returns whether anything was
    /// deleted and whether anything is left.
    static func prune(_ directory: Int32, entries: [Entry], protected: Set<String> = [], before cutoff: Date,
                      deleted: (Int64) -> Void) throws -> (removed: Bool, remains: Bool) {
        var removed = false
        var remains = false
        for entry in entries {
            if protected.contains(entry.name) { remains = true; continue }
            if entry.isDirectory {
                guard let child = try openChild(directory, entry.name) else { remains = true; continue }
                let inner: (removed: Bool, remains: Bool)
                do {
                    defer { close(child) }
                    inner = try prune(child, entries: try Self.entries(of: child), before: cutoff, deleted: deleted)
                }
                removed = removed || inner.removed
                if inner.removed, !inner.remains, unlinkat(directory, entry.name, AT_REMOVEDIR) == 0 { continue }
                remains = true
            } else if entry.isFile, entry.modified < cutoff {
                guard unlinkat(directory, entry.name, 0) == 0 else { throw failure("could not delete \(entry.name)") }
                deleted(entry.size)
                removed = true
            } else {
                remains = true
            }
        }
        return (removed, remains)
    }
}
