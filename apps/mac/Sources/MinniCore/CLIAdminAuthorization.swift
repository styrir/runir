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
    public static func requireIfNeeded(_ arguments: [String], authorizer: AdminAuthorizer) throws {
        let action: String?
        switch arguments {
        case let args where args.count >= 2 && args[0] == "consumer" && ["add", "revoke"].contains(args[1]):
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
    }
}
