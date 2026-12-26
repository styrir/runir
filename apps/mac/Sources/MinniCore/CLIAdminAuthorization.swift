import Foundation
import LocalAuthentication

public protocol AdminAuthorizer: Sendable {
    func authorize(_ action: String) throws
}

public struct DeviceOwnerAuthorizer: AdminAuthorizer {
    public init() {}
    public func authorize(_ action: String) throws {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            throw MinniError.invalid("Operator authentication unavailable for \(action)")
        }
        let semaphore = DispatchSemaphore(value: 0)
        let outcome = AuthorizationOutcome()
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Allow Rúnir to \(action)") { allowed, _ in
            outcome.set(allowed)
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 120) == .success, outcome.allowed else {
            throw MinniError.invalid("Operator authentication denied for \(action)")
        }
    }
}

private final class AuthorizationOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ allowed: Bool) { lock.lock(); value = allowed; lock.unlock() }
    var allowed: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

public enum CLIAdminAuthorization {
    public struct Grant {
        public let client, provider, note, review: String
        public let tiers: [String]
        public let local: Bool

        init(_ args: [String]) throws {
            func value(_ key: String) throws -> String {
                guard let i = args.firstIndex(of: key), args.indices.contains(i + 1),
                      !args[i + 1].hasPrefix("--"), !args[i + 1].isEmpty else {
                    throw MinniError.invalid("Missing \(key)")
                }
                return args[i + 1]
            }
            client = try value("--client")
            provider = try value("--provider")
            tiers = try value("--tiers").components(separatedBy: ",")
            local = args.contains("--local")
            note = try value("--terms-note")
            let deadline = try Clock.parse(value("--review-by"))
            review = Clock.iso(deadline)
            guard [client, provider].allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9._-]{1,64}/) != nil }),
                  tiers.contains("summaries"), Set(tiers).isSubset(of: ["summaries", "raw"]),
                  !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  deadline > Clock.milliseconds() else {
                throw MinniError.invalid("Invalid agent access request")
            }
        }
    }

    @discardableResult
    public static func requireIfNeeded(_ arguments: [String], authorizer: AdminAuthorizer,
                                       confirm: (Grant) -> Bool = { _ in false }) throws -> Grant? {
        let action: String?
        switch arguments {
        case let args where args.starts(with: ["consumer", "add"]):
            let grant = try Grant(args)
            guard confirm(grant) else { throw MinniError.invalid("Agent access cancelled") }
            try authorizer.authorize("grant \(grant.client) access via \(grant.provider)")
            return grant
        case let args where args.starts(with: ["consumer", "revoke"]):
            action = "change agent access"
        case let args where args.count >= 2 && args[0] == "forget" && args[1] == "clear":
            action = "clear all captures"
        case let args where args.first == "purge":
            action = "purge captures"
        case let args where args.count >= 2 && args[0] == "snapshot" && args[1] == "restore":
            action = "restore a snapshot"
        case let args where args.count >= 2 && args[0] == "snapshot" && args[1] == "discard-restore-copy":
            action = "discard a restore copy"
        default: action = nil
        }
        if let action { try authorizer.authorize(action) }
        return nil
    }
}
