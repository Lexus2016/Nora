import AppKit
import MoleKit
import SwiftUI

/// The list behind Tools → Startup items: what starts by itself, with a switch where Nora may change it.
struct StartupItemsList: View {
    let model: StartupModel
    let back: () -> Void
    @Environment(AppModel.self) private var app
    private let module = Module.tools

    var body: some View {
        ModuleScene(module: module, leading: .back(back)) {
            VStack(spacing: 14) {
                StepHeader(module: module, title: "Startup items", subtitle: summary) {
                    Button("Login Items in System Settings") { Self.openLoginItems() }.buttonStyle(GlassButtonStyle())
                }
                if let message = model.message { Notice(text: message).frame(maxWidth: .infinity, alignment: .leading) }
                if model.unreadable > 0 {
                    Notice(text: String(localized: "Files that could not be read: \(model.unreadable)"), color: Palette.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !model.loaded {
                    HStack(spacing: 8) { Spinner(); Text("Checking…").font(.system(size: 13)).foregroundStyle(Palette.fg2) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.items.isEmpty {
                    Text("No startup items found.").font(.system(size: 14)).foregroundStyle(Palette.fg2)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            section("Your agents", .userAgent)
                            section("Agents for all users", .systemAgent,
                                    note: "Installed for every user. A switch here applies to your account only.")
                            section("System services", .systemDaemon,
                                    note: "These start before anyone logs in, so changing them needs administrator rights and Nora leaves them as they are. In Terminal: sudo launchctl disable system/<label>")
                        }
                    }
                    .scrollIndicators(.never)
                }
                ReviewFooter(command: "launchctl disable gui/\(getuid())/<label>",
                             note: String(localized: "Switching an item off stops it now and keeps it from starting at login. Its file stays where it is. Switching it on again does not start it: it runs from the next login."))
            }
            .padding(.horizontal, 34).padding(.top, 8)
        }
        .task { await model.refresh() }
    }

    private var summary: String? {
        model.loaded ? String(localized: "\(model.switchedOn) of \(model.items.count) switched on") : nil
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ scope: LaunchItem.Scope, note: LocalizedStringKey? = nil) -> some View {
        let rows = model.items(in: scope)
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.fg2)
                if let note { Text(note).font(.system(size: 12)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true) }
                ForEach(rows) { item in
                    StartupRow(item: item, busy: model.busy.contains(item.launch.label), tint: module.palette.glow) { on in
                        Task { await model.setOn(on, item, app) }
                    }
                }
            }
        }
    }

    static func openLoginItems() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct StartupRow: View {
    let item: StartupItem
    let busy: Bool
    let tint: Color
    let setOn: (Bool) -> Void

    var body: some View {
        HStack(spacing: 14) {
            control.frame(width: 48, alignment: .center)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(verbatim: item.launch.label).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    if item.running {
                        Text("Running").font(.system(size: 10, weight: .semibold)).padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Palette.good.opacity(0.2))).foregroundStyle(Palette.good)
                    }
                    if item.state == .off, item.control != .switchable {
                        Text("Off").font(.system(size: 10, weight: .semibold)).padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Palette.muted.opacity(0.2))).foregroundStyle(Palette.muted)
                    }
                    if !reasons.isEmpty {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.warn).font(.system(size: 12))
                            .help(reasons.joined(separator: "\n"))
                            .accessibilityLabel(Text(verbatim: reasons.joined(separator: " ")))
                    }
                }
                Text(verbatim: command)
                    .font(.system(size: 12)).foregroundStyle(Palette.fg2).lineLimit(1).truncationMode(.middle)
                if let note { Text(note).font(.system(size: 11)).foregroundStyle(Palette.muted) }
            }
            Spacer(minLength: 8)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.launch.plistPath)])
            } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.plain).help(Text("Show in Finder")).accessibilityLabel(Text("Show in Finder"))
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VolumeFill(radius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .volumeCard(radius: 16, tint: tint)
    }

    @ViewBuilder
    private var control: some View {
        if busy {
            Spinner()
        } else if item.control == .switchable, item.state != .unknown {
            Toggle("", isOn: Binding(get: { item.state == .on }, set: setOn))
                .toggleStyle(.switch).labelsHidden()
                .accessibilityLabel(Text(verbatim: item.launch.label))
        } else {
            Image(systemName: "lock").foregroundStyle(Palette.muted)
                .accessibilityLabel(Text(note ?? ""))
        }
    }

    /// What starts. Without a `Program` key the program is `ProgramArguments[0]`, so `commandLine` would name it twice.
    private var command: String {
        let launch = item.launch
        let text = launch.program != nil && launch.arguments.first == launch.program
            ? launch.arguments.joined(separator: " ") : launch.commandLine
        return text.isEmpty ? launch.plistPath : text
    }

    private var reasons: [String] { LaunchAudit.reasons(for: item.launch).map(\.text) }

    private var note: String? {
        switch item.control {
        case .system: String(localized: "Part of macOS. Nora leaves it alone.")
        case .needsAdmin: String(localized: "Needs administrator rights, so Nora does not change it.")
        case .noLabel: String(localized: "The file has no usable label, so launchctl cannot address it.")
        case .switchable: item.state == .unknown ? String(localized: "Could not read its state.") : nil
        }
    }
}
