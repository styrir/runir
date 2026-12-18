import Foundation
import XCTest
@testable import MinniCore

private final class FrameAX: AXElementSource {
    struct Node { let role: String; let url: String?; let children: [Int] }
    let nodes: [Node]
    let behavior: AXPredicateSupport
    var predicateCalls = 0
    var contentReads = 0
    init(_ nodes: [Node], behavior: AXPredicateSupport) { self.nodes = nodes; self.behavior = behavior }
    func role(_ element: Int) -> String { nodes[element].role }
    func subrole(_ element: Int) -> String { "" }
    func value(_ element: Int, key: String) -> String? {
        if key != "AXURL" { contentReads += 1; return "secret" }
        return nodes[element].url
    }
    func childCount(_ element: Int) -> Int? { nodes[element].children.count }
    func children(_ element: Int, limit: Int) -> [Int] { Array(nodes[element].children.prefix(limit)) }
    func frameSearch(_ element: Int) -> AXFrameSearch<Int> {
        predicateCalls += 1
        switch behavior {
        case .supported: return .supported([3])
        case .unsupported: return .unsupported
        case .error: return .error
        }
    }
}

final class MetadataTraversalTests: XCTestCase {
    private func source(_ behavior: AXPredicateSupport) -> FrameAX {
        FrameAX([
            .init(role: "AXWindow", url: nil, children: [1]),
            .init(role: "AXWebArea", url: "https://example.org", children: [2]),
            .init(role: "AXGroup", url: nil, children: [3]),
            .init(role: "AXWebArea", url: "https://paypal.com/private", children: [])
        ], behavior: behavior)
    }
    private func budget(_ maxNodes: Int = 1_500) -> AXCaptureBudget {
        AXCaptureBudget(limits: AXWalkBudget(maxNodes: maxNodes, maxSeconds: 1), uptime: { 0 }, shouldStop: { false })
    }
    private func window(_ result: AXMetadataResult) -> WindowMetadata {
        WindowMetadata(title: "Public", url: result.primaryURL, webAreaURLs: result.urls,
                       metadataComplete: result.complete, unreadableWebAreaURL: result.unreadableURL)
    }
    func testPredicateFindsExcludedNestedFrameWithoutOpeningWebAreaChildren() {
        let fake = source(.supported)
        let result = AXCaptureTraversal.metadata(root: 0, source: fake, budget: budget(), fallbackBudget: budget())
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.predicateSupport, .supported)
        XCTAssertEqual(result.urls, ["https://example.org", "https://paypal.com/private"])
        XCTAssertEqual(result.nodesVisited, 3)
        XCTAssertEqual(fake.contentReads, 0)
        XCTAssertEqual(CaptureGate(config: MinniConfig()).checkWindow(window(result), app: AppIdentity(bundleID: "test.browser", name: "Browser", webCapable: true)), .domain)
    }
    func testUnsupportedAndErrorBothFallBackToNestedWalk() {
        for behavior in [AXPredicateSupport.unsupported, .error] {
            let fake = source(behavior)
            let result = AXCaptureTraversal.metadata(root: 0, source: fake, budget: budget(), fallbackBudget: budget())
            XCTAssertTrue(result.complete)
            XCTAssertEqual(result.predicateSupport, behavior)
            XCTAssertEqual(result.urls.count, 2)
            XCTAssertEqual(fake.contentReads, 0)
        }
    }
    func testFallbackOverBudgetDenies() {
        let fake = source(.unsupported)
        let result = AXCaptureTraversal.metadata(root: 0, source: fake, budget: budget(), fallbackBudget: budget(2))
        XCTAssertFalse(result.complete)
        XCTAssertEqual(CaptureGate(config: MinniConfig()).checkWindow(window(result), app: AppIdentity(bundleID: "test.browser", name: "Browser", webCapable: true)), .incompleteMetadata)
    }
    func testNonFramePredicateResultHasOwnEndReason() {
        let fake = FrameAX([
            .init(role: "AXWindow", url: nil, children: [1]),
            .init(role: "AXWebArea", url: "https://example.org", children: []),
            .init(role: "AXGroup", url: nil, children: []),
            .init(role: "AXButton", url: nil, children: [])
        ], behavior: .supported)
        let result = AXCaptureTraversal.metadata(root: 0, source: fake, budget: budget())
        XCTAssertFalse(result.complete)
        XCTAssertEqual(result.endReason, .nonFramePredicateResult)
    }
    func testShortAXChildrenBatchIsIncomplete() {
        XCTAssertFalse(AXChildBatch.complete(expected: 3, received: 2, limit: 3))
        XCTAssertTrue(AXChildBatch.complete(expected: 3, received: 3, limit: 3))
        struct ShortAX: AXElementSource {
            func role(_ element: Int) -> String { "AXWindow" }
            func subrole(_ element: Int) -> String { "" }
            func value(_ element: Int, key: String) -> String? { nil }
            func childCount(_ element: Int) -> Int? { 2 }
            func children(_ element: Int, limit: Int) -> [Int] { [1] }
        }
        let result = AXCaptureTraversal.metadata(root: 0, source: ShortAX(), budget: budget())
        XCTAssertFalse(result.complete)
    }
    func testElectronUsesOnlyManualAndLatchesUnsupportedEnhancedPath() {
        var preparation = AccessibilityPreparation()
        var attributes: [AXEnhancementAttribute] = []
        for tick in 0..<75 {
            preparation.prepare(pid: 42, enabled: true, electronOrChromium: true, now: Double(tick)) { attribute in
                attributes.append(attribute)
                return attribute == .manual ? .success : .attributeUnsupported
            }
        }
        XCTAssertEqual(attributes.map(\.rawValue), ["AXManualAccessibility"])
        XCTAssertTrue(preparation.warming(pid: 42, now: 0.9))
        XCTAssertFalse(preparation.warming(pid: 42, now: 1))
    }
    func testUnsupportedManualFallsBackOnceAndTransientRetriesAreSpacedAndCapped() {
        var preparation = AccessibilityPreparation()
        var attributes: [AXEnhancementAttribute] = []
        for time in [0.0, 1, 29, 30, 31, 60, 90] {
            preparation.prepare(pid: 43, enabled: true, electronOrChromium: true, now: time) { attribute in
                attributes.append(attribute)
                return attribute == .manual ? .attributeUnsupported : .cannotComplete
            }
        }
        XCTAssertEqual(attributes.map(\.rawValue), ["AXManualAccessibility", "AXEnhancedUserInterface", "AXEnhancedUserInterface", "AXEnhancedUserInterface"])
        XCTAssertFalse(preparation.warming(pid: 43, now: 90))
    }
    func testNonEngineEnhancesOnlyWhenFirstMetadataSnapshotEmpty() {
        var preparation = AccessibilityPreparation()
        var calls: [AXEnhancementAttribute] = []
        preparation.observeFirstSnapshot(pid: 1, empty: false)
        preparation.observeFirstSnapshot(pid: 1, empty: true)
        preparation.prepare(pid: 1, enabled: true, electronOrChromium: false, now: 0) { calls.append($0); return .success }
        XCTAssertTrue(calls.isEmpty)
        preparation.observeFirstSnapshot(pid: 2, empty: true)
        preparation.prepare(pid: 2, enabled: true, electronOrChromium: false, now: 0) { calls.append($0); return .success }
        XCTAssertEqual(calls, [.enhanced])
    }
    func testMetadataWalkLimiterDropsValueChangeBurstButAllowsWindowAndTitleChanges() {
        var limiter = MetadataWalkLimiter()
        XCTAssertTrue(limiter.shouldWalk(pid: 1, window: 10, title: "One", now: 0))
        for tick in 1...50 {
            XCTAssertFalse(limiter.shouldWalk(pid: 1, window: 10, title: "One", now: Double(tick) / 50))
        }
        XCTAssertTrue(limiter.shouldWalk(pid: 1, window: 10, title: "Two", now: 1.1))
        XCTAssertTrue(limiter.shouldWalk(pid: 1, window: 11, title: "Two", now: 1.2))
        XCTAssertFalse(limiter.shouldWalk(pid: 1, window: 11, title: "Two", now: 1.3))
        XCTAssertTrue(limiter.shouldWalk(pid: 1, window: 10, title: "Two", now: 1.4))
        XCTAssertFalse(limiter.shouldWalk(pid: 1, window: 10, title: "Two", now: 1.5))
        XCTAssertTrue(limiter.shouldWalk(pid: 1, window: 10, title: "Two", now: 3.4))
    }
    func testClipboardPollCannotStarveCaptureOrReadWithStaleURLEvidence() {
        var limiter = MetadataWalkLimiter()
        var poll = ClipboardPollState(changeCount: 0)
        var captureWalks: [Int] = []
        var clipboardWalks: [Int] = []
        var clipboardReads: [Int] = []
        for second in 0...20 {
            if second.isMultiple(of: 4), limiter.shouldWalk(pid: 7, window: 1, title: "Same window",
                                                       now: Double(second), purpose: .capture) {
                captureWalks.append(second)
            }
            let changeCount = second < 1 ? 0 : second < 3 ? 1 : second < 6 ? 2 : second < 8 ? 3 : 4
            let liveURL = second < 3 ? "https://public.example" : second < 6 ? "https://private.example" : "https://public.example"
            guard limiter.shouldWalk(pid: 7, window: 1, title: "Same window",
                                     now: Double(second), purpose: .clipboard) else {
                poll.skipped(changeCount: changeCount)
                continue
            }
            clipboardWalks.append(second)
            let snapshot = ClipboardPolicy.Snapshot(pid: 7, windowKey: 1, urls: [liveURL])
            let allowed = liveURL != "https://private.example"
            if poll.observed(changeCount: changeCount, snapshot: snapshot, allowed: allowed,
                             focusStatus: .safe, now: Double(second), webCapable: true) {
                clipboardReads.append(second)
            }
        }
        XCTAssertEqual(captureWalks, [0, 4, 8, 12, 16, 20])
        XCTAssertEqual(clipboardWalks, Array(0...20))
        XCTAssertEqual(clipboardReads, [1, 8], "Only consecutive allowed clipboard walks can attribute a change")
    }
    func testOperatorOverrideIsCaseInsensitiveAndOnlyForListedBundle() throws {
        var config = MinniConfig()
        XCTAssertTrue(config.trustTopLevelWebAreaBundleIDs.isEmpty)
        let old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any]
        var legacy = try XCTUnwrap(old)
        legacy.removeValue(forKey: "trustTopLevelWebAreaBundleIDs")
        XCTAssertTrue(try JSONDecoder().decode(MinniConfig.self, from: JSONSerialization.data(withJSONObject: legacy)).trustTopLevelWebAreaBundleIDs.isEmpty)
        config.trustTopLevelWebAreaBundleIDs = ["TEST.BROWSER"]
        let listed = source(.supported)
        let topOnly = AXCaptureTraversal.metadata(root: 0, source: listed, budget: budget(), trustTopLevel: config.trustsTopLevelWebArea(bundleID: "test.browser"))
        XCTAssertEqual(topOnly.urls, ["https://example.org"])
        XCTAssertEqual(listed.predicateCalls, 0)
        let unlisted = source(.supported)
        let all = AXCaptureTraversal.metadata(root: 0, source: unlisted, budget: budget(), trustTopLevel: config.trustsTopLevelWebArea(bundleID: "com.apple.Safari"))
        XCTAssertEqual(all.urls.count, 2)
        XCTAssertEqual(unlisted.predicateCalls, 1)
        XCTAssertEqual(CaptureGate(config: config).checkWindow(window(all), app: AppIdentity(bundleID: "com.apple.Safari", name: "Safari")), .domain)
        XCTAssertFalse(config.trustsTopLevelWebArea(bundleID: "com.apple.Safari"))
    }
    func testPerfLineContainsOnlyCountersAndBundleID() {
        let sample = PerfMinute(timestamp: Date(timeIntervalSince1970: 120), captures: 0, axDurationsMs: [], ocrDurationsMs: [], cpuSeconds: 0.1,
            metadataDurationsMs: [12], metadataTicksCapture: 1, metadataTicksClipboard: 1,
            metadataNodes: 9, metadataAXCalls: 13,
            walkEnds: [.completed: 1, .nodeCap: 1, .nonFramePredicateResult: 1], predicateSupport: ["test.browser:supported": 2],
            enhanceSets: 1, enhanceResults: ["attributeUnsupported": 1], walkSkippedRate: 4,
            dominantBundleID: "test.browser", fastpathTicks: 2, fastpathNoWebFocus: 1,
            fastpathMs: 12, fastpathCalls: 13, inventoryWalks: 1, inventoryMs: 30,
            inventoryIncomplete: 1)
        XCTAssertTrue(sample.line.contains("metadata_ticks_capture=1 metadata_ticks_clipboard=1 metadata_nodes=9 metadata_ax_calls=13 walk_completed=1 walk_nodeCap=1 walk_timeCap=0 walk_axTimeout=0"))
        XCTAssertEqual(sample.line.components(separatedBy: "predicate_supported=test.browser:2").count - 1, 1)
        XCTAssertTrue(sample.line.contains("walk_nonFramePredicateResult=1 enhance_sets=1 walk_skipped_rate=4"))
        XCTAssertTrue(sample.line.contains("enhance_results=attributeUnsupported:1"))
        XCTAssertTrue(sample.line.contains("dominant_bundle=test.browser fastpath_ticks=2 fastpath_no_web_focus=1 fastpath_ms=12.0 fastpath_calls=13 inventory_walks=1 inventory_ms=30.0 inventory_incomplete=1"))
        XCTAssertFalse(sample.line.contains("https://"))
        XCTAssertFalse(sample.line.contains("Public"))
        let hostile = PerfMinute(timestamp: Date(), captures: 0, axDurationsMs: [], ocrDurationsMs: [],
            cpuSeconds: 0, dominantBundleID: "/Users/me/private/page.html https://example.org secret")
        XCTAssertTrue(hostile.line.contains("dominant_bundle=unknown"))
        for secret in ["/Users", "page.html", "https://", "secret"] { XCTAssertFalse(hostile.line.contains(secret)) }
    }
}

