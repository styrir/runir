import Foundation
import RunirReaderLink
import Security
import ServiceManagement

/// What macOS offers for one login item. Tests stand in for this and never reach the real one.
protocol LoginItem: Sendable {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister(completionHandler: @escaping @Sendable (Error?) -> Void)
}

/// The reader's launch agent in this app, at Contents/Library/LaunchAgents. Asked anew each time, so nothing is kept.
struct BundledReader: LoginItem {
    private var service: SMAppService { .agent(plistName: "com.styrir.runir.reader.plist") }
    var status: SMAppService.Status { service.status }
    func register() throws { try service.register() }
    func unregister(completionHandler: @escaping @Sendable (Error?) -> Void) {
        service.unregister(completionHandler: completionHandler)
    }
}

/// Registration through macOS, and the reader's own word about whether it runs. The calls wait for other processes,
/// so each is async and runs on no actor.
struct RegisteredReader: BackgroundReadingService {
    /// The folder `runir-reader --login` works on. Only its lock file and the reader's words are looked at.
    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/Runir/Activity", directoryHint: .isDirectory)

    private let item: any LoginItem
    private let monitor: ReaderMonitor

    init(item: any LoginItem, folder: URL) {
        self.item = item
        monitor = ReaderMonitor(directory: folder)
    }

    var status: SMAppService.Status { get async { item.status } }
    func register() async throws { try item.register() }
    func unregister(completion: @escaping @Sendable (Error?) -> Void) async { item.unregister(completionHandler: completion) }
    func sample() async throws -> (programMark: UInt32?, loginAnswered: ContinuousClock.Instant?) {
        let seen = try await monitor.sample()
        return (seen.login?.programMark, seen.loginAnswered)
    }
}

extension BackgroundReading {
    /// The controller for the app that was launched, or nil: "Not available in this build".
    /// Reads the app's signature from the disk, so it runs off the main thread. Asks macOS nothing about login items.
    @concurrent static func forLaunch(of app: URL, arguments: [String], usesDefaultFolder: Bool,
                                      defaults: sending UserDefaults) async -> BackgroundReading? {
        guard !arguments.contains("--test-run"), isSignedWithIdentity(app) else { return nil }
        return BackgroundReading(service: RegisteredReader(item: BundledReader(), folder: RegisteredReader.folder), defaults: defaults,
                                 app: app, isAdHoc: false, usesDefaultFolder: usesDefaultFolder)
    }

    /// An ad hoc signature carries no certificate. Whether macOS accepts the identity is for macOS to say.
    private static func isSignedWithIdentity(_ app: URL) -> Bool {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certificates = (info as? [CFString: Any])?[kSecCodeInfoCertificates] as? [Any] else { return false }
        return !certificates.isEmpty
    }
}
