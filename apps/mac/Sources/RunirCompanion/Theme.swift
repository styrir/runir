import SwiftUI

/// Every colour, type style, spacing step and corner radius the app uses.
/// Views read from here and never write colour literals of their own.
/// Values come from the v3 companion design (dark only; there is no light theme).
enum Theme {
    // MARK: Colour

    /// Raw 0xRRGGBB values, kept separate so tests can check them.
    enum Hex {
        static let canvas: UInt32 = 0x090a0d
        static let sidebar: UInt32 = 0x0c0d10
        static let surface: UInt32 = 0x111317
        static let control: UInt32 = 0x17191e
        static let controlBorder: UInt32 = 0x34363f
        /// The accent at 14% over the sidebar, behind the selected row.
        static let selection: UInt32 = 0x1a2331
        static let line: UInt32 = 0x2a2c32
        static let ink: UInt32 = 0xf6f3ed
        static let navText: UInt32 = 0xc0c4cc
        static let dim: UInt32 = 0xacb1bd
        /// The logo's blue, sampled from the app icon source: 8.2:1 on the canvas.
        static let accent: UInt32 = 0x6ea8fe
        /// The logo's off-white, used for the rune beside the wordmark.
        static let runeLight: UInt32 = 0xe8eef6
        static let peach: UInt32 = 0xffc397
        /// The design's danger colour: an expired reader, access stopped. 10.9:1 on the canvas.
        static let coral: UInt32 = 0xffaaa2

        /// Per-project strand palette, in lane order. The design gives four
        /// project lanes, then Other, then Unattributed. The first, a mint, is
        /// the only place that colour remains.
        static let strands: [UInt32] = [0x45ecce, 0x7b9aff, 0xf580bb, 0xffc08a, 0xb5a7dc, 0x9baebf]
    }

    static let canvas = Color(hex: Hex.canvas)
    static let sidebar = Color(hex: Hex.sidebar)
    static let surface = Color(hex: Hex.surface)
    static let control = Color(hex: Hex.control)
    static let controlBorder = Color(hex: Hex.controlBorder)
    static let selection = Color(hex: Hex.selection)
    static let line = Color(hex: Hex.line)
    static let ink = Color(hex: Hex.ink)
    static let navText = Color(hex: Hex.navText)
    static let dim = Color(hex: Hex.dim)
    /// Selection, links, focus rings, status dots, primary buttons and the Allow state.
    static let accent = Color(hex: Hex.accent)
    static let runeLight = Color(hex: Hex.runeLight)
    /// Provenance and "needs a decision" accent.
    static let peach = Color(hex: Hex.peach)
    /// Expired, stopped, refused.
    static let coral = Color(hex: Hex.coral)

    /// Strand colours by lane: project 1–4, Other, Unattributed.
    enum Strand: Int, CaseIterable {
        case project1, project2, project3, project4, other, unattributed

        var color: Color { Color(hex: Hex.strands[rawValue]) }

        static func project(_ slot: Int) -> Color {
            let palette: [Strand] = [.project1, .project2, .project3, .project4]
            if slot < palette.count { return palette[slot].color }
            // Extend the palette by golden-angle steps instead of cycling
            // back to the first four projects. Keep both neutral slots free.
            let turn = (5.0.squareRoot() - 1) / 2
            let hue = (0.21 + Double(slot - palette.count) * turn).truncatingRemainder(dividingBy: 1)
            return Color(hue: hue, saturation: 0.56, brightness: 0.98)
        }
    }

    // MARK: Type

    /// Georgia, as in the design's wordmark and headings.
    static func serif(_ size: CGFloat) -> Font { .custom("Georgia", fixedSize: size) }

    static let wordmark = serif(24)
    static let pageTitle = serif(35)
    static let heading = serif(25)
    static let subheading = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 14)
    static let nav = Font.system(size: 14)
    static let small = Font.system(size: 13)
    static let caption = Font.system(size: 12)
    static let mono = Font.system(size: 12, design: .monospaced)

    /// Tight tracking the design applies to the page title (-0.035em at 35pt).
    static let pageTitleTracking: CGFloat = -1.2

    // MARK: Spacing and shape

    enum Space {
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 8
        static let sm: CGFloat = 12
        static let md: CGFloat = 16
        static let lg: CGFloat = 24
        static let xl: CGFloat = 34
        static let page: CGFloat = 44
    }

    enum Radius {
        static let control: CGFloat = 7
        static let nav: CGFloat = 7
        static let panel: CGFloat = 10
        static let dialog: CGFloat = 14
    }

    enum Metric {
        static let topBarHeight: CGFloat = 65
        static let sidebarWidth: CGFloat = 214
        static let pageMaxWidth: CGFloat = 1260
        static let minWindowWidth: CGFloat = 900
        static let minWindowHeight: CGFloat = 620
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xff) / 255,
            green: Double((hex >> 8) & 0xff) / 255,
            blue: Double(hex & 0xff) / 255
        )
    }
}
