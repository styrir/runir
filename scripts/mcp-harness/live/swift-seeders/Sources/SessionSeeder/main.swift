import Foundation
import RunirSources

func writeText(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

func jsonLine(_ object: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

@main
struct SessionSeeder {
    static func main() async throws {
        guard CommandLine.arguments.count >= 3 else {
            fputs("Usage: SessionSeeder <seed|add-south-hidden> <work-dir>\n", stderr)
            exit(2)
        }
        let mode = CommandLine.arguments[1]
        let outDir = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let storeDir = outDir.appendingPathComponent("store", isDirectory: true)
        let inputsDir = outDir.appendingPathComponent("inputs", isDirectory: true)
        let northID = "proj-north-handoff"
        let southID = "proj-south-handoff"
        let trustedNorth = ProjectAttribution(projectID: northID, confidence: 1.0, rule: .git)
        let trustedSouth = ProjectAttribution(projectID: southID, confidence: 1.0, rule: .git)

        if mode == "seed" {
            try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
            let store = try ActivityStore(directory: storeDir)
            try store.save(Project(id: northID, name: "North", rootFolder: "/workspace/north"))
            try store.save(Project(id: southID, name: "South", rootFolder: "/workspace/south"))

            let claudeLines = [
                try jsonLine([
                    "type": "user", "uuid": "00000000-0000-0000-0000-000000001101",
                    "sessionId": "00000000-0000-0000-0000-000000000111",
                    "timestamp": "2026-12-16T10:00:00.000Z", "isSidechain": false,
                    "cwd": "/workspace/north", "gitBranch": "main", "entrypoint": "cli",
                    "origin": ["kind": "human"],
                    "message": ["role": "user", "content": "Pause the North v2 migration. Customer A still runs an older client (3.2) that requires the legacy XML payload v2 removes."],
                ]),
                try jsonLine([
                    "type": "user", "uuid": "00000000-0000-0000-0000-000000001102",
                    "sessionId": "00000000-0000-0000-0000-000000000112",
                    "timestamp": "2026-12-17T11:00:00.000Z", "isSidechain": false,
                    "cwd": "/workspace/south", "gitBranch": "main", "entrypoint": "cli",
                    "origin": ["kind": "human"],
                    "message": ["role": "user", "content": "South v2 production deployment receipt #SOUTH-PROD-8841 verified green: customer B migrated to client 4.2 in production."],
                ]),
            ]
            try writeText(claudeLines.joined(separator: "\n") + "\n",
                          to: inputsDir.appendingPathComponent("claude/-workspace-north/s1.jsonl"))

            let codexLines = [
                try jsonLine([
                    "timestamp": "2026-12-17T14:10:00.000Z", "ordinal": 0, "type": "session_meta",
                    "payload": [
                        "id": "00000000-0000-0000-0000-000000000221",
                        "session_id": "00000000-0000-0000-0000-000000000221",
                        "timestamp": "2026-12-17T14:10:00.000Z",
                        "cwd": "/workspace/north", "originator": "T3 Code", "thread_source": "user",
                    ],
                ]),
                try jsonLine([
                    "timestamp": "2026-12-17T14:10:00.000Z", "ordinal": 1, "type": "event_msg",
                    "payload": [
                        "type": "item_completed",
                        "thread_id": "00000000-0000-0000-0000-000000000221",
                        "turn_id": "turn-0",
                        "started_at_ms": 1_797_516_600_000,
                        "completed_at_ms": 1_797_516_601_000,
                        "item": [
                            "type": "UserMessage",
                            "id": "item-north-upgrade-q",
                            "content": [["type": "Text", "text": "Any news on customer A upgrading off client 3.2 for North?"]],
                        ],
                    ],
                ]),
                try jsonLine([
                    "timestamp": "2026-12-17T14:10:12.000Z", "ordinal": 2, "type": "event_msg",
                    "payload": [
                        "type": "item_completed",
                        "thread_id": "00000000-0000-0000-0000-000000000221",
                        "turn_id": "turn-1",
                        "started_at_ms": 1_797_516_610_000,
                        "completed_at_ms": 1_797_516_612_000,
                        "item": [
                            "type": "AgentMessage",
                            "id": "item-north-upgrade-guess",
                            "content": [["type": "Text", "text": "I have not seen a deployment receipt, but I guess customer A's client upgrade probably shipped yesterday [CODEX-GUESS-UPGRADE-SHIPPED]."]],
                        ],
                    ],
                ]),
            ]
            try writeText(codexLines.joined(separator: "\n") + "\n",
                          to: inputsDir.appendingPathComponent("codex/2026/12/17/rollout-2026-12-17T14-10-00-00000000-0000-0000-0000-000000000221.jsonl"))

            let claudeAdapter = ClaudeCodeAdapter(root: inputsDir.appendingPathComponent("claude", isDirectory: true))
            for input in try claudeAdapter.inputs() {
                let batch = try claudeAdapter.read(input, after: nil)
                if !batch.records.isEmpty { try store.ingest(batch.records) }
            }
            let codexAdapter = CodexSessionAdapter(root: inputsDir.appendingPathComponent("codex", isDirectory: true))
            for input in try codexAdapter.inputs() {
                let batch = try codexAdapter.read(input, after: nil)
                if !batch.records.isEmpty { try store.ingest(batch.records) }
            }
            try store.attribute(trustedNorth, toWorkingFolder: "/workspace/north")
            try store.attribute(trustedSouth, toWorkingFolder: "/workspace/south")
            print("{\"mode\":\"seed\",\"records\":\(try store.count())}")
        } else if mode == "add-south-hidden" {
            let store = try ActivityStore(directory: storeDir)
            var hidden: [ActivityRecord] = []
            var southIds: [String] = []
            for idx in 1...20 {
                let rec = try ActivityRecord(
                    source: idx % 2 == 0 ? "codex" : "capture",
                    sourceReference: "south-hidden-\(idx)",
                    sessionID: "south-hid-\(idx)",
                    kind: idx % 2 == 0 ? .agentTurn : .screenText,
                    detail: nil,
                    startMs: 1_797_520_000_000 + Int64(idx * 1000),
                    endMs: 1_797_520_000_000 + Int64(idx * 1000),
                    workingFolder: "/workspace/south",
                    branch: "main", startedFrom: nil, appName: nil, appID: nil, windowTitle: nil, address: nil, original: nil,
                    promptOrigin: nil, isAutomatedPrompt: false,
                    text: "South hidden upgrade customer A client receipt #SOUTH-PROD-8841 #SOUTH-MUTATED-9999 row \(idx)",
                    withholding: [], sourceRevision: nil
                )
                hidden.append(rec)
                southIds.append(rec.id)
            }
            try store.ingest(hidden)
            try store.attribute(trustedSouth, toRecordIDs: southIds)
            print("{\"mode\":\"add-south-hidden\",\"added\":\(hidden.count)}")
        } else {
            fputs("Unknown mode: \(mode)\n", stderr)
            exit(2)
        }
    }
}
