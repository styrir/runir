import Foundation
import XCTest
@testable import MinniCore

final class DesktopAuthorityRecheckTests: XCTestCase {
    private let baseTime: Int64 = 1_797_415_200_000 // 2026-12-16T10:00:00Z

    func testConsumerRegistryAuthenticateEnforcesLivePolicyAndFileSafety() throws {
        let dir = try temporary(self)
        try approveExampleClients(in: dir)
        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)

        let (approvedCloud, approvedToken) = try registry.add(
            client: "example-assistant", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Synthetic terms", reviewBy: review
        )
        let (_, builtinCloudToken) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Synthetic terms", reviewBy: review
        )
        let (hermesCloud, hermesCloudToken) = try registry.add(
            client: "hermes", provider: "openai", tiers: ["summaries"],
            local: false, termsNote: "Synthetic terms", reviewBy: review
        )
        let (_, builtinLocalToken) = try registry.add(
            client: "hermes", provider: "ollama", tiers: ["summaries", "raw"],
            local: true, termsNote: "Synthetic local", reviewBy: review
        )

        // Initially all four authenticate cleanly.
        XCTAssertEqual(try registry.authenticate(approvedToken)?.id, approvedCloud.id)
        XCTAssertNotNil(try registry.authenticate(builtinCloudToken))
        XCTAssertEqual(try registry.authenticate(hermesCloudToken)?.id, hermesCloud.id)
        XCTAssertNotNil(try registry.authenticate(builtinLocalToken))

        // 1. Withdrawing local approval in approved-clients.json must deny example-assistant
        // while leaving built-in consumers unaffected.
        try Data("[]".utf8).write(to: dir.appendingPathComponent("approved-clients.json"), options: .atomic)
        XCTAssertNil(try registry.authenticate(approvedToken), "Removed local client approval must deny authentication")
        XCTAssertNotNil(try registry.authenticate(builtinCloudToken), "Unaffected built-in cloud consumer must stay authorized")
        XCTAssertNotNil(try registry.authenticate(builtinLocalToken), "Unaffected built-in local consumer must stay authorized")

        // 2. Corrupting approved-clients.json must fail closed for locally approved clients.
        try Data("{corrupt".utf8).write(to: dir.appendingPathComponent("approved-clients.json"), options: .atomic)
        XCTAssertThrowsError(try registry.authenticate(approvedToken), "Corrupt approved-clients.json must fail closed")

        // Restore valid approved-clients.json -> example-assistant recovers.
        try approveExampleClients(in: dir)
        XCTAssertEqual(try registry.authenticate(approvedToken)?.id, approvedCloud.id)

        // 3. Tampering consumers.json to grant unapproved raw tier to cloud hermes/openai must fail policy check.
        let consumersURL = dir.appendingPathComponent("consumers.json")
        var consumers = try JSONDecoder().decode([Consumer].self, from: Data(contentsOf: consumersURL))
        consumers = consumers.map { c in
            guard c.id == hermesCloud.id else { return c }
            return Consumer(
                id: c.id, client: c.client, provider: c.provider, local: c.local,
                tiers: ["summaries", "raw"], approvedAt: c.approvedAt, reviewBy: c.reviewBy,
                termsNote: c.termsNote, policyBasis: c.policyBasis, tokenHash: c.tokenHash
            )
        }
        try JSONEncoder().encode(consumers).write(to: consumersURL, options: .atomic)
        XCTAssertNil(try registry.authenticate(hermesCloudToken), "Unapproved cloud raw tier must fail live policy validation")
        XCTAssertNotNil(try registry.authenticate(builtinCloudToken), "Unaffected consumer stays valid")

        // 4. Symlinked consumers.json must fail closed.
        let decoy = dir.appendingPathComponent("decoy-consumers.json")
        try FileManager.default.moveItem(at: consumersURL, to: decoy)
        try FileManager.default.createSymbolicLink(at: consumersURL, withDestinationURL: decoy)
        XCTAssertThrowsError(try registry.authenticate(builtinCloudToken), "Symlinked consumers.json must fail closed")
    }

    private func postMCP(
        _ handler: MCPHandler,
        token: String,
        bodyObject: Any
    ) throws -> (status: Int, text: String) {
        let body = try JSONSerialization.data(withJSONObject: bodyObject, options: [.sortedKeys])
        let headers = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n" +
            "Authorization: Bearer \(token)\r\nContent-Length: \(body.count)\r\n\r\n"
        var wire = Data(headers.utf8)
        wire.append(body)
        let reply = try XCTUnwrap(MCPHTTPServer(handler: handler).parse(wire, peer: "127.0.0.1"))
        return (reply.status, String(decoding: reply.body, as: UTF8.self))
    }

    func testMCPHandlerReloadsLiveConfigAndFailsClosedOnInvalidOrDeletedConfig() throws {
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var initialConfig = MinniConfig()
        initialConfig.ownerEmails = ["owner@example.test"]
        initialConfig.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = initialConfig }

        let store = try EventStore(directory: dir)
        let ev = EventInput(
            id: "ev-cfg-1", ts: baseTime + 60_000, app: "SynthBrowser", bundleID: "dev.synth.browser",
            windowTitle: "Config Window", kind: "ax",
            text: "cfgprobe owner@example.test peer@other.test live config payload", source: "minni"
        )
        let content = try XCTUnwrap(
            CaptureGate(config: initialConfig).capture(
                app: AppIdentity(bundleID: ev.bundleID, name: ev.app),
                window: WindowMetadata(title: ev.windowTitle),
                read: { _ in ev.text }
            )
        )
        XCTAssertTrue(try store.insertCapturedEvent(ev, content: content))

        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (_, cloudToken) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Synthetic cloud", reviewBy: review
        )
        let handler = MCPHandler(store: store, registry: registry, config: initialConfig)
        let searchReq: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "search", "arguments": ["query": "cfgprobe"]],
        ]

        // 1. Initial authorized success: owner@example.test unmasked, peer@other.test masked.
        let initial = try postMCP(handler, token: cloudToken, bodyObject: searchReq)
        XCTAssertEqual(initial.status, 200)
        XCTAssertTrue(initial.text.contains("owner@example.test"))
        XCTAssertFalse(initial.text.contains("peer@other.test"))

        // 2. Narrow ownerEmails in config.json live (without restarting handler) -> no stale contact hint.
        try DataDirectory.updateConfig(at: dir) { $0.ownerEmails = [] }
        let narrowed = try postMCP(handler, token: cloudToken, bodyObject: searchReq)
        XCTAssertEqual(narrowed.status, 200)
        XCTAssertFalse(narrowed.text.contains("owner@example.test"), "Narrowed ownerEmails must take effect immediately without restart")
        XCTAssertTrue(narrowed.text.contains("[masked:email]"))

        // 3. Corrupt config.json -> fail closed (403) with zero stale text/metadata/counts/access_log.
        let configURL = dir.appendingPathComponent("config.json")
        let validBackup = try Data(contentsOf: configURL)
        let logsBeforeInvalid = try store.count("access_log")
        try Data("{not-valid-json".utf8).write(to: configURL, options: .atomic)
        let corruptReply = try postMCP(handler, token: cloudToken, bodyObject: searchReq)
        XCTAssertEqual(corruptReply.status, 403, "Corrupt config.json must fail closed")
        XCTAssertFalse(corruptReply.text.contains("ev-cfg-1"))
        XCTAssertFalse(corruptReply.text.contains("localOnlyWithheld"))
        XCTAssertEqual(try store.count("access_log"), logsBeforeInvalid)

        // 4. Delete config.json -> fail closed (403).
        try FileManager.default.removeItem(at: configURL)
        let deletedReply = try postMCP(handler, token: cloudToken, bodyObject: searchReq)
        XCTAssertEqual(deletedReply.status, 403, "Deleted config.json must fail closed")
        XCTAssertFalse(deletedReply.text.contains("ev-cfg-1"))

        // 5. Symlink config.json -> fail closed (403).
        let decoy = dir.appendingPathComponent("decoy-config.json")
        try validBackup.write(to: decoy, options: .atomic)
        try FileManager.default.createSymbolicLink(at: configURL, withDestinationURL: decoy)
        let symlinkReply = try postMCP(handler, token: cloudToken, bodyObject: searchReq)
        XCTAssertEqual(symlinkReply.status, 403, "Symlinked config.json must fail closed")
        XCTAssertFalse(symlinkReply.text.contains("ev-cfg-1"))

        // 6. Rollback: restore valid regular config.json -> recovers cleanly to 200.
        try FileManager.default.removeItem(at: configURL)
        try validBackup.write(to: configURL, options: .atomic)
        let recovered = try postMCP(handler, token: cloudToken, bodyObject: searchReq)
        XCTAssertEqual(recovered.status, 200, "Restoring valid config.json must recover cleanly")
        XCTAssertTrue(recovered.text.contains("ev-cfg-1"))
        XCTAssertFalse(recovered.text.contains("owner@example.test"))
    }

    private static func rewriteConsumer(
        in dir: URL,
        id: String,
        transform: (Consumer) -> Consumer
    ) throws {
        let url = dir.appendingPathComponent("consumers.json")
        let list = try JSONDecoder().decode([Consumer].self, from: Data(contentsOf: url))
        let updated = list.map { $0.id == id ? transform($0) : $0 }
        try JSONEncoder().encode(updated).write(to: url, options: .atomic)
    }

    func testPreDeliveryRecheckBlocksMidRequestWithdrawalTierPolicyAndConfigChangesAcrossAllPaths() throws {
        let dir = try temporary(self)
        try approveExampleClients(in: dir)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.ownerEmails = ["owner@example.test"]
        config.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let store = try EventStore(directory: dir)
        let gate = CaptureGate(config: config)
        func capture(_ id: String, ts: Int64, text: String, title: String = "Auth Window", flags: [String] = []) throws {
            let input = EventInput(
                id: id, ts: ts, app: "SynthBrowser", bundleID: "dev.synth.browser",
                windowTitle: title, kind: "ax", text: text, source: "minni", flags: flags
            )
            let content = try XCTUnwrap(gate.capture(
                app: AppIdentity(bundleID: input.bundleID, name: input.app),
                window: WindowMetadata(title: input.windowTitle),
                read: { _ in input.text }
            ))
            XCTAssertTrue(try store.insertCapturedEvent(input, content: content))
        }

        let anchorBase = "Shared anchor context\n" + String(repeating: "background ", count: 40)
        try capture("local-anchor", ts: baseTime, text: anchorBase + "\nLOCAL_ONLY_SECRET", title: "Delta Window", flags: ["local-only"])
        try capture("allowed-delta", ts: baseTime + 1_000, text: anchorBase + "\nLOCAL_ONLY_SECRET\nrecheckprobe owner@example.test peer@other.test", title: "Delta Window")
        try capture("withheld-item", ts: baseTime + 2_000, text: "recheckprobe PRIVATE_WITHHELD_DETAIL", title: "Private", flags: ["local-only"])
        try store.insertSummary(
            id: "sum-1", start: baseTime, end: baseTime + 5_000,
            name: "Summary", text: "recheckprobe summary body", apps: ["SynthBrowser"], eventIDs: []
        )
        try store.insertConversation(id: "conv-1", name: "Chat", type: "chat", created: baseTime, updated: baseTime + 3_000, annotations: [])
        try store.insertMessage(id: "msg-vis", conversationID: "conv-1", role: "user", created: baseTime + 1_000, text: "recheckprobe chat visible", sentiment: nil)
        try store.insertMessage(id: "msg-hid", conversationID: "conv-1", role: "user", created: baseTime + 2_000, text: "recheckprobe chat private", sentiment: nil, flags: ["local-only"])

        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (_, unaffectedToken) = try registry.add(
            client: "hermes", provider: "ollama", tiers: ["summaries", "raw"],
            local: true, termsNote: "Unaffected local", reviewBy: review
        )
        let handler = MCPHandler(store: store, registry: registry)

        let affectedRequests: [(label: String, body: Any)] = [
            ("search", ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "search", "arguments": ["query": "recheckprobe"]]]),
            ("timeline", ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "timeline", "arguments": ["start": Clock.iso(baseTime), "end": Clock.iso(baseTime + 10_000)]]]),
            ("get_events", ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "get_events", "arguments": ["ids": ["allowed-delta", "local-anchor", "withheld-item"]]]]),
            ("get_conversation", ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "get_conversation", "arguments": ["id": "conv-1"]]]),
            ("tools/list", ["jsonrpc": "2.0", "id": 5, "method": "tools/list"]),
            ("batch", [
                ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "search", "arguments": ["query": "recheckprobe"]]],
                ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": "get_events", "arguments": ["ids": ["allowed-delta"]]]],
            ]),
        ]

        // 1. Mid-request consumer revocation across every search/detail/list/batch path -> 401, zero stale data/counts/anchorId/contact hints/access_log.
        for (label, body) in affectedRequests {
            let (tempConsumer, tempToken) = try registry.add(
                client: "codex", provider: "openai", tiers: ["summaries", "raw"],
                local: false, termsNote: "Temp \(label)", reviewBy: review
            )
            let logsBefore = try store.count("access_log")
            let consumerID = tempConsumer.id
            handler.beforeDeliveryHook = {
                do { try registry.revoke(consumerID) } catch { XCTFail("hook failed: \(error)") }
            }
            let reply = try postMCP(handler, token: tempToken, bodyObject: body)
            handler.beforeDeliveryHook = nil

            XCTAssertEqual(reply.status, 401, "Mid-request revocation on \(label) must return 401")
            for forbidden in ["recheckprobe", "allowed-delta", "local-anchor", "localOnlyWithheld", "nextCursor", "owner@example.test", "sum-1", "msg-vis", "get_events"] {
                XCTAssertFalse(reply.text.contains(forbidden), "Stale \(forbidden) leaked on revoked \(label): \(reply.text)")
            }
            XCTAssertEqual(try store.count("access_log"), logsBefore, "Revoked \(label) must not write stale access_log row")
        }

        // 2. Mid-request consumer expiry (reviewBy moved into the past before delivery) -> 401.
        let (expConsumer, expToken) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Expiry test", reviewBy: review
        )
        let pastISO = Clock.iso(Clock.milliseconds() - 60_000)
        handler.beforeDeliveryHook = {
            do {
                try Self.rewriteConsumer(in: dir, id: expConsumer.id) { c in
                    Consumer(id: c.id, client: c.client, provider: c.provider, local: c.local, tiers: c.tiers,
                             approvedAt: c.approvedAt, reviewBy: pastISO, termsNote: c.termsNote,
                             policyBasis: c.policyBasis, tokenHash: c.tokenHash)
                }
            } catch {
                XCTFail("hook failed: \(error)")
            }
        }
        let expiredReply = try postMCP(handler, token: expToken, bodyObject: affectedRequests[2].body)
        handler.beforeDeliveryHook = nil
        XCTAssertEqual(expiredReply.status, 401, "Mid-request expiry must return 401")
        XCTAssertFalse(expiredReply.text.contains("allowed-delta"))

        // 3. Mid-request recipient tier downgrade (raw removed) -> 403, zero stale raw events/metadata/counts.
        let (tierConsumer, tierToken) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Tier test", reviewBy: review
        )
        let logsBeforeTier = try store.count("access_log")
        handler.beforeDeliveryHook = {
            do {
                try Self.rewriteConsumer(in: dir, id: tierConsumer.id) { c in
                    Consumer(id: c.id, client: c.client, provider: c.provider, local: c.local, tiers: ["summaries"],
                             approvedAt: c.approvedAt, reviewBy: c.reviewBy, termsNote: c.termsNote,
                             policyBasis: c.policyBasis, tokenHash: c.tokenHash)
                }
            } catch {
                XCTFail("hook failed: \(error)")
            }
        }
        let tierReply = try postMCP(handler, token: tierToken, bodyObject: affectedRequests[2].body)
        handler.beforeDeliveryHook = nil
        XCTAssertEqual(tierReply.status, 403, "Mid-request tier downgrade must return 403")
        XCTAssertFalse(tierReply.text.contains("allowed-delta"))
        XCTAssertFalse(tierReply.text.contains("local-anchor"))
        XCTAssertFalse(tierReply.text.contains("localOnlyWithheld"))
        XCTAssertEqual(try store.count("access_log"), logsBeforeTier)

        // 4. Mid-request locality downgrade (local: true -> false) -> 403 (or 401 if policy invalid), zero local-only leak.
        let (locConsumer, locToken) = try registry.add(
            client: "hermes", provider: "ollama", tiers: ["summaries", "raw"],
            local: true, termsNote: "Locality test", reviewBy: review
        )
        handler.beforeDeliveryHook = {
            do {
                try Self.rewriteConsumer(in: dir, id: locConsumer.id) { c in
                    Consumer(id: c.id, client: "codex", provider: "openai", local: false, tiers: ["summaries", "raw"],
                             approvedAt: c.approvedAt, reviewBy: c.reviewBy, termsNote: c.termsNote,
                             policyBasis: c.policyBasis, tokenHash: c.tokenHash)
                }
            } catch {
                XCTFail("hook failed: \(error)")
            }
        }
        let locReply = try postMCP(handler, token: locToken, bodyObject: affectedRequests[0].body)
        handler.beforeDeliveryHook = nil
        XCTAssertEqual(locReply.status, 403, "Mid-request locality/identity change must return 403")
        XCTAssertFalse(locReply.text.contains("PRIVATE_WITHHELD_DETAIL"))

        // 5. Mid-request approved-clients.json withdrawal -> 401; unaffected consumer still returns 200.
        let (_, approvedToken) = try registry.add(
            client: "example-assistant", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Local approval test", reviewBy: review
        )
        handler.beforeDeliveryHook = {
            do {
                try Data("[]".utf8).write(to: dir.appendingPathComponent("approved-clients.json"), options: .atomic)
            } catch {
                XCTFail("hook failed: \(error)")
            }
        }
        let policyReply = try postMCP(handler, token: approvedToken, bodyObject: affectedRequests[0].body)
        handler.beforeDeliveryHook = nil
        XCTAssertEqual(policyReply.status, 401, "Mid-request approved-clients withdrawal must return 401")
        XCTAssertFalse(policyReply.text.contains("recheckprobe"))

        let unaffected = try postMCP(handler, token: unaffectedToken, bodyObject: affectedRequests[0].body)
        XCTAssertEqual(unaffected.status, 200, "Unaffected local consumer must remain authorized")
        XCTAssertTrue(unaffected.text.contains("recheckprobe"))

        // 6. Mid-request ownerEmails narrowing -> 403, zero unmasked owner@example.test contact hint.
        let (_, emailToken) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Email narrow test", reviewBy: review
        )
        handler.beforeDeliveryHook = {
            do {
                try DataDirectory.updateConfig(at: dir) { $0.ownerEmails = [] }
            } catch {
                XCTFail("hook failed: \(error)")
            }
        }
        let emailReply = try postMCP(handler, token: emailToken, bodyObject: affectedRequests[2].body)
        handler.beforeDeliveryHook = nil
        XCTAssertEqual(emailReply.status, 403, "Mid-request ownerEmails narrowing must return 403")
        XCTAssertFalse(emailReply.text.contains("owner@example.test"))
        XCTAssertFalse(emailReply.text.contains("allowed-delta"))

        // 7. Mid-request config.json corruption -> 403, zero stale data; restoring config recovers unaffected consumer.
        let configURL = dir.appendingPathComponent("config.json")
        let validConfigData = try Data(contentsOf: configURL)
        handler.beforeDeliveryHook = {
            do {
                try Data("{corrupt".utf8).write(to: configURL, options: .atomic)
            } catch {
                XCTFail("hook failed: \(error)")
            }
        }
        let corruptMidReply = try postMCP(handler, token: emailToken, bodyObject: affectedRequests[0].body)
        handler.beforeDeliveryHook = nil
        XCTAssertEqual(corruptMidReply.status, 403, "Mid-request config corruption must return 403")
        XCTAssertFalse(corruptMidReply.text.contains("recheckprobe"))

        // Rollback valid config -> active consumer recovers cleanly, withdrawn approved-client stays 401.
        try validConfigData.write(to: configURL, options: .atomic)
        let afterRollback = try postMCP(handler, token: emailToken, bodyObject: affectedRequests[0].body)
        XCTAssertEqual(afterRollback.status, 200)
        XCTAssertFalse(afterRollback.text.contains("owner@example.test"), "Narrowed ownerEmails stays masked after recovery")
        let stillWithdrawn = try postMCP(handler, token: approvedToken, bodyObject: affectedRequests[0].body)
        XCTAssertEqual(stillWithdrawn.status, 401)
    }

    func testMidBatchSecondElementRevocationWritesNoStaleAccessLogAndPermissionDeniedConfigFailsClosed() throws {
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.ownerEmails = ["owner@example.test"]
        config.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let store = try EventStore(directory: dir)
        let ev = EventInput(
            id: "ev-batch-1", ts: baseTime + 60_000, app: "SynthBrowser", bundleID: "dev.synth.browser",
            windowTitle: "Batch Window", kind: "ax", text: "batchprobe owner@example.test", source: "minni"
        )
        let content = try XCTUnwrap(CaptureGate(config: config).capture(
            app: AppIdentity(bundleID: ev.bundleID, name: ev.app),
            window: WindowMetadata(title: ev.windowTitle),
            read: { _ in ev.text }
        ))
        XCTAssertTrue(try store.insertCapturedEvent(ev, content: content))

        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (batchConsumer, batchToken) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Batch test", reviewBy: review
        )
        let handler = MCPHandler(store: store, registry: registry)

        // Revoke ONLY on the 2nd element of a 2-request batch: neither response nor access_log may commit.
        let batchCounter = LockedCounter()
        let batchConsumerID = batchConsumer.id
        handler.beforeDeliveryHook = {
            let n = batchCounter.increment()
            if n == 2 {
                do { try registry.revoke(batchConsumerID) } catch { XCTFail("hook failed: \(error)") }
            }
        }
        let logsBefore = try store.count("access_log")
        let batchBody: [Any] = [
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "search", "arguments": ["query": "batchprobe"]]],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "get_events", "arguments": ["ids": ["ev-batch-1"]]]],
        ]
        let batchReply = try postMCP(handler, token: batchToken, bodyObject: batchBody)
        handler.beforeDeliveryHook = nil
        XCTAssertEqual(batchReply.status, 401)
        XCTAssertFalse(batchReply.text.contains("ev-batch-1"))
        XCTAssertEqual(try store.count("access_log"), logsBefore, "Aborted batch must not write stale access_log rows for unreleased items")

        // chmod 000 config.json -> fail closed (403) with zero stale data or access_log; restore 0600 -> recovers.
        let (activeConsumer, activeToken) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Chmod test", reviewBy: review
        )
        let configURL = dir.appendingPathComponent("config.json")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: configURL.path)
        let deniedConfigReply = try postMCP(handler, token: activeToken, bodyObject: batchBody[0])
        XCTAssertEqual(deniedConfigReply.status, 403, "Unreadable chmod 000 config.json must fail closed")
        XCTAssertFalse(deniedConfigReply.text.contains("ev-batch-1"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)

        // Direct handler.call() also blocks mid-request revocation with zero stale access_log row.
        let directLogsBefore = try store.count("access_log")
        let activeID = activeConsumer.id
        handler.beforeDeliveryHook = {
            do { try registry.revoke(activeID) } catch { XCTFail("hook failed: \(error)") }
        }
        XCTAssertThrowsError(try handler.call("search", args: ["query": "batchprobe"], consumer: activeConsumer))
        handler.beforeDeliveryHook = nil
        XCTAssertEqual(try store.count("access_log"), directLogsBefore)
    }

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() -> Int {
            lock.withLock { value += 1; return value }
        }
    }

    /// TDD Slice 4: Locks down review-surfaced invariants:
    /// 1) Direct `MCPHandler.call` enforces `reviewBy` expiration (pre-call and mid-request).
    /// 2) JSON-RPC batch ABA widen-then-narrow (`ownerEmails`) never delivers unmasked stale contact hints.
    /// 3) `MCPHandler(store:registry:config:)` fails closed if an unreadable/symlinked `config.json` at init is
    ///    later deleted, or if a mutated `config.json` reverts to initial bytes.
    /// 4) Mid-request `consumers.json` deletion/corruption and mid-request tier downgrade on `search`/`tools/list`.
    func testDirectCallExpiryBatchABADriftAndFallbackConfigHardening() throws {
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.ownerEmails = []
        config.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let store = try EventStore(directory: dir)
        let ev = EventInput(
            id: "ev-aba-1", ts: baseTime + 60_000, app: "SynthBrowser", bundleID: "dev.synth.browser",
            windowTitle: "ABA Window", kind: "ax", text: "abaprobe owner@example.test", source: "minni"
        )
        let content = try XCTUnwrap(CaptureGate(config: config).capture(
            app: AppIdentity(bundleID: ev.bundleID, name: ev.app),
            window: WindowMetadata(title: ev.windowTitle),
            read: { _ in ev.text }
        ))
        XCTAssertTrue(try store.insertCapturedEvent(ev, content: content))

        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (cDirect, _) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Direct expiry test", reviewBy: review
        )
        let (cBatch, tBatch) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Batch ABA test", reviewBy: review
        )
        let (cTier, tTier) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Tier search test", reviewBy: review
        )
        let (cCorrupt, tCorrupt) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Corrupt consumers test", reviewBy: review
        )

        let handler = MCPHandler(store: store, registry: registry)

        // 1. Direct handler.call rejects mid-request and pre-call reviewBy expiry (with approvedAt < reviewBy < now) with 0 access_log rows.
        let directLogsBefore = try store.count("access_log")
        let directID = cDirect.id
        let twoHoursAgoISO = Clock.iso(Clock.milliseconds() - 7_200_000)
        let oneMinAgoISO = Clock.iso(Clock.milliseconds() - 60_000)
        handler.beforeDeliveryHook = {
            do {
                try Self.rewriteConsumer(in: dir, id: directID) { c in
                    Consumer(id: c.id, client: c.client, provider: c.provider, local: c.local, tiers: c.tiers,
                             approvedAt: twoHoursAgoISO, reviewBy: oneMinAgoISO,
                             termsNote: c.termsNote, policyBasis: c.policyBasis, tokenHash: c.tokenHash)
                }
            } catch {
                XCTFail("hook failed: \(error)")
            }
        }
        XCTAssertThrowsError(try handler.call("search", args: ["query": "abaprobe"], consumer: cDirect), "Direct call must fail when reviewBy expires mid-request")
        handler.beforeDeliveryHook = nil
        XCTAssertThrowsError(try handler.call("search", args: ["query": "abaprobe"], consumer: cDirect), "Direct call must fail when reviewBy is already expired")
        XCTAssertEqual(try store.count("access_log"), directLogsBefore, "Expired direct calls must write zero access_log rows")

        // 2. Batch single-snapshot invariant (ABA prevention): batch starts with ownerEmails=[] (masked).
        //    Element 1's hook widens ownerEmails=["owner@example.test"] before element 2 runs.
        //    Element 2 MUST NOT widen beyond the batch's admitted authority (ownerEmails=[]), so
        //    unmasked "owner@example.test" can never enter batch responses even if config reverts before delivery.
        let counter = LockedCounter()
        handler.beforeDeliveryHook = {
            let n = counter.increment()
            if n == 1 {
                do {
                    try DataDirectory.updateConfig(at: dir) { $0.ownerEmails = ["owner@example.test"] }
                } catch {
                    XCTFail("hook failed: \(error)")
                }
            }
        }
        let batchBody: [Any] = [
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "search", "arguments": ["query": "abaprobe"]]],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "get_events", "arguments": ["ids": ["ev-aba-1"]]]],
        ]
        let abaReply = try postMCP(handler, token: tBatch, bodyObject: batchBody)
        handler.beforeDeliveryHook = nil
        XCTAssertFalse(abaReply.text.contains("owner@example.test"), "Batch element must not widen beyond batch-admitted authority; status=\(abaReply.status), body=\(abaReply.text)")
        try DataDirectory.updateConfig(at: dir) { $0.ownerEmails = [] }

        // 3. Mid-request tier downgrade on search and tools/list must fail closed (403) with zero data/tool leakage.
        let tierID = cTier.id
        handler.beforeDeliveryHook = {
            do {
                try Self.rewriteConsumer(in: dir, id: tierID) { c in
                    Consumer(id: c.id, client: c.client, provider: c.provider, local: c.local, tiers: ["summaries"],
                             approvedAt: c.approvedAt, reviewBy: c.reviewBy, termsNote: c.termsNote,
                             policyBasis: c.policyBasis, tokenHash: c.tokenHash)
                }
            } catch {
                XCTFail("hook failed: \(error)")
            }
        }
        let tierSearch = try postMCP(handler, token: tTier, bodyObject: batchBody[0])
        handler.beforeDeliveryHook = nil
        XCTAssertEqual(tierSearch.status, 403)
        XCTAssertFalse(tierSearch.text.contains("ev-aba-1"))

        try Self.rewriteConsumer(in: dir, id: tierID) { c in
            Consumer(id: c.id, client: c.client, provider: c.provider, local: c.local, tiers: ["summaries", "raw"],
                     approvedAt: c.approvedAt, reviewBy: c.reviewBy, termsNote: c.termsNote,
                     policyBasis: c.policyBasis, tokenHash: c.tokenHash)
        }
        handler.beforeDeliveryHook = {
            do {
                try Self.rewriteConsumer(in: dir, id: tierID) { c in
                    Consumer(id: c.id, client: c.client, provider: c.provider, local: c.local, tiers: ["summaries"],
                             approvedAt: c.approvedAt, reviewBy: c.reviewBy, termsNote: c.termsNote,
                             policyBasis: c.policyBasis, tokenHash: c.tokenHash)
                }
            } catch {
                XCTFail("hook failed: \(error)")
            }
        }
        let tierTools = try postMCP(handler, token: tTier, bodyObject: ["jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": [:]])
        handler.beforeDeliveryHook = nil
        XCTAssertEqual(tierTools.status, 403)
        XCTAssertFalse(tierTools.text.contains("get_events"))

        // 4. Mid-request consumers.json corruption fails closed (401) with zero stale data or access_log.
        let consumersURL = dir.appendingPathComponent("consumers.json")
        let consumersBackup = try Data(contentsOf: consumersURL)
        defer { try? consumersBackup.write(to: consumersURL, options: .atomic) }
        let corruptLogsBefore = try store.count("access_log")
        handler.beforeDeliveryHook = {
            do {
                try Data("{corrupt-consumers".utf8).write(to: consumersURL, options: .atomic)
            } catch {
                XCTFail("hook failed: \(error)")
            }
        }
        let corruptConsumerReply = try postMCP(handler, token: tCorrupt, bodyObject: batchBody[0])
        handler.beforeDeliveryHook = nil
        try consumersBackup.write(to: consumersURL, options: .atomic)
        XCTAssertEqual(corruptConsumerReply.status, 401)
        XCTAssertFalse(corruptConsumerReply.text.contains("ev-aba-1"))
        XCTAssertEqual(try store.count("access_log"), corruptLogsBefore)

        // 5. MCPHandler(store:registry:config:) must NOT fall back to fallbackConfig when:
        //    (a) config.json was unreadable at init and later deleted;
        //    (b) config.json is mutated away from initial bytes and later reverted to initial bytes.
        let configURL = dir.appendingPathComponent("config.json")
        let originalConfigBytes = try Data(contentsOf: configURL)
        var fallback = MinniConfig()
        fallback.ownerEmails = ["owner@example.test"]

        // (a) Unreadable config.json at init -> deleted later -> must fail closed (403), NOT use fallbackConfig.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: configURL.path)
        let unreadableInitHandler = MCPHandler(store: store, registry: registry, config: fallback)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        try FileManager.default.removeItem(at: configURL)
        let deletedAfterUnreadable = try postMCP(unreadableInitHandler, token: tBatch, bodyObject: batchBody[0])
        try originalConfigBytes.write(to: configURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        XCTAssertEqual(deletedAfterUnreadable.status, 403, "Deleting a config.json that was unreadable at init must fail closed")
        XCTAssertFalse(deletedAfterUnreadable.text.contains("ev-aba-1"))

        // (b) Mutated away from initial bytes (ownerEmails: [] -> ["other@example.test"]), then reverted to initial bytes ([]):
        //     must enforce on-disk ownerEmails=[] (masked), NOT fall back to fallbackConfig (ownerEmails=["owner@example.test"]).
        let revertHandler = MCPHandler(store: store, registry: registry, config: fallback)
        try DataDirectory.updateConfig(at: dir) { $0.ownerEmails = ["other@example.test"] }
        _ = try postMCP(revertHandler, token: tBatch, bodyObject: batchBody[0])
        try originalConfigBytes.write(to: configURL, options: .atomic)
        let revertedReply = try postMCP(revertHandler, token: tBatch, bodyObject: batchBody[0])
        XCTAssertEqual(revertedReply.status, 200)
        XCTAssertFalse(revertedReply.text.contains("owner@example.test"), "Reverting disk config to initial bytes after live mutation must not re-enable stale fallbackConfig")
        XCTAssertTrue(revertedReply.text.contains("[masked:email]"))
        _ = cBatch
        _ = cCorrupt
    }
}
