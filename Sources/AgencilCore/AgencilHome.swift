import Foundation

/// The directory all of Agencil's state lives in (`~/.agencil`, or `$AGENCIL_HOME`), always mode 0700.
public struct AgencilHome: Sendable {
    public let directory: URL

    /// A home that is already there: the app and its panes use this after the broker created it.
    init(existing directory: URL) { self.directory = directory }

    /// `AGENCIL_HOME` in `environment` wins over `directory`.
    public init(directory: URL, environment: [String: String]) throws {
        if let override = environment["AGENCIL_HOME"], !override.isEmpty {
            // Marked a directory up front: without it, Foundation decides by whether the path exists yet, and the
            // same home compares unequal before and after it is created.
            self.directory = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            self.directory = directory
        }
        try FileManager.default.createDirectory(
            at: self.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // An existing directory keeps its old mode through createDirectory.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: self.directory.path)
    }
}

extension AgencilHome {
    /// The Unix socket the broker serves and every `agencil` process connects to.
    public var socketPath: String { directory.appendingPathComponent("agencil.sock").path }
    /// The agent door: the MCP server connects here, and it serves only what an agent needs (docs/U32-SPEC.md).
    public var agentSocketPath: String { directory.appendingPathComponent("agent.sock").path }
}
