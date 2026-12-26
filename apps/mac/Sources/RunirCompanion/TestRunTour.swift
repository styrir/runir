#if HOLD_CHECK
import AppKit
import RunirTestRun

/// Drives the app from inside, in a test run only, so that `scripts/check-interface-holds.sh` can check that nothing
/// holds the interface. It goes to every section in `AppSection.allCases`, so a new one is covered as it is, and does
/// what an owner does there: through the app's own menu, with mouse events and with typed text.
///
/// What it does itself it does in small parts, one to a turn of the run loop. Reading the whole window at once would
/// be a hold of its own making.
enum TourStep: Equatable {
    case press(String)
    /// Puts the keyboard in a field, by what it says while it is empty, and types.
    case type(String, into: String)
    case clear
    case submit
    /// Esc.
    case back
    case scroll
}

extension AppSection {
    /// What there is to do in a section beyond opening it and scrolling through it.
    var tour: [TourStep] {
        switch self {
        case .timeline:
            [.press("Week"), .press("Minutes with agent activity"), .press("Your minutes"), .scroll,
             .press("List view"), .scroll, .press("Previous"), .press("Next"), .press("Show strands"),
             .press("List view"), .press("Day"), .press("Show strands")]
        case .connections:
            [.press("Access history"), .scroll] + Array(repeating: .press("Show older reads"), count: 8) + [.scroll, .press("Readers")]
        case .capture:
            [.type("Invented App 2", into: "Search apps or bundle IDs"), .clear, .scroll]
        case .recollection:
            [.type("pelican", into: "What do you remember?"), .submit, .press("Show all of it"), .scroll,
             .press("Show only the part around the words"), .back, .press("Clear the search")]
        default: []
        }
    }
}

@MainActor final class TestRunTour {
    private let request: TourRequest
    private let folder: TestRunFolder
    private let watch: HoldWatch
    private let capture: CaptureModel
    private let ingest: IngestCoordinator
    private var reader: Task<Void, Never>?
    private var seen: [Seen] = []

    /// An assistive app refers to an element without keeping it. Keeping it would keep alive, and at work, every row
    /// that has been scrolled away.
    private struct Seen {
        weak var element: NSObject?
        var role = ""
        var names: [String] = []
    }

    /// Nil unless the folder asks for a tour.
    static func start(folder: TestRunFolder, watch: HoldWatch, capture: CaptureModel, ingest: IngestCoordinator) async {
        guard let request = await offMain({ folder.tourRequest() }) else { return }
        await TestRunTour(request, folder, watch, capture, ingest).run()
    }

    private init(_ request: TourRequest, _ folder: TestRunFolder, _ watch: HoldWatch, _ capture: CaptureModel, _ ingest: IngestCoordinator) {
        (self.request, self.folder, self.watch, self.capture, self.ingest) = (request, folder, watch, capture, ingest)
    }

    // MARK: The tour

    private var isReading: Bool { ingest.progress != nil || ingest.reads?.isReading == true }
    private var hasReadAll: Bool { ingest.timeline.sessions?.filesLeft == 0 }

    private func run() async {
        begin("launch")
        if let stay = request.stay.flatMap(AppSection.init) {
            await remain(in: stay)
            return await end()
        }
        await pause(2)
        // The same size each time, so that what one tour found another finds in the same place.
        await fromRunLoop { self.window.map { $0.setFrame(NSRect(origin: $0.frame.origin, size: CGSize(width: 1_360, height: 900)), display: true) } }
        if request.reader { reader = Task { await read() } }
        switch request.during {
        case .firstRead, .reading:
            await until("a read has started", 90) { self.isReading }
        case .rest:
            await until("nothing is read", 900) { !self.isReading && self.hasReadAll }
        case .forget:
            await until("nothing is read", 900) { !self.isReading && self.hasReadAll }
            await startForget()
        }
        if !request.endingOnly {
            var sections = AppSection.allCases.filter { request.only == nil || request.only == $0.rawValue }
            if request.during != .rest {
                // Other work may be over before everything has been done, so every section comes in quickly first, and
                // then those in which there is most to do.
                for section in sections { await step(section, "first look") { await self.open(section); await self.scroll() } }
                sections.sort { $0.tour.count > $1.tour.count }
            }
            // At rest twice: a section opened for the first time and one opened before do different work. One section alone once.
            for _ in 0..<(request.during == .rest && request.only == nil ? 2 : 1) { for section in sections { await visit(section) } }
            await open(AppSection.allCases[0])
        }
        reader?.cancel()
        await end()
    }

