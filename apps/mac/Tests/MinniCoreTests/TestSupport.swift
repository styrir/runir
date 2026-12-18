import Foundation
import XCTest
@testable import MinniCore

func temporary(_ test: XCTestCase) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("minni-test-\(UUID().uuidString)",isDirectory:true)
    try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
    test.addTeardownBlock { try? FileManager.default.removeItem(at:url) }
    return url
}
func permit(app: String = "Editor", bundle: String = "dev.synthetic", url: String? = nil) -> ContentReadPermit {
    let decision = CaptureGate(config:MinniConfig()).authorize(app:AppIdentity(bundleID:bundle,name:app),window:WindowMetadata(title:"Window",url:url))
    guard case .allowed(let permit) = decision else { fatalError("synthetic app should pass") }
    return permit
}
func event(_ id: String, ts: Int64, text: String, source: String = "minni", app: String = "Editor", bundle: String = "dev.synthetic", url: String? = nil, flags: [String] = []) -> EventInput {
    EventInput(id:id,ts:ts,app:app,bundleID:bundle,windowTitle:"Window",url:url,kind:"ax",text:text,source:source,flags:flags)
}
func reason(_ decision: GateDecision) -> ExclusionReason? {
    if case .excluded(let reason) = decision { return reason }; return nil
}

func captured(_ input: EventInput) throws -> CapturedContent {
    let gate = CaptureGate(config:MinniConfig())
    guard let content = try gate.capture(app:AppIdentity(bundleID:input.bundleID,name:input.app),window:WindowMetadata(title:input.windowTitle,url:input.url),read:{ _ in input.text }) else { fatalError("synthetic event should pass") }
    return content
}
/// Approves the invented clients used in tests, the way an owner approves one on their Mac.
func approveExampleClients(in directory: URL) throws {
    try Data(#"[{"client":"example-recall","local":true},{"client":"example-assistant","provider":"openai","local":false}]"#.utf8)
        .write(to: directory.appendingPathComponent("approved-clients.json"))
}

/// For tests about storage and recall, not consent: the settings are from before per-app consent, so every
/// app that is not excluded is captured. A new settings file would allow none.
func temporaryBeforeConsent(_ test: XCTestCase) throws -> URL {
    let directory = try temporary(test)
    try JSONEncoder().encode(MinniConfig(appDecisions: nil)).write(to: directory.appendingPathComponent("config.json"))
    return directory
}
/// Says in the settings that the owner allowed these apps. A new settings file allows none.
func allow(_ bundleIDs: [String], in directory: URL) throws {
    _ = try DataDirectory.loadConfig(at: directory)
    try DataDirectory.updateConfig(at: directory) { config in
        var decisions = config.appDecisions ?? [:]
        for id in bundleIDs { decisions[id.lowercased()] = AppDecision(decision: .allow, name: id, decidedAt: 1, source: .settings) }
        config.appDecisions = decisions
    }
}

/// Opening a store never finishes an interrupted Forget; the store does that in the background. Waits for it as long as it
/// gets on, however slow the Mac is: every turn is a commit, and this fails when none came for `stall` seconds. The
/// limit for one test ends a run that gets on for ever.
func waitUntilFinished(_ store: EventStore, stall: TimeInterval = 60) throws {
    let watcher = try StoreConnection(store.directory.appendingPathComponent("minni.sqlite"))
    func commits() throws -> [Int64] {
        // The first changes with every commit of another connection. A reader in another process can hold up the
        // end, where only the log and the notice change.
        [try watcher.int("PRAGMA data_version"), watcher.logSize, Int64(EventStore.noticeSize(in: store.directory) ?? -1)]
    }
    var last = try commits(), since = Date()
    while try store.hasPendingForget() {
        let now = try commits()
        if now != last { (last, since) = (now, Date()) }
        guard Date().timeIntervalSince(since) < stall else { throw MinniError.invalid("nothing was done on the Forget for \(stall) s") }
        usleep(20_000)
    }
}
