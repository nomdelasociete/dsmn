import Foundation
import Darwin

public enum AgentHookTarget: String, CaseIterable, Codable, Hashable, Sendable {
    case claude
    case cursor
    case codex
    case grok
    case pi
    case antigravity

    public var displayName: String {
        switch self {
        case .claude:
            "Claude Code"
        case .cursor:
            "Cursor"
        case .codex:
            "Codex"
        case .grok:
            "Grok Build"
        case .pi:
            "Pi"
        case .antigravity:
            "Antigravity"
        }
    }

    public var shortDisplayName: String {
        switch self {
        case .claude:
            "Claude"
        case .cursor:
            "Cursor"
        case .codex:
            "Codex"
        case .grok:
            "Grok"
        case .pi:
            "Pi"
        case .antigravity:
            "Antigravity"
        }
    }

    public static func parse(_ value: String) throws -> AgentHookTarget {
        guard let target = AgentHookTarget(rawValue: value) else {
            throw DSMNError.invalidCommand("hook target \(value)")
        }

        return target
    }

    public static func joinedDisplayNames(short: Bool = false, conjunction: String = "and") -> String {
        let names = allCases.map { short ? $0.shortDisplayName : $0.displayName }
        switch names.count {
        case 0:
            return ""
        case 1:
            return names[0]
        case 2:
            return "\(names[0]) \(conjunction) \(names[1])"
        default:
            return "\(names.dropLast().joined(separator: ", ")), \(conjunction) \(names.last ?? "")"
        }
    }
}

public struct AgentHookInstallReport: Codable, Equatable, Sendable {
    public var target: String
    public var path: String
    public var changed: Bool
    public var message: String
    public var error: String?

    public init(
        target: String,
        path: String,
        changed: Bool,
        message: String,
        error: String? = nil
    ) {
        self.target = target
        self.path = path
        self.changed = changed
        self.message = message
        self.error = error
    }

    public var succeeded: Bool {
        error == nil
    }
}

public enum AgentHookComponentStatus: String, Codable, Equatable, Sendable {
    case missing
    case notExecutable
    case current
    case outdated

    public var isCurrent: Bool {
        self == .current
    }

    public var isInstalled: Bool {
        self == .current || self == .outdated
    }

    public var needsUpdate: Bool {
        self == .outdated
    }

    public var displayName: String {
        switch self {
        case .missing:
            "missing"
        case .notExecutable:
            "not executable"
        case .current:
            "current"
        case .outdated:
            "outdated"
        }
    }
}

public struct AgentHookTargetInspection: Codable, Equatable, Sendable {
    public var target: AgentHookTarget
    public var path: String
    public var status: AgentHookComponentStatus

    public init(target: AgentHookTarget, path: String, status: AgentHookComponentStatus) {
        self.target = target
        self.path = path
        self.status = status
    }
}

public struct AgentHookSetupInspection: Codable, Equatable, Sendable {
    public var hookScriptPath: String
    public var hookScriptStatus: AgentHookComponentStatus
    public var expectedHookScriptFingerprint: String
    public var installedHookScriptFingerprint: String?
    public var targets: [AgentHookTargetInspection]

    public init(
        hookScriptPath: String,
        hookScriptStatus: AgentHookComponentStatus,
        expectedHookScriptFingerprint: String,
        installedHookScriptFingerprint: String?,
        targets: [AgentHookTargetInspection]
    ) {
        self.hookScriptPath = hookScriptPath
        self.hookScriptStatus = hookScriptStatus
        self.expectedHookScriptFingerprint = expectedHookScriptFingerprint
        self.installedHookScriptFingerprint = installedHookScriptFingerprint
        self.targets = targets
    }

    public var isCurrent: Bool {
        hookScriptStatus.isCurrent && targets.allSatisfy { $0.status.isCurrent }
    }

    public var needsUpdate: Bool {
        hookScriptStatus.needsUpdate || targets.contains { $0.status.needsUpdate }
    }

    public var installedTargetCount: Int {
        targets.filter { $0.status.isInstalled }.count
    }

    public var currentTargetCount: Int {
        targets.filter { $0.status.isCurrent }.count
    }

    public var targetCount: Int {
        targets.count
    }
}

/// A snapshot for one atomic replacement, not a transaction with another process.
private struct ConfigurationFile {
    struct Failure: LocalizedError {
        let path: URL
        let reason: String
        var errorDescription: String? { "\(path.path): \(reason)" }
    }

    let path: URL
    let data: Data?
    let permissions: UInt16
    private let fileNumber: UInt64?
    private let modified: Date?

    init(path: URL) throws {
        self.path = path
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            data = nil
            permissions = 0o600
            fileNumber = nil
            modified = nil
            return
        } catch {
            throw Failure(path: path, reason: "could not read file metadata; configuration was not written")
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw Failure(path: path, reason: "expected a regular configuration file; symbolic links and directories cannot be edited safely")
        }
        permissions = (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o600
        fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        modified = attributes[.modificationDate] as? Date
        do { data = try Data(contentsOf: path) } catch {
            throw Failure(path: path, reason: "could not read configuration; existing file was not written")
        }
    }

    func text() throws -> String {
        guard let data else { return "" }
        guard let text = String(data: data, encoding: .utf8) else {
            throw Failure(path: path, reason: "configuration is not valid UTF-8; existing file was not written")
        }
        return text
    }

    func jsonObject() throws -> [String: Any] {
        guard let data else { return [:] }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Failure(path: path, reason: "invalid JSON object; existing configuration was not written")
        }
        return root
    }

    func verifyUnchanged() throws {
        let current = try Self(path: path)
        guard current.data == data, current.fileNumber == fileNumber,
              current.modified == modified, current.permissions == permissions else {
            throw Failure(path: path, reason: "configuration changed during installation; rerun after saving your edits")
        }
    }

    @discardableResult
    func replace(with candidate: Data) throws -> Bool {
        if candidate == data {
            try verifyUnchanged()
            return false
        }
        let staged = path.deletingLastPathComponent().appendingPathComponent(".dsmn-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: staged) }
        do {
            // Create privately before writing any potentially sensitive configuration.
            let descriptor = open(staged.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard descriptor >= 0 else { throw Failure(path: path, reason: "could not stage configuration replacement") }
            close(descriptor)
            try candidate.write(to: staged)
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: staged.path)
        } catch {
            throw Failure(path: path, reason: "could not stage configuration replacement; existing file was not written")
        }
        try verifyUnchanged()
        // The final check detects observed edits; it cannot lock out another writer.
        guard rename(staged.path, path.path) == 0 else {
            throw Failure(path: path, reason: "could not replace configuration; existing file was not written")
        }
        return true
    }
}

