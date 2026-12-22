import SwiftUI
import RunirSources

extension TimelineData {
    /// Captured time without the chosen measure: a flat tint, so it is neither a ribbon, the hatching
    /// of a gap nor the shade of time that is not loaded.
    static let quietTint = Theme.Strand.unattributed.color.opacity(0.13)

    func color(_ id: String) -> Color {
        switch id {
        case "other": Theme.Strand.other.color
        case "unattributed": Theme.Strand.unattributed.color
        default: Theme.Strand.project(colorSlots[id] ?? 0)
        }
    }
}

/// A layer per project. Hover only changes compositing and the cursor.
private struct SilkLayer: View, @preconcurrency Equatable {
    let strand: TimelineGeometry.Strand
    let color: Color
    let height: Double

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.strand.solid.fine === rhs.strand.solid.fine && lhs.color == rhs.color && lhs.height == rhs.height
    }

    var body: some View {
        Canvas(colorMode: .nonLinear) { context, size in
            context.scaleBy(x: size.width / TimelineGeometry.width, y: 1)
            context.blendMode = .plusLighter
            var ribbon = context
            ribbon.clip(to: Path(strand.active))
            func draw(_ ink: TimelineGeometry.Ink, _ opacity: Double) {
                context.fill(Path(ink.agentDots), with: .color(color.opacity(0.72 * opacity)))
                let radius = min(66, height / 2)
                let glow = Gradient(colors: [color.opacity(0.070 * opacity), color.opacity(0)])
                for p in ink.glows {
                    let rect = CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius)
                    ribbon.fill(Path(rect), with: .radialGradient(glow, center: p, startRadius: 0, endRadius: radius))
                }
                ribbon.stroke(Path(ink.fine), with: .color(color.opacity(0.27 * opacity)), lineWidth: 0.58)
                ribbon.stroke(Path(ink.bright), with: .color(color.opacity(0.68 * opacity)), lineWidth: 0.86)
                ribbon.stroke(Path(ink.capture), with: .color(color.opacity(0.5 * opacity)), lineWidth: 1.2)
                ribbon.stroke(Path(ink.thread), with: .color(color.opacity(0.78 * opacity)), lineWidth: 1.5)
                ribbon.stroke(Path(ink.thread), with: .color(Theme.ink.opacity(0.45 * opacity)), lineWidth: 0.7)
            }
            draw(strand.solid, 1)
            draw(strand.faint, 0.52)
            if let p = strand.tick {
                var mark = Path()
                mark.move(to: CGPoint(x: p.x, y: p.y + 8))
                mark.addLine(to: CGPoint(x: p.x, y: p.y - 8))
                mark.move(to: CGPoint(x: p.x - 3, y: p.y - 8))
                mark.addLine(to: CGPoint(x: p.x + 3, y: p.y - 8))
                context.stroke(mark, with: .color(Theme.peach), lineWidth: 1.5)
            }
        }
        .blendMode(.plusLighter)
    }
}

/// Only the marker and readout observe five-minute cursor changes.
struct TimelineCursor<Content: View>: View {
    @Binding var time: Date?
    @ViewBuilder var content: (Date?) -> Content

    var body: some View { content(time) }
}

struct TimelinePlot: View {
    let geometry: TimelineGeometry
    let data: TimelineData
    let isolated: String?
    @Binding var cursor: Date?
    let hover: (Date?, String?) -> Void
    let select: (Date, String?) -> Void

    var body: some View {
        GeometryReader { proxy in
            let scale = proxy.size.width / TimelineGeometry.width
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    for (_, rect) in geometry.gaps {
                        let r = rect.applying(.init(scaleX: scale, y: 1))
                        context.fill(Path(r), with: .color(Theme.control.opacity(0.55)))
                    }
                    var ink = context
                    ink.scaleBy(x: scale, y: 1)
                    ink.stroke(Path(geometry.hatch), with: .color(Theme.line.opacity(0.52)), lineWidth: 0.6)
                    for rect in geometry.quiet {
                        let band = Path(rect.applying(.init(scaleX: scale, y: 1)))
                        context.fill(band, with: .color(Theme.canvas))
                        context.fill(band, with: .color(TimelineData.quietTint))
                    }
                    for i in 0..<12 {
                        let x = size.width * Double(i) / 12
                        context.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(Theme.line.opacity(0.55)))
                    }
                }
                forEachStrand
                if let tail = geometry.unloaded {
                    let width = tail.width * scale
                    ZStack {
                        Theme.surface
                        if width >= 84 { Text("Not loaded").font(Theme.caption) }
                    }
                    .frame(width: width, height: tail.height)
                    .offset(x: tail.minX * scale)
                }
                TimelineCursor(time: $cursor) { time in
                    if let time, geometry.extent.contains(time) {
                        let fraction = time.timeIntervalSince(geometry.extent.lowerBound) /
                            geometry.extent.upperBound.timeIntervalSince(geometry.extent.lowerBound)
                        Rectangle().fill(Theme.accent).frame(width: 1).offset(x: fraction * proxy.size.width)
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    let hit = geometry.hit(CGPoint(x: p.x / scale, y: p.y))
                    hover(hit.time, hit.project)
                case .ended: hover(nil, nil)
                }
            }
            .onTapGesture { p in
                let hit = geometry.hit(CGPoint(x: p.x / scale, y: p.y))
                select(hit.time, hit.project)
            }
        }
        .frame(height: geometry.height)
        .clipped()
        .accessibilityHidden(true)
    }

    private var forEachStrand: some View {
        ForEach(data.projects, id: \.self) { id in
            if let strand = geometry.strands[id] {
                SilkLayer(strand: strand, color: data.color(id), height: geometry.height)
                    .equatable()
                    .opacity(TimelineGeometry.isVisible(id, isolated: isolated) ? 1 : 0.1)
            }
        }
    }
}