private final class FocusedAX: AXElementSource {
    struct Node {
        let role: String
        let url: String?
        let text: String?
        let parent: Int?
        let window: Int?
        let children: [Int]
    }
    let nodes: [Node]
    let frames: [Int: [Int]]
    var childRequests: [Int] = []
    init(_ nodes: [Node], frames: [Int: [Int]] = [:]) { self.nodes = nodes; self.frames = frames }
    func role(_ element: Int) -> String { nodes[element].role }
    func subrole(_ element: Int) -> String { "" }
    func value(_ element: Int, key: String) -> String? {
        key == "AXURL" ? nodes[element].url : nodes[element].text
    }
    func childCount(_ element: Int) -> Int? { childRequests.append(element); return nodes[element].children.count }
    func children(_ element: Int, limit: Int) -> [Int] { Array(nodes[element].children.prefix(limit)) }
    func ancestryValues(_ element: Int) -> AXAncestryValues<Int>? {
        let node = nodes[element]
        return .init(role: node.role, subrole: "", parent: node.parent, window: node.window)
    }
    func frameSearch(_ element: Int) -> AXFrameSearch<Int> { .supported(frames[element] ?? []) }
}

final class FocusedWebScopeTests: XCTestCase {
    private let browser = AppIdentity(bundleID: "test.browser", name: "Browser", webCapable: true)
    private let gate = CaptureGate(config: MinniConfig())
    private func budget(_ maxNodes: Int = 100) -> AXCaptureBudget {
        AXCaptureBudget(limits: .init(maxNodes: maxNodes, maxSeconds: 1, maxCalls: 100), uptime: { 0 }, shouldStop: { false })
    }
    private func metadata(_ result: AXMetadataResult) -> WindowMetadata {
        .init(title: "Window", url: result.primaryURL, webAreaURLs: result.urls,
              metadataComplete: result.complete, unreadableWebAreaURL: result.unreadableURL)
    }
    func testNestedIframeClimbsToExcludedOutermostWebArea() {
        let fake = FocusedAX([
            .init(role: "AXWindow", url: nil, text: nil, parent: nil, window: 0, children: [1]),
            .init(role: "AXWebArea", url: "https://paypal.com/private", text: nil, parent: 0, window: 0, children: [2]),
            .init(role: "AXWebArea", url: "https://example.org/frame", text: nil, parent: 1, window: 0, children: [3]),
            .init(role: "AXStaticText", url: nil, text: "allowed looking text", parent: 2, window: 0, children: [])
        ], frames: [1: [2]])
        let root = AXCaptureTraversal.focusedWebArea(focus: 3, window: 0, source: fake, budget: budget(), same: ==)
        XCTAssertEqual(root, 1)
        let result = AXCaptureTraversal.metadata(root: 1, source: fake, budget: budget())
        XCTAssertEqual(gate.checkWindow(metadata(result), app: browser), .domain)
    }
    func testAllowedPanelContentIsConfinedAndOtherPageDeniesOCR() {
        let fake = FocusedAX([
            .init(role: "AXWindow", url: nil, text: nil, parent: nil, window: 0, children: [1, 2]),
            .init(role: "AXWebArea", url: "https://paypal.com/private", text: "main secret", parent: 0, window: 0, children: [4]),
            .init(role: "AXWebArea", url: "https://example.org/panel", text: nil, parent: 0, window: 0, children: [3]),
            .init(role: "AXStaticText", url: nil, text: "panel text", parent: 2, window: 0, children: []),
            .init(role: "AXStaticText", url: nil, text: "main secret", parent: 1, window: 0, children: [])
        ])
        let root = AXCaptureTraversal.focusedWebArea(focus: 3, window: 0, source: fake, budget: budget(), same: ==)
        XCTAssertEqual(root, 2)
        let fast = metadata(AXCaptureTraversal.metadata(root: 2, source: fake, budget: budget()))
        XCTAssertNil(gate.checkWindow(fast, app: browser))
        let text = AXCaptureTraversal.walk(root: 2, source: fake, budget: budget())
        XCTAssertTrue(text?.contains("panel text") == true)
        XCTAssertFalse(text?.contains("main secret") ?? true)
        XCTAssertFalse(OCRInventoryPolicy.permits(fast: fast, inventory: nil, app: browser, gate: gate))
        let inventory = metadata(AXCaptureTraversal.metadata(root: 0, source: fake, budget: budget()))
        XCTAssertEqual(gate.checkWindow(inventory, app: browser), .domain)
        XCTAssertFalse(OCRInventoryPolicy.permits(fast: fast, inventory: inventory, app: browser, gate: gate))
    }
    func testToolbarAndCrossWindowParentChainHaveNoFocusedWebArea() {
        let toolbar = FocusedAX([
            .init(role: "AXWindow", url: nil, text: nil, parent: nil, window: 0, children: [1]),
            .init(role: "AXTextField", url: nil, text: "omnibox", parent: 0, window: 0, children: [])
        ])
        XCTAssertNil(AXCaptureTraversal.focusedWebArea(focus: 1, window: 0, source: toolbar, budget: budget(), same: ==))
        let cross = FocusedAX([
            .init(role: "AXWindow", url: nil, text: nil, parent: nil, window: 0, children: []),
            .init(role: "AXWebArea", url: "https://example.org", text: nil, parent: 0, window: 2, children: []),
            .init(role: "AXWindow", url: nil, text: nil, parent: nil, window: 2, children: [])
        ])
        XCTAssertNil(AXCaptureTraversal.focusedWebArea(focus: 1, window: 0, source: cross, budget: budget(), same: ==))
    }
    func testInventoryMustBeCompleteAndPrunedRoleDoesNotExposeHiddenWebArea() {
        let fast = WindowMetadata(title: "Window", url: "https://example.org", webAreaURLs: ["https://example.org"])
        let incomplete = WindowMetadata(title: "Window", webAreaURLs: ["https://example.org"], metadataComplete: false)
        XCTAssertFalse(OCRInventoryPolicy.permits(fast: fast, inventory: incomplete, app: browser, gate: gate))
        XCTAssertTrue(OCRInventoryPolicy.permits(fast: fast, inventory: fast, app: browser, gate: gate))
        let fake = FocusedAX([
            .init(role: "AXWindow", url: nil, text: nil, parent: nil, window: 0, children: [1]),
            .init(role: "AXButton", url: nil, text: nil, parent: 0, window: 0, children: [2]),
            .init(role: "AXWebArea", url: "https://paypal.com", text: nil, parent: 1, window: 0, children: [])
        ])
        let inventory = AXCaptureTraversal.metadata(root: 0, source: fake, budget: budget())
        XCTAssertTrue(inventory.complete)
        XCTAssertTrue(inventory.urls.isEmpty, "AX areas hidden under pruned controls are a residual")
        XCTAssertFalse(fake.childRequests.contains(1))
        XCTAssertFalse(AXCaptureTraversal.isMetadataLeaf("AXWebArea"))
        for role in ["AXButton", "AXStaticText", "AXImage", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXTextField", "AXLink"] {
            XCTAssertTrue(AXCaptureTraversal.isMetadataLeaf(role), role)
        }
    }
    func testLimiterBypassesOCRConfirmationAndIncompleteFirstSnapshotDoesNotLatch() {
        var limiter = MetadataWalkLimiter()
        XCTAssertTrue(limiter.shouldWalk(pid: 7, window: 1, title: "Tab", now: 0))
        XCTAssertFalse(limiter.shouldWalk(pid: 7, window: 1, title: "Tab", now: 0.1))
        XCTAssertTrue(limiter.shouldWalk(pid: 7, window: 1, title: "Tab", now: 0.1, purpose: .confirmation))
        XCTAssertTrue(limiter.shouldWalk(pid: 7, window: 1, title: "Tab", now: 0.1, purpose: .inventory))
        var preparation = AccessibilityPreparation()
        preparation.observeFirstSnapshot(pid: 7, empty: false, complete: false)
        preparation.observeFirstSnapshot(pid: 7, empty: true, complete: true)
        var calls = 0
        preparation.prepare(pid: 7, enabled: true, electronOrChromium: false, now: 0) { _ in
            calls += 1; return .success
        }
        XCTAssertEqual(calls, 1)
    }
    func testClipboardChangeDuringSkippedOrFailedPollIsDiscarded() {
        var poll = ClipboardPollState(changeCount: 4)
        var limiter = MetadataWalkLimiter()
        let page = ClipboardPolicy.Snapshot(pid: 7, windowKey: 1, urls: ["https://example.org"])
        XCTAssertTrue(limiter.shouldWalk(pid: 7, window: 1, title: "Same window", now: 0, purpose: .clipboard))
        XCTAssertFalse(poll.observed(changeCount: 4, snapshot: page, allowed: true,
                                     focusStatus: .safe, now: 0, webCapable: true))
        XCTAssertFalse(limiter.shouldWalk(pid: 7, window: 1, title: "Same window", now: 0.9, purpose: .clipboard))
        poll.skipped(changeCount: 5)
        XCTAssertNil(poll.snapshot)
        XCTAssertTrue(limiter.shouldWalk(pid: 7, window: 1, title: "Same window", now: 1, purpose: .clipboard))
        XCTAssertFalse(poll.observed(changeCount: 5, snapshot: page, allowed: true,
                                     focusStatus: .safe, now: 1, webCapable: true))
        XCTAssertTrue(poll.observed(changeCount: 6, snapshot: page, allowed: true,
                                    focusStatus: .safe, now: 2, webCapable: true))
        XCTAssertFalse(poll.observed(changeCount: 7, snapshot: nil, allowed: false,
                                     focusStatus: .unavailable, now: 3, webCapable: true))
        XCTAssertFalse(poll.observed(changeCount: 7, snapshot: page, allowed: true,
                                     focusStatus: .safe, now: 4, webCapable: true))
        XCTAssertTrue(poll.observed(changeCount: 8, snapshot: page, allowed: true,
                                    focusStatus: .safe, now: 5, webCapable: true))
    }
    func testClipboardSecureFocusAtEitherEndpointDiscardsChange() {
        var poll = ClipboardPollState(changeCount: 0)
        let page = ClipboardPolicy.Snapshot(pid: 7, windowKey: 1, urls: ["https://example.org"])
        XCTAssertFalse(poll.observed(changeCount: 0, snapshot: page, allowed: false,
                                     focusStatus: .secure, now: 0, webCapable: true))
        XCTAssertEqual(poll.focusStatus, .secure)
        XCTAssertFalse(poll.observed(changeCount: 1, snapshot: page, allowed: true,
                                     focusStatus: .safe, now: 1, webCapable: true))
        XCTAssertFalse(poll.observed(changeCount: 2, snapshot: page, allowed: false,
                                     focusStatus: .secure, now: 2, webCapable: true))
        XCTAssertFalse(poll.observed(changeCount: 2, snapshot: page, allowed: true,
                                     focusStatus: .safe, now: 3, webCapable: true))
        XCTAssertTrue(poll.observed(changeCount: 3, snapshot: page, allowed: true,
                                    focusStatus: .safe, now: 4, webCapable: true))
    }
    func testClipboardRequiresAdjacentWalksWithinOnePollInterval() {
        var poll = ClipboardPollState(changeCount: 0)
        let page = ClipboardPolicy.Snapshot(pid: 7, windowKey: 1, urls: ["https://example.org"])
        XCTAssertFalse(poll.observed(changeCount: 0, snapshot: page, allowed: true,
                                     focusStatus: .safe, now: 0, webCapable: true))
        XCTAssertFalse(poll.observed(changeCount: 1, snapshot: page, allowed: true,
                                     focusStatus: .safe, now: 1.21, webCapable: true))
        XCTAssertTrue(poll.observed(changeCount: 2, snapshot: page, allowed: true,
                                    focusStatus: .safe, now: 2.21, webCapable: true))
    }
}
