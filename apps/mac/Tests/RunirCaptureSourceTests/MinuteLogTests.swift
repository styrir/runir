import Foundation
import MinniCore
import RunirCaptureSource
import RunirSources
import Testing
import TestSupport

@Suite(.limited) struct MinuteLogTests {
    let sandbox: CaptureSandbox
    init() throws { sandbox = try CaptureSandbox() }
    private typealias Box = CaptureSandbox

    /// `<minute> <label>` for a moment, `<first>-<end> <label>` for a stretch.
    private func minutes() throws -> [String] {
        try sandbox.activity.records(matching: ActivityFilter(kinds: [.presence, .gap])).map {
            #expect(($0.kind == .presence) == ($0.detail == MinuteLabel.awake.rawValue))
            #expect($0.text.isEmpty)
            let (start, end) = ($0.startMs / 60_000, $0.endMs / 60_000)
            return (start == end ? "\(start)" : "\(start)-\(end)") + " \($0.detail ?? "")"
        }
    }

    // MARK: Labels

    @Test(arguments: [
        ([.insertedKeyframe, .clipboardUnchanged], .awake),
        ([.clipboardUnchanged], .awake),
        ([.unknownURL, .rateSkip], .awake),
        // Partly stopped: the rest got past the check.
        ([.stopped, .clipboardStopped, .clipboardUnchanged], .awake),
        // For the clipboard, a missing front app is found after the check for a locked Mac.
        ([.clipboardNoFrontApp], .awake),
        ([.stopped, .clipboardStopped], .stopped),
        ([.stopped, .clipboardStopped, .noFrontApp], .stopped),
        ([.stopped, .ocrConfirmStopped], .stopped),
        ([.excludedApp], .excluded),
        ([.privateWindow, .excludedDomain, .personalAreas, .clipboardStopped], .excluded),
        // A skipped look had already passed the app's gate.
        ([.excludedApp, .rateSkip], .awake),
        ([.excludedApp, .nearDuplicate], .awake),
        ([.axPermission, .clipboardAXUntrusted], .noPermission),
        ([.configUnavailable, .clipboardConfigUnavailable], .noSettings),
        ([.ocrConfirmConfigUnavailable], .noSettings),
        ([.axPermission, .clipboardConfigUnavailable], .noPermissionOrSettings),
        // For the screen it is found before that check, so it says nothing.
        ([.noFrontApp], .unknown),
        ([.ocrConfirmStopped], .unknown),
        ([.ocrCancelled], .unknown),
        ([.clipboardDenied], .unknown),
        ([.excludedApp, .axPermission], .unknown)
    ] as [([CaptureExitReason], MinuteLabel)])
    func aLineIsLabelledWithWhatItProves(_ outcomes: [CaptureExitReason], _ label: MinuteLabel) throws {
        try sandbox.log(Box.line(100, Dictionary(uniqueKeysWithValues: outcomes.map { ($0, 2) })))
        try sandbox.ingest()
        #expect(try minutes() == ["100 \(label.rawValue)"])
    }

    @Test func anOutcomeFromALaterVersionProvesNothing() throws {
        try sandbox.log(
            "t=100 captures=0 reason_invented_later=3", "t=101 captures=0 reason_invented_later=3 reason_stopped=2",
            "t=102 captures=0 reason_invented_later=3 reason_near_duplicate=2")
        try sandbox.ingest()
        #expect(try minutes() == ["100 Unknown", "101 Unknown", "102 Awake and unlocked"])
        #expect(!(try sandbox.cursors()).contains("invented_later"))
    }

    @Test func linesThatProveNothingAreCountedAndPassedOver() throws {
        try sandbox.log(
            Box.line(100, [:]), "snapshot_ms=12.0 snapshot_bytes=4096 snapshot_result=ok",
            "t=101 captures=3 ocr=0", "damaged", "t=oops captures=1", Box.line(102, [.stopped: 1]))
        let report = try sandbox.ingest()
        #expect(report.skipped == 3 && report.failed == 2 && report.inserted == 1)
    }

    // MARK: Time

    @Test func aLineClaimsOnlyTheMomentItCertainlyCovers() throws {
        try sandbox.log(Box.line(103, [.stopped: 1]), Box.line(105, [.stopped: 1]))
        try sandbox.ingest()
        // A single minute without a line is normal and is not filled in.
        #expect(try minutes() == ["103 Locked, asleep or paused", "105 Locked, asleep or paused"])
    }

    @Test func aStretchWithoutLinesHasNoCause() throws {
        try sandbox.log(Box.line(100, [.nearDuplicate: 1]))
        try sandbox.ingest()
        // Found although reading had stopped before it.
        try sandbox.log(Box.line(120, [.stopped: 1]))
        try sandbox.ingest()
        #expect(try minutes() == ["100 Awake and unlocked", "101-120 Log missing", "120 Locked, asleep or paused"])
        #expect(try sandbox.ingest() == IngestReport())
    }