    /// In steps of two seconds, so that a hold is said to be at its time.
    private func remain(in section: AppSection) async {
        if request.reader { reader = Task { await read() } }
        await pause(0.3)
        await fromRunLoop { self.window.map { $0.setFrame(NSRect(origin: $0.frame.origin, size: CGSize(width: 1_360, height: 900)), display: true) } }
        await open(section)
        // The most that can be drawn again is a week, each time more sessions have been read. Not before that: when the
        // captured activity is there, the Timeline may begin anew with a day.
        if section == .timeline {
            let label = "Week"
            begin("\(section.title): before the sessions")
            await until("the sessions are read", 900) { self.isReading || self.hasReadAll }
            finish(busy: !hasReadAll)
            begin("\(section.title): press \(label)")
            await press(label)
            await pause(1)
            finish(busy: !hasReadAll)
        }
        var time = 0
        repeat {
            begin("\(section.title): from \(time) s of the first read")
            await pause(2)
            finish(busy: !hasReadAll)
            time += 2
        } while !hasReadAll && time < 1_800
        // What the end of the read brings.
        begin("\(section.title): after the first read")
        await pause(4)
        finish(busy: false)
        // A week has a row of seventy points for each day, and a single day is 789 high with all its projects.
        if section == .timeline, pageHeight < 900 { missed("the week was not on screen: the page is \(Int(pageHeight)) high") }
        reader?.cancel()
    }

    private func visit(_ section: AppSection) async {
        await step(section, "open") { await self.open(section) }
        await step(section, "scroll") { await self.scroll() }
        // Nothing has been read yet, or the access history is hidden until the Forget is over: nothing to press.
        guard request.during != .firstRead, !(request.during == .forget && section == .connections) else { return }
        for part in section.tour {
            switch part {
            case .press(let label):
                await step(section, "press " + label) {
                    await self.press(label)
                    await self.settle()
                }
            case .type(let text, let field): await step(section, "type") { await self.type(text, into: field) }
            case .clear:
                await step(section, "clear") {
                    await self.edit { $0.selectAll(nil); $0.insertText("", replacementRange: $0.selectedRange) }
                    await self.until("the field is empty", 5) { self.editor?.string.isEmpty == true }
                }
            case .submit:
                await step(section, "submit") {
                    await self.edit { $0.insertNewline(nil) }
                    await self.until("a moment is open", 10) { TourMark.find("Back to the results", in: self.window) != nil }
                }
            case .back:
                await step(section, "back") {
                    self.key("\u{1b}", code: 53)
                    await self.until("the moment is closed", 10) { TourMark.find("Back to the results", in: self.window) == nil }
                }
            case .scroll: await step(section, "scroll") { await self.scroll() }
            }
        }
    }

    private func step(_ section: AppSection, _ what: String, _ work: () async -> Void) async {
        let busy = { self.request.during == .forget ? self.capture.isForgetting : self.isReading }
        let before = busy()
        begin("\(section.title): \(what)")
        await work()
        await pause(1.2)
        finish(busy: before && busy())
    }

    private var name = ""
    /// Something this step was for did not happen, so it is not counted with those that covered something.
    private var hasMissed = false
    private func begin(_ what: String) {
        name = what
        hasMissed = false
        watch.note(what)
    }

    private func finish(busy: Bool) {
        let longest = watch.note("between steps")
        log("\(hasMissed ? "uncovered" : "step")\t\(name)\t\(longest.held)\t\(busy ? "busy" : "quiet")\theight \(Int(pageHeight))\tby instructions \(longest.byInstructions)")
    }

    private func log(_ line: String) {
        writing = Task { [writing, folder] in
            await writing?.value
            await offMain { folder.addToTourLog(line) }
        }
    }
    private var writing: Task<Void, Never>?

    // MARK: Acting

    private func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    @discardableResult private func until(_ what: String, _ seconds: Double, _ holds: () -> Bool) async -> Bool {
        let limit = ContinuousClock.now + .seconds(seconds)
        while !holds() {
            guard .now < limit else { missed(what); return false }
            await pause(0.1)
        }
        return true
    }

