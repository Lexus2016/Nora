import XCTest
@testable import MoleKit

/// What Mole 1.74 and 1.75 changed in the text Nora reads. Each case here broke or hid something on 1.75.0:
/// the uninstall plan prints sizes after " · " (not " , "), leaves out a size of 0 and puts the "press D"
/// hint on the personal-data heading; `mo clean --dry-run` ends with the families it skipped; `mo optimize`
/// prints its memory warning above the "Performance diagnosis" header.
/// Що Mole 1.74 і 1.75 змінили в тексті, який читає Nora. Кожен випадок тут ламав або ховав щось на 1.75.0.
final class Mole175FormatTests: XCTestCase {
    // MARK: - mo uninstall: the plan screen

    func testPlanWithDotSeparatedSizesAndHintOnTheHeading() throws {
        // Recorded from `mo uninstall --permanent NoraFixtureQ7` (1.75.0, sandbox home).
        let plan = try XCTUnwrap(RemovalList([
            "Files to be removed:",
            "◎ NoraFixtureQ7 · 315KB",
            "  ✓ ~/Applications/NoraFixtureQ7.app · 8KB",
            "  ✓ ~/Library/Caches/com.nora.fixture.q7 · 102KB",
            "",
            "Personal data to remove, press D to choose:",
            "  ✓ ~/Library/Application Support/com.nora.fixture.q7 · 201KB",
            "  ✓ ~/Library/Preferences/com.nora.fixture.q7.plist · 4KB",
            "",
            "➤ Remove 1 app, 315KB, including personal data  Enter confirm, ESC cancel:",
        ], allowingPersonalData: true))
        XCTAssertEqual(plan.groups, ["NoraFixtureQ7"])
        XCTAssertEqual(plan.entries, [
            "~/Applications/NoraFixtureQ7.app", "~/Library/Caches/com.nora.fixture.q7",
            "~/Library/Application Support/com.nora.fixture.q7", "~/Library/Preferences/com.nora.fixture.q7.plist",
        ])
        XCTAssertTrue(plan.personalData.isEmpty)
    }

    func testKeptPersonalDataWithTheHintOnItsHeading() throws {
        let plan = try XCTUnwrap(RemovalList([
            "Files to be removed:",
            "◎ Fixture · 1MB",
            "  ✓ /synthetic/Fixture.app · 1MB",
            "",
            "Personal data kept, press D to choose:",
            "  ⊙ ~/Library/Application Support/com.example.fixture",
            "➤ Remove 1 app, 1MB  Enter confirm, ESC cancel:",
        ], allowingPersonalData: true))
        XCTAssertEqual(plan.groups, ["Fixture"])
        XCTAssertEqual(plan.entries, ["/synthetic/Fixture.app"])
        XCTAssertEqual(plan.personalData, ["~/Library/Application Support/com.example.fixture"])
    }

    func testRemovedAndKeptDataWhenOnlyTheFirstHeadingCarriesTheHint() throws {
        let plan = try XCTUnwrap(RemovalList([
            "Files to be removed:",
            "◎ Fixture [Brew] · 2MB",
            "  ✓ /synthetic/Fixture.app",
            "Personal data to remove, press D to choose:",
            "  ✓ ~/Library/Preferences/com.example.fixture.plist · 4KB",
            "Personal data kept:",
            "  ⊙ ~/Library/Application Support/com.example.fixture",
            "➤ Remove 1 app, 2MB, including personal data  Enter confirm, ESC cancel:",
        ], allowingPersonalData: true))
        XCTAssertEqual(plan.groups, ["Fixture [Brew]"])
        XCTAssertEqual(plan.entries, ["/synthetic/Fixture.app", "~/Library/Preferences/com.example.fixture.plist"])
        XCTAssertEqual(plan.personalData, ["~/Library/Application Support/com.example.fixture"])
    }