    /// Lines from before outcomes were counted still show that the log was kept.
    @Test func oldLinesAreNotAStretchWithoutLines() throws {
        try sandbox.log("t=100 captures=1", "t=101 captures=1", "t=102 captures=1", Box.line(103, [.stopped: 1]), "t=110 captures=1")
        try sandbox.ingest()
        #expect(try minutes() == ["103 Locked, asleep or paused", "104-110 Log missing"])
    }

    /// In one read or across two, the result is the same.
    @Test(arguments: [false, true]) func twoLinesInOneMinuteAreTakenTogether(separately: Bool) throws {
        try sandbox.log(Box.line(105, [.stopped: 1]))
        if separately { try sandbox.ingest() }
        try sandbox.log(Box.line(105, [.insertedKeyframe: 1]), Box.line(105, [.stopped: 1]))
        try sandbox.ingest()
        #expect(try minutes() == ["105 Awake and unlocked"])
    }

    @Test(arguments: [false, true]) func aClockThatRanAheadLeavesNoFalseStretch(separately: Bool) throws {
        try sandbox.log(Box.line(105, [.nearDuplicate: 1]), Box.line(115, [.nearDuplicate: 1]))
        if separately {
            try sandbox.ingest()
            #expect(try minutes().contains("106-115 Log missing"))
        }
        // Set right again, it passes the same minutes and 115 a second time.
        try sandbox.log(Box.line(108, [.stopped: 1]), Box.line(109, [.stopped: 1]), Box.line(115, [.stopped: 1]))
        try sandbox.ingest()
        let found = try minutes()
        #expect(!found.contains("106-115 Log missing"))
        #expect(found.filter { $0.hasPrefix("115 ") }.count == 2)
        #expect(found.contains("108 Locked, asleep or paused") && found.contains("110-115 Log missing"))

        try sandbox.activity.resetCursors(of: "capture")
        try sandbox.ingest()
        #expect(try minutes() == found)
    }

    /// Each jump ahead left a stretch, and the clock went back behind both.
    @Test(arguments: [false, true]) func aClockThatJumpedAheadTwiceLeavesNoFalseStretch(separately: Bool) throws {
        try sandbox.log(Box.line(50, [.stopped: 1]), Box.line(60, [.stopped: 1]), Box.line(100, [.stopped: 1]))
        try sandbox.log(Box.line(110, [.stopped: 1]), Box.line(120, [.stopped: 1]))
        if separately { try sandbox.ingest() }
        try sandbox.log(Box.line(105, [.nearDuplicate: 1]))
        try sandbox.ingest()
        let missing = try sandbox.activity.records(matching: ActivityFilter(kinds: [.gap])).filter { $0.detail == "Log missing" }
        #expect(missing.map { $0.startMs / 60_000 } == [51, 61])
    }

    // MARK: Rotation

    @Test func rotatingTheLogLosesAndRepeatsNothing() throws {
        try sandbox.log(Box.line(100, [.stopped: 1]))
        try sandbox.ingest()
        try sandbox.log(Box.line(101, [.stopped: 1]))
        try rotate()
        try sandbox.log(Box.line(102, [.nearDuplicate: 1]))

        let report = try sandbox.ingest()
        #expect(report.inserted == 2 && report.unchanged == 1 && report.updated == 0)
        // Old lines dropped to save space are not the owner forgetting them.
        try FileManager.default.removeItem(at: sandbox.folder.appendingPathComponent("perf.log.1"))
        #expect(try sandbox.ingest().removed == 0)
        #expect(try minutes().count == 3)
    }

    @Test func rotatingTheLogWhileItIsBeingReadIsNoticed() throws {
        try sandbox.log(Box.line(100, [.stopped: 1]))
        sandbox.quit()
        var rotated = false
        let report = try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, beforeRead: {
            guard !rotated else { return }
            rotated = true
            try rotate()
            try sandbox.log(Box.line(101, [.nearDuplicate: 1]))
        }))
        // The new file is listed and read instead; the old half, under its new
        // name, is found next time.
        #expect(report.failedInputs.isEmpty && report.inserted == 1)
        #expect(try sandbox.ingest().inserted == 1)
        #expect(try minutes() == ["100 Locked, asleep or paused", "101 Awake and unlocked"])
    }

    private func rotate() throws {
        let log = sandbox.folder.appendingPathComponent("perf.log")
        try FileManager.default.moveItem(at: log, to: log.appendingPathExtension("1"))
    }
}
