import AppKit
import Foundation
import MoleKit
import SwiftUI
import XCTest
@testable import Nora

/// A stand-in for launchctl that keeps the state a real one would, and records every command that changes it.
private final class FakeLaunchctl: @unchecked Sendable {
    private let lock = NSLock()
    private var overrides: [String: String]
    private var loaded: Bool
    private var recorded: [String] = []
    var failDisable = false
    var failBootout = false
    /// `disable` answers success but launchd keeps no override, so the read-back disagrees.
    var ignoreDisable = false

    init(overrides: [String: String] = [:], loaded: Bool = false) {
        self.overrides = overrides
        self.loaded = loaded
    }

    var mutations: [String] { lock.withLock { recorded } }

    func preset(_ label: String, _ value: String) { lock.withLock { overrides[label] = value } }

    func run(_ command: ShellCommand) -> CommandResult {
        lock.withLock {
            let args = command.arguments
            switch args.first {
            case "print-disabled":
                let body = overrides.sorted { $0.key < $1.key }.map { "\t\t\"\($0.key)\" => \($0.value)" }.joined(separator: "\n")
                return CommandResult(status: 0, stdout: "\tdisabled services = {\n\(body)\n\t}\n", stderr: "")
            case "list":
                let job = loaded ? "123\t0\tcom.example.agent\n" : ""
                return CommandResult(status: 0, stdout: "PID\tStatus\tLabel\n-\t0\tcom.example.idle\n\(job)", stderr: "")
            case "disable", "enable", "bootout":
                recorded.append(args.joined(separator: " "))
                let label = (args.last ?? "").split(separator: "/").last.map(String.init) ?? ""
                if args.first == "disable" {
                    if failDisable { return CommandResult(status: 1, stdout: "", stderr: "Operation not permitted") }
                    if !ignoreDisable { overrides[label] = "disabled" }
                } else if args.first == "enable" {
                    overrides[label] = "enabled"
                } else {
                    if failBootout { return CommandResult(status: 5, stdout: "", stderr: "Boot-out failed") }
                    loaded = false
                }
                return CommandResult(status: 0, stdout: "", stderr: "")
            default:
                return CommandResult(status: 64, stdout: "", stderr: "unexpected \(args)")
            }
        }
    }
}

@MainActor
final class StartupItemsTests: XCTestCase {
    private func item(_ label: String = "com.example.agent", path: String = "/Users/x/Library/LaunchAgents/a.plist",
                      scope: LaunchItem.Scope = .userAgent, program: String? = "/bin/zsh", signature: CodeSignature? = .apple,
                      labelFromPlist: Bool = true, disabledInPlist: Bool = false) -> LaunchItem {
        LaunchItem(label: label, plistPath: path, scope: scope, program: program, arguments: [], runAtLoad: true, keepAlive: false,
                   binaryExists: true, signature: signature, labelFromPlist: labelFromPlist, disabledInPlist: disabledInPlist)
    }

    // MARK: - parsing

    func testParsesPrintDisabledAsLaunchctlPrintsIt() {
        let output = """
            \tdisabled services = {
            \t\t"com.example.one" => enabled
            \t\t"com.example.two" => disabled
            \t\t"com.example.legacy-off" => true
            \t\t"com.example.legacy-on" => false
            \t\t"com.example.odd" => maybe
            \t}
            """
        XCTAssertEqual(StartupRules.parseOverrides(output), [
            "com.example.one": .on, "com.example.two": .off,
            "com.example.legacy-off": .off, "com.example.legacy-on": .on,
            "com.example.odd": .unknown,
        ])
    }

    func testParsesLaunchctlListAndTellsLoadedFromRunning() {
        let jobs = StartupRules.parseJobs("PID\tStatus\tLabel\n-\t0\tcom.example.idle\n412\t0\tcom.example.up\n")
        XCTAssertEqual(jobs.loaded, ["com.example.idle", "com.example.up"])
        XCTAssertEqual(jobs.running, ["com.example.up"])
    }

