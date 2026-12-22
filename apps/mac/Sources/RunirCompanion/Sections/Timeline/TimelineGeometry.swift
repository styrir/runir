import CoreGraphics
import Foundation
import RunirSources

enum TimelineMeasure: String, CaseIterable {
    case owner = "Your minutes", agent = "Minutes with agent activity", both = "Both"

    /// The key to the quiet band, in the words of the chosen thickness.
    var quietKey: String {
        let missing = switch self {
        case .owner: "none of your minutes"
        case .agent: "no agent activity"
        case .both: "none of your minutes and no agent activity"
        }
        return "Tinted band = something was captured, but " + missing
    }

    func minutes(_ activity: TimelineActivity?) -> Double {
        guard let activity else { return 0 }
        let owner = self == .agent ? 0 : activity.estimatedOwnerMinutes
        let agent = self == .owner ? 0 : activity.agentMinutesTouched
        return Double(owner + agent)
    }
}

struct TimelineGeometry {
    static let width = 960.0

    static func isVisible(_ project: String, isolated: String?) -> Bool {
        isolated == nil || isolated == project
    }

    /// Two equal-duration cubic Béziers, sharing a tangent at their join.
    /// Each cubic's mean is the mean of its four controls. The shared edges
    /// are harmonic means capped at 1.25 times the smaller neighbour, so
    /// the solved middle controls stay nonnegative even beside silence.
    struct Envelope {
        let y: [Double]

        init(_ left: Double, _ value: Double, _ right: Double) {
            func edge(_ n: Double) -> Double {
                guard n > 0, value > 0 else { return 0 }
                return min(1.25 * min(n, value), 2 * n * value / (n + value))
            }
            let a = edge(left), b = edge(right)
            let rise = max(-a, min(a, (value - left) / 6))
            let fall = max(-b, min(b, (value - right) / 6))
            let c = 2 * value - (a + b) / 2 - (rise + fall) / 4
            let d = (b - a) / 4
            y = [a, a + rise, c - d, c, c + d, b + fall, b]
        }
    }

    struct Band {
        let project: String
        let x: Range<Double>
        let top: [Double]
        let bottom: [Double]
        let faint: Bool
        let agent: Bool
        let capture: Bool

        func bounds(at position: Double) -> ClosedRange<Double> {
            let fraction = (position - x.lowerBound) / (x.upperBound - x.lowerBound)
            let i = fraction < 0.5 ? 0 : 3
            let t = fraction * 2 - Double(i / 3), u = 1 - t
            func point(_ v: [Double]) -> Double {
                let left = u * v[i] + 3 * t * v[i + 1]
                let right = 3 * u * v[i + 2] + t * v[i + 3]
                return u * u * left + t * t * right
            }
            return point(top)...point(bottom)
        }
    }

    struct Ink {
        var fine = CGMutablePath()
        var bright = CGMutablePath()
        var thread = CGMutablePath()
        var capture = CGMutablePath()
        let agentDots = CGMutablePath()
        var glows: [CGPoint] = []
    }

    struct Strand {
        let active = CGMutablePath()
        var solid = Ink()
        var faint = Ink()
        var tick: CGPoint?
    }

    let extent: Range<Date>
    let height: Double
    let gaps: [(gap: TimelineGap, rect: CGRect)]
    let unloaded: CGRect?
    private let cutoff: Date
    var bands: [Band] = []
    var strands: [String: Strand] = [:]
    /// Captured time with none of the chosen measure, behind the row it belongs to.
    private(set) var quiet: [CGRect] = []
    let hatch = CGMutablePath()

