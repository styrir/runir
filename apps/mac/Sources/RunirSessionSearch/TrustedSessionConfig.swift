import Darwin
import Foundation
import RunirSources

public enum TrustedSessionConfigError: Error, Equatable {
    case unreadable(String)
    case untrustedFile(String)
    case invalidSchema(String)
}

private struct TrustedSessionDaemonConfig: Decodable {
    let storeDirectory: String
    let refSecretHex: String
    let grants: [SessionSearchGrant]
    let revokedGrantIDs: [String]?
    let forbiddenTokenHashes: [String]?
    let enabled: Bool?
    let readEnabled: Bool?
    let checksAllowed: Bool?
    let readerAvailable: Bool?
}

/// Live trusted configuration loader for `runir-session-searchd`.
/// Pins the validated parent directory fd at startup and opens the config file via
/// `openat(..., O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)` on every reload, enforcing
/// owner-only `0600`-compatible permissions (`(mode & 0o077) == 0`), strict JSON key allowlists
/// (refusing simulated clocks and test-control keys), non-widening startup ceilings, and fail-closed
/// error handling without bypassing real filesystem `background-checks-allowed` state.
public final class TrustedSessionConfigLoader: @unchecked Sendable {
    private static let maxConfigBytes: Int64 = 256 * 1024
    private static let allowedTopLevelKeys: Set<String> = [
        "storeDirectory",
        "refSecretHex",
        "grants",
        "revokedGrantIDs",
        "forbiddenTokenHashes",
        "enabled",
        "readEnabled",
        "checksAllowed",
        "readerAvailable",
    ]
    private static let allowedGrantKeys: Set<String> = [
        "grantID",
        "tokenSha256",
        "userID",
        "client",
        "provider",
        "locality",
        "logicalProject",
        "macProjectID",
        "allowedSources",
        "expiresAtMs",
        "ownerEmails",
        "allowSearch",
        "allowRead",
        "scope",
        "projects",
    ]

    public let configURL: URL
    public let storeURL: URL
    public let policy: SessionGrantPolicy
    public let cipher: SessionReferenceCipher

    private let parentDirFD: Int32
    private let configFileName: String
    private let startupStoreDirectory: String
    private let startupRefSecretHex: String
    private let startupEnabled: Bool
    private let startupReadEnabled: Bool
    private let startupChecksAllowedCeiling: Bool
    private let startupReaderAvailableCeiling: Bool

    private let reloadLock = NSLock()
    private let stateLock = NSLock()
    private weak var boundService: SessionSearchService?
    private var liveEnabled: Bool
    private var liveChecksAllowedCap: Bool
    private var liveReaderAvailable: Bool

    public init(configURL: URL) throws {
        let parentURL = configURL.deletingLastPathComponent()
        let fileName = configURL.lastPathComponent
        guard !fileName.isEmpty, fileName != ".", fileName != ".." else {
            throw TrustedSessionConfigError.untrustedFile("invalid config filename")
        }
        let dirFD = try Self.openTrustedParentDirectory(parentURL)
        do {
            let initial = try Self.readAndDecode(parentFD: dirFD, fileName: fileName)
            let policy = try SessionGrantPolicy(
                grants: initial.grants,
                forbiddenTokenHashes: Set(initial.forbiddenTokenHashes ?? []),
                revokedGrantIDs: Set(initial.revokedGrantIDs ?? [])
            )
            let cipher = try SessionReferenceCipher(secretHex: initial.refSecretHex)

            self.parentDirFD = dirFD
            self.configFileName = fileName
            self.configURL = configURL
            self.startupStoreDirectory = initial.storeDirectory
            self.startupRefSecretHex = initial.refSecretHex
            self.startupEnabled = initial.enabled ?? true
            self.startupReadEnabled = initial.readEnabled ?? false
            self.startupChecksAllowedCeiling = initial.checksAllowed ?? true
            self.startupReaderAvailableCeiling = initial.readerAvailable ?? true
            self.storeURL = URL(fileURLWithPath: initial.storeDirectory, isDirectory: true)
            self.policy = policy
            self.cipher = cipher
            self.liveEnabled = self.startupEnabled
            self.liveChecksAllowedCap = self.startupChecksAllowedCeiling
            self.liveReaderAvailable = self.startupReaderAvailableCeiling
        } catch {
            close(dirFD)
            throw error
        }
    }

    deinit {
        close(parentDirFD)
    }

    public func makeService() -> SessionSearchService {
        let service = SessionSearchService(
            storeDirectory: storeURL,
            policy: policy,
            cipher: cipher,
            enabled: startupEnabled,
            readEnabled: startupReadEnabled,
            refreshPolicy: { [self] in
                self.reload()
            }
        )
        stateLock.withLock {
            self.boundService = service
        }
        return service
    }

