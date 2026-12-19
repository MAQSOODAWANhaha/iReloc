import SwiftUI
import UIKit

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }

    static func adaptive(light: UInt32, dark: UInt32, lightAlpha: Double = 1.0, darkAlpha: Double = 1.0) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            let alpha = traits.userInterfaceStyle == .dark ? darkAlpha : lightAlpha
            let r = CGFloat((hex >> 16) & 0xFF) / 255.0
            let g = CGFloat((hex >> 8) & 0xFF) / 255.0
            let b = CGFloat(hex & 0xFF) / 255.0
            return UIColor(red: r, green: g, blue: b, alpha: alpha)
        })
    }
}

/// Unified visual tokens, Liquid Glass surface styles, and haptic helpers for iReloc.
enum iRelocTheme {
    // MARK: - Brand & Route Spectrum
    static let skyBlue = Color(hex: 0x33B8FF)
    static let cobaltBlue = Color(hex: 0x007AFF)
    static let deepCobalt = Color(hex: 0x0051D5)
    static let routeCyan = Color(hex: 0x00B8D4)
    static let routeGreen = Color(hex: 0x34C759)

    // MARK: - Adaptive Semantic Colors
    static let primary = Color.adaptive(light: 0x0058BC, dark: 0xADC6FF)
    static let onPrimary = Color.adaptive(light: 0xFFFFFF, dark: 0x002E69)
    static let secondary = Color.adaptive(light: 0x006591, dark: 0x89CEFF)
    static let tertiary = Color.adaptive(light: 0x006B27, dark: 0x53E16F)
    static let error = Color.adaptive(light: 0xBA1A1A, dark: 0xFFB4AB)
    static let onError = Color.adaptive(light: 0xFFFFFF, dark: 0x690005)
    static let amber = Color.adaptive(light: 0xB45309, dark: 0xFCD34D)
    static let amberSolid = Color(hex: 0xF59E0B)

    // MARK: - Adaptive Surfaces & Hairlines
    static let pageBackground = Color.adaptive(light: 0xF7FAFE, dark: 0x101417)
    static let headerSurface = Color.adaptive(light: 0xFFFFFF, dark: 0x101417, lightAlpha: 0.90, darkAlpha: 0.90)
    static let surfaceLowest = Color.adaptive(light: 0xFFFFFF, dark: 0x0B0F12)
    static let surfaceLow = Color.adaptive(light: 0xF1F4F8, dark: 0x181C1F)
    static let surfaceContainer = Color.adaptive(light: 0xEBEEF2, dark: 0x1C2023)
    static let surfaceContainerHigh = Color.adaptive(light: 0xE5E8EC, dark: 0x262A2E)
    static let surfaceContainerHighest = Color.adaptive(light: 0xE0E3E7, dark: 0x313538)
    static let cardSurface = Color.adaptive(light: 0xF1F4F8, dark: 0x262A2E)
    static let elevatedGlassTint = Color.adaptive(light: 0xFFFFFF, dark: 0x181C1F, lightAlpha: 0.86, darkAlpha: 0.86)
    static let pillGlassTint = Color.adaptive(light: 0xFFFFFF, dark: 0x181C1F, lightAlpha: 0.84, darkAlpha: 0.84)
    static let onSurface = Color.adaptive(light: 0x181C1F, dark: 0xE0E3E7)
    static let onSurfaceVariant = Color.adaptive(light: 0x414755, dark: 0xC1C6D7)
    static let outlineVariant = Color.adaptive(light: 0xC1C6D7, dark: 0x414755)

    // MARK: - Legacy Aliases (Compatibility)
    static let accent = cobaltBlue
    static let accentDeep = deepCobalt
    static let emerald = routeGreen
    static let crimson = Color(red: 0.86, green: 0.22, blue: 0.24)

