@testable import AgencilCore
import Foundation
import Testing

@Suite(.serialized)
struct U41XcodePathAcceptanceTests {
    // Threat model: only broker-owned inputs select bundles. Forged paths must not
    // broaden a read grant to homes or credentials, or add any write permission.
    // API assumption: developerBundles has no home argument. With AGENCIL_TEST_SEAMS=1,
    // it uses environment["HOME"] exactly as Confinement.home(environment:) does,
    // and environment["AGENCIL_HOME"] for the Agencil home. Profiles use the same homes.

    // Acceptance 1. A bundle below the fake home is valid unless it is too broad.
    @Test(arguments: ["Other.app", "owner/Applications/Other.app"])
    func developerDirectoryProducesResolvedReadOnlyBundle(relative: String) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        let bundle = try makeBundle(temp.url, relative)
        environment["DEVELOPER_DIR"] = bundle.appendingPathComponent("Contents/Developer").path
        let bundles = Confinement.developerBundles(environment: environment, selectLink: missingLink(temp.url))
        let resolved = U34Support.resolved(bundle)
        #expect(bundles == [resolved])
        let baseline = profile(temp.url, environment: environment)
        let expanded = profile(temp.url, environment: environment, bundles: bundles)
        #expect(readRules(expanded).contains("(subpath \"\(resolved)\")"))
        #expect(writeRules(expanded) == writeRules(baseline))
        #expect(!writeRules(expanded).contains(resolved))
        // Adding a bundle changes only file-read rules (including traversal metadata).
        #expect(nonReadRules(expanded) == nonReadRules(baseline))
    }

    // Acceptance 2: selectLink is always a temporary link, never the host's selection.
    @Test func selectLinkDiscoversBundle() throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        let environment = try prepare(temp.url)
        let bundle = try makeBundle(temp.url, "Linked.app")
        let link = temp.url.appendingPathComponent("selected")
        try FileManager.default.createSymbolicLink(atPath: link.path,
            withDestinationPath: "Linked.app/Contents/Developer")
        #expect(Confinement.developerBundles(environment: environment, selectLink: link.path)
            == [U34Support.resolved(bundle)])
    }

    @Test func distinctInputsReturnEachBundleOnce() throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        let other = try makeBundle(temp.url, "Other.app")
        let linked = try makeBundle(temp.url, "Linked.app")
        environment["DEVELOPER_DIR"] = other.appendingPathComponent("Contents/Developer").path
        let link = temp.url.appendingPathComponent("selected")
        try FileManager.default.createSymbolicLink(at: link,
            withDestinationURL: linked.appendingPathComponent("Contents/Developer"))
        let bundles = Confinement.developerBundles(environment: environment, selectLink: link.path)
        #expect(bundles.count == 2)
        #expect(Set(bundles) == Set([U34Support.resolved(other), U34Support.resolved(linked)]))
    }

    @Test(arguments: [false, true])
    func sameBundleInputsAreDeduplicated(useAlias: Bool) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        let bundle = try makeBundle(temp.url, "Linked.app")
        let developer = bundle.appendingPathComponent("Contents/Developer")
        let link = temp.url.appendingPathComponent("selected")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: developer)
        environment["DEVELOPER_DIR"] = useAlias ? link.path : developer.path
        #expect(Confinement.developerBundles(environment: environment, selectLink: link.path)
            == [U34Support.resolved(bundle)])
    }

    // Acceptance 3: invalid inputs must not fall back to a parent directory grant.
    @Test(arguments: ["missing", "empty", "root", "home", "wrong-suffix", "non-app",
                      "nonexistent", ".ssh", ".aws", ".gnupg", ".codex", ".agencil"])
    func invalidDeveloperDirectoriesYieldNothing(scenario: String) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        switch scenario {
        case "missing": break
        case "empty": environment["DEVELOPER_DIR"] = ""
        case "root": environment["DEVELOPER_DIR"] = "/"
        case "home": environment["DEVELOPER_DIR"] = environment["HOME"]
        case "wrong-suffix":
            let bundle = try makeBundle(temp.url, "Other.app")
            environment["DEVELOPER_DIR"] = bundle.appendingPathComponent("Contents").path
        case "non-app":
            let folder = try makeBundle(temp.url, "NotABundle")
            environment["DEVELOPER_DIR"] = folder.appendingPathComponent("Contents/Developer").path
        case "nonexistent":
            environment["DEVELOPER_DIR"] = temp.url.appendingPathComponent("Missing.app/Contents/Developer").path
        default:
            let bundle = try makeBundle(temp.url, "owner/\(scenario)/X.app")
            environment["DEVELOPER_DIR"] = bundle.appendingPathComponent("Contents/Developer").path
        }
        #expect(Confinement.developerBundles(environment: environment, selectLink: missingLink(temp.url)).isEmpty)
    }

    @Test(arguments: [false, true])
    func missingOrDanglingSelectionYieldsNothing(dangling: Bool) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        let environment = try prepare(temp.url)
        let link = temp.url.appendingPathComponent("selected")
        if dangling {
            try FileManager.default.createSymbolicLink(atPath: link.path,
                withDestinationPath: "Missing.app/Contents/Developer")
        }
        #expect(Confinement.developerBundles(environment: environment, selectLink: link.path).isEmpty)
    }

    // Exercise the home/Agencil-home boundary even when the candidate has the required suffix.
    @Test(arguments: ["home", "above-home", "agencil-home", "above-agencil-home", "above-credentials"])
    func bundlesAtOrAboveProtectedRootsAreRejected(scenario: String) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        let bundle = try makeBundle(temp.url, "Broad.app")
        switch scenario {
        case "home": environment["HOME"] = bundle.path
        case "above-home": environment["HOME"] = bundle.appendingPathComponent("owner").path
        case "agencil-home": environment["AGENCIL_HOME"] = bundle.path
        case "above-agencil-home": environment["AGENCIL_HOME"] = bundle.appendingPathComponent("broker").path
        default:
            let secrets = bundle.appendingPathComponent("secrets")
            try FileManager.default.createDirectory(at: secrets, withIntermediateDirectories: true)
            let home = try #require(environment["HOME"])
            try FileManager.default.createSymbolicLink(atPath: home + "/.ssh", withDestinationPath: secrets.path)
        }
        for key in ["HOME", "AGENCIL_HOME"] {
            try FileManager.default.createDirectory(atPath: try #require(environment[key]), withIntermediateDirectories: true)
        }
        environment["DEVELOPER_DIR"] = bundle.appendingPathComponent("Contents/Developer").path
        #expect(Confinement.developerBundles(environment: environment, selectLink: missingLink(temp.url)).isEmpty)
    }

    // Acceptance 4: the link name cannot disguise a credential-folder target.
    @Test(arguments: [false, true])
    func developerSymlinkUsesResolvedTarget(inCredentials: Bool) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        let bundle = try makeBundle(temp.url, inCredentials ? "owner/.ssh/X.app" : "Other.app")
        let link = temp.url.appendingPathComponent("developer-alias")
        try FileManager.default.createSymbolicLink(at: link,
            withDestinationURL: bundle.appendingPathComponent("Contents/Developer"))
        environment["DEVELOPER_DIR"] = link.path
        let bundles = Confinement.developerBundles(environment: environment, selectLink: missingLink(temp.url))
        #expect(bundles == (inCredentials ? [] : [U34Support.resolved(bundle)]))
    }

    // Acceptance 5: xcrun also accepts the bundle itself, but it must hold a developer directory.
    @Test(arguments: [false, true])
    func bundleInputRequiresDeveloperDirectory(hasDeveloperDirectory: Bool) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        let bundle = temp.url.appendingPathComponent("Other.app")
        if hasDeveloperDirectory {
            _ = try makeBundle(temp.url, "Other.app")
        } else {
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        }
        environment["DEVELOPER_DIR"] = bundle.path
        let bundles = Confinement.developerBundles(environment: environment, selectLink: missingLink(temp.url))
        #expect(bundles == (hasDeveloperDirectory ? [U34Support.resolved(bundle)] : []))
    }

    // Acceptance 6: no input form may grant a bundle inside a custom Agencil home.
    @Test(arguments: [false, true])
    func bundleInsideCustomAgencilHomeIsRejected(useBundlePath: Bool) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        environment["AGENCIL_HOME"] = temp.url.appendingPathComponent("broker").path
        let bundle = try makeBundle(temp.url, "broker/runs/x/Fake.app")
        let candidate = useBundlePath ? bundle : bundle.appendingPathComponent("Contents/Developer")
        environment["DEVELOPER_DIR"] = candidate.path
        #expect(Confinement.developerBundles(environment: environment, selectLink: missingLink(temp.url)).isEmpty)
        environment.removeValue(forKey: "DEVELOPER_DIR")
        let link = temp.url.appendingPathComponent("selected")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: candidate)
        #expect(Confinement.developerBundles(environment: environment, selectLink: link.path).isEmpty)
    }

    // Acceptance 7: normalize both accepted forms and aliases before the seat changes directory.
    @Test(arguments: ["bundle", "developer", "bundle-link", "developer-link"])
    func developerDirectoryReturnsCanonicalPath(scenario: String) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        let bundle = try makeBundle(temp.url, "Other.app")
        let target = scenario.hasPrefix("bundle") ? bundle : bundle.appendingPathComponent("Contents/Developer")
        if scenario.hasSuffix("-link") {
            let link = temp.url.appendingPathComponent("developer-alias")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            environment["DEVELOPER_DIR"] = link.path
        } else {
            environment["DEVELOPER_DIR"] = target.path
        }
        #expect(Confinement.developerDirectory(environment: environment)
            == U34Support.resolved(bundle) + "/Contents/Developer")
    }

    @Test(.serialized, arguments: ["Other.app", "Other.app/Contents/Developer"])
    func relativeDeveloperDirectoryResolvesFromBrokerWorkingDirectory(relative: String) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        let bundle = try makeBundle(temp.url, "Other.app")
        let currentComponents = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .resolvingSymlinksInPath().pathComponents
        let targetComponents = temp.url.appendingPathComponent(relative)
            .resolvingSymlinksInPath().pathComponents
        let commonCount = zip(currentComponents, targetComponents).prefix { $0.0 == $0.1 }.count
        let parentComponents = Array(repeating: "..", count: currentComponents.count - commonCount)
        environment["DEVELOPER_DIR"] = (parentComponents + targetComponents.dropFirst(commonCount))
            .joined(separator: "/")
        #expect(Confinement.developerDirectory(environment: environment)
            == U34Support.resolved(bundle) + "/Contents/Developer")
    }

    @Test(arguments: ["missing", "empty", "root", "nonexistent", "bundle-without-developer",
                      "credentials", "custom-agencil-home"])
    func invalidDeveloperDirectoryReturnsNil(scenario: String) throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        var environment = try prepare(temp.url)
        switch scenario {
        case "missing": break
        case "empty": environment["DEVELOPER_DIR"] = ""
        case "root": environment["DEVELOPER_DIR"] = "/"
        case "nonexistent":
            environment["DEVELOPER_DIR"] = temp.url.appendingPathComponent("Missing.app/Contents/Developer").path
        case "bundle-without-developer":
            let bundle = temp.url.appendingPathComponent("Empty.app")
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            environment["DEVELOPER_DIR"] = bundle.path
        case "credentials":
            let bundle = try makeBundle(temp.url, "owner/.ssh/X.app")
            environment["DEVELOPER_DIR"] = bundle.appendingPathComponent("Contents/Developer").path
        default:
            environment["AGENCIL_HOME"] = temp.url.appendingPathComponent("broker").path
            environment["DEVELOPER_DIR"] = try makeBundle(temp.url, "broker/runs/x/Fake.app").path
        }
        #expect(Confinement.developerDirectory(environment: environment) == nil)
    }

    // Acceptance 8: default and explicit empty inputs preserve the same complete profile.
    @Test func profileRetainsDefaultXcodeAndEmptyInputRules() throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        let environment = try prepare(temp.url)
        let home = try #require(environment["HOME"]), broker = try #require(environment["AGENCIL_HOME"])
        let bundle = try makeBundle(temp.url, "Other.app")
        let other = try makeBundle(temp.url, "Linked.app")
        for harness in ["codex", "claude", "opencode", "hermes"] {
            for port in [nil, 49152] as [Int?] {
                let baseline = Confinement.profile(copy: temp.url.appendingPathComponent("run/copy").path,
                    runDirectory: temp.url.appendingPathComponent("run").path, executable: "/bin/cat",
                    harness: harness, home: home, brokerHome: broker, egressPort: port)
                let empty = profile(temp.url, environment: environment, harness: harness, port: port)
                #expect(empty == baseline)
                for bundles in [[], [U34Support.resolved(bundle)],
                                [U34Support.resolved(bundle), U34Support.resolved(other)]] {
                    let text = profile(temp.url, environment: environment, bundles: bundles, harness: harness, port: port)
                    #expect(readRules(text).contains("(subpath \"/Applications/Xcode.app\")"))
                    #expect(nonReadRules(text) == nonReadRules(baseline))
                }
            }
        }
    }

    // Acceptance 9 (and Acceptance 1's no-write promise): use native tools, not xcrun shims.
    @Test(.enabled(if: U34Support.sandboxAvailable, "sandbox-exec cannot apply a profile in this environment"))
    func realSandboxReadsMarkerOnlyWithBundleGrant() throws {
        let temp = try AcceptanceDirectory()
        defer { temp.remove() }
        let environment = try prepare(temp.url)
        let bundle = try makeBundle(temp.url, "Fake.app")
        let marker = bundle.appendingPathComponent("Contents/Developer/marker")
        try U34Support.put(marker, "U41_MARKER")
        let baseline = profile(temp.url, environment: environment)
        let expanded = profile(temp.url, environment: environment, bundles: [U34Support.resolved(bundle)])
        // Both profiles must actually launch; an invalid profile is not proof of denied access.
        for text in [baseline, expanded] {
            let control = try sandbox(temp.url, environment: environment, profile: text, argv: ["/usr/bin/true"])
            try #require(control.0 == 0, "\(control)")
        }
        let allowed = try sandbox(temp.url, environment: environment, profile: expanded, argv: ["/bin/cat", marker.path])
        #expect(allowed.0 == 0, "\(allowed)")
        #expect(allowed.1 == "U41_MARKER")
        let denied = try sandbox(temp.url, environment: environment, profile: baseline, argv: ["/bin/cat", marker.path])
        #expect(denied.0 != 0, "\(denied)")
        #expect(denied.1.isEmpty)
        let write = try sandbox(temp.url, environment: environment, profile: expanded,
            argv: ["/bin/sh", "-c", "printf changed > \"$1\"", "u41", marker.path])
        #expect(write.0 != 0, "\(write)")
        #expect(try String(contentsOf: marker, encoding: .utf8) == "U41_MARKER")
    }

    private func prepare(_ root: URL) throws -> [String: String] {
        for path in ["owner/.agencil", "run/copy"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        return ["AGENCIL_TEST_SEAMS": "1", "HOME": root.appendingPathComponent("owner").path,
                "AGENCIL_HOME": root.appendingPathComponent("owner/.agencil").path]
    }

    private func makeBundle(_ root: URL, _ relative: String) throws -> URL {
        let bundle = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/Developer"),
                                               withIntermediateDirectories: true)
        return bundle
    }

    private func missingLink(_ root: URL) -> String { root.appendingPathComponent("missing-select-link").path }

    private func profile(_ root: URL, environment: [String: String], bundles: [String] = [],
                         harness: String = "codex", port: Int? = nil) -> String {
        Confinement.profile(copy: root.appendingPathComponent("run/copy").path,
            runDirectory: root.appendingPathComponent("run").path, executable: "/bin/cat", harness: harness,
            home: Confinement.home(environment: environment), brokerHome: environment["AGENCIL_HOME"]!,
            egressPort: port, developerBundles: bundles)
    }

    private func readRules(_ profile: String) -> String {
        profile.split(separator: "\n").filter { $0.hasPrefix("(allow file-read* ") }.joined(separator: "\n")
    }

    private func writeRules(_ profile: String) -> String {
        profile.split(separator: "\n").filter { $0.contains("(allow file-write") }.joined(separator: "\n")
    }

    private func nonReadRules(_ profile: String) -> [String] {
        profile.split(separator: "\n").filter { !$0.hasPrefix("(allow file-read") }.map(String.init)
    }

    private func sandbox(_ root: URL, environment: [String: String], profile: String,
                         argv: [String]) throws -> (Int32, String, String) {
        let file = root.appendingPathComponent("profile.sb")
        try profile.write(to: file, atomically: true, encoding: .utf8)
        let process = try BrokerProcess(["-f", file.path] + argv, home: root, env: environment,
            executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"))
        return try process.finish(15)
    }
}
