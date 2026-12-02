import Foundation

/// Harness probes kept for ten minutes (docs/AGENT-API.md step 3); older than that, the next ask probes again.
final class DiscoveryCache: @unchecked Sendable {
    private static let lifetime: TimeInterval = 600
    /// How long a refresh may take (docs/U42-SPEC.md). Past it the previous probes stay, and the next call tries again;
    /// the probes' processes run on threads of their own and end at their own timeouts.
    private static let refreshLimit: Duration = .seconds(60)
    private let lock = NSLock()
    private let refreshing = NSLock()
    private var probes: [String: HarnessProbe] = [:]
    private var taken: Date?
    /// Kinds whose last good probe stood in for a failed one at the latest refresh.
    private var carried: Set<String> = []

    /// The world the resolver sees. Probing starts at the first probe lookup, so a refused route costs no process runs.
    /// `preflight` is the seat's fresh standing (docs/U25-SPEC.md); without it only install and sign-in are judged.
    func world(environment: [String: String], home: URL, preflight: @escaping @Sendable (Seat) -> String? = { _ in nil }) -> ResolverWorld {
        let catalog = try? HarnessCatalog.embedded()
        return ResolverWorld(probe: { [self] kind in
                                 if let catalog { refreshIfStale(catalog, environment: environment, home: home, force: false) }
                                 return lock.withLock { probes[kind] }
                             },
                             statusless: Set(catalog?.entries.filter { $0.status == nil }.map(\.kind) ?? []),
                             ollamaProblem: { OllamaClient.problem(for: $0) }, preflight: preflight)
    }

    /// Every catalog harness in catalog order. `force` probes again; otherwise the cache serves while it is fresh.
    func snapshot(environment: [String: String], home: URL, force: Bool) -> [HarnessProbe] {
        marked(environment: environment, home: home, force: force).probes
    }

    /// `snapshot`, with the kinds whose result is an earlier probe standing in for one that failed at the latest
    /// refresh. Both are read under one lock, so a refresh in between cannot pair one refresh's probes with another's.
    func marked(environment: [String: String], home: URL, force: Bool) -> (probes: [HarnessProbe], carried: Set<String>) {
        guard let catalog = try? HarnessCatalog.embedded() else { return ([], []) }
        refreshIfStale(catalog, environment: environment, home: home, force: force)
        return lock.withLock { (catalog.entries.compactMap { probes[$0.kind] }, carried) }
    }

    /// One refresh at a time, and freshness is judged after waiting: callers that found the cache stale together
    /// share one probe instead of each probing, which would also spend a carried result on the second one.
    private func refreshIfStale(_ catalog: HarnessCatalog, environment: [String: String], home: URL, force: Bool) {
        refreshing.withLock {
            let fresh = lock.withLock { taken.map { Date().timeIntervalSince($0) < Self.lifetime } ?? false }
            if force || !fresh { refresh(catalog, environment: environment, home: home) }
        }
    }

    /// Superset's agent wrappers (`~/.superset/bin`, `~/.superset-<name>/bin`, and since its rename to Paradev
    /// `~/.paradev/bin`, `~/.paradev-<name>/bin`) re-run the real binary found on PATH, and so do super.engineering's
    /// (`~/.super.engineering/bin`).
    private static func isShimDirectory(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        guard components.count >= 2, components.last == "bin" else { return false }
        let parent = components[components.count - 2]
        return parent.hasPrefix(".superset") || parent.hasPrefix(".paradev") || parent == ".super.engineering"
    }

    private func refresh(_ catalog: HarnessCatalog, environment: [String: String], home: URL) {
        // A seat runs the real harness: a launcher shim that looks the binary up on PATH cannot find it from the sandbox.
        var directories = (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":")
            .filter { !Self.isShimDirectory(String($0)) }.map { URL(fileURLWithPath: String($0)) }
        // Where each harness was found last time is looked at again: a version folder that cannot be listed this time
        // must not make an install that is still there read as removed.
        // A shim folder remembered from before this rule (or a build without it) is dropped here too.
        let previous = lock.withLock { probes.values.flatMap { $0.paths.map { $0.deletingLastPathComponent() } } }
            .filter { !Self.isShimDirectory($0.path) }
        var known = HarnessDiscovery.knownInstallDirectories(home: FileManager.default.homeDirectoryForCurrentUser) + previous
        // With test seams on, a stub directory goes first and only PATH entries inside the Agencil home count,
        // so the real installs on the machine running the tests cannot leak in.
        if environment["AGENCIL_TEST_SEAMS"] == "1" {
            known = []
            directories = directories.filter { $0.path.hasPrefix(home.path + "/") }
            if let prefix = environment["AGENCIL_PATH_PREFIX"] { directories.insert(URL(fileURLWithPath: prefix), at: 0) }
        }
        // Bounded (docs/U42-SPEC.md): a refresh that did not finish in time leaves the last probes and their time as they were.
        guard let found = Blocking.run(limit: Self.refreshLimit, environment: environment, { [directories, known] in
            (try? await HarnessDiscovery().discover(catalog: catalog, searchPath: directories,
                                                    knownInstallDirectories: known, environment: environment)) ?? []
        }) else { return }
        lock.withLock {
            (probes, carried) = Self.merge(previous: probes, fresh: Dictionary(found.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first }),
                                           carried: carried)
            taken = Date()
        }
    }

    /// An install still on disk whose version command failed this time is an unknown state, not a reason to run a
    /// seat on an older copy: the last good result for that one install stands for one more lifetime, beside what
    /// this probe found for the others. Carried once only, so an install that stays broken gives way at the next
    /// refresh; a newer install found meanwhile always wins.
    static func merge(previous: [String: HarnessProbe], fresh: [String: HarnessProbe], carried: Set<String>)
        -> (probes: [String: HarnessProbe], carried: Set<String>) {
        var merged = fresh, nowCarried: Set<String> = []
        for (kind, probe) in fresh {
            guard !carried.contains(kind), let last = previous[kind], let lastBest = last.executable, let lastVersion = last.version,
                  probe.paths.contains(lastBest), !probe.installs.contains(where: { $0.executable == lastBest }),
                  probe.version.map({ HarnessDiscovery.isNewer(lastVersion, than: $0) }) ?? true else { continue }
            let lastInstall = last.installs.first { $0.executable == lastBest }
                ?? HarnessProbe.Install(executable: lastBest, version: lastVersion, signedIn: last.signedIn)
            var kept = HarnessProbe(kind: kind, paths: probe.paths, executable: lastBest, version: lastVersion, signedIn: last.signedIn,
                                    probeStatus: last.probeStatus, chainSupport: last.chainSupport)
            kept.installs = probe.installs + [lastInstall]
            merged[kind] = kept
            nowCarried.insert(kind)
        }
        return (merged, nowCarried)
    }
}