    /// Does something the way input and an assistive app's requests arrive: called by the run loop, in a turn of its
    /// own, and neither within a task nor on the main queue. An app that asks itself to quit within a task of the main
    /// actor waits for ever for another one, and work on the main queue would hold up whatever waits there behind it.
    private func fromRunLoop(_ work: @escaping @MainActor () -> Void) async {
        await withCheckedContinuation { done in
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated(work)
                done.resume()
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    private var window: NSWindow? { NSApp.windows.first { $0.canBecomeMain && $0.isVisible } }
    private var editor: NSTextView? { window?.firstResponder as? NSTextView }

    /// The largest scrolling part of the window: the page.
    private var scroller: NSScrollView? {
        var found: NSScrollView?
        func look(_ view: NSView) {
            if let scroll = view as? NSScrollView, scroll.frame.height * scroll.frame.width > (found.map { $0.frame.height * $0.frame.width } ?? 0) { found = scroll }
            view.subviews.forEach(look)
        }
        window?.contentView.map(look)
        return found
    }

    private var pageHeight: Double { Double(scroller?.documentView?.frame.height ?? 0) }

    private func choose(_ title: String) async {
        for top in NSApp.mainMenu?.items ?? [] {
            if let menu = top.submenu, let index = menu.items.firstIndex(where: { $0.title == title && $0.isEnabled && !$0.hasSubmenu }) {
                await fromRunLoop { menu.performActionForItem(at: index) }
                return
            }
        }
        missed("there is no menu item \(title)")
    }

    private func open(_ section: AppSection) async {
        let mark = "section " + section.title, before = TourMark.presses[mark, default: 0]
        await choose(section.title)
        await until("\(section.title) is on screen", 10) {
            TourMark.presses[mark, default: 0] > before && TourMark.find(mark, in: self.window) != nil
        }
    }

    /// Down the page and back, a window at a time, as far as twenty windows.
    private func scroll() async {
        guard let scroller else { missed("there is no page"); return }
        let canMove = (scroller.documentView?.frame.height ?? 0) > scroller.contentView.bounds.height + 1
        var hasMoved = false
        for down in [true, false] {
            for _ in 0..<(down ? 20 : 4) {
                var moved = false
                await fromRunLoop {
                    guard let scroller = self.scroller, let page = scroller.documentView else { return }
                    let clip = scroller.contentView, most = max(0, page.frame.height - clip.bounds.height)
                    let next = min(most, max(0, down ? clip.bounds.minY + clip.bounds.height * 0.8 : clip.bounds.minY - most / 4))
                    guard abs(next - clip.bounds.minY) >= 1 else { return }
                    clip.scroll(to: CGPoint(x: clip.bounds.minX, y: next))
                    scroller.reflectScrolledClipView(clip)
                    moved = true
                }
                if !moved { break }
                hasMoved = true
                await pause(0.1)
            }
        }
        if canMove, !hasMoved { missed("the page did not scroll") }
    }

    private func edit(_ work: @escaping @MainActor (NSTextView) -> Void) async {
        guard editor != nil else { missed("no field has the keyboard"); return }
        await fromRunLoop { self.editor.map(work) }
    }

    private func key(_ characters: String, code: UInt16) {
        guard let window else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, characters: characters,
                                               charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    /// Presses a control and waits for what that is for. That the page is as high as before says nothing: that is so
    /// after a choice of thickness, and after a click beside it.
    private func press(_ label: String) async {
        guard await until("“\(label)” is there", 60, { TourMark.find(label, in: self.window) != nil }) else { return }
        let element = request.reader ? await find(label) : nil
        if request.reader, element == nil { return }
        let ran = TourMark.presses[label, default: 0], state = TourMark.find(label, in: window)?.state ?? ""
        if request.drop != label { if let element { await press(element) } else { await click(label) } }
        await until("pressing “\(label)” did what it is for", 10) {
            TourMark.tookEffect(label, ranBefore: ran, stateBefore: state, now: TourMark.find(label, in: self.window)?.state)
        }
    }

    private func press(_ element: NSObject) async {
        let selector = Selector(("accessibilityPerformPress"))
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        var isPressed = false
        await fromRunLoop {
            if element.responds(to: selector) { isPressed = unsafeBitCast(element.method(for: selector), to: Press.self)(element, selector) }
        }
        if !isPressed { missed("it could not be pressed") }
    }

    /// Until the page has been as high for two seconds as it is then: what was pressed may have something to read.
    private func settle() async {
        var last = pageHeight, same = 0
        for _ in 0..<200 where same < 20 {
            await pause(0.1)
            same = pageHeight == last ? same + 1 : 0
            last = pageHeight
        }
    }

    /// Clicks in the middle of a control, where it is now.
    private func click(_ label: String) async {
        func place() -> CGRect? {
            guard let mark = TourMark.find(label, in: window), let page = scroller?.documentView, mark.isDescendant(of: page) else { return nil }
            return mark.convert(mark.bounds, to: page)
        }
        // A long page only guesses how high it is, so it moves while what was far away is laid out. Until it stands still.
        var last: CGRect?
        for _ in 0..<50 {
            await fromRunLoop {
                guard let scroller = self.scroller, let place = place() else { return }
                let clip = scroller.contentView
                guard place.minY < clip.bounds.minY + 10 || place.maxY > clip.bounds.maxY - 10 else { return }
                let most = max(0, self.pageHeight - clip.bounds.height)
                clip.scroll(to: CGPoint(x: clip.bounds.minX, y: min(most, max(0, place.midY - clip.bounds.height / 2))))
                scroller.reflectScrolledClipView(clip)
            }
            await pause(0.1)
            let now = place()
            if now != nil, now == last { break }
            last = now
        }
        guard let window, let mark = TourMark.find(label, in: window) else { return }
        let point = mark.convert(CGPoint(x: mark.bounds.midX, y: mark.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseDown ? 1 : 0) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    private func missed(_ what: String) {
        hasMissed = true
        log("missed\t\(name)\t\(what)")
    }

    /// `field` is what an empty field says.
    private func type(_ text: String, into field: String) async {
        await fromRunLoop {
            @MainActor func look(_ view: NSView) -> NSTextField? {
                if let found = view as? NSTextField, [found.placeholderString, found.placeholderAttributedString?.string].contains(field) { return found }
                for inner in view.subviews { if let found = look(inner) { return found } }
                return nil
            }
            if let window = self.window, let found = window.contentView.flatMap(look) { window.makeFirstResponder(found) }
        }
        guard await until("the field has the keyboard", 10, { self.editor != nil }) else { return }
        for letter in text {
            await edit { $0.insertText(String(letter), replacementRange: $0.selectedRange) }
            await pause(0.06)
        }
        await until("the field says “\(text)”", 5) { self.editor?.string == text }
    }

    // MARK: Reading the window through Accessibility

    /// Goes round and round the window, one element to a turn, as an assistive app's requests arrive.
    private func read() async {
        // VoiceOver sets this on every app it reads. Until something does, SwiftUI builds nothing for Accessibility.
        NSApp.perform(Selector(("setAccessibilityEnhancedUserInterface:")), with: true as NSNumber)
        while !Task.isCancelled {
            guard let window else { await pause(0.2); continue }
            var found: [Seen] = [], waiting = [Seen(element: window)]
            while let next = waiting.popLast(), !Task.isCancelled, found.count < 20_000 {
                await fromRunLoop {
                    guard let element = next.element else { return }
                    let names = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { Self.ask(element, $0) as? String }
                    found.append(Seen(element: element, role: Self.ask(element, "accessibilityRole") as? String ?? "", names: names))
                    waiting += (Self.ask(element, "accessibilityChildren") as? [NSObject] ?? []).reversed().map { Seen(element: $0) }
                }
            }
            if !Task.isCancelled { seen = found; rounds += 1 }
            await pause(0.15)
        }
    }
    private var rounds = 0

    private static func ask(_ element: NSObject, _ name: String) -> Any? {
        let selector = Selector((name))
        return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
    }

    private func find(_ label: String) async -> NSObject? {
        var element: NSObject?
        // What was seen before this step began may be gone.
        let round = rounds + 1
        await until("“\(label)” is there for a reader", 60) {
            guard self.rounds > round else { return false }
            element = self.seen.last { $0.names.contains(label) && ["AXButton", "AXTextField", "AXRadioButton"].contains($0.role) }?.element
            return element != nil
        }
        return element
    }

    // MARK: Forget and the end

    /// Forgets everything from the app with the most stored activity, the way the Capture screen does.
    private func startForget() async {
        await capture.reload()
        let settings = capture.settings, apps = capture.forgetApps
        let counted = await offMain {
            apps.map { app in (app, settings.matchCount(ForgetRequest(target: .app(app.bundleID), start: 0, end: .max / 2)) ?? 0) }
        }
        guard let (app, count) = counted.max(by: { $0.1 < $1.1 }), count > 0, let range = ForgetRange.everything.bounds() else {
            begin("Forget")
            missed("nothing stored is left to forget: make a new folder")
            return
        }
        log("forget\t\(app.bundleID)\t\(count)")
        capture.forget(ForgetRequest(target: .app(app.bundleID), start: range.start, end: range.end), sentence: "This removes everything stored from \(app.name).", subject: app.name)
        await pause(1)
    }

    private func end() async {
        // Found in the file afterwards, it shows that the watchdog was at work to the end.
        await fromRunLoop { self.watch.plant() }
        await pause(0.5)
        let file = folder.activity.appendingPathComponent("activity.sqlite-wal").path
        let size = await offMain { () -> off_t in
            var info = stat()
            return lstat(file, &info) == 0 ? info.st_size : 0
        }
        log("store log\t\(size)")
        log("done")
        await writing?.value
        watch.note("ending: \(request.ending.rawValue)")
        switch request.ending {
        case .menu: await choose("Quit Rúnir")
        case .window: await fromRunLoop { self.window?.performClose(nil) }
        case .windowDuringForget:
            await fromRunLoop { self.window?.performClose(nil) }
            while capture.isForgetting { await pause(0.1) }
            log("forgotten")
        // The script sends it.
        case .signal: break
        }
    }
}
#endif