    // MARK: - state and rules

    func testStatePrefersTheLaunchdOverrideThenThePlistThenOn() {
        let plistOff = item(disabledInPlist: true)
        XCTAssertEqual(StartupRules.state(of: plistOff, overrides: [:]), .off)
        XCTAssertEqual(StartupRules.state(of: plistOff, overrides: ["com.example.agent": .on]), .on)
        XCTAssertEqual(StartupRules.state(of: item(), overrides: [:]), .on)
        XCTAssertEqual(StartupRules.state(of: item(), overrides: ["com.example.agent": .off]), .off)
        XCTAssertEqual(StartupRules.state(of: item(), overrides: nil), .unknown, "an unreadable override list claims nothing")
    }

    func testControlIsDecidedByTheItemNotByTheProgramsSignature() {
        // Apple signs /bin/zsh and osascript; an agent that runs through them is still the user's own.
        XCTAssertEqual(StartupRules.control(for: item(program: "/usr/bin/osascript", signature: .apple)), .switchable)
        XCTAssertEqual(StartupRules.control(for: item(signature: .unsigned)), .switchable)
        XCTAssertEqual(StartupRules.control(for: item("com.apple.Siri.agent")), .system)
        XCTAssertEqual(StartupRules.control(for: item(path: "/System/Library/LaunchAgents/a.plist")), .system)
        XCTAssertEqual(StartupRules.control(for: item(scope: .systemDaemon)), .needsAdmin)
        XCTAssertEqual(StartupRules.control(for: item(labelFromPlist: false)), .noLabel)
        XCTAssertEqual(StartupRules.control(for: item("../system/x")), .noLabel)
        XCTAssertEqual(StartupRules.control(for: item("two words")), .noLabel)
        XCTAssertEqual(StartupRules.control(for: item("")), .noLabel)
    }

