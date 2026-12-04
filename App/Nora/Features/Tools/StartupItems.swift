import Foundation
import MoleKit
import Observation

/// One launchd service that starts by itself, and what Nora may do with it.
struct StartupItem: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable { case on, off, unknown }

    /// Why a row has no switch, or `.switchable` when it has one.
    enum Control: Equatable, Sendable { case switchable, system, needsAdmin, noLabel }

    let launch: LaunchItem
    var state: State
    var running: Bool
    var control: Control

    var id: String { launch.plistPath }
}

/// The rules and the `launchctl` parsing, apart from the model so tests can drive them directly.
enum StartupRules {
    /// launchctl names a service by its label inside `gui/<uid>/<label>`, so only a plain label is passed on.
    static func isUsableLabel(_ label: String) -> Bool {
        !label.isEmpty && label.unicodeScalars.allSatisfy { scalar in
            scalar != "/" && !CharacterSet.whitespacesAndNewlines.contains(scalar) && !CharacterSet.controlCharacters.contains(scalar)
        }
    }

    /// Items are told apart by the item, not by the program's signature: Apple signs `/bin/zsh`,
    /// `osascript` and `/usr/bin/python3`, and plenty of the user's own agents run through them.
    static func control(for item: LaunchItem) -> StartupItem.Control {
        guard item.labelFromPlist, isUsableLabel(item.label) else { return .noLabel }
        if item.label.lowercased().hasPrefix("com.apple.") || item.plistPath.hasPrefix("/System/") { return .system }
        if item.scope == .systemDaemon { return .needsAdmin }
        return .switchable
    }

    /// `launchctl print-disabled gui/<uid>`: one `"label" => disabled|enabled` line per override.
    /// Older systems print `true`/`false`; any other word is kept as unknown, never guessed.
    static func parseOverrides(_ output: String) -> [String: StartupItem.State] {
        var result: [String: StartupItem.State] = [:]
        for line in output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard let match = text.firstMatch(of: #/^"(.+)"\s*=>\s*(\S+)$/#) else { continue }
            switch match.2 {
            case "disabled", "true": result[String(match.1)] = .off
            case "enabled", "false": result[String(match.1)] = .on
            default: result[String(match.1)] = .unknown
            }
        }
        return result
    }

    /// `launchctl list`: `PID  Status  Label`. The PID is `-` while a job is loaded but not running.
    static func parseJobs(_ output: String) -> (loaded: Set<String>, running: Set<String>) {
        var loaded = Set<String>(), running = Set<String>()
        for line in output.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 3, parts[0] != "PID" else { continue }
            let label = parts[2...].joined(separator: " ")
            loaded.insert(label)
            if Int(parts[0]) != nil { running.insert(label) }
        }
        return (loaded, running)
    }

    /// A launchd override wins, then the plist's own `Disabled` key, then enabled. With no readable
    /// overrides nothing is claimed: a state shown from the plist alone could be the opposite.
    static func state(of item: LaunchItem, overrides: [String: StartupItem.State]?) -> StartupItem.State {
        guard let overrides else { return .unknown }
        if let override = overrides[item.label] { return override }
        return item.disabledInPlist ? .off : .on
    }
}

/// Startup items: every launchd plist in the three launch folders, with a switch where Nora may
/// change one. A switch is `launchctl disable` / `enable`, so the plist is never moved or edited
/// and switching an item back on restores exactly what it was.
@MainActor @Observable
final class StartupModel {
    private(set) var items: [StartupItem] = []
    private(set) var loading = false
    private(set) var loaded = false
    /// Plists that could not be parsed.
    private(set) var unreadable = 0
    /// Labels being switched right now.
    private(set) var busy: Set<String> = []
    private(set) var message: String?

    @ObservationIgnored private let directories: [LaunchAudit.Directory]
    @ObservationIgnored private let uid: uid_t
    @ObservationIgnored private let exec: @Sendable (ShellCommand) async throws -> CommandResult

    init(directories: [LaunchAudit.Directory] = LaunchAudit.defaultDirectories,
         uid: uid_t = getuid(),
         exec: @escaping @Sendable (ShellCommand) async throws -> CommandResult = StartupModel.launchctl) {
        self.directories = directories
        self.uid = uid
        self.exec = exec
    }

    nonisolated static let launchctl: @Sendable (ShellCommand) async throws -> CommandResult = { command in
        try await ProcessRunner.run(URL(fileURLWithPath: command.executable), command.arguments,
                                    environment: BrewTools.environment)
    }

    var switchedOn: Int { items.filter { $0.state == .on }.count }