    static var accentGradient: LinearGradient {
        LinearGradient(
            colors: [skyBlue, cobaltBlue, deepCobalt],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static var liquidGlassFill: LinearGradient {
        LinearGradient(
            colors: [
                skyBlue.opacity(0.26),
                cobaltBlue.opacity(0.16),
                skyBlue.opacity(0.30)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    static var emeraldGradient: LinearGradient {
        LinearGradient(
            colors: [routeGreen, Color(red: 0.05, green: 0.56, blue: 0.40)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static var crimsonGradient: LinearGradient {
        LinearGradient(
            colors: [crimson, Color(red: 0.72, green: 0.14, blue: 0.18)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    @MainActor private static let lightImpactGenerator = UIImpactFeedbackGenerator(style: .light)
    @MainActor private static let mediumImpactGenerator = UIImpactFeedbackGenerator(style: .medium)
    @MainActor private static let notificationGenerator = UINotificationFeedbackGenerator()

    @MainActor static func hapticLight() {
        lightImpactGenerator.impactOccurred()
    }

    @MainActor static func hapticMedium() {
        mediumImpactGenerator.impactOccurred()
    }

    @MainActor static func hapticSuccess() {
        notificationGenerator.notificationOccurred(.success)
    }
}

/// Elevated Liquid Glass surface for floating map cards and bottom control deck.
struct iRelocGlassCard: ViewModifier {
    var cornerRadius: CGFloat = 28
    var padding: CGFloat = 18

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(iRelocTheme.elevatedGlassTint)
                    )
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
            )
            .shadow(color: iRelocTheme.cobaltBlue.opacity(0.10), radius: 20, y: 8)
    }
}

/// Quiet tonal container card (`18pt` corner radius, zero drop shadow).
struct iRelocTonalCard: ViewModifier {
    var cornerRadius: CGFloat = 18
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

extension View {
    func irelocGlassCard(cornerRadius: CGFloat = 28, padding: CGFloat = 18) -> some View {
        modifier(iRelocGlassCard(cornerRadius: cornerRadius, padding: padding))
    }

    func irelocTonalCard(cornerRadius: CGFloat = 18, padding: CGFloat = 16) -> some View {
        modifier(iRelocTonalCard(cornerRadius: cornerRadius, padding: padding))
    }

    @ViewBuilder
    func irelocOnChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(iOS 17.0, *) {
            self.onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            self.onChange(of: value, perform: action)
        }
    }
}

/// Compact 40pt circular 1px-hairline frosted icon button for floating HUD and sticky headers.
struct MapHUDIconButton: View {
    let systemName: String
    var isActive: Bool = false
    var activeColor: Color = iRelocTheme.cobaltBlue
    var foregroundColor: Color? = nil
    var size: CGFloat = 40
    let action: () -> Void

    var body: some View {
        Button {
            iRelocTheme.hapticLight()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isActive ? Color.white : (foregroundColor ?? iRelocTheme.onSurface))
                .frame(width: size, height: size)
                .background {
                    if isActive {
                        Circle().fill(activeColor)
                    } else {
                        Circle()
                            .fill(.regularMaterial)
                            .overlay(Circle().fill(iRelocTheme.pillGlassTint))
                    }
                }
                .overlay(
                    Circle()
                        .strokeBorder(
                            isActive ? Color.white.opacity(0.28) : iRelocTheme.outlineVariant.opacity(0.60),
                            lineWidth: 0.9
                        )
                )
                .shadow(color: Color.black.opacity(0.08), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
    }
}

/// Unified sticky Liquid Glass modal navigation bar:
/// 40pt `xmark` dismiss button on leading edge, horizontally centered title, and optional trailing icon(s).
struct iRelocModalHeader<Trailing: View, BottomContent: View>: View {
    @Environment(\.appStrings) private var strings
    let title: String
    let onDismiss: () -> Void
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let bottomContent: () -> BottomContent

    init(
        title: String,
        onDismiss: @escaping () -> Void,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder bottomContent: @escaping () -> BottomContent
    ) {
        self.title = title
        self.onDismiss = onDismiss
        self.trailing = trailing
        self.bottomContent = bottomContent
    }

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Text(title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 52)

                HStack(spacing: 8) {
                    MapHUDIconButton(systemName: "xmark") {
                        onDismiss()
                    }
                    .accessibilityLabel(strings.tr("common.close"))

                    Spacer(minLength: 8)

                    trailing()
                }
            }
            .frame(minHeight: 40)

            bottomContent()
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(iRelocTheme.headerSurface)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(iRelocTheme.outlineVariant.opacity(0.4))
                .frame(height: 0.5)
        }
    }
}

extension iRelocModalHeader where BottomContent == EmptyView {
    init(
        title: String,
        onDismiss: @escaping () -> Void,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.init(title: title, onDismiss: onDismiss, trailing: trailing, bottomContent: { EmptyView() })
    }
}

extension iRelocModalHeader where Trailing == EmptyView, BottomContent == EmptyView {
    init(title: String, onDismiss: @escaping () -> Void) {
        self.init(title: title, onDismiss: onDismiss, trailing: { EmptyView() }, bottomContent: { EmptyView() })
    }
}

/// Tactile spring press feedback for Liquid Glass capsule CTA buttons.
private struct iRelocLiquidGlassPressStyle: ButtonStyle {
    var disabled: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !disabled
        configuration.label
            .scaleEffect(pressed && !reduceMotion ? 0.965 : 1.0)
            .brightness(pressed ? 0.04 : 0.0)
            .opacity(pressed ? 0.94 : 1.0)
            .animation(.spring(response: 0.24, dampingFraction: 0.72), value: pressed)
    }
}

/// Concentric capsule ring that expands uniformly by exact points on all 4 sides,
/// preserving true circular capsule corners regardless of button width.
private struct ConcentricCapsuleRing: Shape {
    var expansion: CGFloat

    var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let expanded = rect.insetBy(dx: -expansion, dy: -expansion)
        let radius = min(expanded.width, expanded.height) / 2.0
        return Path(roundedRect: expanded, cornerRadius: radius, style: .continuous)
    }
}

/// Crisp outward-radiating concentric pulse ring for an active running session button.
private struct LiquidGlassBreathingBackdrop: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ringPulse = false

    var body: some View {
        ZStack {
            if reduceMotion {
                ConcentricCapsuleRing(expansion: 4.5)
                    .stroke(color.opacity(0.42), lineWidth: 1.8)
            } else {
                // Crisp outward-radiating concentric pulse ring
                ConcentricCapsuleRing(expansion: ringPulse ? 10.5 : 0.5)
                    .stroke(color.opacity(ringPulse ? 0.0 : 0.65), lineWidth: 2.0)
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 1.35).repeatForever(autoreverses: false)) {
                ringPulse = true
            }
        }
    }
}

/// Specular rim & inner surface luminescence synced to the active breathing rhythm.
private struct LiquidGlassBreathingSheen: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathe = false

    var body: some View {
        ZStack {
            Capsule()
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(reduceMotion ? 0.10 : (breathe ? 0.22 : 0.03)),
                            Color.white.opacity(0.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(reduceMotion ? 0.44 : (breathe ? 0.80 : 0.22)),
                            Color.white.opacity(reduceMotion ? 0.16 : (breathe ? 0.34 : 0.08))
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1.4
                )
        }
        .allowsHitTesting(false)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                breathe = true
            }
        }
    }
}

