import Foundation
import Testing
import TestSupport
@testable import RunirCompanion

@Suite(.limited) struct SectionModelTests {
    @Test func orderAndIdentifiersAreStable() {
        #expect(AppSection.allCases.map(\.id) == [
            "recollection", "insights", "timeline", "connections", "capture", "settings"
        ])
        #expect(AppSection.allCases.map(\.title) == [
            "Recollection", "Insights", "Timeline", "Connections", "Capture", "Settings"
        ])
    }

    @Test func groupsCoverEverySectionOnceInOrder() {
        #expect(AppSection.groups.flatMap { $0 } == AppSection.allCases)
        #expect(AppSection.groups.map(\.count) == [3, 3])
    }

    @Test func shortcutDigitsAreOneToSix() {
        #expect(AppSection.allCases.map(\.shortcutDigit) == [1, 2, 3, 4, 5, 6])
    }
}

@Suite(.limited) struct ThemeTests {
    @Test func everyDesignStrandColourHasAToken() {
        // Lane colours from the v3 design: four projects, Other, Unattributed.
        #expect(Theme.Hex.strands == [0x45ecce, 0x7b9aff, 0xf580bb, 0xffc08a, 0xb5a7dc, 0x9baebf])
        #expect(Theme.Strand.allCases.count == Theme.Hex.strands.count)
        #expect(Set(Theme.Hex.strands).count == Theme.Hex.strands.count)
    }

    @Test func accentsMatchTheDesign() {
        #expect(Theme.Hex.accent == 0x6ea8fe, "the logo's blue, sampled from the icon source")
        #expect(Theme.Hex.runeLight == 0xe8eef6, "the logo's off-white")
        #expect(Theme.Hex.peach == 0xffc397)
    }

    /// WCAG relative luminance and contrast ratio for 0xRRGGBB values.
    private static func luminance(_ hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let value = Double((hex >> shift) & 0xff) / 255
            return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    @Test func accentIsReadableOnEveryBackgroundItSitsOn() {
        let backgrounds: [(String, UInt32)] = [
            ("canvas", Theme.Hex.canvas), ("sidebar", Theme.Hex.sidebar), ("surface", Theme.Hex.surface),
            ("control", Theme.Hex.control), ("selection", Theme.Hex.selection),
        ]
        for (name, background) in backgrounds {
            #expect(Self.contrast(Theme.Hex.accent, background) >= 4.5, "accent on \(name)")
        }
        // Primary buttons: canvas-coloured text on an accent fill.
        #expect(Self.contrast(Theme.Hex.canvas, Theme.Hex.accent) >= 4.5)
    }

    @Test func coralIsTheDesignsDangerColourAndReadable() {
        #expect(Theme.Hex.coral == 0xffaaa2)
        for background in [Theme.Hex.canvas, Theme.Hex.surface, Theme.Hex.control, Theme.Hex.sidebar] {
            #expect(Self.contrast(Theme.Hex.coral, background) >= 4.5)
        }
    }

    @Test func theSelectionTintIsTheAccentOverTheSidebar() {
        func mixed(_ shift: UInt32) -> UInt32 {
            let accent = Double((Theme.Hex.accent >> shift) & 0xff), base = Double((Theme.Hex.sidebar >> shift) & 0xff)
            return UInt32((accent * 0.14 + base * 0.86).rounded())
        }
        #expect(Theme.Hex.selection == mixed(16) << 16 | mixed(8) << 8 | mixed(0))
    }

    @Test func mintSurvivesOnlyAsAStrandColour() {
        #expect(Theme.Hex.strands.first == 0x45ecce)
        #expect(!Theme.Hex.strands.dropFirst().contains(0x45ecce))
    }
}

@Suite(.limited) struct KeyboardUseTests {
    @MainActor @Test func noKeyIsUsedAtLaunchAndAKeyPressIsRemembered() {
        let keyboard = KeyboardUse()
        #expect(!keyboard.used, "no focus ring at launch")
        keyboard.noteKeyDown()
        #expect(keyboard.used)
    }
}

@Suite(.limited) struct RuneMarkTests {
    @Test func everyPointLiesInsideTheLogoBox() {
        let box = CGRect(origin: RuneGeometry.origin, size: RuneGeometry.size)
        let points = RuneGeometry.body.flatMap { $0 } + RuneGeometry.leg
        #expect(points.allSatisfy { (box.minX...box.maxX).contains($0.x) && (box.minY...box.maxY).contains($0.y) })
        // The box is tight: each side is touched by some point.
        #expect(points.map(\.x).min() == box.minX && points.map(\.x).max() == box.maxX)
        #expect(points.map(\.y).min() == box.minY && points.map(\.y).max() == box.maxY)
    }

    @Test func theShapesFillTheirFrameAtTopBarSizes() {
        for height in [20.0, 24.0, 28.0] {
            let width = height * RuneGeometry.size.width / RuneGeometry.size.height
            let frame = CGRect(x: 0, y: 0, width: width, height: height)
            let all = RuneBody().path(in: frame).boundingRect.union(RuneLeg().path(in: frame).boundingRect)
            #expect(abs(all.width - width) < 0.01 && abs(all.height - height) < 0.01, "height \(height)")
            #expect(frame.insetBy(dx: -0.01, dy: -0.01).contains(all))
        }
    }

