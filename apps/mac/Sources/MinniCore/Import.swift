import Foundation

public struct ImportReport: Sendable, CustomStringConvertible {
    public var events = 0; public var summaries = 0; public var conversations = 0; public var messages = 0
    public var duplicates = 0; public var masked = 0; public var dropped: [String:Int] = [:]
    public var droppedByKind: [String:[String:Int]] = [:]
    public var maskedByKind: [String:Int] = [:]
    public var importedEventKinds: [String:Int] = [:]
    public var droppedEventKinds: [String:[String:Int]] = [:]
    public var maskedEventKinds: [String:Int] = [:]
    public mutating func drop(_ kind: String, _ reason: String) {
        dropped[reason,default:0] += 1
        droppedByKind[kind,default:[:]][reason,default:0] += 1
    }
    public mutating func dropEvent(_ kind: String, _ reason: String) {
        drop("events",reason)
        droppedEventKinds[kind,default:[:]][reason,default:0] += 1
    }
    public mutating func mask(_ kind: String, _ original: String) {
        if TextMask.credentials(original) != original {
            masked += 1; maskedByKind[kind,default:0] += 1
        }
    }
    public var description: String {
        "imported events=\(events) summaries=\(summaries) conversations=\(conversations) messages=\(messages) duplicates=\(duplicates) masked=\(masked) maskedByKind=\(maskedByKind) importedEventKinds=\(importedEventKinds) maskedEventKinds=\(maskedEventKinds) dropped=\(dropped) droppedByKind=\(droppedByKind) droppedEventKinds=\(droppedEventKinds)"
    }
}