    func testTheHintMustAppearOnceAndWithPaths() {
        let both = [
            "Files to be removed:", "◎ Fixture · 1MB", "  ✓ /synthetic/Fixture.app",
            "Personal data to remove, press D to choose:", "  ✓ ~/Library/Preferences/a.plist · 4KB",
            "Personal data kept, press D to choose:", "  ⊙ ~/Library/Application Support/a",
            "➤ Remove 1 app, 1MB  Enter confirm, ESC cancel:",
        ]
        XCTAssertNil(RemovalList(both, allowingPersonalData: true), "the hint sits on the first personal-data heading only")
        let empty = [
            "Files to be removed:", "◎ Fixture · 1MB", "  ✓ /synthetic/Fixture.app",
            "Personal data kept, press D to choose:",
            "➤ Remove 1 app, 1MB  Enter confirm, ESC cancel:",
        ]
        XCTAssertNil(RemovalList(empty, allowingPersonalData: true), "a personal-data heading with no paths is not a plan")
        let notAllowed = [
            "Files to be removed:", "◎ Fixture · 1MB", "  ✓ /synthetic/Fixture.app",
            "Personal data kept, press D to choose:", "  ⊙ ~/Library/Application Support/a",
            "➤ Remove 1 app, 1MB  Enter confirm, ESC cancel:",
        ]
        XCTAssertNil(RemovalList(notAllowed), "a caller that did not ask for personal data does not accept it")
    }

    func testOnlyATailThatReadsAsASizeIsCutOffAPath() throws {
        let plan = try XCTUnwrap(RemovalList([
            "Files to be removed:",
            "◎ Fixture",
            "  ✓ ~/Library/Caches/Fixture, Inc · Cache",
            "  ✓ ~/Library/Logs/Fixture , 12KB",
            "  ✓ ~/Library/Logs/Fixture2 · 1.5GB",
            "➤ Remove 1 app  Enter confirm, ESC cancel:",
        ]))
        XCTAssertEqual(plan.entries, ["~/Library/Caches/Fixture, Inc · Cache", "~/Library/Logs/Fixture", "~/Library/Logs/Fixture2"])
    }

    // MARK: - mo clean --dry-run: what the preview skipped

    func testPreviewNamesTheFamiliesItSkipped() throws {
        let list = """
        # Mole Cleanup Preview - 2026-12-04 13:18:36

        === User essentials ===
        /Users/u/Library/Caches/ExampleCache  # 52.6MB
        """
        let stdout = """
        ➤ User essentials
          → User app cache · 22 items, 738.8MB dry
        ======================================================================
        Dry run complete - no changes made
        Potential space: 4.30GB · 1288 items
        Detailed file list: /Users/u/.config/mole/clean-list.txt
        Skipped in this preview · Xcode, Clang, Codex, Simulator
        ======================================================================
        """
        let now = Date()
        let preview = try XCTUnwrap(CleanPreview.validated(stdout: stdout, list: list, listModified: now, since: now.addingTimeInterval(-60)),
                                    "the new line must not make the preview invalid")
        XCTAssertEqual(preview.skippedFamilies, ["Xcode", "Clang", "Codex", "Simulator"])
        XCTAssertEqual(preview.reportedItemCount, 1288)
        XCTAssertEqual(preview.potentialSize, 4_300_000_000)
        let older = stdout.split(separator: "\n").filter { !$0.hasPrefix("Skipped in this preview") }.joined(separator: "\n")
        let without = try XCTUnwrap(CleanPreview.validated(stdout: older, list: list, listModified: now, since: now.addingTimeInterval(-60)))
        XCTAssertEqual(without.skippedFamilies, [])
    }

    // MARK: - mo optimize: the memory warning above the diagnosis

    func testMemoryWarningPrintedAboveTheDiagnosisHeaderIsKept() {
        let report = OptimizeReport.parse("""

        Optimize
        ○ DRY RUN MODE, No files will be modified

        ⚙ System  25/64 GB RAM | 1793/1858 GB Disk | Uptime 4d
        ◎ Memory is tight · claude ×3 1.2GB · Docker 800MB

        Performance diagnosis
          ◎ Likely bottleneck: Spotlight indexing · ~188.4% CPU
          ⊙ Metadata indexing or import work is consuming CPU.

        ➤ Finder Cache Refresh
          ○ QuickLook thumbnails refreshed
        """)
        XCTAssertEqual(report.diagnosis, [
            "◎ Memory is tight · claude ×3 1.2GB · Docker 800MB",
            "◎ Likely bottleneck: Spotlight indexing · ~188.4% CPU",
            "⊙ Metadata indexing or import work is consuming CPU.",
        ])
        XCTAssertEqual(report.tasks.map(\.title), ["Finder Cache Refresh"])
    }

    func testMemoryWarningIsNotInventedWhereMoleSaysNothing() {
        let report = OptimizeReport.parse("""
        ⚙ System  25/64 GB RAM | 1793/1858 GB Disk | Uptime 4d

        Performance diagnosis
          ✓ No sustained high-CPU bottleneck detected
        """)
        XCTAssertEqual(report.diagnosis, ["✓ No sustained high-CPU bottleneck detected"])
    }
}
