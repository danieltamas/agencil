@testable import AgencilCore
import Foundation
import Testing

// A confined seat controls entries inside its run and may replace the run itself.
// Cleanup must enforce the boundary in the broker, preserving every outside target.
struct RunDirCleanupAcceptanceTests {
    @Test func normalRunRemovesCopyAndHomeButKeepsAnswer() throws {
        let fixture = try CleanupFixture()
        let run = fixture.run("th_x-1")
        try fixture.put(run, "copy/nested/deeper/source.swift", "source")
        try fixture.put(run, "copy/top.txt", "export")
        try fixture.put(run, "home/.codex/auth.json", "{}")
        try fixture.put(run, "answer.txt", "answer")

        fixture.broker.removeCopy(thread: "th_x", seq: 1)

        #expect(try fixture.names(run) == ["answer.txt"])
        #expect(try fixture.read(run, "answer.txt") == "answer")
    }

    @Test func linkedRunPreservesOutsideCopyAndHomeAndLink() throws {
        let fixture = try CleanupFixture()
        let run = fixture.run("th_x-1"), outside = fixture.outside.url
        try fixture.put(outside, "copy/keep", "outside copy")
        try fixture.put(outside, "home/keep", "outside home")
        try fixture.link(run, to: outside)

        fixture.broker.removeCopy(thread: "th_x", seq: 1)

        #expect(try fixture.read(outside, "copy/keep") == "outside copy")
        #expect(try fixture.read(outside, "home/keep") == "outside home")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: run.path) == outside.path)
    }

    @Test func linkedCopyIsUnlinkedWithoutDeletingOutsideTarget() throws {
        let fixture = try CleanupFixture()
        let run = fixture.run("th_x-1"), outside = fixture.outside.url
        try fixture.put(outside, "keep", "outside")
        try fixture.put(run, "answer.txt", "answer")
        try fixture.link(run.appendingPathComponent("copy"), to: outside)

        fixture.broker.removeCopy(thread: "th_x", seq: 1)

        // Listing the parent detects a dangling symlink as well as a live one.
        #expect(try fixture.names(run) == ["answer.txt"])
        #expect(try fixture.names(outside) == ["keep"])
        #expect(try fixture.read(outside, "keep") == "outside")
        #expect(try fixture.read(run, "answer.txt") == "answer")
    }

    @Test func nestedLinkDoesNotRedirectRecursiveCopyDeletion() throws {
        let fixture = try CleanupFixture()
        let run = fixture.run("th_x-1"), outside = fixture.outside.url
        try fixture.put(outside, "keep", "outside")
        try fixture.put(run, "copy/nested/local.txt", "local")
        try fixture.put(run, "answer.txt", "answer")
        try fixture.link(run.appendingPathComponent("copy/nested/link"), to: outside)

        fixture.broker.removeCopy(thread: "th_x", seq: 1)

        #expect(try fixture.names(run) == ["answer.txt"])
        #expect(try fixture.names(outside) == ["keep"])
        #expect(try fixture.read(outside, "keep") == "outside")
        #expect(try fixture.read(run, "answer.txt") == "answer")
    }

    @Test func strandedCleanupPreservesAskingRunAndOutsideLinkedRun() throws {
        let fixture = try CleanupFixture()
        let asking = fixture.run("th_asking-1"), stranded = fixture.run("th_stranded-1")
        let outside = fixture.outside.url
        try fixture.put(asking, "copy/keep", "asking copy")
        try fixture.put(asking, "home/keep", "asking home")
        try fixture.put(outside, "copy/keep", "outside copy")
        try fixture.put(outside, "home/keep", "outside home")
        try fixture.put(stranded, "copy/old", "old export")
        try FileManager.default.removeItem(at: stranded)
        try fixture.link(stranded, to: outside)

        fixture.broker.removeStrandedCopies(except: ["th_asking-1"])

        #expect(try fixture.read(asking, "copy/keep") == "asking copy")
        #expect(try fixture.read(asking, "home/keep") == "asking home")
        #expect(try fixture.read(outside, "copy/keep") == "outside copy")
        #expect(try fixture.read(outside, "home/keep") == "outside home")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: stranded.path) == outside.path)
    }

    @Test func missingChildrenAndMissingRunAreHarmless() throws {
        let fixture = try CleanupFixture()
        let sibling = fixture.run("th_untouched-1")
        try fixture.put(sibling, "copy/keep", "untouched copy")
        try fixture.put(sibling, "home/keep", "untouched home")
        // Missing home, missing copy, then both missing; each run keeps its answer.
        for (index, child) in ["copy", "home", ""].enumerated() {
            let run = fixture.run("th_x-\(index + 1)")
            try fixture.put(run, "answer.txt", "answer")
            if !child.isEmpty { try fixture.put(run, "\(child)/nested/file", "temporary") }

            fixture.broker.removeCopy(thread: "th_x", seq: index + 1)

            #expect(try fixture.names(run) == ["answer.txt"])
            #expect(try fixture.read(run, "answer.txt") == "answer")
        }
        let before = try fixture.names(fixture.runs)
        fixture.broker.removeCopy(thread: "th_missing", seq: 1)
        #expect(try fixture.names(fixture.runs) == before)
        #expect(try fixture.read(sibling, "copy/keep") == "untouched copy")
        #expect(try fixture.read(sibling, "home/keep") == "untouched home")
    }
}

private final class CleanupFixture {
    // BrokerHome owns and removes a fresh temporary directory on deinit. The second
    // directory is independent of AGENCIL_HOME and is used only for outside targets.
    let home: BrokerHome
    let outside: BrokerHome
    let broker: Broker
    let runs: URL

    init() throws {
        home = try BrokerHome()
        outside = try BrokerHome()
        let environment = ["AGENCIL_HOME": home.url.path]
        let location = try AgencilHome(directory: home.url, environment: environment)
        broker = try Broker(home: location, environment: environment)
        runs = home.url.appendingPathComponent("runs")
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
    }

    func run(_ name: String) -> URL { runs.appendingPathComponent(name) }

    func put(_ root: URL, _ path: String, _ contents: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: file)
    }

    func link(_ path: URL, to destination: URL) throws {
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: destination)
    }

    func names(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    func read(_ root: URL, _ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}
