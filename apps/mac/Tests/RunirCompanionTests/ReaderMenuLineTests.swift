import Foundation
import MinniCore
import os
import Testing
import TestSupport
@testable import RunirCompanion

/// Settings shows the line the capture agent kept about background reading. Only the agent's own preferences are read,
/// off the main thread, and never in a test run.
@Suite(.limited) struct ReaderMenuLineTests {
    private let kept = ReaderSwitchRecord(line: "On · verified: the reader started at login answers",
                                          checkedAt: Date(timeIntervalSince1970: 1_700_000_000))

    @Test @MainActor func showsWhatTheAgentKeptReadingOffTheMainThread() async {
        let defaults = MemoryDefaults()
        kept.store(in: defaults)
        let onMain = OSAllocatedUnfairLock(initialState: false)
        let model = ReaderSettingsLineModel { onMain.withLock { $0 = Thread.isMainThread }; return ReaderSwitchRecord.load(from: defaults) }
        await model.load()
        #expect(model.text == kept.line)
        #expect(onMain.withLock { $0 } == false)
    }

    @Test @MainActor func saysWhenNothingWasKeptYet() async {
        let model = ReaderSettingsLineModel { ReaderSwitchRecord.load(from: MemoryDefaults()) }
        await model.load()
        #expect(model.text == "Not turned on. Use the capture agent’s menu to turn it on.")
    }

    @Test @MainActor func aTestRunReadsNothingOfTheAgent() async {
        let asked = OSAllocatedUnfairLock(initialState: false)
        let model = ReaderSettingsLineModel.forLaunch(testRun: true) { asked.withLock { $0 = true }; return kept }
        await model.load()
        #expect(asked.withLock { $0 } == false)
        #expect(model.text == "Not turned on. Use the capture agent’s menu to turn it on.")
    }
}
