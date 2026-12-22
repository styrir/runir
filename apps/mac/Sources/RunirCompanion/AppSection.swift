import Foundation

/// The six top-level sections, in sidebar order. Raw values are the stable
/// identifiers; do not rename them once other code persists or links to them.
enum AppSection: String, CaseIterable, Identifiable, Hashable {
    case recollection
    case insights
    case timeline
    case connections
    case capture
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recollection: "Recollection"
        case .insights: "Insights"
        case .timeline: "Timeline"
        case .connections: "Connections"
        case .capture: "Capture"
        case .settings: "Settings"
        }
    }

    /// SF Symbol standing in for the design's line icons.
    var symbol: String {
        switch self {
        case .recollection: "magnifyingglass"
        case .insights: "lightbulb"
        case .timeline: "waveform.path.ecg"
        case .connections: "link"
        case .capture: "viewfinder"
        case .settings: "slider.horizontal.3"
        }
    }

    /// Position in the sidebar, 1-based; also the ⌘ digit that selects it.
    var shortcutDigit: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }

    /// The design separates the sidebar into two groups with a gap between.
    static let groups: [[AppSection]] = [
        [.recollection, .insights, .timeline],
        [.connections, .capture, .settings]
    ]
}