/// Live pulse ring behind the leading icon when a session is actively running.
private struct LiquidGlassBreathingIcon: View {
    let systemImage: String
    let isBreathing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            if isBreathing && !reduceMotion {
                Circle()
                    .fill(Color.white.opacity(pulse ? 0.0 : 0.50))
                    .frame(width: 20, height: 20)
                    .scaleEffect(pulse ? 1.65 : 0.78)
            }
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .scaleEffect(isBreathing && !reduceMotion && pulse ? 1.10 : 1.0)
        }
        .frame(width: 20, height: 20)
        .onAppear {
            startIfNeeded()
        }
        .irelocOnChange(of: isBreathing) { active in
            if active {
                startIfNeeded()
            } else {
                withAnimation(.easeOut(duration: 0.20)) {
                    pulse = false
                }
            }
        }
    }

    private func startIfNeeded() {
        guard isBreathing && !reduceMotion else {
            pulse = false
            return
        }
        pulse = false
        withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }
}

/// Primary Liquid Glass capsule CTA button matching Stitch design system.
struct iRelocLiquidGlassButton: View {
    let title: String
    let systemImage: String
    var destructive: Bool = false
    var disabled: Bool = false
    var isBreathing: Bool = false
    let action: () -> Void

    private var activeBreathing: Bool {
        isBreathing && !disabled
    }

