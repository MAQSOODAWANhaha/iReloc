import CoreLocation
import GeoKit
import SwiftUI

/// Deterministic, harmonious accent color for a user-defined favorite group tag.
enum FavoriteGroupColor {
    private static let palette: [Color] = [
        iRelocTheme.cobaltBlue,
        iRelocTheme.routeGreen,
        Color(red: 0.94, green: 0.52, blue: 0.14),
        Color(red: 0.56, green: 0.34, blue: 0.92),
        Color(red: 0.88, green: 0.28, blue: 0.52),
        iRelocTheme.routeCyan,
        iRelocTheme.primary,
    ]

    static func color(for group: String?) -> Color {
        guard let trimmed = group?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return iRelocTheme.primary
        }
        var hash: UInt64 = 5381
        for byte in trimmed.utf8 {
            hash = ((hash &<< 5) &+ hash) &+ UInt64(byte)
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

/// Crisp miniature vector preview of a saved or planned route polyline (with start/finish markers).
struct RoutePolylineThumbnail: View {
    let points: [RoutePoint]
    let isFreehand: Bool
    let isClosedLoop: Bool
    var size: CGFloat = 46

    private var normalizedPoints: [CGPoint] {
        guard points.count >= 2 else { return [] }
        let strideStep = max(1, points.count / 48)
        var sampled: [RoutePoint] = []
        var i = 0
        while i < points.count {
            sampled.append(points[i])
            i += strideStep
        }
        if let last = points.last, sampled.last != last {
            sampled.append(last)
        }

        var minLat = Double.infinity
        var maxLat = -Double.infinity
        var minLon = Double.infinity
        var maxLon = -Double.infinity
        for pt in sampled {
            if pt.latitude < minLat { minLat = pt.latitude }
            if pt.latitude > maxLat { maxLat = pt.latitude }
            if pt.longitude < minLon { minLon = pt.longitude }
            if pt.longitude > maxLon { maxLon = pt.longitude }
        }

        let latSpan = max(1e-6, maxLat - minLat)
        let lonSpan = max(1e-6, maxLon - minLon)
        let inset: CGFloat = 7
        let drawW = max(1, size - inset * 2)
        let drawH = max(1, size - inset * 2)

        return sampled.map { pt in
            let nx = (pt.longitude - minLon) / lonSpan
            let ny = 1.0 - ((pt.latitude - minLat) / latSpan)
            return CGPoint(
                x: inset + CGFloat(nx) * drawW,
                y: inset + CGFloat(ny) * drawH
            )
        }
    }

    var body: some View {
        let pts = normalizedPoints
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(iRelocTheme.skyBlue.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(iRelocTheme.outlineVariant.opacity(0.45), lineWidth: 0.7)
                )

            if pts.count >= 2 {
                Canvas { context, _ in
                    var path = Path()
                    path.move(to: pts[0])
                    for pt in pts.dropFirst() {
                        path.addLine(to: pt)
                    }
                    if isClosedLoop, let first = pts.first {
                        path.addLine(to: first)
                    }
                    context.stroke(
                        path,
                        with: .linearGradient(
                            Gradient(colors: [iRelocTheme.routeGreen, iRelocTheme.routeCyan, iRelocTheme.cobaltBlue]),
                            startPoint: .zero,
                            endPoint: CGPoint(x: size, y: size)
                        ),
                        style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round)
                    )

                    if let start = pts.first {
                        let startRect = CGRect(x: start.x - 3, y: start.y - 3, width: 6, height: 6)
                        context.fill(Path(ellipseIn: startRect), with: .color(iRelocTheme.routeGreen))
                    }
                    if let end = pts.last, !isClosedLoop {
                        let endRect = CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6)
                        context.fill(Path(ellipseIn: endRect), with: .color(iRelocTheme.cobaltBlue))
                    }
                }
            } else {
                Image(systemName: isFreehand ? "scribble.variable" : "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(iRelocTheme.primary)
            }
        }
        .frame(width: size, height: size)
        .environment(\.layoutDirection, .leftToRight)
    }
}
