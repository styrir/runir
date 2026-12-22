import Foundation
import MinniCore
import RunirSources
import os

/// The only way an error becomes words on this screen. Wording is fixed here: no system error text,
/// no file path and no internal name of the capture agent ever reaches the interface. What went wrong
/// is logged by type only, without paths or messages, which can contain either.
enum CaptureErrorText {
    private static let log = Logger(subsystem: "com.styrir.runir.companion", category: "capture")

    static let settingsUnreadable = "The capture settings could not be read, so nothing here can be changed."
    private static let captureStops = " Capture stops until the settings can be read again. The capture agent looks again every 5 seconds."
    static let settingsMissing = "The settings file is missing, so nothing here can be changed." + captureStops
    static let settingsEmpty = "The settings file is empty or cut short, so nothing here can be changed." + captureStops
    static let settingsUnknownValue = "The settings cannot be read: a saved choice has a value this version does not know, so nothing here can be changed." + captureStops
    static let settingsCannotOpen = "The settings file cannot be opened, so nothing here can be changed." + captureStops

    /// Why the settings file could not be read, in words that say what it means for capture.
    static func settingsProblem(for error: Error) -> String {
        log.error("read settings failed: \(String(describing: type(of: error)), privacy: .public)")
        switch error {
        case DecodingError.dataCorrupted(let context) where !context.codingPath.isEmpty: return settingsUnknownValue
        case DecodingError.typeMismatch(_, let context) where !context.codingPath.isEmpty: return settingsUnknownValue
        case DecodingError.dataCorrupted: return settingsEmpty
        case DecodingError.keyNotFound, is DecodingError: return settingsUnreadable + captureStops
        default: return settingsCannotOpen
        }
    }
    static let settingsNotSaved = "The change could not be saved. Your capture settings were left as they were."
    static let storeBusy = "The capture store is in use right now. Try again in a moment."
    static let storeRestoring = "The capture store is being restored, so nothing can be removed yet. Try again once the restore has finished."
    static let settingsBusy = "Another program is changing the capture settings. Nothing was changed. Try again in a moment."
    /// While the core is still trying to save: capture follows the file, so it goes on meanwhile.
    static let coreRetrying = "The settings file could not be written yet."
    static let storeUnreadable = "The capture store could not be read just now."
    /// The core can remove items from view and still be unable to clear their text from the disk. This is
    /// said in its own words, not as "did not finish": the items are gone from view, the text is not yet
    /// gone from the disk, and the owner knows what to do about it.
    static let textNotCleared = "The items were removed from view, but their text could not be cleared from the disk yet. It is not shown anywhere. Run Forget again in a little while to finish clearing it."
    static let notConfirmed = "The items were removed, but Rúnir could not confirm that every page of the store is clear of them. They are not shown anywhere. It checks again later."
    static let forgetNotFinished = "The capture store could not finish removing this activity. Some of it may still be stored. Check what is left, then try again."

    /// True for the core's "removed, but the text is not yet cleared from the disk" answer.
    static func isTextNotCleared(_ error: Error) -> Bool {
        // The core's own sentence, from the end of every Forget that cannot clear the disk.
        guard case .database(let detail)? = error as? MinniError else { return false }
        return detail.hasPrefix("The items were removed, but their text could not be cleared from the disk yet")
    }

    /// `action` names what was being done, for the log only.
    static func message(for error: Error, action: String, fallback: String = settingsNotSaved) -> String {
        log.error("\(action, privacy: .public) failed: \(String(describing: type(of: error)), privacy: .public)")
        if let known = error as? CaptureSettingsError { return known.errorDescription ?? fallback }
        if let known = error as? StoreWindowError { return known.description }
        if let known = error as? ForgetNotFinished { return known.description }
        if isTextNotCleared(error) { return textNotCleared }
        if let known = error as? MinniError {
            switch known {
            case .database(let detail), .invalid(let detail):
                if detail.hasPrefix("Forget removed the items, but could not confirm") { return notConfirmed }
                // The core says in plain words how much room it needs.
                if detail.hasPrefix("There is too little free space") { return detail }
                let lower = detail.lowercased()
                if lower.contains("held by") { return storeRestoring }
                if lower.contains("locked") || lower.contains("busy") { return storeBusy }
                if lower.contains("changing the settings") || lower.contains("settings kept changing") { return settingsBusy }
            }
            return fallback
        }
        if let known = error as? CaptureReadError {
            switch known {
            case .finishingForget: return known.description
            case .restoring: return storeRestoring
            case .openForWriting, .changedWhileReading: return storeBusy
            default: return storeUnreadable
            }
        }
        if error is DecodingError { return settingsUnreadable }
        if error is StoredActivityError { return storeUnreadable }
        return fallback
    }
}
