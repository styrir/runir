import Foundation
import RunirSources
import Testing
import TestSupport
@testable import RunirCompanion

/// The owner's choice in Settings, as the background reader finds it. The store's folder is an invented one.
@Suite(.limited) @MainActor struct BackgroundChecksSettingTests {
    private let folder = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("runir-\(UUID().uuidString)"))

    @Test func theReaderFindsWhatTheOwnerChoseAndTheChoiceCanBeTakenBack() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = ProjectChecksModel(directory: folder)
        await model.load()
        #expect(model.isAllowed == false)

        await model.allow(true)
        #expect(model.isAllowed == true)
        #expect(BackgroundChecks.areAllowed(in: folder))
        let next = ProjectChecksModel(directory: folder)
        await next.load()
        #expect(next.isAllowed == true)

        await model.allow(false)
        #expect(model.isAllowed == false)
        #expect(!BackgroundChecks.areAllowed(in: folder))
    }

    @Test func aChoiceThatCannotBeSavedIsNotShownAsMade() async {
        let model = ProjectChecksModel(directory: folder)
        await model.allow(true)
        #expect(model.isAllowed == false)
        #expect(model.problem != nil)
    }
}