public struct AgentHookInstaller: Sendable {
    private static let antigravityHookName = "dsmn-keep-awake"

    private struct AntigravityInstallationFailure: LocalizedError {
        let report: AgentHookInstallReport

        var errorDescription: String? { report.error }
    }

    private static let hookEventNames = [
        "SessionStart",
        "UserPromptSubmit",
        "PreToolUse",
        "PostToolUse"
    ]

    private static let cursorHookEventNames = [
        "sessionStart",
        "beforeSubmitPrompt",
        "preToolUse",
        "postToolUse"
    ]

    public var homeDirectory: URL
    public var hookScriptPath: URL
    public var dsmnctlPath: String?
    // Test seam for a concurrent editor or failure immediately before replacement.
    var beforeCodexReplacement: (@Sendable (URL) throws -> Void)?

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        hookScriptPath: URL? = nil,
        dsmnctlPath: String? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.hookScriptPath = hookScriptPath ?? homeDirectory
            .appendingPathComponent(".dsmn", isDirectory: true)
            .appendingPathComponent("dsmn-agent-hook.sh")
        self.dsmnctlPath = dsmnctlPath
    }

    public func install(targets: [AgentHookTarget] = AgentHookTarget.allCases) throws -> [AgentHookInstallReport] {
        let hookScriptChanged = try installHookScript()

        return try targets.map { target in
            var report = try installTarget(target)
            applyHookScriptChange(hookScriptChanged, to: &report)
            return report
        }
    }

    public func installReportingFailures(
        targets: [AgentHookTarget] = AgentHookTarget.allCases
    ) -> [AgentHookInstallReport] {
        let hookScriptChanged: Bool
        do {
            hookScriptChanged = try installHookScript()
        } catch {
            return targets.map { target in
                AgentHookInstallReport(
                    target: target.rawValue,
                    path: hookScriptPath.path,
                    changed: false,
                    message: "failed",
                    error: "shared hook script: \(error.localizedDescription)"
                )
            }
        }

        return targets.map { target in
            do {
                var report = try installTarget(target)
                applyHookScriptChange(hookScriptChanged, to: &report)
                return report
            } catch let failure as AntigravityInstallationFailure {
                return failure.report
            } catch {
                return AgentHookInstallReport(
                    target: target.rawValue,
                    path: hookConfigPath(for: target).path,
                    changed: false,
                    message: "failed",
                    error: error.localizedDescription
                )
            }
        }
    }

    private func applyHookScriptChange(_ hookScriptChanged: Bool, to report: inout AgentHookInstallReport) {
        guard hookScriptChanged, report.succeeded else {
            return
        }

        report.changed = true
        if report.message == "already installed" {
            report.message = "shared hook script updated"
        }
    }

    private func installTarget(_ target: AgentHookTarget) throws -> AgentHookInstallReport {
        switch target {
        case .claude:
            return try installClaudeHook()
        case .cursor:
            return try installCursorHook()
        case .codex:
            return try installCodexHook()
        case .grok:
            return try installGrokHook()
        case .pi:
            return try installPiHook()
        case .antigravity:
            return try updateAntigravityHook(definition: antigravityHookDefinition())
        }
    }

    public func uninstall(targets: [AgentHookTarget] = AgentHookTarget.allCases) throws -> [AgentHookInstallReport] {
        var reports = try targets.map { target in
            switch target {
            case .claude:
                return try uninstallClaudeHook()
            case .cursor:
                return try uninstallCursorHook()
            case .codex:
                return try uninstallCodexHook()
            case .grok:
                return try uninstallGrokHook()
            case .pi:
                return try uninstallPiHook()
            case .antigravity:
                return try updateAntigravityHook(definition: nil)
            }
        }

        if Set(targets) == Set(AgentHookTarget.allCases) {
            reports.append(try uninstallHookScript())
        }

        return reports
    }

    public func inspect(targets: [AgentHookTarget] = AgentHookTarget.allCases) throws -> AgentHookSetupInspection {
        let expectedHookScript = hookScript()
        let installedHookScript = try? String(contentsOf: hookScriptPath, encoding: .utf8)
        let hookScriptStatus: AgentHookComponentStatus

        if let installedHookScript {
            if !FileManager.default.isExecutableFile(atPath: hookScriptPath.path) {
                hookScriptStatus = .notExecutable
            } else if installedHookScript == expectedHookScript {
                hookScriptStatus = .current
            } else {
                hookScriptStatus = .outdated
            }
        } else {
            hookScriptStatus = .missing
        }

        return AgentHookSetupInspection(
            hookScriptPath: hookScriptPath.path,
            hookScriptStatus: hookScriptStatus,
            expectedHookScriptFingerprint: fingerprint(expectedHookScript),
            installedHookScriptFingerprint: installedHookScript.map(fingerprint),
            targets: try targets.map(inspectTarget)
        )
    }

    @discardableResult
    private func installHookScript() throws -> Bool {
        let directory = hookScriptPath.deletingLastPathComponent()
        let payload = hookScript()
        let current = try? String(contentsOf: hookScriptPath, encoding: .utf8)
        let changed = current != payload
            || !FileManager.default.isExecutableFile(atPath: hookScriptPath.path)

        guard changed else {
            return false
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try payload.write(to: hookScriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookScriptPath.path)
        return true
    }

    private func installClaudeHook() throws -> AgentHookInstallReport {
        let path = homeDirectory.appendingPathComponent(".claude/settings.json")
        var root = try readJSONObject(path)
        let changed = try installHook(into: &root, target: .claude)
        try writeJSONObject(root, to: path)

        return AgentHookInstallReport(
            target: AgentHookTarget.claude.rawValue,
            path: path.path,
            changed: changed,
            message: changed ? "installed" : "already installed"
        )
    }

    private func installCodexHook() throws -> AgentHookInstallReport {
        let directory = homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        let path = directory.appendingPathComponent("hooks.json")
        let hooksFile = try ConfigurationFile(path: path)
        let featureFile = try ConfigurationFile(path: directory.appendingPathComponent("config.toml"))
        var root = try readCodexJSONObject(hooksFile)
        let originalFeatureText = try featureFile.text()
        let featureText: String
        do {
            featureText = try CodexFeatureConfiguration.enablingHooks(in: originalFeatureText)
        } catch {
            throw ConfigurationFile.Failure(path: featureFile.path, reason: error.localizedDescription)
        }
        let hooksChanged = try installHook(into: &root, target: .codex)
        var hooksData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        hooksData.append(10)
        // Keep exact original JSON formatting on an idempotent install.
        if !hooksChanged, let original = hooksFile.data { hooksData = original }
        _ = try JSONSerialization.jsonObject(with: hooksData)
        let featureChanged = featureText != originalFeatureText
        let changed = hooksChanged || featureChanged

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var featureWritten = false
        do {
            try beforeCodexReplacement?(featureFile.path)
            // Preparation errors and observed changes to either file leave both untouched.
            try hooksFile.verifyUnchanged()
            try featureFile.verifyUnchanged()
            featureWritten = try featureFile.replace(with: Data(featureText.utf8))
            try beforeCodexReplacement?(hooksFile.path)
            _ = try hooksFile.replace(with: hooksData)
        } catch {
            return AgentHookInstallReport(
                target: AgentHookTarget.codex.rawValue,
                path: path.path,
                changed: featureWritten,
                message: featureWritten ? "partially installed" : "failed",
                error: (featureWritten ? "config.toml was updated, but hooks.json was not updated; rerun installation after resolving the error. " : "")
                    + error.localizedDescription
            )
        }

        return AgentHookInstallReport(
            target: AgentHookTarget.codex.rawValue,
            path: path.path,
            changed: changed,
            message: changed ? "installed; Codex hooks feature enabled" : "already installed"
        )
    }

    private func installGrokHook() throws -> AgentHookInstallReport {
        let directory = homeDirectory
            .appendingPathComponent(".grok", isDirectory: true)
            .appendingPathComponent("hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let path = directory.appendingPathComponent("dsmn.json")
        let root: [String: Any] = ["hooks": hookEventPayload(target: .grok)]

        let changed = try !jsonEquals(readJSONObject(path), root)
        if changed {
            try writeJSONObject(root, to: path)
        }

        return AgentHookInstallReport(
            target: AgentHookTarget.grok.rawValue,
            path: path.path,
            changed: changed,
            message: changed ? "installed" : "already installed"
        )
    }

    private func updateAntigravityHook(definition: [String: Any]?) throws -> AgentHookInstallReport {
        let path = hookConfigPath(for: .antigravity)
        let name = Self.antigravityHookName
        let edits = try antigravityHookPaths().compactMap { path -> (ConfigurationFile, Data)? in
            let file = try ConfigurationFile(path: path)
            var root = try file.jsonObject()
            let existing = root[name]
            let ownsEntry = isDsmnAntigravityHook(existing)
            if let definition {
                if let existing {
                    guard ownsEntry else {
                        throw ConfigurationFile.Failure(path: path, reason: "a user hook already uses the name \(name)")
                    }
                    guard !jsonEquals(existing as? [String: Any] ?? [:], definition) else { return nil }
                }
            } else {
                guard ownsEntry else { return nil }
            }
            root[name] = definition
            var data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            data.append(10)
            return (file, data)
        }

        var changed = false
        for (file, data) in edits {
            do {
                try FileManager.default.createDirectory(at: file.path.deletingLastPathComponent(), withIntermediateDirectories: true)
                if try file.replace(with: data) { changed = true }
            } catch {
                let context = changed ? "earlier hook files were updated; rerun after resolving this error. " : ""
                let failure = ConfigurationFile.Failure(
                    path: file.path, reason: context + error.localizedDescription
                )
                guard definition != nil else { throw failure }
                throw AntigravityInstallationFailure(report: AgentHookInstallReport(
                    target: AgentHookTarget.antigravity.rawValue,
                    path: file.path.path,
                    changed: changed,
                    message: changed ? "partially installed" : "failed",
                    error: failure.localizedDescription
                ))
            }
        }
        let message = definition == nil ? (changed ? "removed" : "not installed") : (changed ? "installed" : "already installed")
        return AgentHookInstallReport(target: AgentHookTarget.antigravity.rawValue, path: path.path, changed: changed, message: message)
    }

    private func antigravityHookPaths() throws -> [URL] {
        let global = hookConfigPath(for: .antigravity)
        let profiles = homeDirectory.appendingPathComponent(".t3/userdata/providers/antigravity", isDirectory: true)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(at: profiles, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [global]
        }
        let profileHooks = try entries.sorted { $0.path < $1.path }.compactMap { entry -> URL? in
            let profile = try entry.resourceValues(forKeys: keys)
            guard profile.isDirectory == true, profile.isSymbolicLink == false else { return nil }
            let config = entry.appendingPathComponent("config", isDirectory: true)
            let directory: URLResourceValues
            do {
                directory = try config.resourceValues(forKeys: keys)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return nil
            }
            guard directory.isDirectory == true, directory.isSymbolicLink == false else { return nil }
            let hooks = config.appendingPathComponent("hooks.json")
            // T3 users can share the global hooks file with a profile.
            if hooks.resolvingSymlinksInPath() == global.resolvingSymlinksInPath() { return nil }
            return hooks
        }
        return [global] + profileHooks
    }

    private func installPiHook() throws -> AgentHookInstallReport {
        let directory = homeDirectory
            .appendingPathComponent(".pi", isDirectory: true)
            .appendingPathComponent("agent", isDirectory: true)
            .appendingPathComponent("extensions", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let path = directory.appendingPathComponent("dsmn.ts")
        let payload = piExtension()
        let current = try? String(contentsOf: path, encoding: .utf8)
        let changed = current != payload

        if changed {
            try payload.write(to: path, atomically: true, encoding: .utf8)
        }

        return AgentHookInstallReport(
            target: AgentHookTarget.pi.rawValue,
            path: path.path,
            changed: changed,
            message: changed ? "installed" : "already installed"
        )
    }

    private func installCursorHook() throws -> AgentHookInstallReport {
        let path = hookConfigPath(for: .cursor)
        var root = try readJSONObject(path)
        let versionChanged = ensureCursorVersion(&root)
        let hooksChanged = installCursorHooks(into: &root)
        let changed = versionChanged || hooksChanged
        if changed {
            try writeJSONObject(root, to: path)
        }

        return AgentHookInstallReport(
            target: AgentHookTarget.cursor.rawValue,
            path: path.path,
            changed: changed,
            message: changed ? "installed" : "already installed"
        )
    }

    private func uninstallClaudeHook() throws -> AgentHookInstallReport {
        let path = homeDirectory.appendingPathComponent(".claude/settings.json")
        guard FileManager.default.fileExists(atPath: path.path) else {
            return AgentHookInstallReport(
                target: AgentHookTarget.claude.rawValue,
                path: path.path,
                changed: false,
                message: "not installed"
            )
        }

        var root = try readJSONObject(path)
        let changed = try uninstallHook(from: &root, target: .claude)
        if changed {
            try writeJSONObject(root, to: path)
        }

        return AgentHookInstallReport(
            target: AgentHookTarget.claude.rawValue,
            path: path.path,
            changed: changed,
            message: changed ? "removed" : "not installed"
        )
    }

    private func uninstallCodexHook() throws -> AgentHookInstallReport {
        let path = homeDirectory.appendingPathComponent(".codex/hooks.json")
        guard FileManager.default.fileExists(atPath: path.path) else {
            return AgentHookInstallReport(
                target: AgentHookTarget.codex.rawValue,
                path: path.path,
                changed: false,
                message: "not installed"
            )
        }

        var root = try readJSONObject(path)
        let changed = try uninstallHook(from: &root, target: .codex)
        if changed {
            try writeJSONObject(root, to: path)
        }

        return AgentHookInstallReport(
            target: AgentHookTarget.codex.rawValue,
            path: path.path,
            changed: changed,
            message: changed ? "removed" : "not installed"
        )
    }

    private func uninstallGrokHook() throws -> AgentHookInstallReport {
        let path = homeDirectory
            .appendingPathComponent(".grok", isDirectory: true)
            .appendingPathComponent("hooks", isDirectory: true)
            .appendingPathComponent("dsmn.json")

        guard FileManager.default.fileExists(atPath: path.path) else {
            return AgentHookInstallReport(
                target: AgentHookTarget.grok.rawValue,
                path: path.path,
                changed: false,
                message: "not installed"
            )
        }

        let root = try readJSONObject(path)
        let hadDsmnHooks = hookCommands(in: root).contains { $0.contains("dsmn-agent-hook.sh") }
        if hadDsmnHooks {
            try FileManager.default.removeItem(at: path)
        }

        return AgentHookInstallReport(
            target: AgentHookTarget.grok.rawValue,
            path: path.path,
            changed: hadDsmnHooks,
            message: hadDsmnHooks ? "removed" : "not installed"
        )
    }

    private func uninstallPiHook() throws -> AgentHookInstallReport {
        let path = homeDirectory
            .appendingPathComponent(".pi", isDirectory: true)
            .appendingPathComponent("agent", isDirectory: true)
            .appendingPathComponent("extensions", isDirectory: true)
            .appendingPathComponent("dsmn.ts")

        guard FileManager.default.fileExists(atPath: path.path) else {
            return AgentHookInstallReport(
                target: AgentHookTarget.pi.rawValue,
                path: path.path,
                changed: false,
                message: "not installed"
            )
        }

        let current = try String(contentsOf: path, encoding: .utf8)
        let isDsmnExtension = current.contains("dsmn-agent-hook.sh")
            && current.contains("DSMN_HOOK_AGENT: \"pi\"")
        if isDsmnExtension {
            try FileManager.default.removeItem(at: path)
        }

        return AgentHookInstallReport(
            target: AgentHookTarget.pi.rawValue,
            path: path.path,
            changed: isDsmnExtension,
            message: isDsmnExtension ? "removed" : "not installed"
        )
    }

    private func uninstallCursorHook() throws -> AgentHookInstallReport {
        let path = hookConfigPath(for: .cursor)
        guard FileManager.default.fileExists(atPath: path.path) else {
            return AgentHookInstallReport(
                target: AgentHookTarget.cursor.rawValue,
                path: path.path,
                changed: false,
                message: "not installed"
            )
        }

        var root = try readJSONObject(path)
        let changed = uninstallCursorHooks(from: &root)
        if changed {
            try writeJSONObject(root, to: path)
        }

        return AgentHookInstallReport(
            target: AgentHookTarget.cursor.rawValue,
            path: path.path,
            changed: changed,
            message: changed ? "removed" : "not installed"
        )
    }

    private func uninstallHookScript() throws -> AgentHookInstallReport {
        guard FileManager.default.fileExists(atPath: hookScriptPath.path) else {
            return AgentHookInstallReport(
                target: "hook-script",
                path: hookScriptPath.path,
                changed: false,
                message: "not present"
            )
        }

        try FileManager.default.removeItem(at: hookScriptPath)
        return AgentHookInstallReport(
            target: "hook-script",
            path: hookScriptPath.path,
            changed: true,
            message: "removed"
        )
    }

    private func inspectTarget(_ target: AgentHookTarget) throws -> AgentHookTargetInspection {
        let path = hookConfigPath(for: target)

        guard target == .antigravity || FileManager.default.fileExists(atPath: path.path) else {
            return AgentHookTargetInspection(target: target, path: path.path, status: .missing)
        }

        switch target {
        case .codex:
            let root = try readCodexJSONObject(ConfigurationFile(path: path))
            let configuration = try ConfigurationFile(path: homeDirectory.appendingPathComponent(".codex/config.toml"))
            let enabled: Bool
            do {
                enabled = try CodexFeatureConfiguration.hooksEnabled(in: configuration.text())
            } catch {
                throw ConfigurationFile.Failure(path: configuration.path, reason: error.localizedDescription)
            }
            let status: AgentHookComponentStatus
            if hasCurrentHookConfiguration(in: root, target: target), enabled {
                status = .current
            } else if hookCommands(in: root).contains(where: { $0.contains("dsmn-agent-hook.sh") }) {
                status = .outdated
            } else {
                status = .missing
            }
            return AgentHookTargetInspection(target: target, path: path.path, status: status)
        case .claude, .grok:
            let root = try readJSONObject(path)
            if hasCurrentHookConfiguration(in: root, target: target) {
                return AgentHookTargetInspection(target: target, path: path.path, status: .current)
            }

            if hookCommands(in: root).contains(where: { $0.contains("dsmn-agent-hook.sh") }) {
                return AgentHookTargetInspection(target: target, path: path.path, status: .outdated)
            }

            return AgentHookTargetInspection(target: target, path: path.path, status: .missing)
        case .cursor:
            let root = try readJSONObject(path)
            if hasCurrentCursorHookConfiguration(in: root) {
                return AgentHookTargetInspection(target: target, path: path.path, status: .current)
            }

            if hookCommands(in: root).contains(where: { $0.contains("dsmn-agent-hook.sh") }) {
                return AgentHookTargetInspection(target: target, path: path.path, status: .outdated)
            }

            return AgentHookTargetInspection(target: target, path: path.path, status: .missing)
        case .pi:
            let contents = try String(contentsOf: path, encoding: .utf8)
            if contents == piExtension() {
                return AgentHookTargetInspection(target: target, path: path.path, status: .current)
            }

            if contents.contains("dsmn-agent-hook.sh") && contents.contains("DSMN_HOOK_AGENT") {
                return AgentHookTargetInspection(target: target, path: path.path, status: .outdated)
            }

            return AgentHookTargetInspection(target: target, path: path.path, status: .missing)
        case .antigravity:
            let definitions = try antigravityHookPaths().map { path in
                try ConfigurationFile(path: path).jsonObject()[Self.antigravityHookName]
            }
            let expected = antigravityHookDefinition()
            let status: AgentHookComponentStatus
            if definitions.allSatisfy({ jsonEquals($0 as? [String: Any] ?? [:], expected) }) {
                status = .current
            } else if definitions.contains(where: isDsmnAntigravityHook) {
                status = .outdated
            } else {
                status = .missing
            }
            return AgentHookTargetInspection(target: target, path: path.path, status: status)
        }
    }

    private func hookConfigPath(for target: AgentHookTarget) -> URL {
        switch target {
        case .claude:
            homeDirectory.appendingPathComponent(".claude/settings.json")
        case .cursor:
            homeDirectory.appendingPathComponent(".cursor/hooks.json")
        case .codex:
            homeDirectory.appendingPathComponent(".codex/hooks.json")
        case .grok:
            homeDirectory
                .appendingPathComponent(".grok", isDirectory: true)
                .appendingPathComponent("hooks", isDirectory: true)
                .appendingPathComponent("dsmn.json")
        case .pi:
            homeDirectory
                .appendingPathComponent(".pi", isDirectory: true)
                .appendingPathComponent("agent", isDirectory: true)
                .appendingPathComponent("extensions", isDirectory: true)
                .appendingPathComponent("dsmn.ts")
        case .antigravity:
            homeDirectory.appendingPathComponent(".gemini/config/hooks.json")
        }
    }

    private func ensureCursorVersion(_ root: inout [String: Any]) -> Bool {
        if let version = root["version"] as? Int, version == 1 {
            return false
        }
        if let version = root["version"] as? NSNumber, version.intValue == 1 {
            return false
        }

        root["version"] = 1
        return true
    }

    private func cursorHookEntry(eventName: String) -> [String: Any] {
        [
            "command": hookCommand(target: .cursor, eventName: eventName),
            "timeout": 5
        ]
    }

    private func hasCurrentCursorHookConfiguration(in root: [String: Any]) -> Bool {
        guard let hooks = root["hooks"] as? [String: Any] else {
            return false
        }

        return Self.cursorHookEventNames.allSatisfy { eventName in
            let entries = hooks[eventName] as? [[String: Any]] ?? []
            let expectedCommand = hookCommand(target: .cursor, eventName: eventName)
            return entries.contains { ($0["command"] as? String) == expectedCommand }
        }
    }

    @discardableResult
    private func installCursorHooks(into root: inout [String: Any]) -> Bool {
        var changed = false
        var hooks = root["hooks"] as? [String: Any] ?? [:]

        for eventName in Self.cursorHookEventNames {
            let expected = cursorHookEntry(eventName: eventName)
            let expectedCommand = expected["command"] as? String
            var entries = hooks[eventName] as? [[String: Any]] ?? []
            let filtered = entries.filter { entry in
                (entry["command"] as? String) == expectedCommand || !isDsmnHook(entry, target: .cursor)
            }
            if filtered.count != entries.count {
                changed = true
                entries = filtered
            }

            if !entries.contains(where: { ($0["command"] as? String) == expectedCommand }) {
                entries.append(expected)
                changed = true
            }

            hooks[eventName] = entries
        }

        root["hooks"] = hooks
        return changed
    }

    @discardableResult
    private func uninstallCursorHooks(from root: inout [String: Any]) -> Bool {
        guard var hooks = root["hooks"] as? [String: Any] else {
            return false
        }

        var changed = false
        for eventName in Array(hooks.keys) {
            guard let entries = hooks[eventName] as? [[String: Any]] else {
                continue
            }

            let filtered = entries.filter { entry in
                !isDsmnHook(entry, target: .cursor)
            }
            if filtered.count != entries.count {
                changed = true
            }

            if filtered.isEmpty {
                hooks.removeValue(forKey: eventName)
            } else {
                hooks[eventName] = filtered
            }
        }

        if hooks.isEmpty {
            root["hooks"] = [:]
        } else {
            root["hooks"] = hooks
        }

        return changed
    }

    private func hasCurrentHookConfiguration(in root: [String: Any], target: AgentHookTarget) -> Bool {
        guard let hooks = root["hooks"] as? [String: Any] else {
            return false
        }

        return Self.hookEventNames.allSatisfy { eventName in
            let groups = hooks[eventName] as? [[String: Any]] ?? []
            let expected = hookGroup(target: target, eventName: eventName)
            return groups.contains { jsonEquals($0, expected) }
        }
    }

    private func installHook(into root: inout [String: Any], target: AgentHookTarget) throws -> Bool {
        var changed = false
        var hooks = root["hooks"] as? [String: Any] ?? [:]

        for eventName in Self.hookEventNames {
            var groups = hooks[eventName] as? [[String: Any]] ?? []
            let newGroup = hookGroup(target: target, eventName: eventName)

            groups = groups.compactMap { group in
                guard !jsonEquals(group, newGroup) else {
                    return group
                }

                let result = removeLegacyAwakeHooks(from: group, target: target)
                if result.changed {
                    changed = true
                }

                return result.group
            }

            if !groups.contains(where: { jsonEquals($0, newGroup) }) {
                groups.append(newGroup)
                changed = true
            }

            hooks[eventName] = groups
        }

        root["hooks"] = hooks
        return changed
    }

    private func removeLegacyAwakeHooks(
        from group: [String: Any],
        target: AgentHookTarget
    ) -> (group: [String: Any]?, changed: Bool) {
        guard let groupHooks = group["hooks"] as? [[String: Any]] else {
            return (group, false)
        }

        let hasMatcher = (group["matcher"] as? String)?.isEmpty == false
        if !hasMatcher,
           groupHooks.count == 1,
           let command = groupHooks.first?["command"] as? String,
           command.contains("caffeinate") {
            return (nil, true)
        }

        let filteredHooks = groupHooks.filter { hook in
            !isLegacyAwakeHook(hook, target: target)
        }

        guard filteredHooks.count != groupHooks.count else {
            return (group, false)
        }

        guard !filteredHooks.isEmpty else {
            return (nil, true)
        }

        var updatedGroup = group
        updatedGroup["hooks"] = filteredHooks
        return (updatedGroup, true)
    }

    private func isLegacyAwakeHook(_ hook: [String: Any], target: AgentHookTarget) -> Bool {
        guard let command = hook["command"] as? String else {
            return false
        }

        return command.contains("dsmn-agent-hook.sh")
            || command.contains("claude-hook.sh")
            || isDsmnHook(hook, target: target)
    }

    private func uninstallHook(from root: inout [String: Any], target: AgentHookTarget) throws -> Bool {
        guard var hooks = root["hooks"] as? [String: Any] else {
            return false
        }

        var changed = false

        for eventName in Self.hookEventNames {
            guard var groups = hooks[eventName] as? [[String: Any]] else {
                continue
            }

            groups = groups.compactMap { group in
                var updatedGroup = group
                guard let groupHooks = updatedGroup["hooks"] as? [[String: Any]] else {
                    return group
                }

                let filteredHooks = groupHooks.filter { hook in
                    !isDsmnHook(hook, target: target)
                }

                if filteredHooks.count != groupHooks.count {
                    changed = true
                }

                guard !filteredHooks.isEmpty else {
                    return nil
                }

                updatedGroup["hooks"] = filteredHooks
                return updatedGroup
            }

            if groups.isEmpty {
                hooks.removeValue(forKey: eventName)
            } else {
                hooks[eventName] = groups
            }
        }

        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }

        return changed
    }

    private func isDsmnHook(_ hook: [String: Any], target: AgentHookTarget) -> Bool {
        guard let command = hook["command"] as? String else {
            return false
        }

        if command.contains("claude-hook.sh") {
            return true
        }

        guard command.contains("dsmn-agent-hook.sh") else {
            return false
        }

        let agentMarker = "DSMN_HOOK_AGENT=\(shellSingleQuoted(target.rawValue))"
        let agentMarkerSingleQuoted = "DSMN_HOOK_AGENT='\(target.rawValue)'"
        return command.contains(agentMarker)
            || command.contains(agentMarkerSingleQuoted)
            || command.contains("DSMN_HOOK_AGENT=\(target.rawValue)")
    }

    private func hookCommands(in root: [String: Any]) -> [String] {
        guard let hooks = root["hooks"] as? [String: Any] else {
            return []
        }

        return hooks.values.flatMap { eventValue in
            (eventValue as? [[String: Any]] ?? []).flatMap { group in
                let nested = (group["hooks"] as? [[String: Any]] ?? []).compactMap { hook in
                    hook["command"] as? String
                }
                if let command = group["command"] as? String {
                    return nested + [command]
                }
                return nested
            }
        }
    }

    private func hookEventPayload() -> [String: Any] {
        hookEventPayload(target: .grok)
    }

    private func hookEventPayload(target: AgentHookTarget) -> [String: Any] {
        Dictionary(uniqueKeysWithValues: Self.hookEventNames.map { eventName in
            (eventName, [hookGroup(target: target, eventName: eventName)])
        })
    }

    private func hookGroup(target: AgentHookTarget, eventName: String) -> [String: Any] {
        [
            "hooks": [
                [
                    "type": "command",
                    "command": hookCommand(target: target, eventName: eventName),
                    "timeout": 5
                ]
            ]
        ]
    }

    private func hookCommand(target: AgentHookTarget, eventName: String) -> String {
        let agent = target.rawValue
        return "DSMN_HOOK_AGENT=\(shellSingleQuoted(agent)) DSMN_HOOK_EVENT=\(shellSingleQuoted(eventName)) \(shellSingleQuoted(hookScriptPath.path))"
    }

    private func isDsmnAntigravityHook(_ entry: Any?) -> Bool {
        guard var entry = entry as? [String: Any] else { return false }
        if let enabled = entry.removeValue(forKey: "enabled"), !(enabled is Bool) { return false }
        guard !entry.isEmpty else { return false }
        return entry.allSatisfy { event, value in
            guard let groups = value as? [[String: Any]], !groups.isEmpty else { return false }
            return groups.allSatisfy { group in
                let handlers: [[String: Any]]
                switch event {
                case "SessionStart", "PreInvocation":
                    handlers = [group]
                case "PreToolUse", "PostToolUse":
                    handlers = group["hooks"] as? [[String: Any]] ?? []
                default:
                    return false
                }
                return !handlers.isEmpty && handlers.allSatisfy { handler in
                    guard let command = handler["command"] as? String else { return false }
                    let marker = command.lowercased()
                    return command.contains("dsmn-agent-hook.sh") &&
                        (marker.contains("dsmn_hook_agent='antigravity'") || marker.contains("dsmn_hook_agent=antigravity "))
                }
            }
        }
    }

    private func antigravityHookDefinition() -> [String: Any] {
        var definition: [String: Any] = [:]
        for event in ["SessionStart", "PreInvocation", "PreToolUse", "PostToolUse"] {
            let command = hookCommand(target: .antigravity, eventName: event)
            // Preserve stdin for the detached renewal and leave Antigravity's response pipe with the foreground shell.
            let response = event == "PreToolUse" ? #"{"decision":"allow"}"# : "{}"
            let handler = [
                "type": "command",
                "command": "exec 3<&0; \(command) <&3 3<&- >/dev/null 2>&1 & /usr/bin/printf '%s' '\(response)'"
            ]
            switch event {
            case "PreToolUse", "PostToolUse":
                definition[event] = [["matcher": "*", "hooks": [handler]]]
            default:
                definition[event] = [handler]
            }
        }
        return definition
    }

    private func piExtension() -> String {
        let hookPath = jsonStringLiteral(hookScriptPath.path)

        return """
        import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
        import { spawn } from "node:child_process";

        const hookPath = \(hookPath);

        function trigger(eventName: string) {
          try {
            const child = spawn(hookPath, [], {
              detached: true,
              stdio: "ignore",
              env: {
                ...process.env,
                DSMN_HOOK_AGENT: "pi",
                DSMN_HOOK_EVENT: eventName,
              },
            });
            child.on("error", () => {});
            child.unref();
          } catch {
            // Keep Pi fail-open if dsmn is unavailable.
          }
        }

        export default function (pi: ExtensionAPI) {
          pi.on("session_start", async () => trigger("session_start"));
          pi.on("input", async () => trigger("input"));
          pi.on("turn_start", async () => trigger("turn_start"));
          pi.on("tool_call", async () => trigger("tool_call"));
          pi.on("tool_result", async () => trigger("tool_result"));
          pi.on("turn_end", async () => trigger("turn_end"));
        }

        """
    }

    private func readJSONObject(_ path: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: path.path) else {
            return [:]
        }

        let data = try Data(contentsOf: path)
        guard !data.isEmpty else {
            return [:]
        }

        let object = try JSONSerialization.jsonObject(with: data)
        return object as? [String: Any] ?? [:]
    }

    private func writeJSONObject(_ object: [String: Any], to path: URL) throws {
        let directory = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )

        var payload = String(data: data, encoding: .utf8) ?? "{}"
        payload += "\n"
        try payload.write(to: path, atomically: true, encoding: .utf8)
    }

    private func readCodexJSONObject(_ file: ConfigurationFile) throws -> [String: Any] {
        let root = try file.jsonObject()
        if let value = root["hooks"] {
            guard let hooks = value as? [String: Any], Self.hookEventNames.allSatisfy({ event in
                hooks[event] == nil || hooks[event] is [[String: Any]]
            }) else {
                throw ConfigurationFile.Failure(path: file.path, reason: "unsupported hooks JSON structure; existing configuration was not written")
            }
        }
        return root
    }

    private func jsonEquals(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(lhs),
              JSONSerialization.isValidJSONObject(rhs),
              let lhsData = try? JSONSerialization.data(withJSONObject: lhs, options: [.sortedKeys]),
              let rhsData = try? JSONSerialization.data(withJSONObject: rhs, options: [.sortedKeys])
        else {
            return false
        }

        return lhsData == rhsData
    }

    private func hookScript() -> String {
        let installerDsmnctlPath = (dsmnctlPath ?? CommandLine.arguments.first ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var candidateLines = [
            "\"/Applications/dsmn.app/Contents/Library/Helpers/dsmnctl\"",
            "\"$HOME/Applications/dsmn.app/Contents/Library/Helpers/dsmnctl\""
        ]
        if !installerDsmnctlPath.isEmpty {
            candidateLines.append(shellSingleQuoted(installerDsmnctlPath))
        }
        let candidatesBlock = candidateLines.map { "    \($0)" }.joined(separator: "\n")

        return """
        #!/usr/bin/env bash
        set -u

        MINUTES="${DSMN_HOOK_MINUTES:-20}"
        MIN_INTERVAL_SECONDS="${DSMN_HOOK_MIN_INTERVAL_SECONDS:-120}"
        STAMP_PATH="${DSMN_HOOK_STAMP:-$HOME/.dsmn/last-extend.stamp}"
        LOCK_PATH="${DSMN_HOOK_LOCK:-$HOME/.dsmn/extend.lock}"
        FALLBACK_SECONDS="${DSMN_HOOK_FALLBACK_SECONDS:-600}"
        LOG_PATH="${DSMN_HOOK_LOG:-/tmp/dsmn-agent-hook.log}"
        HOOK_AGENT="${DSMN_HOOK_AGENT:-agent}"
        HOOK_EVENT="${DSMN_HOOK_EVENT:-}"
        HOOK_PAYLOAD=""
        if [[ ! -t 0 ]]; then
          HOOK_PAYLOAD="$(head -c 65536 2>/dev/null || true)"
        fi

        log_event() {
          printf '%s %s\\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_PATH" 2>/dev/null || true
        }

        dsmnctl_bundle_version() {
          local ctl="$1"
          local app_path info_path version
          app_path="$(cd "$(dirname "$ctl")/../../.." >/dev/null 2>&1 && pwd -P || true)"
          info_path="$app_path/Contents/Info.plist"

          if [[ ! -f "$info_path" ]]; then
            printf '0\\n'
            return 0
          fi

          version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info_path" 2>/dev/null || true)"
          if [[ "$version" =~ ^[0-9]+$ ]]; then
            printf '%s\\n' "$version"
          else
            printf '0\\n'
          fi
        }

        resolve_dsmnctl() {
          if [[ -n "${DSMNCTL_PATH:-}" && -x "$DSMNCTL_PATH" ]]; then
            printf '%s\\n' "$DSMNCTL_PATH"
            return 0
          fi

          local candidates=(
        \(candidatesBlock)
          )

          local candidate version best best_version
          best=""
          best_version="-1"
          for candidate in "${candidates[@]}"; do
            if [[ -x "$candidate" ]]; then
              version="$(dsmnctl_bundle_version "$candidate")"
              if (( version > best_version )); then
                best="$candidate"
                best_version="$version"
              fi
            fi
          done

          if [[ -n "$best" ]]; then
            printf '%s\\n' "$best"
            return 0
          fi

          return 1
        }

        fallback_caffeinate() {
          record_extend_stamp

          if ! command -v caffeinate >/dev/null 2>&1; then
            log_event "fallback unavailable: caffeinate not found"
            return 0
          fi

          caffeinate -is -t "$FALLBACK_SECONDS" >/dev/null 2>&1 &
          disown "$!" 2>/dev/null || true
          log_event "fallback caffeinate started seconds=$FALLBACK_SECONDS"
        }

        requester_name() {
          case "$HOOK_AGENT" in
          claude)
            printf '%s\\n' "Claude Code"
            ;;
          cursor)
            printf '%s\\n' "Cursor"
            ;;
          codex)
            printf '%s\\n' "Codex"
            ;;
          grok)
            printf '%s\\n' "Grok Build"
            ;;
          pi)
            printf '%s\\n' "Pi"
            ;;
          antigravity)
            printf '%s\\n' "Antigravity"
            ;;
          *)
            printf '%s\\n' "Agent"
            ;;
          esac
        }

        json_value() {
          local key="$1"
          command -v python3 >/dev/null 2>&1 || return 0

          JSON_KEY="$key" python3 -c 'import json, os, sys; key = os.environ.get("JSON_KEY"); root = json.loads(sys.stdin.read() or "{}"); walk = lambda value: [value] + sum((walk(child) for child in (value.values() if isinstance(value, dict) else value)), []) if isinstance(value, (dict, list)) else [value]; values = [item.get(key) for item in walk(root) if isinstance(item, dict) and item.get(key) not in (None, "")]; print(str(values[0]).replace("\\n", " ").replace("\\r", " ").strip()[:200]) if values else None' <<<"$HOOK_PAYLOAD" 2>/dev/null || true
        }

        short_session() {
          local value="$1"
          value="${value##*/}"
          value="${value%.jsonl}"
          value="${value%.json}"
          printf '%.8s\\n' "$value"
        }

        hook_context() {
          local session_id cwd project session_short
          session_id="$(json_value "session_id")"
          [[ -z "$session_id" ]] && session_id="$(json_value "sessionId")"
          [[ -z "$session_id" ]] && session_id="$(json_value "conversation_id")"
          [[ -z "$session_id" ]] && session_id="$(json_value "conversationId")"
          [[ -z "$session_id" ]] && session_id="$(json_value "transcript_path")"

          cwd="$(json_value "cwd")"
          [[ -z "$cwd" ]] && cwd="$(json_value "project_dir")"
          [[ -z "$cwd" ]] && cwd="$(json_value "project")"
          [[ -z "$cwd" && -n "${PWD:-}" ]] && cwd="$PWD"

          project="${cwd##*/}"
          session_short=""
          if [[ -n "$session_id" ]]; then
            session_short="$(short_session "$session_id")"
          fi

          if [[ -n "$project" && -n "$session_short" ]]; then
            printf '%s\\n' "$project - session $session_short"
          elif [[ -n "$session_short" ]]; then
            printf '%s\\n' "session $session_short"
          elif [[ -n "$project" && "$project" != "." ]]; then
            printf '%s\\n' "$project"
          fi
        }

        hook_event() {
          if [[ -n "$HOOK_EVENT" ]]; then
            printf '%s\\n' "$HOOK_EVENT"
            return 0
          fi

          local event
          event="$(json_value "hook_event_name")"
          [[ -z "$event" ]] && event="$(json_value "hookEventName")"
          [[ -z "$event" ]] && event="$(json_value "eventName")"
          [[ -z "$event" ]] && event="$(json_value "event")"
          printf '%s\\n' "$event"
        }

        should_skip_extend() {
          local last now
          [[ -f "$STAMP_PATH" ]] || return 1

          last="$(tr -dc '0-9' <"$STAMP_PATH" 2>/dev/null || true)"
          [[ -n "$last" ]] || return 1

          now="$(date +%s)"
          if (( now - last < MIN_INTERVAL_SECONDS )); then
            return 0
          fi

          return 1
        }

        record_extend_stamp() {
          mkdir -p "$(dirname "$STAMP_PATH")" 2>/dev/null || true
          date +%s >"$STAMP_PATH" 2>/dev/null || true
        }

        acquire_extend_lock() {
          local attempts
          attempts=0

          mkdir -p "$(dirname "$LOCK_PATH")" 2>/dev/null || true

          while ! mkdir "$LOCK_PATH" 2>/dev/null; do
            if [[ -d "$LOCK_PATH" ]] && find "$LOCK_PATH" -prune -mmin +5 2>/dev/null | grep -q .; then
              rm -rf "$LOCK_PATH" 2>/dev/null || true
              continue
            fi

            if (( attempts >= 20 )); then
              log_event "extend lock busy; skipping requester=$REQUESTER_NAME event=$REQUESTER_EVENT"
              exit 0
            fi

            attempts=$((attempts + 1))
            sleep 0.05
          done

          trap 'rmdir "$LOCK_PATH" 2>/dev/null || true' EXIT
        }

        REQUESTER_NAME="$(requester_name)"
        REQUESTER_CONTEXT="$(hook_context)"
        REQUESTER_EVENT="$(hook_event)"

        acquire_extend_lock

        if should_skip_extend; then
          log_event "dsmn extend throttled seconds=$MIN_INTERVAL_SECONDS requester=$REQUESTER_NAME event=$REQUESTER_EVENT"
          exit 0
        fi

        ctl="$(resolve_dsmnctl || true)"
        if [[ -z "$ctl" ]]; then
          log_event "dsmnctl not found"
          fallback_caffeinate
          exit 0
        fi

        manual_args=(manual --minutes "$MINUTES" --extend-only --requester "$REQUESTER_NAME" --json)
        [[ -n "$REQUESTER_CONTEXT" ]] && manual_args+=(--context "$REQUESTER_CONTEXT")
        [[ -n "$REQUESTER_EVENT" ]] && manual_args+=(--event "$REQUESTER_EVENT")

        if ! "$ctl" "${manual_args[@]}" >/dev/null 2>&1; then
          log_event "dsmn manual failed ctl=$ctl requester=$REQUESTER_NAME"
          fallback_caffeinate
          exit 0
        fi

        doctor="$("$ctl" doctor 2>&1 || true)"

        if grep -q "Status source: local fallback" <<<"$doctor"; then
          log_event "helper unavailable; using fallback"
          fallback_caffeinate
          exit 0
        fi

        if grep -q "^Status: active" <<<"$doctor"; then
          record_extend_stamp
          log_event "dsmn active minutes=$MINUTES requester=$REQUESTER_NAME context=$REQUESTER_CONTEXT event=$REQUESTER_EVENT"
        elif grep -q "macOS SleepDisabled: on" <<<"$doctor"; then
          record_extend_stamp
          log_event "dsmn active minutes=$MINUTES requester=$REQUESTER_NAME context=$REQUESTER_CONTEXT event=$REQUESTER_EVENT"
        else
          log_event "dsmn helper reachable but sleep lock is off"
        fi

        exit 0
        """
    }

    private func shellSingleQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private func jsonStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]),
              let array = String(data: data, encoding: .utf8)
        else {
            return "\"\(value.replacingOccurrences(of: "\"", with: "\\\""))\""
        }

        return String(array.dropFirst().dropLast())
    }

    private func fingerprint(_ contents: String) -> String {
        let basis: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        let hash = contents.utf8.reduce(basis) { partial, byte in
            (partial ^ UInt64(byte)) &* prime
        }

        return String(format: "%016llx", hash)
    }
}