    var body: some View {
        Button {
            iRelocTheme.hapticMedium()
            action()
        } label: {
            HStack(spacing: 8) {
                LiquidGlassBreathingIcon(
                    systemImage: systemImage,
                    isBreathing: activeBreathing
                )
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .foregroundStyle(
                disabled
                    ? iRelocTheme.onSurfaceVariant.opacity(0.55)
                    : (destructive ? Color.white : iRelocTheme.primary)
            )
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .background {
                ZStack {
                    if activeBreathing {
                        LiquidGlassBreathingBackdrop(
                            color: destructive ? iRelocTheme.crimson : iRelocTheme.cobaltBlue
                        )
                        .transition(.opacity)
                    }

                    if disabled {
                        Capsule()
                            .fill(iRelocTheme.surfaceContainerHigh.opacity(0.65))
                    } else if destructive {
                        Capsule()
                            .fill(iRelocTheme.crimsonGradient)
                    } else {
                        Capsule()
                            .fill(.ultraThinMaterial)
                            .overlay(Capsule().fill(iRelocTheme.liquidGlassFill))
                    }
                }
            }
            .overlay {
                ZStack {
                    Capsule()
                        .strokeBorder(
                            disabled
                                ? iRelocTheme.outlineVariant.opacity(0.4)
                                : (destructive ? iRelocTheme.crimson : iRelocTheme.cobaltBlue.opacity(0.45)),
                            lineWidth: 1.0
                        )
                    if activeBreathing {
                        LiquidGlassBreathingSheen()
                            .transition(.opacity)
                    }
                }
            }
            .shadow(
                color: disabled ? .clear : (destructive ? iRelocTheme.crimson.opacity(0.24) : iRelocTheme.cobaltBlue.opacity(0.10)),
                radius: 8,
                y: 3
            )
            .animation(.easeInOut(duration: 0.24), value: destructive)
            .animation(.easeInOut(duration: 0.26), value: activeBreathing)
        }
        .buttonStyle(iRelocLiquidGlassPressStyle(disabled: disabled))
        .disabled(disabled)
    }
}

/// Animated container for the home screen's core Start / Stop session action bar.
/// Provides a launch shockwave on start, an inward settle ripple on stop,
/// and smooth spring layout morphing between idle and active button states.
struct iRelocSessionActionContainer<Content: View>: View {
    let isRunning: Bool
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startRippleProgress: CGFloat = 0
    @State private var showStartRipple = false
    @State private var stopRippleProgress: CGFloat = 0
    @State private var showStopRipple = false

    var body: some View {
        HStack(spacing: 10) {
            content()
        }
        .overlay {
            ZStack {
                if showStartRipple && !reduceMotion {
                    ConcentricCapsuleRing(expansion: 10.0 * startRippleProgress)
                        .stroke(
                            LinearGradient(
                                colors: [
                                    iRelocTheme.routeGreen.opacity(0.85),
                                    iRelocTheme.skyBlue.opacity(0.65)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            lineWidth: max(0.5, 2.4 * (1.0 - startRippleProgress))
                        )
                        .opacity(Double(1.0 - startRippleProgress) * 0.90)
                        .allowsHitTesting(false)
                }

                if showStopRipple && !reduceMotion {
                    ConcentricCapsuleRing(expansion: 8.0 * (1.0 - stopRippleProgress))
                        .stroke(
                            iRelocTheme.skyBlue.opacity(0.68),
                            lineWidth: max(0.5, 2.0 * (1.0 - stopRippleProgress))
                        )
                        .opacity(Double(1.0 - stopRippleProgress) * 0.78)
                        .allowsHitTesting(false)
                }
            }
        }
        .animation(
            reduceMotion
                ? .easeInOut(duration: 0.20)
                : .spring(response: 0.36, dampingFraction: 0.82),
            value: isRunning
        )
        .irelocOnChange(of: isRunning) { running in
            guard !reduceMotion else { return }
            if running {
                triggerStartRipple()
            } else {
                triggerStopRipple()
            }
        }
    }

    private func triggerStartRipple() {
        showStopRipple = false
        startRippleProgress = 0
        showStartRipple = true
        withAnimation(.easeOut(duration: 0.50)) {
            startRippleProgress = 1.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.52) {
            if startRippleProgress >= 1.0 {
                showStartRipple = false
            }
        }
    }

    private func triggerStopRipple() {
        showStartRipple = false
        stopRippleProgress = 0
        showStopRipple = true
        withAnimation(.easeOut(duration: 0.38)) {
            stopRippleProgress = 1.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.40) {
            if stopRippleProgress >= 1.0 {
                showStopRipple = false
            }
        }
    }
}

/// Circular soft-tinted icon badge matching Stitch Settings / Favorites lists.
struct SettingsIconBadge: View {
    let systemName: String
    let color: Color
    var size: CGFloat = 32

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.15), in: Circle())
    }
}

/// Subtle animated pulsing dot for live NMEA states.
struct PulsingStatusDot: View {
    let color: Color
    let isPulsing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            if isPulsing && !reduceMotion {
                Circle()
                    .fill(color.opacity(0.35))
                    .frame(width: 15, height: 15)
                    .scaleEffect(pulse ? 1.35 : 0.75)
                    .opacity(pulse ? 0.0 : 0.85)
                    .animation(.easeOut(duration: 1.25).repeatForever(autoreverses: false), value: pulse)
            }
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
        }
        .frame(width: 16, height: 16)
        .onAppear {
            if isPulsing && !reduceMotion { pulse = true }
        }
        .irelocOnChange(of: isPulsing) { active in
            pulse = active && !reduceMotion
        }
        .irelocOnChange(of: reduceMotion) { reduced in
            pulse = isPulsing && !reduced
        }
    }
}