    static func make(_ data: TimelineData, lanes: Bool, measure: TimelineMeasure) -> [Self] {
        let multi = data.days.count > 1
        let lanes = lanes && !multi
        let count = max(1, data.projects.count)
        let height = multi ? 70.0 : lanes ? max(300, Double(count) * 68) : 320
        let row = lanes ? height / Double(count) : height
        let columns = data.days.map { day in
            let slices = Dictionary(uniqueKeysWithValues: day.drawingSlices.map { ($0.extent.lowerBound, $0) })
            return day.drawingSlices.map { slice in
                data.projects.map { id in
                    let t = slice.extent.lowerBound
                    return Envelope(measure.minutes(slices[t.addingTimeInterval(-900)]?.projects[id]),
                                    measure.minutes(slice.projects[id]),
                                    measure.minutes(slices[t.addingTimeInterval(900)]?.projects[id]))
                }
            }
        }
        // Do not enlarge an isolated prompt to fill an otherwise empty day.
        var peak = (lanes ? 24.0 : 42.0) * (measure == .both ? 2 : 1)
        for column in columns.joined() {
            for k in 0...6 {
                let values = column.map { $0.y[k] }
                peak = max(peak, lanes ? values.max() ?? 0 : values.reduce(0, +))
            }
        }
        let scale = row * (lanes ? 0.89 : 0.67) / peak
        return zip(data.days, columns).map { day, envelopes in
            Self(day: day, data: data, columns: envelopes, height: height, row: row, scale: scale, lanes: lanes)
        }
    }

    private init(day: TimelineDay, data: TimelineData, columns: [[Envelope]], height: Double,
                 row: Double, scale: Double, lanes: Bool) {
        extent = day.extent
        cutoff = day.loadedExtent?.upperBound ?? day.extent.lowerBound
        self.height = height
        func x(_ date: Date) -> Double {
            Self.width * date.timeIntervalSince(day.extent.lowerBound) / day.extent.upperBound.timeIntervalSince(day.extent.lowerBound)
        }
        unloaded = day.unloaded.map { tail in
            let start = x(tail.lowerBound)
            return CGRect(x: start, y: 0, width: Self.width - start, height: height)
        }
        gaps = day.gaps.map { gap in
            let start = x(gap.extent.lowerBound)
            return (gap, CGRect(x: start, y: 0, width: x(gap.extent.upperBound) - start, height: height))
        }
        for (_, rect) in gaps {
            for x in stride(from: rect.minX, to: rect.maxX + height, by: 6) {
                let start = min(rect.maxX, x), end = max(rect.minX, x - height)
                hatch.move(to: CGPoint(x: start, y: x - start))
                hatch.addLine(to: CGPoint(x: end, y: x - end))
            }
        }
        for (slice, column) in zip(day.drawingSlices, columns) {
            let start = x(slice.extent.lowerBound), end = x(slice.extent.upperBound)
            let xs = (0...6).map { start + (end - start) * Double($0) / 6 }
            var stack = xs.indices.map { k in
                let swing = sin(xs[k] * 0.023) + 0.42 * sin(xs[k] * 0.043 + 1.2)
                let thickness = column.reduce(0) { $0 + $1.y[k] } * scale
                let drift = min(height * 0.11, thickness * 0.4) * swing
                return height / 2 + drift - thickness / 2
            }
            let idle = column.allSatisfy { $0.y[3] == 0 }
            if idle, !lanes ? slice.activity.captureMinutes > 0 : slice.unattributedCapture.captureMinutes > 0 {
                addQuiet(start, end, 0)
            } else if lanes {
                // Capture that belongs to a project is quiet in that project's lane alone.
                for (i, id) in data.projects.enumerated()
                where column[i].y[3] == 0 && (slice.projects[id]?.captureMinutes ?? 0) > 0 {
                    addQuiet(start, end, i, of: row)
                }
            }
            for (i, id) in data.projects.enumerated() {
                guard let activity = slice.projects[id],
                      activity.estimatedOwnerMinutes > 0 || activity.agentMinutesTouched > 0 else { continue }
                let widths = column[i].y.map { $0 * scale }
                let top = lanes ? widths.map { row * (Double(i) + 0.5) - $0 / 2 } : stack
                let bottom = zip(top, widths).map(+)
                if !lanes { stack = bottom }
                let band = Band(project: id, x: start..<end, top: top, bottom: bottom,
                                faint: activity.uncertainProject,
                                agent: activity.agentMinutesTouched > 0, capture: activity.captureMinutes > 0)
                bands.append(band)
                var strand = strands[id] ?? Strand()
                if widths[3] > 0 {
                    strand.active.addRect(CGRect(x: start, y: 0, width: end - start, height: height))
                }
                // A finish can land exactly on a slice boundary, including midnight.
                if let last = day.lastActivity[id], slice.extent.lowerBound <= last.time, last.time <= slice.extent.upperBound {
                    let point = x(last.time)
                    let bounds = band.bounds(at: point)
                    strand.tick = CGPoint(x: point, y: (bounds.lowerBound + bounds.upperBound) / 2)
                }
                if band.faint {
                    Self.trace(band, xs, i, row, into: &strand.faint)
                } else {
                    Self.trace(band, xs, i, row, into: &strand.solid)
                }
                strands[id] = strand
            }
        }
    }

