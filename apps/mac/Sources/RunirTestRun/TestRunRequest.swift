#if HOLD_CHECK
import Darwin
import Foundation

/// What `scripts/check-interface-holds.sh` asks a test run to do by itself.
public struct TourRequest: Codable, Sendable {
    public enum While: String, Codable, Sendable { case firstRead, rest, reading, forget }
    public var during: While
    /// An Accessibility reader goes through the window all the while, and buttons are found and pressed through it.
    /// Without one nothing may ask for Accessibility at all: from the first time SwiftUI pays for it until the app ends.
    /// Buttons then say themselves where they are, and are clicked there.
    public var reader: Bool
    /// How the app is ended when the tour is over.
    public enum Ending: String, Codable, Sendable { case menu, window, windowDuringForget, signal }
    public var ending: Ending
    /// Only the ending, without going anywhere.
    public var endingOnly: Bool
    /// One section alone, by its identifier, while working on it.
    public var only: String?
    /// Stay in this section, by its identifier, from the start of a first read to its end. What it shows is drawn
    /// again each time more has been read.
    public var stay: String?
    /// Presses of this name are not made. Only to show that a tour notices.
    public var drop: String?
}

/// The files of a tour, in the test run's folder. None of this is for the main thread.
extension TestRunFolder {
    private var request: URL { root.appendingPathComponent("tour.json") }
    private var log: URL { root.appendingPathComponent("tour.log") }

    public func tourRequest() -> TourRequest? {
        (try? Data(contentsOf: request)).flatMap { try? JSONDecoder().decode(TourRequest.self, from: $0) }
    }

    public func addToTourLog(_ line: String) { Self.add(line, to: log) }

    /// Adds a line to a file of the folder, never through a link.
    static func add(_ line: String, to file: URL) {
        let descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        _ = Data((line + "\n").utf8).withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
    }
}
#endif