    /// Reloads the trusted configuration file live without restart. Never widens authority beyond
    /// startup invariants; fails closed on any file, schema, or invariant error.
    @discardableResult
    public func reload() -> Bool {
        reloadLock.withLock {
            guard let reloaded = try? Self.readAndDecode(parentFD: parentDirFD, fileName: configFileName),
                  reloaded.storeDirectory == startupStoreDirectory,
                  reloaded.refSecretHex == startupRefSecretHex else {
                policy.failClosed()
                return false
            }
            let applied = policy.applyReload(
                grants: reloaded.grants,
                revokedGrantIDs: Set(reloaded.revokedGrantIDs ?? []),
                forbiddenTokenHashes: Set(reloaded.forbiddenTokenHashes ?? [])
            )
            guard applied else {
                return false
            }
            let (service, effectiveEnabled, effectiveReadEnabled) = stateLock.withLock { () -> (SessionSearchService?, Bool, Bool) in
                // If `enabled` was rolled back to `false`, omitting `"enabled"` on a later write does not silently re-enable it.
                let nextEnabled = startupEnabled && (reloaded.enabled ?? liveEnabled)
                let nextReadEnabled = startupReadEnabled && (reloaded.readEnabled ?? false)
                liveEnabled = nextEnabled
                liveChecksAllowedCap = startupChecksAllowedCeiling && (reloaded.checksAllowed ?? true)
                liveReaderAvailable = startupReaderAvailableCeiling && (reloaded.readerAvailable ?? true)
                return (boundService, nextEnabled, nextReadEnabled)
            }
            service?.setEnabled(effectiveEnabled)
            service?.setReadEnabled(effectiveReadEnabled)
            return true
        }
    }

    /// Computes live reader context without ever allowing `config.json` to override a missing
    /// `background-checks-allowed` file to `true`.
    public func currentReaderContext() -> SessionReaderContext {
        let (checksCap, readerAvailable) = stateLock.withLock {
            (liveChecksAllowedCap, liveReaderAvailable)
        }
        let realChecksAllowed = ActivityStore.areBackgroundChecksAllowed(in: storeURL)
        return SessionReaderContext(
            checksAllowed: checksCap && realChecksAllowed,
            readerAvailable: readerAvailable
        )
    }

    private static func openTrustedParentDirectory(_ dirURL: URL) throws -> Int32 {
        let fd = open(dirURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            throw TrustedSessionConfigError.unreadable("cannot open config parent directory (errno=\(errno))")
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            close(fd)
            throw TrustedSessionConfigError.unreadable("cannot stat config parent directory")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            close(fd)
            throw TrustedSessionConfigError.untrustedFile("config parent is not a directory")
        }
        guard st.st_uid == geteuid() else {
            close(fd)
            throw TrustedSessionConfigError.untrustedFile("config parent directory must be owned by effective user")
        }
        guard (st.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            close(fd)
            throw TrustedSessionConfigError.untrustedFile("config parent directory must not be group- or world-writable")
        }
        return fd
    }

    private static func readTrustedData(parentFD: Int32, fileName: String) throws -> Data {
        let fd = openat(parentFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                throw TrustedSessionConfigError.untrustedFile("config file must not be a symlink")
            }
            throw TrustedSessionConfigError.unreadable("cannot open config file (errno=\(err))")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw TrustedSessionConfigError.unreadable("cannot stat config file")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw TrustedSessionConfigError.untrustedFile("config path must be a regular file")
        }
        guard st.st_uid == geteuid() else {
            throw TrustedSessionConfigError.untrustedFile("config file must be owned by effective user")
        }
        // Require owner-only permissions (0600-compatible) because config holds `refSecretHex` and grant hashes.
        guard (st.st_mode & (S_IRWXG | S_IRWXO)) == 0 else {
            throw TrustedSessionConfigError.untrustedFile("config file must not have group or other permissions")
        }
        guard st.st_size >= 0, st.st_size <= maxConfigBytes else {
            throw TrustedSessionConfigError.invalidSchema("config file size out of bounds")
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
                if Int64(data.count) > maxConfigBytes {
                    throw TrustedSessionConfigError.invalidSchema("config file size exceeded limit during read")
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw TrustedSessionConfigError.unreadable("failed reading config file")
            }
        }
        return data
    }

    private static func readAndDecode(parentFD: Int32, fileName: String) throws -> TrustedSessionDaemonConfig {
        let data = try readTrustedData(parentFD: parentFD, fileName: fileName)
        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw TrustedSessionConfigError.invalidSchema("config file is not valid JSON")
        }
        guard let root = rawObj as? [String: Any] else {
            throw TrustedSessionConfigError.invalidSchema("config root must be a JSON object")
        }
        for key in root.keys {
            guard allowedTopLevelKeys.contains(key) else {
                throw TrustedSessionConfigError.invalidSchema("disallowed config key: \(key)")
            }
        }
        guard let rawGrants = root["grants"] as? [Any] else {
            throw TrustedSessionConfigError.invalidSchema("grants must be an array")
        }
        for item in rawGrants {
            guard let grantObj = item as? [String: Any] else {
                throw TrustedSessionConfigError.invalidSchema("each grant must be a JSON object")
            }
            for key in grantObj.keys {
                guard allowedGrantKeys.contains(key) else {
                    throw TrustedSessionConfigError.invalidSchema("disallowed grant key: \(key)")
                }
            }
        }
        do {
            return try JSONDecoder().decode(TrustedSessionDaemonConfig.self, from: data)
        } catch {
            throw TrustedSessionConfigError.invalidSchema("failed decoding trusted config")
        }
    }
}
