import Foundation
import XCTest
@testable import MinniCore

private final class MetadataAX: AXElementSource {
    struct Node { let role: String; let url: String?; let children: [Int] }
    let nodes: [Node]
    var contentReads = 0
    init(_ nodes: [Node]) { self.nodes = nodes }
    func role(_ element: Int) -> String { nodes[element].role }
    func subrole(_ element: Int) -> String { "" }
    func value(_ element: Int, key: String) -> String? {
        if key != "AXURL" { contentReads += 1; return "private content" }
        return nodes[element].url
    }
    func childCount(_ element: Int) -> Int? { nodes[element].children.count }
    func children(_ element: Int, limit: Int) -> [Int] { Array(nodes[element].children.prefix(limit)) }
}

private final class MutableProbe: CaptureLockProbe, @unchecked Sendable {
    var isLockedOrScreenSaving = false
}

final class CaptureFailClosedTests: XCTestCase {
    private let browser = AppIdentity(bundleID: "com.apple.Safari", name: "Safari")

    private func fakeBundle(framework: String? = nil, schemes: [String]? = [], documents: [[String: Any]] = []) throws -> URL {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        if let framework {
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("Frameworks/" + framework), withIntermediateDirectories: true)
        }
        if let schemes {
            let info: [String: Any] = ["CFBundleURLTypes": [["CFBundleURLSchemes": schemes]],
                                       "CFBundleDocumentTypes": documents]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
        }
        return bundle
    }

    func testFrameworkBrowserToolbarOnlyDeniesAllCaptureKindsAndOCR() throws {
        let bundle = try fakeBundle(framework: "Chromium Embedded Framework.framework")
        let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
        defer { try? FileManager.default.removeItem(at: bundle) }
        var capabilities = WebCapabilityCache()
        XCTAssertTrue(capabilities.isWebCapable(bundle: bundle))
        try FileManager.default.removeItem(at: frameworks.appendingPathComponent("Chromium Embedded Framework.framework"))
        XCTAssertTrue(capabilities.isWebCapable(bundle: bundle), "bundle-path classification is cached")
        let app = AppIdentity(bundleID: "dev.shell", name: "Shell", webCapable: true)
        let source = MetadataAX([.init(role: "AXWindow", url: nil, children: [1]), .init(role: "AXToolbar", url: nil, children: [])])
        let web = AXCaptureTraversal.metadata(root: 0, source: source, budget: AXCaptureBudget(uptime: { 0 }, shouldStop: { false }))
        let window = WindowMetadata(title: "Toolbar", webAreaURLs: web.urls, metadataComplete: web.complete)
        let gate = CaptureGate(config: MinniConfig())
        XCTAssertEqual(reason(gate.authorize(app: app, window: window)), .pageNotReadable)
        XCTAssertNil(try gate.capture(app: app, window: window) { _ in XCTFail("content read"); return "private" })
        XCTAssertEqual(reason(gate.authorizeClipboard(app: app, window: window, pasteboardTypes: [])), .pageNotReadable)
        XCTAssertNil(CaptureDecision(gate: gate, lock: MutableProbe()).afterOCR("private", app: app, window: window, secureFocus: false))
        XCTAssertEqual(MenuCaptureState.excluded(.pageNotReadable, app: app, window: window).line, "Not capturing · page not readable yet")
    }

    func testBrandedChromiumPreparesAccessibilityBeforePageFocus() throws {
        let bundle = try fakeBundle(framework: "Comet Framework.framework", schemes: ["http", "https"],
                                    documents: [["LSItemContentTypes": ["public.html"]]])
        defer { try? FileManager.default.removeItem(at: bundle) }
        let helper = bundle.appendingPathComponent("Contents/Frameworks/Comet Framework.framework/Helpers/chrome_crashpad_handler")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: helper)
        XCTAssertFalse(WebCapability.classify(bundle: bundle).electronOrChromium, "a non-executable marker is insufficient")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let capability = WebCapability.classify(bundle: bundle)
        XCTAssertTrue(capability.electronOrChromium)
        XCTAssertTrue(WebCapability.bundleContainsEngine(at: bundle))
        XCTAssertFalse(capability.allowsAppSchemes)
        var preparation = AccessibilityPreparation()
        var attributes: [AXEnhancementAttribute] = []
        preparation.prepare(pid: 1, enabled: true, electronOrChromium: capability.electronOrChromium, now: 0) {
            attributes.append($0); return .success
        }
        XCTAssertEqual(attributes, [.manual], "activation must not wait for a click or an empty snapshot")
        let app = AppIdentity(bundleID: "test.browser", name: "Browser", webCapable: capability.webCapable)
        XCTAssertEqual(CaptureGate(config: MinniConfig()).checkWindow(WindowMetadata(title: "Toolbar"), app: app), .pageNotReadable)
        XCTAssertEqual(CaptureGate(config: MinniConfig()).checkWindow(
            WindowMetadata(title: "Blocked", webAreaURLs: ["https://paypal.com"]), app: app), .domain)
        try FileManager.default.removeItem(at: helper)
        XCTAssertFalse(WebCapability.classify(bundle: bundle).electronOrChromium)
    }

    func testFrameworkOrHTTPHTMLDocumentRecognizesChromeAndFirefox() throws {
        let gate = CaptureGate(config: MinniConfig())
        let frameworks: [String?] = ["Google Chrome Framework.framework", nil]
        for framework in frameworks {
            let bundle = try fakeBundle(framework: framework, schemes: ["https", "http"],
                                        documents: [["LSItemContentTypes": ["public.html"]]])
            defer { try? FileManager.default.removeItem(at: bundle) }
            var cache = WebCapabilityCache()
            let capability = cache.classification(bundle: bundle)
            XCTAssertTrue(capability.webCapable)
            XCTAssertFalse(capability.allowsAppSchemes)
            let app = AppIdentity(bundleID: "test.browser", name: "Browser", webCapable: capability.webCapable,
                                  allowsAppSchemes: capability.allowsAppSchemes)
            let source = MetadataAX([.init(role: "AXWindow", url: nil, children: [1]), .init(role: "AXToolbar", url: nil, children: [])])
            let web = AXCaptureTraversal.metadata(root: 0, source: source, budget: AXCaptureBudget(uptime: { 0 }, shouldStop: { false }))
            let window = WindowMetadata(title: "Toolbar", webAreaURLs: web.urls, metadataComplete: web.complete)
            XCTAssertEqual(reason(gate.authorize(app: app, window: window)), .pageNotReadable)
            XCTAssertNil(try gate.capture(app: app, window: window) { _ in XCTFail("content read"); return "private" })
            XCTAssertEqual(reason(gate.authorizeClipboard(app: app, window: window, pasteboardTypes: [])), .pageNotReadable)
            XCTAssertNil(CaptureDecision(gate: gate, lock: MutableProbe()).afterOCR("private", app: app, window: window, secureFocus: false))
            XCTAssertEqual(source.contentReads, 0)
            XCTAssertFalse(ClipboardPolicy.canAttribute(previous: .init(pid: 1, windowKey: 1, urls: []), current: .init(pid: 1, windowKey: 1, urls: []), previousAllowed: true, currentAllowed: true, webCapable: app.webCapable))
            try FileManager.default.removeItem(at: bundle.appendingPathComponent("Contents/Info.plist"))
            XCTAssertTrue(cache.classification(bundle: bundle).webCapable, "classification is cached by bundle path")
        }
    }

    func testHTTPHandlerWithoutHTMLIsNormalAppAndOverridesApplyAtGateTime() throws {
        let vlc = try fakeBundle(schemes: ["HTTP", "https"])
        let firefox = try fakeBundle(schemes: ["https"], documents: [["LSItemContentTypes": ["PUBLIC.HTML"]]])
        let legacyHTML = try fakeBundle(schemes: ["http"], documents: [["CFBundleTypeExtensions": ["HTM"]]])
        defer {
            try? FileManager.default.removeItem(at: vlc)
            try? FileManager.default.removeItem(at: firefox)
            try? FileManager.default.removeItem(at: legacyHTML)
        }
        var cache = WebCapabilityCache()
        let vlcCapability = cache.classification(bundle: vlc)
        XCTAssertFalse(vlcCapability.webCapable)
        XCTAssertTrue(cache.classification(bundle: firefox).webCapable)
        XCTAssertTrue(cache.classification(bundle: legacyHTML).webCapable)
        let vlcApp = AppIdentity(bundleID: "org.videolan.vlc", name: "VLC", webCapable: vlcCapability.webCapable)
        let firefoxApp = AppIdentity(bundleID: "org.mozilla.firefox", name: "Firefox",
                                     webCapable: cache.classification(bundle: firefox).webCapable)
        let toolbar = WindowMetadata(title: "Toolbar")
        let baseline = CaptureGate(config: MinniConfig())
        XCTAssertNil(reason(baseline.authorize(app: vlcApp, window: toolbar)))
        XCTAssertEqual(try baseline.capture(app: vlcApp, window: toolbar) { _ in "visible AX text" }?.text, "visible AX text")
        XCTAssertEqual(reason(baseline.authorize(app: firefoxApp, window: toolbar)), .pageNotReadable)

        var config = MinniConfig()
        config.webCapableBundleIDs = ["ORG.VIDEOLAN.VLC"]
        config.notWebCapableBundleIDs = ["org.videolan.vlc", "ORG.MOZILLA.FIREFOX"]
        let overridden = CaptureGate(config: config)
        XCTAssertTrue(overridden.webCapable(vlcApp), "webCapable wins when listed in both overrides")
        XCTAssertFalse(overridden.webCapable(firefoxApp))
        XCTAssertEqual(reason(overridden.authorize(app: vlcApp, window: toolbar)), .pageNotReadable)
        XCTAssertNil(reason(overridden.authorize(app: firefoxApp, window: toolbar)))
        XCTAssertFalse(cache.classification(bundle: vlc).webCapable, "overrides do not alter the bundle-path cache")

        var oldJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        oldJSON.removeValue(forKey: "webCapableBundleIDs")
        oldJSON.removeValue(forKey: "notWebCapableBundleIDs")
        let decoded = try JSONDecoder().decode(MinniConfig.self, from: JSONSerialization.data(withJSONObject: oldJSON))
        XCTAssertTrue(decoded.webCapableBundleIDs.isEmpty)
        XCTAssertTrue(decoded.notWebCapableBundleIDs.isEmpty)
        XCTAssertEqual(CaptureGate(config: decoded).checkApp(AppIdentity(bundleID: "me.proton.pass.electron", name: "Proton Pass")), .app)
    }

    func testCredentialFloorSurvivesEmptyConfigForAXOCRAndClipboard() throws {
        let gate = CaptureGate(config: MinniConfig(excludedBundleIDs: [], excludedApps: []))
        let window = WindowMetadata(title: "Vault", webAreaURLs: ["app://localhost/vault"])
        let apps = [
            AppIdentity(bundleID: "ME.PROTON.PASS.ELECTRON", name: "Unknown", webCapable: true, allowsAppSchemes: true),
            AppIdentity(bundleID: "other.app", name: "pRoToN pAsS"),
            AppIdentity(bundleID: "com.r4id4.authenticator-vault-macos", name: "obsidian")
        ]
        var reads = 0
        for app in apps {
            let decision = CaptureDecision(gate: gate, lock: MutableProbe())
            XCTAssertEqual(decision.beforeMetadata(app: app), .app)
            XCTAssertNil(try gate.capture(app: app, window: window) { _ in reads += 1; return "secret" })
            XCTAssertNil(decision.afterOCR("secret", app: app, window: window, secureFocus: false))
            XCTAssertEqual(reason(gate.authorizeClipboard(app: app, window: window, pasteboardTypes: [])), .app)
        }
        XCTAssertEqual(reads, 0)
        for name in ["1Password", "Bitwarden", "Dashlane", "KeePassXC", "Keychain Access", "Passwords",
                     "Proton Pass", "NordPass", "Enpass", "LastPass"] {
            XCTAssertEqual(gate.checkApp(AppIdentity(bundleID: "unlisted.app", name: name)), .app, name)
        }
        XCTAssertNil(gate.checkApp(AppIdentity(bundleID: "music.app", name: "Example Music Pass")))
    }

    func testUnreadablePlistFailsClosedAndElectronAppSchemesRemainAvailable() throws {
        let unreadable = try fakeBundle(schemes: nil)
        let electron = try fakeBundle(framework: "Electron Framework.framework")
        defer { try? FileManager.default.removeItem(at: unreadable); try? FileManager.default.removeItem(at: electron) }
        var cache = WebCapabilityCache()
        let unknown = cache.classification(bundle: unreadable)
        XCTAssertTrue(unknown.webCapable)
        XCTAssertFalse(unknown.allowsAppSchemes)
        try Data("not a plist".utf8).write(to: unreadable.appendingPathComponent("Contents/Info.plist"))
        var malformedCache = WebCapabilityCache()
        XCTAssertTrue(malformedCache.classification(bundle: unreadable).webCapable)
        let engine = cache.classification(bundle: electron)
        XCTAssertTrue(engine.webCapable)
        XCTAssertTrue(engine.allowsAppSchemes)
        let app = AppIdentity(bundleID: "test.electron", name: "Editor", webCapable: engine.webCapable,
                              allowsAppSchemes: engine.allowsAppSchemes)
        let gate = CaptureGate(config: MinniConfig())
        XCTAssertNil(reason(gate.authorize(app: app, window: WindowMetadata(title: "Editor", webAreaURLs: ["app://localhost/index.html"]))))
        XCTAssertNil(reason(gate.authorize(app: app, window: WindowMetadata(title: "Editor", webAreaURLs: ["vscode-webview://panel/body"]))))
        XCTAssertEqual(reason(gate.authorize(app: AppIdentity(bundleID: "test.unknown", name: "Unknown", webCapable: unknown.webCapable), window: WindowMetadata(title: "Tab", webAreaURLs: ["app://localhost/"]))), .unknownBrowserURL)
    }

    func testVSCodeFileWorkbenchIsAllowedForElectronAndGatesItsPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let areas = root.appendingPathComponent("Areas")
        try FileManager.default.createDirectory(at: areas, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = CaptureGate(config: MinniConfig(areasRoot: areas.path))
        let cursor = AppIdentity(bundleID: "com.todesktop.230313mzl4w4u92", name: "Cursor", webCapable: true, allowsAppSchemes: true)
        let workbench = "vscode-file://vscode-app/Applications/Cursor.app/Contents/Resources/app/out/vs/code/electron-sandbox/workbench/workbench.html"
        XCTAssertNil(reason(gate.authorize(app: cursor, window: WindowMetadata(title: "main.swift — example-project", webAreaURLs: [workbench]))))
        XCTAssertNil(reason(gate.authorize(app: cursor, window: WindowMetadata(title: "Editor", webAreaURLs: [workbench, "vscode-webview://panel/index.html"]))))
        let insideAreas = "vscode-file://vscode-app" + root.appendingPathComponent("areas/My%20Note.html").path
        XCTAssertEqual(reason(gate.authorize(app: cursor, window: WindowMetadata(title: "Editor", webAreaURLs: [workbench, insideAreas]))), .areas)
        XCTAssertEqual(reason(gate.authorize(app: cursor, window: WindowMetadata(title: "Editor", webAreaURLs: ["vscode-file://evil.example/workbench.html"]))), .unknownBrowserURL)
        let browser = AppIdentity(bundleID: "test.browser", name: "Browser", webCapable: true)
        XCTAssertEqual(reason(gate.authorize(app: browser, window: WindowMetadata(title: "Tab", webAreaURLs: [workbench]))), .unknownBrowserURL)
    }

    func testBrowserInternalPagesDenyWholeWindow() {
        let gate = CaptureGate(config: MinniConfig())
        for url in ["chrome://password-manager", "about:logins", "about:preferences", "edge://settings", "brave://settings", "app://localhost/index.html"] {
            let window = WindowMetadata(title: "Tab", webAreaURLs: ["https://example.org", url])
            XCTAssertEqual(reason(gate.authorize(app: browser, window: window)), .unknownBrowserURL, url)
            XCTAssertNil(CaptureDecision(gate: gate, lock: MutableProbe()).afterOCR("private", app: browser, window: window, secureFocus: false))
        }
    }

    func testT3CodeShellIsBoundToAppAndStillChecksEveryFrame() throws {
        let app = AppIdentity(bundleID: "com.t3tools.t3code", name: "T3 Code (Beta)", webCapable: true, allowsAppSchemes: true)
        let gate = CaptureGate(config: MinniConfig())
        let shell = "t3code://app/"
        let window = WindowMetadata(title: "T3", webAreaURLs: [shell])
        XCTAssertNotNil(try gate.capture(app: app, window: window) { _ in "synthetic thread" })
        XCTAssertNil(gate.checkWindow(WindowMetadata(title: "T3", webAreaURLs: [shell + "#/thread"]), app: app))
        XCTAssertEqual(gate.checkWindow(window, app: browser), .unknownBrowserURL)
        XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "T3", webAreaURLs: [shell, "https://paypal.com"]), app: app), .domain)
        for url in ["t3code://pair/", "t3code://app.evil/", "t3code://user@app/", "t3code://app:80/", "t3code://app/other"] {
            XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "T3", webAreaURLs: [shell, url]), app: app), .unknownBrowserURL, url)
        }
    }

    func testChatGPTBundledShellAllowsOnlyVerifiedPagesAndRetainsPrivacyGates() throws {
        let app = AppIdentity(bundleID: "com.openai.codex", name: "ChatGPT", webCapable: true)
        let gate = CaptureGate(config: MinniConfig())
        for url in ["app://-/index.html", "app://-/detached-window.html?initialRoute=chat#section"] {
            let window = WindowMetadata(title: "ChatGPT", webAreaURLs: [url])
            XCTAssertNil(gate.checkWindow(window, app: app), url)
            XCTAssertNotNil(try gate.capture(app: app, window: window) { _ in "synthetic chat" })
            XCTAssertEqual(reason(gate.authorize(app: app, window: window, state: .init(secureField: true))), .secureField)
            XCTAssertEqual(reason(gate.authorize(app: app, window: window, state: .init(locked: true))), .unavailableCapture)
            XCTAssertEqual(gate.checkWindow(window, app: browser), .unknownBrowserURL)
            XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "ChatGPT", webAreaURLs: [url, "https://paypal.com"]), app: app), .domain)
            XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "ChatGPT", webAreaURLs: [url], unreadableWebAreaURL: true), app: app), .unknownBrowserURL)
            XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "ChatGPT", webAreaURLs: [url], metadataComplete: false), app: app), .incompleteMetadata)
        }
        for url in ["app://fs/@fs/private/note.png", "app://localhost/index.html", "app://-:443/index.html",
                    "app://user@-/index.html", "app://-/other.html", "app://-/%69ndex.html", "vscode-webview://-/index.html"] {
            XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "ChatGPT", webAreaURLs: [url]), app: app), .unknownBrowserURL, url)
        }
        XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "ChatGPT"), app: app), .pageNotReadable)
        XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "Private Window", webAreaURLs: ["app://-/index.html"]), app: app), .privateWindow)
    }

    func testEnhancementFailureRetriesAndWebKitIDsAreRecognized() {
        var preparation = AccessibilityPreparation()
        var calls = 0
        preparation.prepare(pid: 20, enabled: true, electronOrChromium: true, now: 0) { _ in calls += 1; return .cannotComplete }
        preparation.prepare(pid: 20, enabled: true, electronOrChromium: true, now: 29) { _ in calls += 1; return .success }
        preparation.prepare(pid: 20, enabled: true, electronOrChromium: true, now: 30) { _ in calls += 1; return .success }
        preparation.prepare(pid: 20, enabled: true, electronOrChromium: true, now: 60) { _ in calls += 1; return .success }
        XCTAssertEqual(calls, 2)
        for id in ["com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.kagi.kagimacOS", "com.duckduckgo.macos.browser"] {
            XCTAssertTrue(AppIdentity(bundleID: id, name: "Browser").webCapable)
        }
    }

    func testClipboardSnapshotDropsTabSwitchAndAcceptsStableWindow() {
        let allowed = ClipboardPolicy.Snapshot(pid: 9, windowKey: 3, urls: ["https://example.org"])
        let bank = ClipboardPolicy.Snapshot(pid: 9, windowKey: 3, urls: ["https://paypal.com"])
        XCTAssertFalse(ClipboardPolicy.canAttribute(previous: bank, current: allowed, previousAllowed: false, currentAllowed: true, webCapable: true))
        XCTAssertFalse(ClipboardPolicy.canAttribute(previous: allowed, current: bank, previousAllowed: true, currentAllowed: false, webCapable: true))
        XCTAssertTrue(ClipboardPolicy.canAttribute(previous: allowed, current: allowed, previousAllowed: true, currentAllowed: true, webCapable: true))
        let empty = ClipboardPolicy.Snapshot(pid: 9, windowKey: 3, urls: [])
        XCTAssertFalse(ClipboardPolicy.canAttribute(previous: empty, current: empty, previousAllowed: true, currentAllowed: true, webCapable: true))
        XCTAssertFalse(OCRSnapshotMatch.sameWindow(before: WindowMetadata(title: "Toolbar"), after: WindowMetadata(title: "Toolbar"), webCapable: true))
    }

    func testStoreRechecksTheCaptureStateAtInsert() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let input = event("clipboard", ts: 2_000_000_000_000, text: "synthetic clipboard")
        let content = try captured(input)
        XCTAssertThrowsError(try store.insertCapturedEvent(input, content: content, state: CaptureState(secureField: true)))
        XCTAssertEqual(try store.count("events"), 0)
        XCTAssertTrue(try store.insertCapturedEvent(input, content: content, state: CaptureState()))
    }

    func testFocusBudgetExhaustionIsUnavailableNotSecure() {
        XCTAssertLessThan(Double(AXFocusCheck.messagingTimeoutSeconds), AXFocusCheck.budgetSeconds)
        final class FocusAX: AXElementSource {
            var ticks = 0.0
            func role(_ element: Int) -> String { "AXTextField" }
            func subrole(_ element: Int) -> String { "" }
            func value(_ element: Int, key: String) -> String? { XCTFail("focus check read a value"); return nil }
            func children(_ element: Int, limit: Int) -> [Int] { [] }
            func childCount(_ element: Int) -> Int? { 0 }
        }
        let source = FocusAX()
        let budget = AXCaptureBudget(limits: AXWalkBudget(maxNodes: 4, maxSeconds: 0.02), uptime: { source.ticks += 0.012; return source.ticks }, shouldStop: { false })
        XCTAssertEqual(AXFocusCheck.check(element: 1, source: source, budget: budget), .unavailable)
        XCTAssertEqual(AXFocusCheck.check(element: 1, source: source, budget: AXCaptureBudget(uptime: { 0 }, shouldStop: { false })), .safe)
    }

    func testBlobOnlyIsDeniedAndExcludedFrameHostIsShown() {
        let gate = CaptureGate(config: MinniConfig())
        let blob = WindowMetadata(title: "Tab", webAreaURLs: ["blob:https://example.org/uuid"])
        XCTAssertEqual(reason(gate.authorize(app: browser, window: blob)), .pageNotReadable)
        XCTAssertEqual(reason(gate.authorize(app: browser, window: WindowMetadata(title: "Tab", webAreaURLs: ["data:text/plain,hello"]))), .pageNotReadable)
        XCTAssertEqual(reason(gate.authorize(app: browser, window: WindowMetadata(title: "Tab", webAreaURLs: ["about:blank"]))), .pageNotReadable)
        XCTAssertNil(reason(gate.authorize(app: browser, window: WindowMetadata(title: "Tab", webAreaURLs: ["https://example.org", "blob:https://example.org/uuid"]))))
        let blocked = WindowMetadata(title: "Tab", webAreaURLs: ["https://example.org", "https://sub.paypal.com"])
        XCTAssertEqual(MenuCaptureState.excluded(.domain, app: browser, window: blocked).line, "Not capturing · sub.paypal.com is excluded")
    }

    func testCapabilityGateCoversUnlistedAppBlankAndNestedFrames() {
        let app = AppIdentity(bundleID: "dev.chromium.shell", name: "Northstar")
        let gate = CaptureGate(config: MinniConfig())
        let source = MetadataAX([
            .init(role: "AXWindow", url: nil, children: [1]),
            .init(role: "AXWebArea", url: "https://example.org", children: [2, 3]),
            .init(role: "AXWebArea", url: "about:blank", children: []),
            .init(role: "AXWebArea", url: "https://sub.paypal.com/pay", children: [])
        ])
        let metadata = AXCaptureTraversal.metadata(root: 0, source: source, budget: AXCaptureBudget(uptime: { 0 }, shouldStop: { false }))
        XCTAssertTrue(metadata.complete)
        XCTAssertEqual(reason(gate.authorize(app: app, window: WindowMetadata(title: "Public", url: metadata.primaryURL, webAreaURLs: metadata.urls))), .domain)
        XCTAssertNil(reason(gate.authorize(app: app, window: WindowMetadata(title: "Public", webAreaURLs: ["https://example.org", "about:blank", "about:srcdoc"]))))
        let electron = AppIdentity(bundleID: "dev.electron", name: "Editor", webCapable: true, allowsAppSchemes: true)
        XCTAssertNil(reason(gate.authorize(app: electron, window: WindowMetadata(title: "Public", webAreaURLs: ["app://localhost/index.html", "vscode-webview://panel/body"]))))
        XCTAssertEqual(reason(gate.authorize(app: app, window: WindowMetadata(title: "Public", webAreaURLs: ["unreadable address"]))), .unknownBrowserURL)
        XCTAssertEqual(reason(gate.authorize(app: app, window: WindowMetadata(title: "Public", webAreaURLs: ["https:paypal.com"]))), .unknownBrowserURL)
        XCTAssertEqual(source.contentReads, 0)
    }

    func testNilWebAreaURLIsDifferentFromBudgetExhaustion() {
        let app = AppIdentity(bundleID: "dev.shell", name: "Northstar")
        let source = MetadataAX([
            .init(role: "AXWindow", url: nil, children: [1]),
            .init(role: "AXWebArea", url: nil, children: [])
        ])
        let metadata = AXCaptureTraversal.metadata(root: 0, source: source, budget: AXCaptureBudget(uptime: { 0 }, shouldStop: { false }))
        XCTAssertTrue(metadata.complete)
        XCTAssertTrue(metadata.unreadableURL)
        XCTAssertEqual(reason(CaptureGate(config: MinniConfig()).authorize(app: app, window: WindowMetadata(title: "Public", unreadableWebAreaURL: metadata.unreadableURL))), .unknownBrowserURL)
        XCTAssertEqual(MenuCaptureState.excluded(.incompleteMetadata, app: app, window: WindowMetadata(title: "Public")).line, MenuCaptureState.windowTooLarge.line)
        var elapsed = 0.0
        let timed = AXCaptureTraversal.metadata(root: 0, source: source, budget: AXCaptureBudget(limits: AXWalkBudget(maxNodes: 100, maxSeconds: 0.01), uptime: { elapsed += 0.02; return elapsed }, shouldStop: { false }))
        XCTAssertFalse(timed.complete)
        XCTAssertEqual(reason(CaptureGate(config: MinniConfig()).authorize(app: app, window: WindowMetadata(title: "Public", metadataComplete: timed.complete))), .incompleteMetadata)
    }

    func testFileWebAreaUnderAreasDeniesWithDifferentCase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let areas = root.appendingPathComponent("Areas")
        try FileManager.default.createDirectory(at: areas, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = MinniConfig(areasRoot: areas.path)
        let lowerPath = root.appendingPathComponent("areas/note.md").absoluteString
        let app = AppIdentity(bundleID: "dev.editor", name: "Editor")
        XCTAssertEqual(reason(CaptureGate(config: config).authorize(app: app, window: WindowMetadata(title: "Public", webAreaURLs: [lowerPath]))), .areas)
        let embedded = "app://localhost/view?source=" + lowerPath.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        XCTAssertEqual(reason(CaptureGate(config: config).authorize(app: app, window: WindowMetadata(title: "Public", webAreaURLs: [embedded]))), .areas)
    }

    func testPreparationPrecedesFakeAXMetadataWalkAndRunsOncePerPID() {
        var preparation = AccessibilityPreparation()
        final class PreparedAX: AXElementSource {
            var enabled = false
            var readBeforeEnhancement = false
            func role(_ element: Int) -> String { element == 0 ? "AXWindow" : "AXWebArea" }
            func subrole(_ element: Int) -> String { "" }
            func value(_ element: Int, key: String) -> String? { if !enabled { readBeforeEnhancement = true }; return "https://example.org" }
            func childCount(_ element: Int) -> Int? { if !enabled { readBeforeEnhancement = true }; return element == 0 ? 1 : 0 }
            func children(_ element: Int, limit: Int) -> [Int] { if !enabled { readBeforeEnhancement = true }; return element == 0 ? [1] : [] }
        }
        let source = PreparedAX()
        var calls = 0
        preparation.prepare(pid: 17, enabled: true, electronOrChromium: true, now: 0) { _ in source.enabled = true; calls += 1; return .success }
        XCTAssertTrue(preparation.warming(pid: 17, now: 0.5))
        let metadata = AXCaptureTraversal.metadata(root: 0, source: source, budget: AXCaptureBudget(uptime: { 0 }, shouldStop: { false }))
        XCTAssertEqual(metadata.urls, ["https://example.org"])
        XCTAssertFalse(source.readBeforeEnhancement)
        preparation.prepare(pid: 17, enabled: true, electronOrChromium: true, now: 2) { _ in calls += 1; return .success }
        XCTAssertEqual(calls, 1)
        preparation.prepare(pid: 18, enabled: false, electronOrChromium: true, now: 2) { _ in calls += 1; return .success }
        XCTAssertEqual(calls, 1)
    }

    func testOCRSnapshotRejectsChangedLiveURLSetDespiteStaleMenuHost() {
        var cache = BrowserHostCache()
        cache.record(pid: 17, window: 4, urls: ["https://example.org"])
        let before = WindowMetadata(title: "Public", webAreaURLs: ["https://example.org", "about:blank"])
        let changed = WindowMetadata(title: "Public", webAreaURLs: ["https://other.org", "about:blank"])
        XCTAssertEqual(cache.host(pid: 17, window: 4, urls: []), "example.org")
        XCTAssertFalse(OCRSnapshotMatch.sameWindow(before: before, after: changed))
        XCTAssertFalse(OCRSnapshotMatch.sameWindow(before: before, after: WindowMetadata(title: "Public", unreadableWebAreaURL: true)))
        XCTAssertTrue(OCRSnapshotMatch.sameWindow(before: before, after: WindowMetadata(title: "Public", webAreaURLs: ["about:blank", "https://example.org"])))
        XCTAssertNil(reason(CaptureGate(config: MinniConfig()).authorize(app: browser, window: changed)))
    }

    func testUnreadableWebAreaDeniesAllReadKindsAndCacheCannotAuthorize() {
        let gate = CaptureGate(config: MinniConfig())
        var cache = BrowserHostCache()
        let unknown = WindowMetadata(title: "Public tab", unreadableWebAreaURL: true)
        var reads = 0
        for _ in ["ax", "ocr", "clipboard"] {
            XCTAssertEqual(reason(gate.authorize(app: browser, window: unknown)), .unknownBrowserURL)
            XCTAssertNil(try? gate.capture(app: browser, window: unknown) { _ in reads += 1; return "private" })
            XCTAssertEqual(reason(gate.authorizeClipboard(app: browser, window: unknown, pasteboardTypes: [])), .unknownBrowserURL)
        }
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(MenuCaptureState.excluded(.unknownBrowserURL, app: browser, window: unknown).line, "Not capturing · page address unknown")
        cache.record(pid: 10, window: 20, urls: ["https://paypal.com/login"])
        XCTAssertEqual(cache.host(pid: 10, window: 20, urls: []), "paypal.com")
        XCTAssertEqual(reason(gate.authorize(app: browser, window: unknown)), .unknownBrowserURL)
        XCTAssertNil(cache.host(pid: 10, window: 21, urls: []))
    }

    func testMetadataWalkCollectsTopAndEveryFrameAndDeniesExcludedFrame() {
        let source = MetadataAX([
            .init(role: "AXWindow", url: nil, children: [1]),
            .init(role: "AXWebArea", url: "https://example.org", children: [2, 3]),
            .init(role: "AXWebArea", url: "https://safe.org", children: []),
            .init(role: "AXWebArea", url: "https://sub.paypal.com/pay", children: [])
        ])
        let budget = AXCaptureBudget(uptime: { 0 }, shouldStop: { false })
        let metadata = AXCaptureTraversal.metadata(root: 0, source: source, budget: budget)
        XCTAssertTrue(metadata.complete)
        XCTAssertEqual(metadata.urls.count, 3)
        XCTAssertEqual(source.contentReads, 0)
        let window = WindowMetadata(title: "Public", url: metadata.primaryURL, webAreaURLs: metadata.urls, metadataComplete: metadata.complete)
        XCTAssertEqual(reason(CaptureGate(config: MinniConfig()).authorize(app: browser, window: window)), .domain)
        XCTAssertNil(reason(CaptureGate(config: MinniConfig()).authorize(app: browser, window: WindowMetadata(title: "Tab", webAreaURLs: ["https://example.org", "about:blank", "about:srcdoc"]))))
    }

    func testIncompleteBrowserMetadataDeniesBeforeContent() {
        let source = MetadataAX([
            .init(role: "AXWindow", url: nil, children: [1, 2]),
            .init(role: "AXWebArea", url: "https://example.org", children: []),
            .init(role: "AXWebArea", url: "https://paypal.com", children: [])
        ])
        let budget = AXCaptureBudget(limits: AXWalkBudget(maxNodes: 3, maxSeconds: 40), uptime: { 0 }, shouldStop: { false })
        let metadata = AXCaptureTraversal.metadata(root: 0, source: source, budget: budget)
        XCTAssertFalse(metadata.complete)
        let gate = CaptureGate(config: MinniConfig())
        XCTAssertEqual(reason(gate.authorize(app: browser, window: WindowMetadata(title: "Tab", url: "https://example.org", webAreaURLs: metadata.urls, metadataComplete: metadata.complete))), .incompleteMetadata)
        XCTAssertEqual(source.contentReads, 0)
    }

    func testFileURLsInFramesAndDocumentUseCanonicalAreasAndVaultFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = root.appendingPathComponent("Vault")
        let areas = vault.appendingPathComponent("Areas")
        let outside = root.appendingPathComponent("Outside")
        try FileManager.default.createDirectory(at: areas, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let link = outside.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: areas)
        var config = MinniConfig(); config.areasRoot = areas.path
        let gate = CaptureGate(config: config)
        let file = URL(fileURLWithPath: link.appendingPathComponent("note.md").path).absoluteString
        XCTAssertEqual(reason(gate.authorize(app: browser, window: WindowMetadata(title: "Tab", url: "https://example.org", webAreaURLs: [file]))), .areas)
        XCTAssertEqual(reason(gate.authorize(app: browser, window: WindowMetadata(title: "Tab", url: file, webAreaURLs: [file]))), .areas)
        XCTAssertEqual(reason(gate.authorize(app: AppIdentity(bundleID: "editor", name: "Editor"), window: WindowMetadata(title: "Note", documentPath: file))), .areas)
        XCTAssertEqual(reason(gate.authorize(app: AppIdentity(bundleID: "editor", name: "Editor"), window: WindowMetadata(title: "Note", documentPath: link.appendingPathComponent("note.md").path))), .areas)
        config.areasRoot = nil; config.obsidianVaultRoots = [vault.path]
        XCTAssertEqual(reason(CaptureGate(config: config).authorize(app: browser, window: WindowMetadata(title: "Tab", url: "https://example.org", webAreaURLs: [areas.appendingPathComponent("note.md").absoluteString]))), .areas)
    }

    func testNotificationLatchSurvivesClearDirectProbeUntilMatchingEnd() {
        let signal = CaptureStopSignal(), direct = MutableProbe()
        let combined = LatchedCaptureLockProbe(signal: signal, direct: direct)
        signal.update { $0.screensaver = true }
        XCTAssertTrue(combined.isLockedOrScreenSaving)
        direct.isLockedOrScreenSaving = false
        XCTAssertTrue(combined.isLockedOrScreenSaving)
        signal.update { $0.screensaver = false; $0.locked = true; $0.asleep = true; $0.displayAsleep = true }
        XCTAssertTrue(combined.isLockedOrScreenSaving)
        signal.update { $0.locked = false }
        XCTAssertTrue(combined.isLockedOrScreenSaving)
        signal.update { $0.asleep = false }
        XCTAssertTrue(combined.isLockedOrScreenSaving, "display sleep has a separate wake notification")
        signal.update { $0.displayAsleep = false }
        XCTAssertFalse(combined.isLockedOrScreenSaving)
        direct.isLockedOrScreenSaving = true
        XCTAssertTrue(combined.isLockedOrScreenSaving)
    }

    func testOCRResultRechecksCurrentGateAndLock() {
        let lock = MutableProbe()
        let window = WindowMetadata(title: "Tab", url: "https://example.org", webAreaURLs: ["https://example.org"])
        let initial = CaptureDecision(gate: CaptureGate(config: MinniConfig()), lock: lock)
        XCTAssertEqual(initial.afterOCR("synthetic", app: browser, window: window, secureFocus: false), "synthetic")
        var changed = MinniConfig(); changed.excludedDomains.append("example.org")
        let current = CaptureDecision(gate: CaptureGate(config: changed), lock: lock)
        XCTAssertNil(current.afterOCR("synthetic", app: browser, window: window, secureFocus: false))
        XCTAssertFalse(OCRSnapshotMatch.sameWindow(before: window, after: WindowMetadata(title: "Other", url: nil)))
        XCTAssertNil(initial.afterOCR("synthetic", app: browser, window: window, secureFocus: true))
        lock.isLockedOrScreenSaving = true
        XCTAssertNil(initial.afterOCR("synthetic", app: browser, window: window, secureFocus: false))
    }
}
