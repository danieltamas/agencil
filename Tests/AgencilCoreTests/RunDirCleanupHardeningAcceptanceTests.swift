@testable import AgencilCore
import Darwin
import Foundation
import os
import Testing

// Seats control run contents and may supply hostile path components or modes.
// The cleanup boundary must reject traversal and handle hostile entries itself.
struct RunDirCleanupHardeningAcceptanceTests {
    @Test func invalidComponentsRefuseTheWholeRemoval() throws {
        let fixture = try HardeningCleanupFixture()
        let roots = [fixture.home.url, fixture.runs, fixture.home.url.appendingPathComponent("victim"),
                     fixture.runs.appendingPathComponent("a/b"), fixture.run]
        for root in roots {
            try fixture.put(root, "copy/file")
            try fixture.put(root, "home/file")
        }
        let names = ["copy", "home"]
        for run in ["../victim", "a/b", ".", "..", ""] {
            #expect(!RunsTree.isComponent(run))
            #expect(RunsTree.removeRunChildren(runs: fixture.runs, run: run, names) == names.count)
            for root in roots {
                #expect(try fixture.read(root, "copy/file") == "sentinel")
                #expect(try fixture.read(root, "home/file") == "sentinel")
            }
        }
        let invalidNames = ["home", "../copy", "copy"]
        #expect(!RunsTree.isComponent("../copy"))
        #expect(RunsTree.removeRunChildren(runs: fixture.runs, run: "th_x-1", invalidNames)
                == invalidNames.count)
        for root in roots {
            #expect(try fixture.read(root, "copy/file") == "sentinel")
            #expect(try fixture.read(root, "home/file") == "sentinel")
        }
    }

    @Test func unreadableHomeChildDoesNotStrandCredentials() throws {
        let fixture = try HardeningCleanupFixture()
        try fixture.put(fixture.run, "home/.a/file")
        try fixture.put(fixture.run, "home/.codex/auth.json")
        let locked = fixture.run.appendingPathComponent("home/.a")
        defer { _ = chmod(locked.path, 0o700) }
        try #require(chmod(locked.path, 0o000) == 0)

        fixture.broker.removeCopy(thread: "th_x", seq: 1)

        #expect(try fixture.names(fixture.run).isEmpty)
    }

    @Test func nonWritableCopyFolderIsFullyRemoved() throws {
        let fixture = try HardeningCleanupFixture()
        try fixture.put(fixture.run, "copy/locked/first")
        try fixture.put(fixture.run, "copy/locked/second")
        let locked = fixture.run.appendingPathComponent("copy/locked")
        defer { _ = chmod(locked.path, 0o700) }
        try #require(chmod(locked.path, 0o500) == 0)

        #expect(RunsTree.removeRunChildren(runs: fixture.runs, run: "th_x-1", ["copy"]) == 0)
        #expect(try fixture.names(fixture.run).isEmpty)
    }

    @Test func excessiveDepthReportsRemainderAndStillRemovesSibling() throws {
        let fixture = try HardeningCleanupFixture()
        #expect(RunsTree.removalDepth == 64)
        try fixture.put(fixture.run, "copy/aaa/file")
        var directory = fixture.run.appendingPathComponent("copy")
        var directories = [directory]
        defer { for path in directories { _ = chmod(path.path, 0o700) } }
        for _ in 0..<(RunsTree.removalDepth + 10) {
            directory.appendPathComponent("z")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            directories.append(directory)
        }
        try fixture.put(directory, "file")

        #expect(RunsTree.removeRunChildren(runs: fixture.runs, run: "th_x-1", ["copy"]) > 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.run.appendingPathComponent("copy/aaa/file").path))
        #expect(try fixture.read(directory, "file") == "sentinel")
    }

    @Test func fifoAndUnixSocketAreRemovedWithoutBlocking() throws {
        let fixture = try HardeningCleanupFixture()
        try fixture.put(fixture.run, "copy/file")
        let copy = fixture.run.appendingPathComponent("copy")
        try #require(mkfifo(copy.appendingPathComponent("fifo").path, 0o600) == 0)
        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(socketFD >= 0)
        defer { close(socketFD) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(copy.appendingPathComponent("socket").path.utf8) + [0]
        try #require(bytes.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(try fixture.names(copy) == ["fifo", "file", "socket"])
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: -1)
        let runs = fixture.runs
        DispatchQueue.global().async {
            let left = RunsTree.removeRunChildren(runs: runs, run: "th_x-1", ["copy"])
            result.withLock { $0 = left }
            done.signal()
        }
        // clock-wait: a blocking FIFO/socket regression must fail within two seconds.
        try #require(done.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(result.withLock { $0 } == 0)
        #expect(try fixture.names(fixture.run).isEmpty)
    }
}

private final class HardeningCleanupFixture {
    let home: BrokerHome
    let broker: Broker
    let runs: URL
    var run: URL { runs.appendingPathComponent("th_x-1") }

    init() throws {
        home = try BrokerHome()
        let environment = ["AGENCIL_HOME": home.url.path]
        let location = try AgencilHome(directory: home.url, environment: environment)
        broker = try Broker(home: location, environment: environment)
        runs = home.url.appendingPathComponent("runs")
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
    }

    func put(_ root: URL, _ path: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("sentinel".utf8).write(to: file)
    }

    func names(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    func read(_ root: URL, _ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}