    @Test func theCounterIsOpenAndTheLegIsSeparate() {
        let frame = CGRect(x: 0, y: 0, width: 392, height: 767)
        let body = RuneBody().path(in: frame)
        // Frame coordinates are the logo's minus its origin (328, 128).
        let counter = CGPoint(x: 450 - 328, y: 407 - 128)
        let stem = CGPoint(x: 360 - 328, y: 500 - 128)
        let leg = CGPoint(x: 540 - 328, y: 720 - 128)
        #expect(!body.contains(counter, eoFill: true), "the counter shows the background")
        #expect(body.contains(stem, eoFill: true))
        #expect(!body.contains(leg, eoFill: true))
        #expect(RuneLeg().path(in: frame).contains(leg))
    }
}

@Suite(.limited) struct SourceHygieneTests {
    /// apps/mac, found from this file so the test works from any cwd.
    private static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func files(in directory: String, extensions: Set<String>) -> [URL] {
        let root = packageRoot.appendingPathComponent(directory)
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        return (walker?.allObjects as? [URL] ?? []).filter { extensions.contains($0.pathExtension) }
    }

    @Test func noMinniInTheTargetOrItsResources() throws {
        let files = Self.files(in: "Sources/RunirCompanion", extensions: ["swift"])
            + [Self.packageRoot.appendingPathComponent("Resources/Companion-Info.plist")]
        #expect(files.count > 5)  // guards against scanning an empty or wrong directory
        for file in files {
            // The capture agent's module, its types and its database file name still carry the
            // old name in code (`import MinniCore`, `MinniConfig`, "minni.sqlite", the agent's folder name). The name must
            // never reach the interface, so only those code forms are set aside before looking.
            let text = try String(contentsOf: file, encoding: .utf8)
                .replacingOccurrences(of: #"\bMinni[A-Z][A-Za-z]*"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "\"minni.sqlite\"", with: "")
                .replacingOccurrences(of: "\"Library/Application Support/Minni\"", with: "")
                .replacingOccurrences(of: "static let agentID = \"com.styrir.minni\"", with: "")
            #expect(!text.localizedCaseInsensitiveContains("minni"), "\(file.lastPathComponent) mentions the capture agent's old name")
        }
    }

    @Test func theIconSourceIsTheOneCommittedLogoAndThePlistUsesIt() throws {
        let png = try Data(contentsOf: Self.packageRoot.appendingPathComponent("Resources/AppIcon/logo-1024.png"))
        #expect(Array(png.prefix(8)) == [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], "a PNG file")
        func bigEndian(_ range: Range<Int>) -> Int { png[range].reduce(0) { $0 << 8 | Int($1) } }
        #expect(bigEndian(16..<20) == 1024 && bigEndian(20..<24) == 1024, "the logo is 1024 x 1024")
        #expect(png.count < 100_000, "keep the repository small")
        let info = try String(contentsOf: Self.packageRoot.appendingPathComponent("Resources/Companion-Info.plist"), encoding: .utf8)
        #expect(info.contains("<key>CFBundleIconFile</key><string>AppIcon</string>"))
        let script = try String(contentsOf: Self.packageRoot.appendingPathComponent("scripts/build-companion.sh"), encoding: .utf8)
        #expect(script.contains("make-icns.swift") && script.contains("Resources/AppIcon.icns"))
    }

    @Test func expiredReadersUseCoralAndNothingElseUsesItForOk() throws {
        let list = try String(contentsOf: Self.packageRoot.appendingPathComponent("Sources/RunirCompanion/Sections/Connections/ReadersList.swift"), encoding: .utf8)
        let expired = try #require(list.range(of: "case .expired:"))
        #expect(list[expired.upperBound...].contains("Theme.coral"))
        #expect(!list.contains("Theme.coral).") || list.contains("Expired"))
    }

    @Test func theSidebarRingWaitsForTheKeyboard() throws {
        let sidebar = try String(contentsOf: Self.packageRoot.appendingPathComponent("Sources/RunirCompanion/Sidebar.swift"), encoding: .utf8)
        #expect(sidebar.contains("focused == section && keyboard.used"))
    }

    @Test func colourLiteralsLiveOnlyInTheTheme() throws {
        let files = Self.files(in: "Sources/RunirCompanion", extensions: ["swift"])
            .filter { $0.lastPathComponent != "Theme.swift" }
        #expect(files.count > 5)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("Color(hex:") && !text.contains("Color(red") && !text.contains("0x"),
                    "\(file.lastPathComponent) has a colour literal outside Theme.swift")
            #expect(!text.contains(".white") && !text.contains(".black") && !text.contains(".gray"),
                    "\(file.lastPathComponent) uses a system colour instead of a Theme token")
        }
    }
}
