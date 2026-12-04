import Foundation

public enum MoleScreenError: Error, Equatable {
    /// sudo asked for a password on the terminal; drivers never answer it.
    case privilegePrompt
    /// Mole printed escape sequences the screen model does not know: its UI changed.
    case unknownTerminalSequences([String])
}

extension PTYSession {
    /// `waitUntil` for Mole's screens: stops on a password prompt (sending Ctrl-C)
    /// and on terminal drift, so a driver never acts on a screen it cannot read.
    @discardableResult
    func awaitMoleScreen(timeout: TimeInterval, _ what: String, _ predicate: ([String]) -> Bool) throws -> [String] {
        var sawPrompt = false
        let lines = try waitUntil(timeout: timeout, what) { lines in
            if lines.contains(where: { $0.contains("Password:") }) {
                sawPrompt = true
                return true
            }
            return predicate(lines)
        }
        if sawPrompt {
            send(.interrupt)
            throw MoleScreenError.privilegePrompt
        }
        let unknown = unknownSequences
        guard unknown.isEmpty else { throw MoleScreenError.unknownTerminalSequences(unknown) }
        return lines
    }
}

/// `Files to be removed:` lists as Mole prints them: an optional `◎ Group , total`
/// header per app, then `✓ entry , size` rows, ending at the `➤` prompt.
///
/// Strict on purpose: the list is accepted only when every non-empty line up to the `➤` prompt is
/// a header, an entry, a `System:` target or a `Review only:` note, and the prompt is on screen.
/// A wrapped long path, an unexpected line or a list that scrolled off the top makes it nil, and
/// the drivers then refuse to confirm.
/// Mole 1.64 groups selected personal paths under `Personal data to remove:`; those are entries.
/// Mole 1.64 групує вибрані особисті шляхи під `Personal data to remove:`; вони входять до списку видалення.
/// Mole 1.72 adds `System:` targets (removed with admin rights) and `Review only:` notes
/// (diagnostic reports Mole names but never removes); the notes must not become group headers.
/// Mole 1.72 додає цілі `System:` (видаляються з правами адміністратора) і примітки
/// `Review only:` (звіти діагностики, які Mole називає, але не видаляє); примітки не мають
/// ставати заголовками груп.
struct RemovalList: Equatable {
    var groups: [String] = []
    var entries: [String] = []
    var personalData: [String] = []
    /// Paths Mole prints under `Review only:`: shown, never removed, so never part of the plan.
    /// Шляхи під `Review only:`: показані, але не видаляються, тому не входять до плану.
    var reviewOnly: [String] = []

    init(groups: [String] = [], entries: [String] = []) {
        self.groups = groups
        self.entries = entries
    }

