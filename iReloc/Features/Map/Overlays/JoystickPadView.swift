import SwiftUI

/// Ergonomic 360° Liquid Glass thumb joystick overlay for real-time free-roam GPS movement.
struct JoystickPadView: View {
    private struct DragVectorState: Equatable {
        var isDragging: Bool = false
        var offset: CGSize = .zero
        var magnitude: Double = 0.0
        var headingDegrees: Double? = nil
    }

    let headingDegrees: Double
    let isMoving: Bool
    let isCruiseLocked: Bool
    let isWaitingForLock: Bool
    let onVectorChange: (_ magnitude: Double, _ headingDegrees: Double?) -> Void

    @GestureState private var dragState = DragVectorState()

    private let outerDiameter: CGFloat = 128
    private let knobDiameter: CGFloat = 44
    private var maxRadius: CGFloat { (outerDiameter - knobDiameter) * 0.5 }
    private var activeHeadingDegrees: Double {
        dragState.headingDegrees ?? headingDegrees
    }

    var body: some View {
        ZStack {
            // Base translucent Liquid Glass pad
            Circle()
                .fill(.regularMaterial)
                .overlay(Circle().fill(iRelocTheme.elevatedGlassTint))
                .frame(width: outerDiameter, height: outerDiameter)
                .overlay(
                    Circle()
                        .strokeBorder(
                            isCruiseLocked
                                ? iRelocTheme.routeGreen.opacity(0.80)
                                : (dragState.isDragging ? iRelocTheme.cobaltBlue.opacity(0.75) : iRelocTheme.outlineVariant.opacity(0.60)),
                            lineWidth: isCruiseLocked || dragState.isDragging ? 1.6 : 0.9
                        )
                )
                .shadow(color: iRelocTheme.cobaltBlue.opacity(0.14), radius: 14, y: 6)

            // Inner concentric guide ring (`80pt`)
            Circle()
                .strokeBorder(iRelocTheme.cobaltBlue.opacity(0.22), lineWidth: 1.0)
                .frame(width: 80, height: 80)

            // Outer directional caret along active heading
            if dragState.isDragging || isCruiseLocked || isMoving {
                Image(systemName: "arrowtriangle.up.fill")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(isCruiseLocked ? iRelocTheme.routeGreen : iRelocTheme.cobaltBlue)
                    .offset(y: -(outerDiameter * 0.5 - 7))
                    .rotationEffect(.degrees(activeHeadingDegrees))
            }

            // Cardinal labels tucked inside the rim
            Text("N")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .offset(y: -(outerDiameter * 0.37))
            Text("S")
                .font(.caption2.weight(.medium))
                .foregroundStyle(iRelocTheme.onSurfaceVariant.opacity(0.85))
                .offset(y: outerDiameter * 0.37)
            Text("W")
                .font(.caption2.weight(.medium))
                .foregroundStyle(iRelocTheme.onSurfaceVariant.opacity(0.85))
                .offset(x: -(outerDiameter * 0.36))
            Text("E")
                .font(.caption2.weight(.medium))
                .foregroundStyle(iRelocTheme.onSurfaceVariant.opacity(0.85))
                .offset(x: outerDiameter * 0.36)

            // Liquid Glass Thumb Knob
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(
                    Circle().fill(
                        LinearGradient(
                            colors: isCruiseLocked
                                ? [iRelocTheme.routeGreen.opacity(0.42), iRelocTheme.routeGreen.opacity(0.28)]
                                : [iRelocTheme.skyBlue.opacity(0.38), iRelocTheme.cobaltBlue.opacity(0.38)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                )
                .frame(width: knobDiameter, height: knobDiameter)
                .overlay(
                    Image(systemName: isCruiseLocked ? "location.north.fill" : "safari")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(isCruiseLocked ? iRelocTheme.tertiary : iRelocTheme.primary)
                        .rotationEffect(.degrees(isCruiseLocked ? activeHeadingDegrees : 0))
                )
                .overlay(
                    Circle().strokeBorder(
                        (isCruiseLocked ? iRelocTheme.routeGreen : iRelocTheme.cobaltBlue).opacity(0.55),
                        lineWidth: 1.0
                    )
                )
                .shadow(color: (isCruiseLocked ? iRelocTheme.routeGreen : iRelocTheme.cobaltBlue).opacity(0.24), radius: 8, y: 3)
                .offset(dragState.offset)
                .animation(
                    dragState.isDragging ? nil : .spring(response: 0.24, dampingFraction: 0.72),
                    value: dragState.offset
                )
                .opacity(isWaitingForLock ? 0.55 : 1.0)
        }
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($dragState) { value, state, _ in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    let dist = hypot(dx, dy)
                    let clampedDist = min(maxRadius, dist)
                    let angleRad = atan2(dx, -dy)
                    let clampedX = sin(angleRad) * clampedDist
                    let clampedY = -cos(angleRad) * clampedDist
                    let magnitude = Double(clampedDist / max(1, maxRadius))
                    let headingDeg = ((angleRad * 180.0 / .pi) + 360.0).truncatingRemainder(dividingBy: 360.0)
                    state = DragVectorState(
                        isDragging: true,
                        offset: CGSize(width: clampedX, height: clampedY),
                        magnitude: magnitude,
                        headingDegrees: magnitude > 0.04 ? headingDeg : nil
                    )
                }
        )
        .irelocOnChange(of: dragState) { state in
            if state.isDragging {
                onVectorChange(state.magnitude, state.headingDegrees)
            } else {
                onVectorChange(0.0, nil)
            }
        }
        .irelocOnChange(of: dragState.isDragging) { dragging in
            if dragging {
                iRelocTheme.hapticLight()
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}