public enum PiecesImporter {
    static let conversationsMaxBytes = 64 * 1024 * 1024
    private static func time(_ value: Any?) -> Int64? {
        guard let value = value as? String, !value.isEmpty else { return nil }
        return try? Clock.parse(value)
    }
    public static func run(directory: URL, store: EventStore, config: MinniConfig) throws -> ImportReport {
        // Validate inputs which can reject the whole import before the first batch commits.
        let eventsURL = directory.appendingPathComponent("workstream_events.jsonl")
        let summariesURL = directory.appendingPathComponent("workstream_summaries.jsonl")
        let conversationURL = directory.appendingPathComponent("conversations.json")
        guard FileManager.default.isReadableFile(atPath: eventsURL.path),
              FileManager.default.isReadableFile(atPath: summariesURL.path) else {
            throw MinniError.invalid("Missing or unreadable workstream import file")
        }
        var conversations: [[String:Any]] = []
        if FileManager.default.fileExists(atPath: conversationURL.path) {
            let size = try FileManager.default.attributesOfItem(atPath:conversationURL.path)[.size] as? NSNumber
            guard (size?.int64Value ?? 0) <= Int64(conversationsMaxBytes) else {
                throw MinniError.invalid("conversations.json exceeds 64 MB import limit")
            }
            let handle = try FileHandle(forReadingFrom: conversationURL)
            defer { try? handle.close() }
            guard let contents = try handle.read(upToCount: conversationsMaxBytes + 1), contents.count <= conversationsMaxBytes else {
                throw MinniError.invalid("conversations.json exceeds 64 MB import limit")
            }
            guard let parsed = try JSONSerialization.jsonObject(with: contents) as? [[String:Any]] else {
                throw MinniError.invalid("Invalid conversations JSON")
            }
            conversations = parsed
        }
        var report = ImportReport()
        let gate = CaptureGate(config: config)
        var droppedIDs = Set<String>()
        var forgottenEventIDs = Set<String>()
        var audioIDs = Set<String>()
        var eventApps: [String:String] = [:]
        try lines(at: eventsURL, store: store, onMalformedLine: { report.dropEvent("unknown","malformed") }) { line in
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String:Any],
                  let id = event["id"] as? String, !id.isEmpty else { report.dropEvent("unknown","malformed"); return }
            let rawKind = event["kind"] as? String ?? "unknown"
            let isAudio = rawKind == "native_audio"
            guard isAudio || event["urls"] == nil || event["urls"] is [String] else {
                droppedIDs.insert(id); report.dropEvent(rawKind,"malformed"); return
            }
            guard let created = time(event["created"]) ?? time(event["updated"]) else {
                droppedIDs.insert(id); report.dropEvent(rawKind,"bad-time"); return
            }
            // Check forgotten ranges BEFORE consent/exclusion gates so later app/domain exclusions
            // cannot turn a forgotten event into a "contaminated" local-only derived summary.
            if try store.isForgottenRange(start: created, end: created) {
                forgottenEventIDs.insert(id); report.dropEvent(rawKind,"forgotten"); return
            }
            let app = isAudio ? AppIdentity(bundleID:"",name:"Audio (Pieces)") : AppIdentity(bundleID: event["bundle_id"] as? String ?? "", name: event["app"] as? String ?? "")
            let urls = event["urls"] as? [String] ?? []
            let window = isAudio ? WindowMetadata(title:"") : WindowMetadata(title: event["window_title"] as? String ?? "", url: urls.first)
            if !isAudio {
                let decision = gate.authorize(app: app, window: window, allowUndecided: true)
                let extraExcluded = urls.dropFirst().compactMap { gate.checkWindow(WindowMetadata(title:window.title,url:$0),app:app) }.first
                switch decision {
                case .excluded(let reason):
                    droppedIDs.insert(id); report.dropEvent(rawKind,reason.rawValue); return
                case .allowed:
                    if let extraExcluded { droppedIDs.insert(id); report.dropEvent(rawKind,extraExcluded.rawValue); return }
                }
            }
            let kind: String
            switch event["kind"] as? String {
            case "native_ocr": kind = "ocr"
            case "native_clipboard": kind = "clipboard"
            case "native_browser": kind = "browser"
            case "native_audio": kind = "audio"
            default: droppedIDs.insert(id); report.dropEvent(rawKind,"malformed"); return
            }
            let text = event["text"] as? String ?? ""
            let readable = event["readable"] as? String ?? ""
            let audio = event["audio"] as? String ?? ""
            let original = !text.isEmpty ? text : !readable.isEmpty ? readable : kind == "audio" ? audio : ""
            report.mask("events",original)
            if TextMask.credentials(original) != original { report.maskedEventKinds[kind,default:0] += 1 }
            let flags = kind == "audio" ? ["audio", "local-only", "previously-processed-by=google,xai,openai"] : ["previously-processed-by=google,xai,openai"]
            if kind == "audio" { audioIDs.insert(id) }
            let input = EventInput(id:id,ts:created,app:app.name,bundleID:app.bundleID,windowTitle:window.title,url:window.url,kind:kind,text:original,source:"pieces-import",flags:flags)
            eventApps[id] = app.name
            do { if try store.insertImportedEvent(input) { report.events += 1; report.importedEventKinds[kind,default:0] += 1 } else { report.duplicates += 1 } }
            catch { droppedIDs.insert(id); report.dropEvent(rawKind,"malformed") }
        }
        try lines(at: summariesURL, store: store, onMalformedLine: { report.drop("summaries","malformed") }) { line in
            guard let summary = try? JSONSerialization.jsonObject(with: line) as? [String:Any],
                  let id = summary["id"] as? String, !id.isEmpty else { report.drop("summaries","malformed"); return }
            guard let start = time(summary["created"]) ?? time(summary["updated"]) else { report.drop("summaries","bad-time"); return }
            let end = time(summary["updated"]) ?? start
            let malformedEventIDs = summary["event_ids"] != nil && !(summary["event_ids"] is [String])
            let eventIDs = summary["event_ids"] as? [String] ?? []
            if try store.isForgottenRange(start: start, end: end) ||
                eventIDs.contains(where: { forgottenEventIDs.contains($0) }) ||
                store.hasForgottenEventReference(eventIDs) {
                report.drop("summaries","forgotten"); return
            }
            let contaminated = malformedEventIDs || eventIDs.contains { droppedIDs.contains($0) }
            let audioDerived = eventIDs.contains { audioIDs.contains($0) }
            var flags = ["previously-processed-by=google,xai,openai"]
            if contaminated { flags += ["contains-excluded-source","local-only"] }
            if audioDerived { flags.append("audio"); if !flags.contains("local-only") { flags.append("local-only") } }
            let annotations = summary["annotations"] as? [[String:Any]] ?? []
            let fallback = annotations.first { ($0["type"] as? String)?.uppercased() == "SUMMARY" }?["text"] as? String
            let primary = summary["summary_text"] as? String
            let original = primary.flatMap { $0.isEmpty ? nil : $0 } ?? fallback ?? ""
            report.mask("summaries",original)
            let apps = Array(Set(eventIDs.compactMap { eventApps[$0] })).sorted()
            do {
                let before = try store.count("summaries")
                try store.insertSummary(id:id,start:start,end:end,name:summary["name"] as? String ?? "",text:original,apps:apps.isEmpty ? (summary["sources"] as? [String] ?? []) : apps,eventIDs:eventIDs,flags:flags)
                if try store.count("summaries") > before { report.summaries += 1 } else { report.duplicates += 1 }
            } catch { report.drop("summaries","malformed") }
        }
        if !conversations.isEmpty {
            for chunkStart in stride(from: 0, to: conversations.count, by: 200) {
                let chunk = conversations[chunkStart..<min(chunkStart + 200, conversations.count)]
                try store.importBatch {
                    for conversation in chunk {
                        guard let id = conversation["id"] as? String, !id.isEmpty else { report.drop("conversations","malformed"); continue }
                        guard let created = time(conversation["created"]) ?? time(conversation["updated"]) else {
                            report.drop("conversations","bad-time")
                            for _ in conversation["messages"] as? [[String:Any]] ?? [] { report.drop("messages","bad-time") }
                            continue
                        }
                        let updated = time(conversation["updated"]) ?? created
                        let rawMessages = conversation["messages"] as? [[String:Any]] ?? []
                        var validCount = 0
                        var forgottenCount = 0
                        var surviving: [(id: String, role: String, created: Int64, text: String, sentiment: String?)] = []
                        var malformedCount = 0
                        for message in rawMessages {
                            guard let messageID = message["id"] as? String, !messageID.isEmpty else { malformedCount += 1; continue }
                            validCount += 1
                            let messageCreated = time(message["created"]) ?? created
                            if try store.isForgottenRange(start: messageCreated, end: messageCreated) {
                                forgottenCount += 1
                            } else {
                                surviving.append((
                                    id: messageID,
                                    role: message["role"] as? String ?? "",
                                    created: messageCreated,
                                    text: message["text"] as? String ?? "",
                                    sentiment: message["sentiment"] as? String
                                ))
                            }
                        }
                        let dropConversation = try (validCount > 0 && surviving.isEmpty) ||
                            (validCount == 0 && store.isForgottenRange(start: created, end: updated))
                        if dropConversation {
                            report.drop("conversations","forgotten")
                            for _ in 0..<malformedCount { report.drop("messages","malformed") }
                            for _ in 0..<forgottenCount { report.drop("messages","forgotten") }
                            continue
                        }
                        let annotations = forgottenCount > 0 ? [] : (conversation["annotation_texts"] as? [String] ?? [])
                        do {
                            let before = try store.count("conversations")
                            try store.insertConversation(id:id,name:conversation["name"] as? String ?? "",type:conversation["type"] as? String ?? "",created:created,updated:updated,annotations:annotations)
                            if try store.count("conversations") > before { report.conversations += 1 } else { report.duplicates += 1 }
                        } catch { report.drop("conversations","malformed"); continue }
                        for _ in 0..<malformedCount { report.drop("messages","malformed") }
                        for _ in 0..<forgottenCount { report.drop("messages","forgotten") }
                        for message in surviving {
                            report.mask("messages",message.text)
                            do {
                                let before = try store.count("messages")
                                try store.insertMessage(id:message.id,conversationID:id,role:message.role,created:message.created,text:message.text,sentiment:message.sentiment)
                                if try store.count("messages") > before { report.messages += 1 } else { report.duplicates += 1 }
                            } catch { report.drop("messages","malformed") }
                        }
                    }
                }
            }
        }
        return report
    }
    /// Bounded line reader: each batch is committed and released before more input is read.
    static func lines(at url: URL, store: EventStore, onBatch: ((Int,Int) -> Void)? = nil, onMalformedLine: (() -> Void)? = nil, consume: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var pending = Data()
        var batch: [Data] = []
        var batchBytes = 0
        var skippingOversizedLine = false
        func flush() throws {
            guard !batch.isEmpty else { return }
            onBatch?(batch.count,batchBytes)
            try store.importBatch {
                for line in batch { try autoreleasepool { try consume(line) } }
            }
            batch.removeAll(keepingCapacity: false)
            batchBytes = 0
        }
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            var offset = chunk.startIndex
            while offset < chunk.endIndex, let newline = chunk[offset...].firstIndex(of: 10) {
                if !skippingOversizedLine {
                    let segment = chunk[offset..<newline]
                    if pending.count + segment.count > 16 * 1024 * 1024 {
                        onMalformedLine?()
                    } else {
                        pending.append(contentsOf: segment)
                        if !pending.isEmpty { batch.append(pending); batchBytes += pending.count }
                    }
                }
                pending.removeAll(keepingCapacity:false)
                skippingOversizedLine = false
                offset = chunk.index(after:newline)
                if batch.count >= 1_000 || batchBytes >= 4 * 1024 * 1024 { try flush() }
            }
            if offset < chunk.endIndex && !skippingOversizedLine {
                let tail = chunk[offset...]
                if pending.count + tail.count > 16 * 1024 * 1024 {
                    onMalformedLine?()
                    pending.removeAll(keepingCapacity:false)
                    skippingOversizedLine = true
                } else { pending.append(contentsOf:tail) }
            }
        }
        if !pending.isEmpty { batch.append(pending) }
        try flush()
    }
}