    init?(_ lines: [String], allowingPersonalData: Bool = false) {
        guard let start = lines.firstIndex(of: "Files to be removed:"),
              lines.lastIndex(of: "Files to be removed:") == start else { return nil }
        let rest = lines[(start + 1)...].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // The prompt is the one "➤" line and the last thing on screen. A file name that draws its
        // own "➤" (a carriage return inside it) cannot end the list early and hide what follows.
        guard let prompt = rest.last, prompt.hasPrefix("➤"), rest.filter({ $0.hasPrefix("➤") }).count == 1 else { return nil }
        var inPersonalData = false
        var sawDataControl = false
        // Mole 1.74 and newer put the key hint on the first personal-data heading ("Personal data kept,
        // press D to choose:") instead of a line of its own, so paths still follow it.
        // Mole 1.74 і новіші ставлять підказку клавіші на перший заголовок особистих даних, тож шляхи
        // йдуть і після неї.
        var sawDataHint = false
        var inSelectedData = false
        var sawSelectedData = false
        var selectedDataCount = 0
        for line in rest.dropLast() {
            if allowingPersonalData && Self.removeHeadings.contains(line) && !sawSelectedData && !inPersonalData && !sawDataControl
                && !(line == Self.removeHintHeading && sawDataHint) {
                inSelectedData = true
                sawSelectedData = true
                sawDataHint = sawDataHint || line == Self.removeHintHeading
            } else if allowingPersonalData && Self.keptHeadings.contains(line) && !inPersonalData && !sawDataControl
                && !(line == Self.keptHintHeading && sawDataHint) {
                inPersonalData = true
                inSelectedData = false
                sawDataHint = sawDataHint || line == Self.keptHintHeading
            } else if allowingPersonalData && line == "D choose personal data" && !sawDataControl && !sawDataHint {
                sawDataControl = true
            } else if sawDataControl {
                return nil
            } else if inPersonalData {
                guard line.hasPrefix("⊙ ") else { return nil }
                let path = String(line.dropFirst(2))
                guard path.hasPrefix("/") || path.hasPrefix("~/") else { return nil }
                personalData.append(path)
            } else if line.hasPrefix(Self.reviewOnlyPrefix) {
                // Mole names these but never removes them, so they stay out of the plan.
                let path = Self.stripSize(line.dropFirst(Self.reviewOnlyPrefix.count))
                guard path.hasPrefix("/") || path.hasPrefix("~/") else { return nil }
                reviewOnly.append(path)
            } else if line.hasPrefix(Self.systemPrefix) {
                // Mole removes system-level leftovers with admin rights; they are real entries.
                let path = Self.stripSize(line.dropFirst(Self.systemPrefix.count))
                guard path.hasPrefix("/") || path.hasPrefix("~/") else { return nil }
                entries.append(path)
            } else if line.hasPrefix("◎ ") {
                guard !sawSelectedData else { return nil }
                groups.append(Self.stripSize(line.dropFirst(2)))
            } else if line.hasPrefix("✓ ") {
                entries.append(Self.stripSize(line.dropFirst(2)))
                if inSelectedData { selectedDataCount += 1 }
            } else {
                return nil
            }
        }
        guard !inPersonalData || (!personalData.isEmpty && (sawDataControl || sawDataHint)),
              !sawSelectedData || (selectedDataCount > 0 && (sawDataControl || sawDataHint)),
              Set(personalData).count == personalData.count,
              Set(entries).isDisjoint(with: personalData) else { return nil }
    }

    /// Mole 1.72 prefixes these rows with its warning icon (`◎` in 1.72).
    /// Mole 1.72 позначає ці рядки іконкою попередження (`◎` у 1.72).
    static let removeHintHeading = "Personal data to remove, press D to choose:"
    static let keptHintHeading = "Personal data kept, press D to choose:"
    static let removeHeadings: Set = ["Personal data to remove:", removeHintHeading]
    static let keptHeadings: Set = ["Personal data kept:", keptHintHeading]

    static let reviewOnlyPrefix = "◎ Review only: "
    static let systemPrefix = "◎ System: "

    /// Mole prints a size after a path or app name: ` , 8KB` up to 1.72, ` · 8KB` from 1.74 (and nothing
    /// for a size of 0). Only a tail that reads as a size is cut, so a name that merely contains a comma
    /// or a dot stays whole.
    /// Mole друкує розмір після шляху чи назви: ` , 8KB` до 1.72, ` · 8KB` з 1.74 (а для нуля нічого).
    /// Відрізається лише хвіст, схожий на розмір, тож назва з комою чи крапкою лишається цілою.
    private static func stripSize(_ text: Substring) -> String {
        let cut = [" · ", " , ", ", "].compactMap { text.range(of: $0, options: .backwards) }
            .max { $0.lowerBound < $1.lowerBound }
        guard let cut, MoleSize.parse(text[cut.upperBound...].trimmingCharacters(in: .whitespaces)) != nil else {
            return String(text)
        }
        return text[..<cut.lowerBound].trimmingCharacters(in: .whitespaces)
    }
}