    func testInspectTellsADeclaredLabelFromTheFileName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func write(_ name: String, _ plist: [String: Any]) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
            return url
        }
        let declared = try write("a.plist", ["Label": "com.example.a", "ProgramArguments": ["/bin/echo"], "Disabled": true])
        let missing = try write("b.plist", ["ProgramArguments": ["/bin/echo"]])
        let first = try XCTUnwrap(LaunchAudit.inspect(declared, scope: .userAgent))
        XCTAssertEqual(first.label, "com.example.a")
        XCTAssertTrue(first.labelFromPlist)
        XCTAssertTrue(first.disabledInPlist)
        let second = try XCTUnwrap(LaunchAudit.inspect(missing, scope: .userAgent))
        XCTAssertEqual(second.label, "b")
        XCTAssertFalse(second.labelFromPlist, "a file name is not a launchd label")
    }

    // MARK: - switching

    private struct Rig {
        let model: StartupModel
        let fake: FakeLaunchctl
        let app: AppModel
        let cleanup: () -> Void
    }

    private func makeRig(loaded: Bool = true, extra: [(String, [String: Any], LaunchItem.Scope)] = [],
                     configure: (FakeLaunchctl) -> Void = { _ in }) async throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var directories: [LaunchAudit.Directory] = []
        var scopes: [LaunchItem.Scope: URL] = [:]
        func add(_ name: String, _ plist: [String: Any], _ scope: LaunchItem.Scope) throws {
            let dir = scopes[scope] ?? root.appendingPathComponent("\(scope)")
            if scopes[scope] == nil {
                scopes[scope] = dir
                directories.append(.init(url: dir, scope: scope))
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: dir.appendingPathComponent(name))
        }
        try add("agent.plist", ["Label": "com.example.agent", "ProgramArguments": ["/bin/zsh", "-c", "true"], "RunAtLoad": true], .userAgent)
        for (index, entry) in extra.enumerated() { try add("extra\(index).plist", entry.1, entry.2) }
        let fake = FakeLaunchctl(loaded: loaded)
        configure(fake)
        let model = StartupModel(directories: directories, uid: 501, exec: { fake.run($0) })
        let trash = TrashReminderModel(services: .disabled, monitor: InertTrashDirectoryMonitor(), permitsMonitoring: false)
        let app = AppModel(visualSnapshot: true, home: root, trash: trash)
        await model.refresh()
        return Rig(model: model, fake: fake, app: app, cleanup: { try? FileManager.default.removeItem(at: root) })
    }

    private func agent(_ model: StartupModel) throws -> StartupItem {
        try XCTUnwrap(model.items.first { $0.launch.label == "com.example.agent" })
    }

    func testSwitchingOffDisablesThenStopsTheLoadedJobAndReadsTheStateBack() async throws {
        let rig = try await makeRig()
        defer { rig.cleanup() }
        let before = try agent(rig.model)
        XCTAssertEqual(before.state, .on)
        XCTAssertTrue(before.running)
        await rig.model.setOn(false, before, rig.app)
        XCTAssertEqual(rig.fake.mutations, ["disable gui/501/com.example.agent", "bootout gui/501/com.example.agent"])
        let after = try agent(rig.model)
        XCTAssertEqual(after.state, .off)
        XCTAssertFalse(after.running)
        XCTAssertNil(rig.model.message)
        XCTAssertEqual(rig.app.console.entries.count, 2, "both changes are in the console, so in the command log")
    }

    func testSwitchingOffAJobThatIsNotLoadedOnlyDisablesIt() async throws {
        let rig = try await makeRig(loaded: false)
        defer { rig.cleanup() }
        await rig.model.setOn(false, try agent(rig.model), rig.app)
        XCTAssertEqual(rig.fake.mutations, ["disable gui/501/com.example.agent"])
        XCTAssertEqual(try agent(rig.model).state, .off)
    }

    func testSwitchingOnOnlyEnablesAndNeverStartsTheJob() async throws {
        let rig = try await makeRig()
        defer { rig.cleanup() }
        await rig.model.setOn(false, try agent(rig.model), rig.app)
        await rig.model.setOn(true, try agent(rig.model), rig.app)
        XCTAssertEqual(rig.fake.mutations.last, "enable gui/501/com.example.agent")
        XCTAssertFalse(rig.fake.mutations.contains { $0.hasPrefix("bootstrap") || $0.hasPrefix("kickstart") || $0.hasPrefix("load") })
        XCTAssertEqual(try agent(rig.model).state, .on)
    }

    func testAFailedDisableStopsBeforeBootoutAndLeavesTheStateAlone() async throws {
        let rig = try await makeRig(configure: { $0.failDisable = true })
        defer { rig.cleanup() }
        await rig.model.setOn(false, try agent(rig.model), rig.app)
        XCTAssertEqual(rig.fake.mutations, ["disable gui/501/com.example.agent"])
        XCTAssertEqual(try agent(rig.model).state, .on)
        XCTAssertTrue(try XCTUnwrap(rig.model.message).contains("com.example.agent"))
    }

    func testAFailedBootoutIsReportedAsStillRunning() async throws {
        let rig = try await makeRig(configure: { $0.failBootout = true })
        defer { rig.cleanup() }
        await rig.model.setOn(false, try agent(rig.model), rig.app)
        XCTAssertEqual(try agent(rig.model).state, .off)
        XCTAssertTrue(try agent(rig.model).running)
        let label = "com.example.agent"
        XCTAssertEqual(rig.model.message, String(localized: "\(label) is switched off, but it is still running. It stops at the next login or when you quit it yourself."))
    }

    func testAChangeLaunchdDoesNotConfirmIsNotShownAsDone() async throws {
        let rig = try await makeRig(configure: { $0.ignoreDisable = true })
        defer { rig.cleanup() }
        await rig.model.setOn(false, try agent(rig.model), rig.app)
        XCTAssertEqual(rig.fake.mutations, ["disable gui/501/com.example.agent"], "nothing is stopped on an unconfirmed change")
        XCTAssertEqual(try agent(rig.model).state, .on, "the switch shows what launchd says, not what was asked")
        let label = "com.example.agent"
        XCTAssertEqual(rig.model.message, String(localized: "launchctl did not confirm the change for \(label). The console has the output."))
    }

    func testRowsNotMeantToBeSwitchedRunNothing() async throws {
        let rig = try await makeRig(extra: [
            ("daemon", ["Label": "com.example.daemon", "ProgramArguments": ["/bin/echo"]], .systemDaemon),
            ("apple", ["Label": "com.apple.example", "ProgramArguments": ["/bin/echo"]], .systemAgent),
            ("nolabel", ["ProgramArguments": ["/bin/echo"]], .systemAgent),
        ])
        defer { rig.cleanup() }
        let others = rig.model.items.filter { $0.launch.label != "com.example.agent" }
        XCTAssertEqual(Set(others.map(\.control)), [.needsAdmin, .system, .noLabel])
        for other in others { await rig.model.setOn(false, other, rig.app) }
        XCTAssertEqual(rig.fake.mutations, [])
        XCTAssertTrue(rig.app.console.entries.isEmpty)
    }

    func testAnUnreadableOverrideListHidesTheSwitchesInsteadOfGuessing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["Label": "com.example.agent", "ProgramArguments": ["/bin/echo"]], format: .xml, options: 0)
            .write(to: root.appendingPathComponent("a.plist"))
        let model = StartupModel(directories: [.init(url: root, scope: .userAgent)], uid: 501,
                                 exec: { _ in CommandResult(status: 1, stdout: "", stderr: "denied") })
        await model.refresh()
        XCTAssertEqual(model.items.first?.state, .unknown)
        XCTAssertNotNil(model.message)
    }

    // MARK: - rendering

    /// Renders the list over synthetic data, in English and Ukrainian, for a look at the layout.
    func testListRendersForVisualReview() async throws {
        let rig = try await makeRig(extra: [
            ("hermes", ["Label": "ai.hermes.gateway", "ProgramArguments": ["/usr/bin/osascript", "-e", "run"], "RunAtLoad": true, "KeepAlive": true], .userAgent),
            ("watch", ["Label": "com.example.paper-watch", "ProgramArguments": ["/opt/homebrew/bin/python3.11", "/Users/x/watch.py"], "RunAtLoad": true], .userAgent),
            ("gone", ["Label": "com.example.removed-app", "ProgramArguments": ["/Applications/Removed.app/Contents/MacOS/helper"], "RunAtLoad": true], .userAgent),
            ("keystone", ["Label": "com.example.updater.agent", "ProgramArguments": ["/Library/Updater/agent"], "RunAtLoad": true], .systemAgent),
            ("apple", ["Label": "com.apple.example.agent", "ProgramArguments": ["/usr/bin/true"]], .systemAgent),
            ("nolabel", ["ProgramArguments": ["/bin/echo"]], .systemAgent),
            ("vmnet", ["Label": "com.example.vmnetd", "ProgramArguments": ["/Library/PrivilegedHelperTools/vmnetd"]], .systemDaemon),
            ("snitch", ["Label": "com.example.firewall.daemon", "ProgramArguments": ["/Library/Application Support/Firewall/daemon"]], .systemDaemon),
        ], configure: { $0.preset("com.example.paper-watch", "disabled"); $0.preset("com.example.vmnetd", "disabled") })
        defer { rig.cleanup() }
        let palette = Module.tools.palette
        for locale in ["en", "uk"] {
            try capture(ZStack {
                SceneBackground(palette: palette)
                StartupItemsList(model: rig.model, back: {}).environment(\.scenePalette, palette)
            }
            .environment(rig.app).environment(\.locale, Locale(identifier: locale))
            .preferredColorScheme(.dark).allowsHitTesting(false),
            name: "startup-items-\(locale)-1000x1150", size: CGSize(width: 1000, height: 1150))
        }
        XCTAssertEqual(rig.fake.mutations, [], "Rendering must not run a launchctl change")
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize) throws {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 4_096, "Blank or failed render: \(name)")
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("NoraVisualSmoke", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }
}