    func items(in scope: LaunchItem.Scope) -> [StartupItem] {
        items.filter { $0.launch.scope == scope }
            .sorted { $0.launch.label.localizedCaseInsensitiveCompare($1.launch.label) == .orderedAscending }
    }

    /// The command a switch runs for `label`, as the footer and the tooltip show it.
    func command(_ verb: String, _ label: String) -> ShellCommand {
        ShellCommand("/bin/launchctl", [verb, "gui/\(uid)/\(label)"])
    }

    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let report = await LaunchAudit.scan(directories)
        let overrides = await readOverrides()
        let jobs = await readJobs()
        unreadable = report.unreadable.count
        message = overrides.user == nil ? String(localized: "Could not read which items are switched off, so the switches are hidden.") : nil
        items = report.items.map { launch in
            StartupItem(launch: launch, state: Self.state(of: launch, overrides), running: Self.isRunning(launch, jobs),
                        control: StartupRules.control(for: launch))
        }
        loaded = true
    }

    /// Switches one item on or off. The state shown afterwards is read back from launchd, not assumed.
    func setOn(_ on: Bool, _ item: StartupItem, _ app: AppModel) async {
        let label = item.launch.label
        guard item.control == .switchable, item.state != .unknown, !busy.contains(label) else { return }
        busy.insert(label)
        defer { busy.remove(label) }
        message = nil

        let change = await logged(command(on ? "enable" : "disable", label), app)
        guard change.succeeded else {
            message = String(localized: "launchctl could not change \(label). \(Self.detail(change))")
            return
        }
        // `disable` has to show in launchd before anything is stopped, or a job would be stopped that comes back.
        await reread()
        let target: StartupItem.State = on ? .on : .off
        guard items.first(where: { $0.launch.label == label })?.state == target else {
            message = String(localized: "launchctl did not confirm the change for \(label). The console has the output.")
            return
        }
        guard !on else { return }
        // `disable` only stops the next start: a job that is loaded now keeps running until booted out.
        switch await readJobs()?.loaded.contains(label) {
        case true?:
            let stop = await logged(command("bootout", label), app)
            if !stop.succeeded {
                message = String(localized: "\(label) is switched off, but it is still running. It stops at the next login or when you quit it yourself.")
            }
        case nil:
            message = String(localized: "\(label) is switched off. Nora could not check whether it is still running.")
        case false?:
            break
        }
        await reread()
    }

    // MARK: - launchctl

    /// Re-reads the switches and running jobs for the items already listed; the plists are not scanned again.
    private func reread() async {
        let overrides = await readOverrides()
        let jobs = await readJobs()
        items = items.map { item in
            var next = item
            next.state = Self.state(of: item.launch, overrides)
            next.running = Self.isRunning(item.launch, jobs)
            return next
        }
    }

    /// Agents are switched in the user's domain, daemons in `system`: the two lists do not describe each other.
    private func readOverrides() async -> (user: [String: StartupItem.State]?, system: [String: StartupItem.State]?) {
        async let user = readOverrides(domain: "gui/\(uid)")
        async let system = readOverrides(domain: "system")
        return await (user, system)
    }

    private func readOverrides(domain: String) async -> [String: StartupItem.State]? {
        guard let result = try? await exec(ShellCommand("/bin/launchctl", ["print-disabled", domain])), result.succeeded else { return nil }
        return StartupRules.parseOverrides(result.stdout)
    }

    private static func state(of launch: LaunchItem, _ overrides: (user: [String: StartupItem.State]?, system: [String: StartupItem.State]?)) -> StartupItem.State {
        StartupRules.state(of: launch, overrides: launch.scope == .systemDaemon ? overrides.system : overrides.user)
    }

    /// `launchctl list` covers the user's domain only, so a daemon is never reported as running.
    private static func isRunning(_ launch: LaunchItem, _ jobs: (loaded: Set<String>, running: Set<String>)?) -> Bool {
        launch.scope != .systemDaemon && (jobs?.running.contains(launch.label) ?? false)
    }

    private func readJobs() async -> (loaded: Set<String>, running: Set<String>)? {
        guard let result = try? await exec(ShellCommand("/bin/launchctl", ["list"])), result.succeeded else { return nil }
        return StartupRules.parseJobs(result.stdout)
    }

    /// A command that changes something goes through the console, so it is in the command log.
    private func logged(_ command: ShellCommand, _ app: AppModel) async -> CommandResult {
        let id = app.console.begin(command)
        do {
            let result = try await exec(command)
            app.console.finish(id, result: result)
            return result
        } catch {
            app.console.fail(id, error: error)
            return CommandResult(status: -1, stdout: "", stderr: error.localizedDescription)
        }
    }

    private static func detail(_ result: CommandResult) -> String {
        result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
