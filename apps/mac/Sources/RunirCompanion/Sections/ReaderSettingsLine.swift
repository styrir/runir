import MinniCore
import SwiftUI

/// The line about background reading that Settings shows: what the capture agent last checked. The agent owns the
/// switch; this only reads what it kept.
@MainActor @Observable final class ReaderSettingsLineModel {
    static let nothingKept = "Not turned on. Use the capture agent’s menu to turn it on."

    private(set) var text = "Checking…"
    private(set) var checkedAt: Date?
    private let read: @Sendable () -> ReaderSwitchRecord?

    init(read: @escaping @Sendable () -> ReaderSwitchRecord?) { self.read = read }

    /// The agent's own preferences in a real run; nothing in a test run, which has no agent.
    static func forLaunch(testRun: Bool, agent: @escaping @Sendable () -> ReaderSwitchRecord? = {
        UserDefaults(suiteName: ReaderSwitchRecord.agentDomain).flatMap(ReaderSwitchRecord.load(from:))
    }) -> ReaderSettingsLineModel {
        ReaderSettingsLineModel { testRun ? nil : agent() }
    }

    func load() async {
        let kept = await offMain { [read] in read() }
        text = kept?.line ?? Self.nothingKept
        checkedAt = kept?.checkedAt
    }
}

/// The line under the heading in Settings, with when the agent last checked.
struct ReaderSettingsLine: View {
    @Environment(\.testRun) private var testRun
    @State private var model: ReaderSettingsLineModel?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            SectionHeading("Reading in the background")
            Text("Whether session history keeps being read while this window is closed. The switch is in the capture agent’s menu.")
                .font(Theme.small).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            if let model {
                Text(model.text).font(Theme.small).fixedSize(horizontal: false, vertical: true)
                if let checkedAt = model.checkedAt {
                    Text("Last checked \(checkedAt, format: .relative(presentation: .named))")
                        .font(Theme.small).foregroundStyle(Theme.dim)
                }
            }
        }
        .task {
            let made = ReaderSettingsLineModel.forLaunch(testRun: testRun != nil)
            model = made
            await made.load()
        }
    }
}
