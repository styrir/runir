import Foundation
import TestSupport
import XCTest
@testable import MinniCore

final class SettingsSaveTests: XCTestCase {
    private static let newer = """
    {
      "appDecisions": {
        "dev.example.calendar": {"decision": "allow", "name": "Calendar", "decidedAt": 5, "source": "prompt", "reviewedBy": "later", "scope": {"windows": [1, null]}},
        "dev.example.chess": {"decision": "deny", "name": "Chess", "decidedAt": 6, "source": "menu", "note": "x"}
      },
      "excludedBundleIDs": [], "excludedApps": [], "excludedDomains": ["bank.example"], "ownerEmails": [],
      "futureSetting": {"mode": "strict", "limits": [1, 2.5, -3], "nested": {"on": true, "off": false, "nothing": null}},
      "flag": true, "one": 1, "ratio": 0.1, "big": 9007199254740993, "huge": 18446744073709551615, "empty": {}, "none": null, "word": "é\\n"
    }
    """
    private func folder(_ json: String) throws -> URL {
        let dir = try temporary(self)
        try Data(json.utf8).write(to: dir.appendingPathComponent("config.json"))
        return dir
    }
    private func object(_ dir: URL) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("config.json"))) as? NSDictionary)
    }

    func testUnknownKeysRoundTrip() throws {
        let dir = try folder(Self.newer), before = try object(dir)
        try DataDirectory.updateConfig(at: dir) { _ in }
        let after = try object(dir)
        for (key, value) in before { XCTAssertEqual(after[key] as? NSObject, value as? NSObject, "\(key)") }
        let text = try String(contentsOf: dir.appendingPathComponent("config.json"), encoding: .utf8)
        XCTAssertTrue(text.contains("9007199254740993") && text.contains("18446744073709551615"), "whole numbers stay exact")
        XCTAssertTrue(text.contains(#""one":1"#) && text.contains(#""flag":true"#), "1 and true stay apart")
        try DataDirectory.updateConfig(at: dir) { _ in }
        XCTAssertEqual(try object(dir), after)
    }

    func testUnknownKeysSurviveChangesAndGoWithARemovedDecision() throws {
        let dir = try folder(Self.newer)
        try DataDirectory.updateConfig(at: dir) {
            $0.setDecision(bundleID: "Dev.Example.Calendar", name: "Calendar", .deny, source: .settings, now: 9)
            $0.resetDecision(bundleID: "dev.example.chess")
            $0.excludedDomains.append("wallet.example")
        }
        let after = try object(dir), decisions = try XCTUnwrap(after["appDecisions"] as? [String: NSDictionary])
        XCTAssertEqual(Set(decisions.keys), ["dev.example.calendar"])
        XCTAssertEqual(decisions["dev.example.calendar"], ["decision": "deny", "name": "Calendar", "decidedAt": 9, "source": "settings",
                                                           "reviewedBy": "later", "scope": ["windows": [1, NSNull()]]])
        XCTAssertEqual(after["excludedDomains"] as? [String], ["bank.example", "wallet.example"])
        XCTAssertNotNil(after["futureSetting"])
    }

    /// The encoder is written out by hand; this fails if a setting is left out of it.
    func testEveryKnownSettingIsSavedUnderItsOwnName() throws {
        var config = MinniConfig(excludedBundleIDs: ["a"], excludedApps: ["b"], excludedDomains: ["c"], webCapableBundleIDs: ["d"],
                                 notWebCapableBundleIDs: ["e"], trustTopLevelWebAreaBundleIDs: ["f"], areasRoot: "/g", ownerEmails: ["h@example.test"],
                                 obsidianVaultRoots: ["/i"], strictNonWebOCR: true,
                                 appDecisions: ["j": AppDecision(decision: .deny, name: "J", decidedAt: 1, source: .menu)])
        config.enhanceAccessibilityWhenEmpty = false; config.snapshotIntervalHours = 3; config.snapshotKeep = 4
        let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? NSDictionary
        XCTAssertEqual(saved, ["excludedBundleIDs": ["a"], "excludedApps": ["b"], "excludedDomains": ["c"], "webCapableBundleIDs": ["d"],
                               "notWebCapableBundleIDs": ["e"], "trustTopLevelWebAreaBundleIDs": ["f"], "areasRoot": "/g", "ownerEmails": ["h@example.test"],
                               "obsidianVaultRoots": ["/i"], "strictNonWebOCR": true, "enhanceAccessibilityWhenEmpty": false,
                               "snapshotIntervalHours": 3, "snapshotKeep": 4,
                               "appDecisions": ["j": ["decision": "deny", "name": "J", "decidedAt": 1, "source": "menu"]]])
        XCTAssertEqual(saved?.count, Mirror(reflecting: config).children.count - 2, "all but the unknown and the absent keys")
    }

    /// The agent may take a protected folder from its environment. A process without that variable
    /// must not save an empty list in its place, nor one with it save the folder.
    func testASaveDoesNotAddKeysTheFileLacks() throws {
        let old = ProcessInfo.processInfo.environment["STYRIR_VAULT_ROOT"], vault = try temporary(self).path
        defer { if let old { setenv("STYRIR_VAULT_ROOT", old, 1) } else { unsetenv("STYRIR_VAULT_ROOT") } }
        let dir = try folder(Self.newer), keys = Set(try object(dir).allKeys as? [String] ?? []).subtracting(["none"])
        for variable in [nil, vault] {
            if let variable { setenv("STYRIR_VAULT_ROOT", variable, 1) } else { unsetenv("STYRIR_VAULT_ROOT") }
            try DataDirectory.updateConfig(at: dir) { $0.excludedDomains.append("x.example") }
            XCTAssertEqual(Set(try object(dir).allKeys as? [String] ?? []).subtracting(["none"]), keys)
        }
        let gate = CaptureGate(config: try DataDirectory.loadConfig(at: dir)), editor = AppIdentity(bundleID: "dev.editor", name: "Editor")
        XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "Note", documentPath: vault + "/note.md"), app: editor), .areas)

        // A value that is set is saved, and one that was there stays, even when it equals the default.
        try DataDirectory.updateConfig(at: dir) { $0.obsidianVaultRoots = ["/elsewhere"]; $0.areasRoot = "/areas"; $0.snapshotKeep = 3 }
        try DataDirectory.updateConfig(at: dir) { $0.snapshotKeep = 2 }
        XCTAssertEqual(try object(dir)["obsidianVaultRoots"] as? [String], ["/elsewhere"])
        XCTAssertEqual(try object(dir)["areasRoot"] as? String, "/areas")
        XCTAssertEqual(try object(dir)["snapshotKeep"] as? Int, 2)
    }

    /// Two threads of one process. `testAChangeWaitsForAnotherProcess` has two processes.
    func testTwoWritersAtOnceLoseNothing() throws {
        let dir = try folder(Self.newer)
        DispatchQueue.concurrentPerform(iterations: 2) { writer in
            for step in 0..<40 {
                do {
                    try DataDirectory.updateConfig(at: dir) {
                        if writer == 0 { $0.setDecision(bundleID: "dev.menu.\(step)", name: "M", .allow, source: .menu, now: 1) }
                        else { $0.excludedDomains.append("site\(step).example") }
                    }
                } catch { XCTFail("\(error)") }
            }
        }
        let config = try XCTUnwrap(DataDirectory.readConfig(at: dir))
        XCTAssertEqual(config.appDecisions?.count, 42)
        XCTAssertEqual(config.excludedDomains.count, 41)
        XCTAssertEqual(try object(dir)["flag"] as? Bool, true)
    }

    func testAChangeWaitsForAnotherProcess() throws {
        let dir = try folder(Self.newer), holder = childProcess(), input = Pipe(), output = Pipe()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        holder.arguments = ["-e", #"$| = 1; sysopen(D, $ARGV[0], 0) && flock(D, 2) || die; print "held\n"; <STDIN>;"#, dir.path]
        holder.standardInput = input; holder.standardOutput = output
        try holder.run()
        XCTAssertEqual(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self), "held\n")
        let saved = expectation(description: "saved")
        DispatchQueue.global().async {
            do { try DataDirectory.updateConfig(at: dir) { $0.excludedDomains = ["ours.example"] } }
            catch { XCTFail("\(error)") }
            saved.fulfill()
        }
        usleep(200_000)
        XCTAssertEqual(try DataDirectory.readConfig(at: dir)?.excludedDomains, ["bank.example"])
        try input.fileHandleForWriting.close()
        wait(for: [saved], timeout: 60)
        XCTAssertEqual(try DataDirectory.readConfig(at: dir)?.excludedDomains, ["ours.example"])
    }

    /// An editor or an older build saves without taking a turn.
    func testAWriterThatTakesNoTurnIsNotOverwritten() throws {
        let dir = try folder(Self.newer), url = dir.appendingPathComponent("config.json")
        var runs = 0
        try DataDirectory.updateConfig(at: dir) { config in
            runs += 1
            if runs == 1 {
                var other = try XCTUnwrap(DataDirectory.readConfig(at: dir))
                other.excludedDomains.append("theirs.example")
                try JSONEncoder().encode(other).write(to: url, options: .atomic)
            }
            config.excludedDomains.append("ours.example")
        }
        XCTAssertEqual(runs, 2)
        XCTAssertEqual(try DataDirectory.readConfig(at: dir)?.excludedDomains, ["bank.example", "theirs.example", "ours.example"])
    }

    func testARefusedChangeWritesNothing() throws {
        let dir = try folder(Self.newer), url = dir.appendingPathComponent("config.json"), before = try Data(contentsOf: url)
        XCTAssertThrowsError(try DataDirectory.updateConfig(at: dir) { $0.excludedDomains = []; throw MinniError.invalid("no") })
        // Another process that never lets go of its turn.
        let descriptor = open(dir.path, O_RDONLY)
        defer { close(descriptor) }
        XCTAssertEqual(fileLock(descriptor, LOCK_EX), 0)
        XCTAssertThrowsError(try DataDirectory.updateConfig(at: dir) { $0.excludedDomains = [] })
        XCTAssertEqual(fileLock(descriptor, LOCK_UN), 0)
        XCTAssertEqual(try Data(contentsOf: url), before)
        try Data("{ not json".utf8).write(to: url)
        XCTAssertThrowsError(try DataDirectory.updateConfig(at: dir) { _ in })
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{ not json")
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try DataDirectory.updateConfig(at: dir) { _ in })
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testSavingKeepsTheFilePrivateAndAddsNoOtherFile() throws {
        let dir = try folder(Self.newer), url = dir.appendingPathComponent("config.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try DataDirectory.updateConfig(at: dir) { $0.snapshotKeep = 5 }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["config.json"])
    }

    func testANumberTooLargeForADoubleIsKeptAndDoesNotHideTheSettings() throws {
        let dir = try folder(Self.newer.replacingOccurrences(of: "\"flag\": true", with: "\"flag\": true, \"later\": [1e999, -2E+400, 3.14159265358979323846, 1e-999, \"1e999\"]"))
        let url = dir.appendingPathComponent("config.json")
        XCTAssertEqual(try DataDirectory.loadConfig(at: dir).excludedDomains, ["bank.example"])
        XCTAssertNotNil(try DataDirectory.readConfig(at: dir))
        for _ in 0..<2 { try DataDirectory.updateConfig(at: dir) { $0.excludedDomains.append("x.example") } }
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains(#"[1e999,-2E+400,3.14159265358979323846,1e-999,"1e999"]"#), text)
        // An encoder that cannot keep it refuses, so that nobody saves the file without it.
        XCTAssertThrowsError(try JSONEncoder().encode(DataDirectory.loadConfig(at: dir)))
    }

    func testANewFileDoesNotSayThatThereIsNoVault() throws {
        let old = ProcessInfo.processInfo.environment["STYRIR_VAULT_ROOT"], vault = try temporary(self).path
        defer { if let old { setenv("STYRIR_VAULT_ROOT", old, 1) } else { unsetenv("STYRIR_VAULT_ROOT") } }
        unsetenv("STYRIR_VAULT_ROOT")
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        XCTAssertNil(try object(dir)["obsidianVaultRoots"])
        setenv("STYRIR_VAULT_ROOT", vault, 1)
        XCTAssertEqual(try DataDirectory.loadConfig(at: dir).obsidianVaultRoots, [vault])
        // Made by a process that knows the vault, the file says so for those that do not.
        let other = try temporary(self)
        _ = try DataDirectory.loadConfig(at: other)
        unsetenv("STYRIR_VAULT_ROOT")
        XCTAssertEqual(try DataDirectory.loadConfig(at: other).obsidianVaultRoots, [vault])
    }

    /// Creating the file needs no turn, happens once, and leaves nothing else behind.
    func testANewFileIsCreatedWhileTheTurnIsHeldAndOnlyOnce() throws {
        let dir = try temporary(self), descriptor = open(dir.path, O_RDONLY)
        defer { close(descriptor) }
        XCTAssertEqual(fileLock(descriptor, LOCK_EX), 0)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in do { _ = try DataDirectory.loadConfig(at: dir) } catch { XCTFail("\(error)") } }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)), ["config.json", "tokens"])
    }

    /// Every site of the default list, so that none can go without a test saying so.
    func testEveryDefaultSiteIsPinnedAndBlocked() {
        let sites = """
        paypal.com wise.com revolut.com stripe.com n26.com bunq.com monzo.com starlingbank.com
        chase.com bankofamerica.com wellsfargo.com citi.com capitalone.com americanexpress.com citibank.com citibankonline.com
        hsbc.com hsbc.co.uk barclays.co.uk barclays.com lloydsbank.com lloydsbank.co.uk natwest.com
        santander.com santander.co.uk bancosantander.es gruposantander.es santanderbank.com santander.de santander.pt
        ing.com ing.nl ing.de rabobank.nl abnamro.nl deutsche-bank.de db.com deutsche-bank.es deutschebank.be dbeasy.it
        commerzbank.de sparkasse.de bbva.es caixabank.es unicredit.it nordea.com nordea.fi nordea.se nordea.dk nordea.no
        danskebank.com danskebank.dk danskebank.fi danskebank.no danskebank.se danskebank.co.uk
        handelsbanken.se handelsbanken.com handelsbanken.no handelsbanken.nl handelsbanken.co.uk dnb.no
        swedbank.se swedbank.ee swedbank.lv swedbank.lt seb.se seb.ee seb.lv seb.lt
        lhv.ee luminor.ee luminor.lv luminor.lt luminorgroup.com cooppank.ee my.bank
        """.split(whereSeparator: \.isWhitespace).map(String.init)
        XCTAssertEqual(Set(PaymentDefaults.domains), Set(sites.map { $0 == "my.bank" ? "*.bank" : $0 }))
        let gate = CaptureGate(config: MinniConfig()), browser = AppIdentity(bundleID: "com.apple.Safari", name: "Safari")
        for site in sites {
            for host in [site, "login." + site] {
                XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "Accounts", webAreaURLs: ["https://\(host)/"]), app: browser), .domain, host)
            }
        }
    }

    func testDefaultSitesCoverWhereCustomersSignIn() {
        let gate = CaptureGate(config: MinniConfig()), browser = AppIdentity(bundleID: "com.apple.Safari", name: "Safari")
        for host in ["i.cooppank.ee", "online.lloydsbank.co.uk", "netbank.nordea.se", "ebank.danskebank.fi", "particulares.bancosantander.es",
                     "online.citibank.com", "bridge.luminorgroup.com", "secure.handelsbanken.se", "international.barclays.com", "lamiabanca.db.com"] {
            XCTAssertEqual(gate.checkWindow(WindowMetadata(title: "Accounts", webAreaURLs: ["https://\(host)/"]), app: browser), .domain, host)
        }
        XCTAssertEqual(Set(PaymentDefaults.domains).count, PaymentDefaults.domains.count, "no site twice")
    }
}
