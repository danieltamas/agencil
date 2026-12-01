import Foundation

/// What one seat run is shown and where it works (docs/U6-SPEC.md "Ask with a repo", "Briefs").
struct Packet {
    let prompt: String
    /// The exported repo, which is also the seat's working directory; nil when the ask named no repo.
    let copy: URL?
    /// Where this seat run's copies of the attached images were written, for the harness that takes them as flags.
    var imagePaths: [String] = []
}

extension Broker {
    func packet(seat: Seat, runDirectory: URL, repo: String?, question: String, files: [(path: String, text: String)],
                transcript: [(asked: String, answered: String)], snapshot: Snapshot? = nil, verbatim: Bool = false,
                images: [AttachedImage] = []) throws -> Packet {
        var copy: URL?
        if let repo {
            let target = runDirectory.appendingPathComponent("copy")
            try RepoCopy.export(repo: repo, commit: snapshot?.commit ?? "HEAD", patch: snapshot?.patch, to: target)
            copy = target
        }
        var shown = files
        var withheld = 0
        if seat.hosted {
            let rules = try copy.map(Redaction.init(copy:)) ?? Redaction()
            if let copy { try rules.sweep(copy: copy) }
            shown = files.filter { !rules.withholds(attachment: $0.path, text: $0.text, base: repo) }
            withheld = files.count - shown.count
        }
        let shownImages = try imagesFor(seat, images, runDirectory: runDirectory)
        let briefsRoot = copy ?? (Adapter.restrictsExternalDirectories(seat.harness) ? runDirectory : nil)
        guard let briefsRoot, !shown.isEmpty else {
            return Packet(prompt: Adapter.prompt(question: question, files: shown, transcript: transcript, withheld: withheld, verbatim: verbatim,
                                                 imageLines: shownImages.lines), copy: copy, imagePaths: shownImages.paths)
        }
        let names = try RepoCopy.writeBriefs(shown, into: briefsRoot)
        return Packet(prompt: Adapter.prompt(question: question, files: [], transcript: transcript, attached: names, withheld: withheld, verbatim: verbatim,
                                             imageLines: shownImages.lines),
                      copy: copy, imagePaths: shownImages.paths)
    }

    /// What a seat run is given of the attached images: a seat that can see them gets a private copy in its run
    /// directory (claude is told the path, codex gets it as a flag); any other seat is only told one was attached.
    private func imagesFor(_ seat: Seat, _ images: [AttachedImage], runDirectory: URL) throws -> (paths: [String], lines: [String]) {
        guard !images.isEmpty else { return ([], []) }
        guard Adapter.seesImages(seat.harness) else {
            return ([], images.map { "IMAGE \($0.name): attached, not shown to this seat" })
        }
        let folder = runDirectory.appendingPathComponent("images")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var paths: [String] = []
        for image in images {
            let url = folder.appendingPathComponent(image.name)
            guard FileManager.default.createFile(atPath: url.path, contents: image.data, attributes: [.posixPermissions: 0o600]) else {
                throw Refusal(exit: 70, message: "failed: could not write the attached image")
            }
            paths.append(url.path)
        }
        let lines = seat.harness == "claude" ? paths.map { "IMAGE FILE \($0) (an attached image; open it with your Read tool)" } : []
        return (paths, lines)
    }

    func removeStrandedCopies(except asking: Set<String>) {
        let runs = directory.appendingPathComponent("runs")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: runs.path)) ?? [] where name.hasPrefix("th_") && !asking.contains(name) {
            reportLeft(RunsTree.removeRunChildren(runs: runs, run: name, ["copy", SeatHome.folder]), run: name)
        }
    }

    /// Removes the exported repo and the seat's own home (its login copy included) of an exchange that has ended,
    /// whatever its outcome. The seat could write its run directory, so the delete never follows a link it left.
    func removeCopy(thread: String, seq: Int) {
        let run = "\(thread)-\(seq)"
        reportLeft(RunsTree.removeRunChildren(runs: directory.appendingPathComponent("runs"), run: run, [SeatHome.folder, "copy"]), run: run)
    }

    /// A seat can build a tree the cleanup cannot finish (deeper than RunsTree.removalDepth); what stays is said, not hidden.
    private func reportLeft(_ left: Int, run: String) {
        guard left > 0 else { return }
        FileHandle.standardError.write(Data("agencil: cleanup of run \(run) left \(left) entries or subtrees in place\n".utf8))
    }
}

extension Broker {
    /// The `repo` of an ask: an absolute path that is the top of a git work tree, else the ask fails.
    func repository(_ value: Any?) throws -> String? {
        if value == nil || value is NSNull { return nil }
        guard let path = value as? String, RepoCopy.isRepository(path) else {
            throw Refusal(exit: 4, message: "failed: repo \(value as? String ?? "") is not a git repository")
        }
        return path
    }

    /// The invocation started under the sandbox, with a private temporary directory inside the run directory.
    func confined(_ invocation: Invocation, copy: URL, runDirectory: URL, harness: String) throws -> Invocation {
        let launcher = try Confinement.executable(environment: environment)
        let temporary = runDirectory.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let home = Confinement.home(environment: environment)
        let egressPort = try egressPort(for: harness)
        let bundles = Confinement.developerBundles(environment: environment, brokerHome: directory.path)
        let argv = try Confinement.wrap(invocation.argv, launcher: launcher, copy: copy, runDirectory: runDirectory, harness: harness,
                                        home: home, brokerHome: directory.path, egressPort: egressPort, developerBundles: bundles)
        // Claude ignores TMPDIR and makes /tmp/claude-<uid>, which the profile denies, unless CLAUDE_CODE_TMPDIR names a place.
        let temporaryEnvironment = ["TMPDIR": temporary.path, "CLAUDE_CODE_TMPDIR": temporary.path]
        var confinedEnvironment = temporaryEnvironment.merging(egressPort.map(Egress.environment(port:)) ?? [:]) { _, mine in mine }
        if let seatHome = try SeatHome.prepare(harness: harness, runDirectory: runDirectory, home: home) {
            confinedEnvironment.merge(seatHome) { _, mine in mine }
        }
        // The seat starts in the copy: it gets the absolute spelling of the developer directory the profile grants.
        if let developer = Confinement.developerDirectory(environment: environment, brokerHome: directory.path) {
            confinedEnvironment["DEVELOPER_DIR"] = developer
        }
        // Outside the sandbox Claude reads its own Keychain login; inside it, the broker passes the token (docs/U39-SPEC.md).
        let login = harness == "claude" ? try ClaudeLogin.secretEnvironment(environment: environment) : [:]
        return Invocation(argv: argv, environment: invocation.environment.merging(confinedEnvironment) { _, mine in mine },
                          workingDirectory: copy.path, stdoutIsAnswer: invocation.stdoutIsAnswer, usage: invocation.usage,
                          secretEnvironment: invocation.secretEnvironment.merging(login) { _, mine in mine })
    }
}
