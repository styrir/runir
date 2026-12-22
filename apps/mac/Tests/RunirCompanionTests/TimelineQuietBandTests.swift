import CoreGraphics
import Foundation
import SwiftUI
import Testing
import TestSupport
@testable import RunirSources
@testable import RunirCompanion

/// What the Timeline draws where something was captured but the chosen thickness is zero.
/// These look at the drawn picture, because a stray line is something only the picture shows.
@Suite(.limited) @MainActor struct TimelineQuietBandTests {
    private let start = Date(timeIntervalSince1970: 0)

    private func event(_ project: String?, _ minute: Int, _ kind: ActivityKind) throws -> ActivityRecord {
        var record = try ActivityRecord(source: "test", sourceReference: "\(project ?? "none")-\(minute)-\(kind)",
                                        kind: kind, startMs: Int64(minute) * 60_000)
        if let project { record.project = ProjectAttribution(projectID: project, confidence: 1) }
        return record
    }

    /// Unattributed capture 00:00–02:00 and 12:15–12:30, a prompt and a reply in "a" at 12:00 and a
    /// prompt alone at 12:15, capture that belongs to "b" 18:00–18:40, and nothing read in after 22:00.
    private func day() throws -> TimelineDay {
        var records = try [event("a", 720, .ownerTurn), event("a", 721, .agentTurn), event("a", 735, .ownerTurn)]
        for minute in Array(stride(from: 0, to: 120, by: 5)) + [735, 740, 745] {
            records.append(try event(nil, minute, .screenText))
        }
        for minute in stride(from: 1080, to: 1120, by: 5) { records.append(try event("b", minute, .screenText)) }
        var builder = StretchBuilder(timeZone: .gmt)
        try builder.replace(range: start..<start.addingTimeInterval(86400), with: records)
        return builder.day(containing: start, asOf: start.addingTimeInterval(22 * 3600))
    }

    /// The drawn colours, column by column, at one pixel per point.
    private struct Picture {
        let width: Int, height: Int
        let pixels: [UInt32]

        /// The column at a time of day, over a part of the height.
        func column(_ hour: Double, _ part: Range<Double> = 0..<1) -> [UInt32] {
            let x = Int(hour / 24 * Double(width))
            let rows = Int(part.lowerBound * Double(height))..<Int(part.upperBound * Double(height))
            return rows.map { pixels[$0 * width + x] }
        }
    }

    private func draw(_ geometry: TimelineGeometry, _ data: TimelineData) throws -> Picture {
        let width = Int(TimelineGeometry.width), height = Int(geometry.height)
        let renderer = ImageRenderer(content: TimelinePlot(geometry: geometry, data: data, isolated: nil, cursor: .constant(nil),
                                                           hover: { _, _ in }, select: { _, _ in })
            .frame(width: TimelineGeometry.width).background(Theme.canvas))
        let image = try #require(renderer.cgImage)
        var pixels = [UInt32](repeating: 0, count: width * height)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                                 bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return Picture(width: width, height: height, pixels: pixels)
    }

    @Test(arguments: TimelineMeasure.allCases, ["river", "lanes", "week"])
    func capturedTimeWithoutTheMeasureIsAPlainBandAndNeverALine(measure: TimelineMeasure, drawing: String) throws {
        let day = try day()
        let data = TimelineData(days: drawing == "week" ? [day, day] : [day])
        #expect(data.projects == ["a", "b"])
        let geometry = TimelineGeometry.make(data, lanes: drawing == "lanes", measure: measure)[0]
        let picture = try draw(geometry, data)

        // One flat colour from top to bottom: a line anywhere in the row would be a second colour.
        let quiet = Set(picture.column(1.1))
        #expect(quiet.count == 1, "00:00–02:00 holds captures only")
        // Not the plain shade of time that is not loaded, nor the hatching of a gap, nor bare canvas.
        let notLoaded = Set(picture.column(23.1))
        let hatched = Set(picture.column(6.1))
        #expect(notLoaded.count == 1 && hatched.count > 1)
        #expect(quiet.isDisjoint(with: notLoaded) && quiet.isDisjoint(with: hatched))

        // Pointing at the band still finds its five minutes, and belongs to no project.
        let hit = geometry.hit(CGPoint(x: 1.1 / 24 * TimelineGeometry.width, y: geometry.height / 2))
        #expect(hit.time == start.addingTimeInterval(65 * 60) && hit.project == nil)
        #expect(day.slices.first { $0.extent.contains(hit.time) }?.unattributedCapture.details.contains("1 capture min") == true)

        // Where the measure has a value there is a ribbon, and where it has none there is not.
        #expect(Set(picture.column(12.13)).count > 2, "a ribbon at 12:00")
        let next = Set(picture.column(12.38))
        #expect(measure == .agent ? next == quiet : next.count > 2, "12:15 has owner minutes and no agent minutes")

        // Capture that belongs to a project is the same band, in that project's own lane.
        if drawing == "lanes" {
            #expect(Set(picture.column(18.6, 0.52..<1)) == quiet)
            #expect(Set(picture.column(18.6, 0..<0.48)).count > 1, "the other lane only has a hatched gap there")
        } else {
            #expect(Set(picture.column(18.6)) == quiet)
        }
    }

    @Test func theKeySaysWhatTheBandIsForTheChosenThickness() {
        #expect(TimelineMeasure.allCases.map(\.quietKey) == [
            "Tinted band = something was captured, but none of your minutes",
            "Tinted band = something was captured, but no agent activity",
            "Tinted band = something was captured, but none of your minutes and no agent activity",
        ])
    }

    @Test func countsOfAThousandOrMoreAreGrouped() throws {
        // A reply that runs all day, split so that no single one is too long to count as work.
        let records = try (0..<8).map { part in
            var record = try ActivityRecord(source: "test", sourceReference: "\(part)", sessionID: "s\(part)", kind: .agentTurn,
                                            startMs: Int64(part) * 10_800_000, endMs: Int64(part + 1) * 10_800_000)
            record.project = ProjectAttribution(projectID: "a", confidence: 1)
            return record
        }
        var builder = StretchBuilder(timeZone: .gmt)
        try builder.replace(range: start..<start.addingTimeInterval(86400), with: records)
        let day = builder.day(containing: start)
        let grouped = NumberFormatter.localizedString(from: 1440, number: .decimal)
        #expect(day.activeMinutesLabel == grouped + " min")
        let summary = TimelineData(days: [day]).summary
        #expect(summary.contains(grouped + " min with recorded events"))
        #expect(summary.contains(grouped + " minutes with agent activity"))
        #expect(day.stretches.first?.activity.details.contains(grouped + " minutes with agent activity") == true)
    }
}