    /// Adjoining quarters become one band, so no seam shows between them.
    private mutating func addQuiet(_ start: Double, _ end: Double, _ lane: Int, of row: Double? = nil) {
        let size = row ?? height
        let rect = CGRect(x: start, y: Double(lane) * size, width: end - start, height: size)
        if let i = quiet.lastIndex(where: { $0.minY == rect.minY && $0.height == rect.height && abs($0.maxX - start) < 0.001 }) {
            quiet[i] = quiet[i].union(rect)
        } else {
            quiet.append(rect)
        }
    }

    private static func trace(_ band: Band, _ xs: [Double], _ index: Int, _ row: Double, into ink: inout Ink) {
        let widths = zip(band.bottom, band.top).map(-)
        let phase = Double(index) * 2.1
        let wave = xs.map { sin($0 * 0.041 + phase) }
        func point(_ k: Int, _ f: Double, _ bend: Double) -> CGPoint {
            let fraction = f + bend * wave[k]
            return CGPoint(x: xs[k], y: band.top[k] + widths[k] * fraction)
        }
        func curve(_ path: CGMutablePath, _ f: Double, _ bend: Double) {
            path.move(to: point(0, f, bend))
            for k in [0, 3] {
                path.addCurve(to: point(k+3, f, bend), control1: point(k+1, f, bend), control2: point(k+2, f, bend))
            }
        }
        // A thread needs a ribbon. A recorded agent-only quarter gets a
        // discrete mark instead of tracing the river's empty baseline.
        guard widths[3] > 0 else {
            if band.agent {
                let p = point(3, 0.5, 0)
                ink.agentDots.addEllipse(in: CGRect(x: p.x - 1.25, y: p.y - 1.25, width: 2.5, height: 2.5))
            }
            return
        }
        let count = row > 150 ? 54 : 18
        for i in 0...count {
            let f = Double(i) / Double(count)
            curve(i.isMultiple(of: 6) ? ink.bright : ink.fine, f, 0.315 * sin(.pi * f))
        }
        if widths[3] > row * 0.07 { ink.glows.append(point(3, 0.5, 0.27)) }
        if band.agent { curve(ink.thread, 0.5, 0.27) }
        if band.capture { curve(ink.capture, 0.5, 0) }
    }

    func hit(_ point: CGPoint) -> (time: Date, project: String?) {
        let x = max(0, min(point.x, Self.width.nextDown))
        let duration = extent.upperBound.timeIntervalSince(extent.lowerBound)
        let time = extent.lowerBound.addingTimeInterval(floor(x / Self.width * duration / 300) * 300)
        if let unloaded, x >= unloaded.minX {
            return (max(cutoff, time), nil)
        }
        var closest: String?
        var distance = 5.0
        for band in bands where band.x.contains(x) {
            let bounds = band.bounds(at: x)
            let d = max(bounds.lowerBound - point.y, point.y - bounds.upperBound, 0)
            if d < distance { closest = band.project; distance = d }
        }
        return (time, closest)
    }

    func moved(_ time: Date, by steps: Int) -> Date {
        let cell = floor(time.timeIntervalSince(extent.lowerBound) / 300)
        let target = extent.lowerBound.addingTimeInterval((cell + Double(steps)) * 300)
        return max(extent.lowerBound, min(extent.upperBound.addingTimeInterval(-300), target))
    }
}
