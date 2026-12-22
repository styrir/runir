import SwiftUI

/// The Rúnir mark drawn as vector shapes, from the geometry of the owner's logo.
///
/// Coordinates are the logo's own 1024-point artboard, cropped to the mark's
/// bounding box (x 328…720, y 128…895). Two shapes: the off-white angular R and
/// the blue leg that starts under its bowl.
enum RuneGeometry {
    static let origin = CGPoint(x: 328, y: 128)
    static let size = CGSize(width: 392, height: 767)

    /// The R: stem with a slanted foot, a pointed bowl, and a triangular counter.
    static let body: [[CGPoint]] = [
        [(328, 128), (720, 407), (400, 635), (400, 808), (328, 895)].map(point),
        [(400, 264), (601, 407), (400, 551)].map(point),
    ]
    /// The leg: a bar leaving the bowl's underside and ending in a slanted tip.
    static let leg: [CGPoint] = [(406, 632), (466, 589), (664, 808), (688, 895), (600, 840)].map(point)

    private static func point(_ p: (CGFloat, CGFloat)) -> CGPoint { CGPoint(x: p.0, y: p.1) }
}

/// Scales the mark's box to fit `rect` and centres it.
private func place(_ polygons: [[CGPoint]], in rect: CGRect) -> Path {
    let scale = min(rect.width / RuneGeometry.size.width, rect.height / RuneGeometry.size.height)
    let dx = rect.midX - RuneGeometry.size.width * scale / 2
    let dy = rect.midY - RuneGeometry.size.height * scale / 2
    var path = Path()
    for polygon in polygons {
        guard let first = polygon.first else { continue }
        func map(_ p: CGPoint) -> CGPoint {
            CGPoint(x: dx + (p.x - RuneGeometry.origin.x) * scale, y: dy + (p.y - RuneGeometry.origin.y) * scale)
        }
        path.move(to: map(first))
        for p in polygon.dropFirst() { path.addLine(to: map(p)) }
        path.closeSubpath()
    }
    return path
}

/// The off-white R. Fill with the even-odd rule so the counter is open.
struct RuneBody: Shape {
    func path(in rect: CGRect) -> Path { place(RuneGeometry.body, in: rect) }
}

/// The blue leg.
struct RuneLeg: Shape {
    func path(in rect: CGRect) -> Path { place([RuneGeometry.leg], in: rect) }
}

/// The complete mark. Its frame keeps the logo's proportions (about 1 : 1.96).
struct RuneMark: View {
    var height: CGFloat = 28

    var body: some View {
        ZStack {
            RuneBody().fill(Theme.runeLight, style: FillStyle(eoFill: true))
            RuneLeg().fill(Theme.accent)
        }
        .frame(width: height * RuneGeometry.size.width / RuneGeometry.size.height, height: height)
        .accessibilityHidden(true)
    }
}
