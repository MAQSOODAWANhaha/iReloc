import CoreLocation
import GeoKit
import SwiftUI
import UIKit

/// Owns the panel's gestures, drawers and dialogs independently of the map camera.
struct MapControlDeck: View {
    @Environment(\.appStrings) var strings
    @ObservedObject var viewModel: iRelocViewModel
    @Binding var selectedWaypointIndex: Int?
    @Binding var cameraTarget: CLLocationCoordinate2D?
    let floatingCardMaxWidth: CGFloat
    let isRouteMode: Bool
    let onSearch: (SearchSelectionTarget) -> Void
    let presentGPXImporter: () -> Void
    let onShare: (URL) -> Void
    let onShowProxyRules: () -> Void

    @Environment(\.verticalSizeClass) var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var isRouteSpeedDrawerExpanded = false
    @State private var isJoystickSpeedDrawerExpanded = false
    @State var isBottomDeckCollapsed = false
    @State private var bottomDeckDragOffset: CGFloat = 0
    @State var showStopConfirm = false
    @State var showSaveRouteAlert = false
    @State var saveRouteName = ""
    @State private var copiedCoordsToast = false
    @State private var copiedCoordsTask: Task<Void, Never>?

    var isJoystickMode: Bool {
        viewModel.controlMode == .joystick || viewModel.isJoystickSessionActive
    }

    var body: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)

            if !viewModel.isFreehandDrawing && viewModel.isJoystickSessionActive {
                TelemetryObserved(telemetryStore: viewModel.telemetryStore) { telemetry in
                    HStack(alignment: .bottom, spacing: 12) {
                        JoystickPadView(
                            headingDegrees: telemetry.joystickProgress?.headingDegrees ?? 0,
                            isMoving: telemetry.joystickProgress?.isMoving ?? false,
                            isCruiseLocked: viewModel.joystickCruiseLocked,
                            isWaitingForLock: telemetry.joystickProgress?.isWaitingForStartLock ?? true,
                            onVectorChange: { mag, heading in
                                viewModel.updateJoystickInput(magnitude: mag, headingDegrees: heading)
                            }
                        )
                        Spacer()
                        joystickHeadingChip(telemetry: telemetry)
                    }
                    .frame(maxWidth: floatingCardMaxWidth)
                    .padding(.horizontal, 4)
                }
            }

            Group {
                if viewModel.isFreehandDrawing && !viewModel.isRouteSessionActive {
                    compactFreehandDrawingCard
                } else if isRouteMode {
                    routeControlCard
                        .modifier(BottomDeckInteractiveModifier(dragOffset: bottomDeckDragOffset, isCollapsed: isBottomDeckCollapsed))
                } else if isJoystickMode {
                    joystickControlCard
                        .modifier(BottomDeckInteractiveModifier(dragOffset: bottomDeckDragOffset, isCollapsed: isBottomDeckCollapsed))
                } else {
                    fixedLocationCard
                        .modifier(BottomDeckInteractiveModifier(dragOffset: bottomDeckDragOffset, isCollapsed: isBottomDeckCollapsed))
                }
            }
            .frame(maxWidth: floatingCardMaxWidth)
        }
        .animation(statusBannerAnimation, value: activeStatusBannerAnimationKey)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .confirmationDialog(strings.tr("map.stop_confirm.title"), isPresented: $showStopConfirm, titleVisibility: .visible) {
            Button(strings.tr("map.stop_confirm.button"), role: .destructive) {
                iRelocTheme.hapticMedium()
                viewModel.stopAndRestore()
            }
            Button(strings.tr("common.cancel"), role: .cancel) {}
        } message: {
            Text(strings.tr("map.stop_confirm.message"))
        }
        .alert(strings.tr("route.save.title"), isPresented: $showSaveRouteAlert) {
            TextField(strings.tr("route.save.placeholder"), text: $saveRouteName)
            Button(strings.tr("common.cancel"), role: .cancel) {
                saveRouteName = ""
            }
            Button(strings.tr("common.save")) {
                viewModel.saveCurrentRoute(name: saveRouteName)
                saveRouteName = ""
                iRelocTheme.hapticSuccess()
            }
        } message: {
            Text(strings.tr("route.save.message"))
        }
    }

    var modeTogglePill: some View {
        HStack(spacing: 2) {
            ForEach(LocationControlMode.allCases) { mode in
                let selected = viewModel.controlMode == mode
                Button {
                    guard viewModel.controlMode != mode else { return }
                    iRelocTheme.hapticLight()
                    selectedWaypointIndex = nil
                    withAnimation(.easeInOut(duration: 0.16)) {
                        viewModel.controlMode = mode
                    }
                } label: {
                    Text(mode.title(in: strings))
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(iRelocTheme.surfaceLowest)
                                    .overlay(
                                        Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.35), lineWidth: 0.6)
                                    )
                                    .shadow(color: iRelocTheme.cobaltBlue.opacity(0.10), radius: 6, y: 2)
                            }
                        }
                        .foregroundStyle(selected ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(viewModel.snapshot.isRunning)
            }
        }
        .padding(4)
        .background {
            Capsule()
                .fill(iRelocTheme.surfaceLow.opacity(0.85))
                .overlay(
                    Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.38), lineWidth: 0.8)
                )
        }
    }

    private func joystickHeadingChip(telemetry: LiveSessionTelemetryStore) -> some View {
        let rawDeg = Int((telemetry.joystickProgress?.headingDegrees ?? 0).rounded())
        let headingDeg = ((rawDeg % 360) + 360) % 360
        return VStack(alignment: .trailing, spacing: 2) {
            Text(strings.tr("joystick.heading.live"))
                .font(.caption.weight(.medium))
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
            Text(String(format: "%03d°", headingDeg))
                .font(.system(size: 26, weight: .light, design: .rounded).monospacedDigit())
                .foregroundStyle(iRelocTheme.onSurface)
                .environment(\.layoutDirection, .leftToRight)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(iRelocTheme.pillGlassTint))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 8, y: 3)
    }

    // MARK: - Shared Bottom Control Deck Helpers

    private var isDraggingBottomDeck: Bool {
        abs(bottomDeckDragOffset) > 1.0
    }

    var sheetGrabber: some View {
        ZStack {
            Capsule()
                .fill(
                    isDraggingBottomDeck
                        ? iRelocTheme.primary.opacity(0.65)
                        : iRelocTheme.outlineVariant.opacity(0.75)
                )
                .frame(width: isDraggingBottomDeck ? 46 : 36, height: isDraggingBottomDeck ? 5 : 4)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 22)
        .contentShape(Rectangle())
        .onTapGesture {
            toggleBottomDeckDetent()
        }
        .gesture(bottomDeckDragGesture)
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: isDraggingBottomDeck)
    }

    private func toggleBottomDeckDetent() {
        iRelocTheme.hapticLight()
        withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
            bottomDeckDragOffset = 0
            isBottomDeckCollapsed.toggle()
        }
    }

    var bottomDeckDragGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { value in
                let dy = value.translation.height
                let dx = value.translation.width
                if bottomDeckDragOffset == 0 && abs(dx) > abs(dy) * 0.9 {
                    return
                }
                let damped: CGFloat
                if !isBottomDeckCollapsed {
                    if dy >= 0 {
                        damped = 78.0 * (1.0 - exp(-dy / 110.0))
                    } else {
                        damped = -22.0 * (1.0 - exp(dy / 70.0))
                    }
                } else {
                    if dy <= 0 {
                        damped = -78.0 * (1.0 - exp(dy / 110.0))
                    } else {
                        damped = 20.0 * (1.0 - exp(-dy / 70.0))
                    }
                }
                bottomDeckDragOffset = damped
            }
            .onEnded { value in
                let dy = value.translation.height
                let predictedY = value.predictedEndTranslation.height
                let shouldToggle: Bool
                if !isBottomDeckCollapsed {
                    shouldToggle = dy > 44 || predictedY > 96
                } else {
                    shouldToggle = dy < -40 || predictedY < -88
                }
                withAnimation(.spring(response: 0.38, dampingFraction: 0.84)) {
                    bottomDeckDragOffset = 0
                    if shouldToggle {
                        iRelocTheme.hapticLight()
                        isBottomDeckCollapsed.toggle()
                    }
                }
            }
    }

    private struct BottomDeckInteractiveModifier: ViewModifier {
        let dragOffset: CGFloat
        let isCollapsed: Bool

        func body(content: Content) -> some View {
            let progress = min(1.0, abs(dragOffset) / 80.0)
            let scale = 1.0 - progress * 0.015
            return content
                .background {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(Color.clear)
                        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                        .onTapGesture {}
                }
                .scaleEffect(x: scale, y: scale, anchor: .bottom)
                .offset(y: dragOffset)
                .animation(.spring(response: 0.36, dampingFraction: 0.84), value: isCollapsed)
        }
    }

    func travelModeChipRow(
        selectedPreset: RouteTransportPreset?,
        onSelect: @escaping (RouteTransportPreset) -> Void
    ) -> some View {
        HStack(spacing: 6) {
            ForEach(RouteTransportPreset.allCases) { preset in
                let selected = selectedPreset == preset
                Button {
                    iRelocTheme.hapticLight()
                    onSelect(preset)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: preset.systemImage)
                            .font(.system(size: 12, weight: .semibold))
                        Text(preset.title(in: strings))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .padding(.horizontal, 4)
                    .background(
                        selected ? iRelocTheme.skyBlue.opacity(0.12) : iRelocTheme.cardSurface,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            selected ? iRelocTheme.cobaltBlue : iRelocTheme.outlineVariant.opacity(0.45),
                            lineWidth: 0.9
                        )
                    )
                    .foregroundStyle(selected ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Bottom Fixed Location Card

    private var fixedLocationCard: some View {
        VStack(alignment: .leading, spacing: isBottomDeckCollapsed ? 10 : 14) {
            sheetGrabber

            if !isBottomDeckCollapsed {
                modeTogglePill

                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .center, spacing: 10) {
                            Button {
                                iRelocTheme.hapticLight()
                                cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(strings.tr(viewModel.pendingLocation == nil ? "map.pin.active" : "map.pin.pending"))
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(iRelocTheme.onSurfaceVariant)

                                        if viewModel.pendingLocation == nil, let distMeters = viewModel.distanceFromRealLocationMeters {
                                            distanceFromRealPill(distMeters)
                                        }
                                    }

                                    Text(viewModel.selectedPlaceName)
                                        .font(.title3.weight(.semibold))
                                        .foregroundStyle(iRelocTheme.onSurface)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            HStack(spacing: 8) {
                                Button {
                                    iRelocTheme.hapticLight()
                                    viewModel.toggleFavoriteForInspected()
                                } label: {
                                    Image(systemName: viewModel.isCurrentInspectedFavorite ? "star.fill" : "star")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(viewModel.isCurrentInspectedFavorite ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                                        .frame(width: 34, height: 34)
                                        .background(
                                            viewModel.isCurrentInspectedFavorite ? iRelocTheme.skyBlue.opacity(0.16) : iRelocTheme.cardSurface,
                                            in: Circle()
                                        )
                                        .overlay(
                                            Circle().strokeBorder(
                                                viewModel.isCurrentInspectedFavorite
                                                    ? iRelocTheme.cobaltBlue.opacity(0.32)
                                                    : iRelocTheme.outlineVariant.opacity(0.50),
                                                lineWidth: 0.85
                                            )
                                        )
                                        .contentShape(Circle())
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(strings.tr(viewModel.isCurrentInspectedFavorite ? "search.action.favorited_current" : "search.action.favorite_current"))

                                if viewModel.telemetryStore.fixedPresentation != nil {
                                    fixedLocationActions
                                }

                                if viewModel.pendingLocation != nil {
                                    Button {
                                        iRelocTheme.hapticLight()
                                        viewModel.clearPendingSelection()
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                            .frame(width: 34, height: 34)
                                            .background(iRelocTheme.cardSurface, in: Circle())
                                            .overlay(
                                                Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
                                            )
                                            .contentShape(Circle())
                                            .frame(minWidth: 44, minHeight: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(strings.tr("common.clear"))
                                }
                            }
                        }

                        Button {
                            iRelocTheme.hapticLight()
                            cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
                        } label: {
                            let hasAddress = !viewModel.selectedPlaceAddress.isEmpty
                            Text(
                                hasAddress
                                    ? viewModel.selectedPlaceAddress
                                    : String(format: "%.5f, %.5f", viewModel.inspectedLocation.latitude, viewModel.inspectedLocation.longitude)
                            )
                            .font(.subheadline)
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .environment(\.layoutDirection, hasAddress ? (strings.isRTL ? .rightToLeft : .leftToRight) : .leftToRight)
                        }
                        .buttonStyle(.plain)
                    }

                    // Compact Telemetry Row: Altitude + Copyable Coordinates
                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            if viewModel.isResolvingAltitude {
                                ProgressView().controlSize(.mini)
                                Text(strings.tr("map.altitude.resolving"))
                            } else {
                                if #available(iOS 16.1, *) {
                                    Image(systemName: "mountain.2.fill")
                                        .font(.system(size: 10, weight: .semibold))
                                } else {
                                    Image(systemName: "arrow.up.and.down")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                Text(strings.format("map.altitude.value", viewModel.inspectedLocation.altitude))
                                    .monospacedDigit()
                            }
                        }
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .foregroundStyle(iRelocTheme.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(iRelocTheme.skyBlue.opacity(0.15), in: Capsule())

                        Button {
                            let lat = viewModel.inspectedLocation.latitude
                            let lon = viewModel.inspectedLocation.longitude
                            let alt = viewModel.inspectedLocation.altitude
                            UIPasteboard.general.string = String(format: "%.6f, %.6f, %.1fm", lat, lon, alt)
                            iRelocTheme.hapticLight()
                            copiedCoordsToast = true
                            copiedCoordsTask?.cancel()
                            copiedCoordsTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                guard !Task.isCancelled else { return }
                                copiedCoordsToast = false
                            }
                        } label: {
                            HStack(spacing: 5) {
                                let latStr = String(format: "%.4f° %@", abs(viewModel.inspectedLocation.latitude), viewModel.inspectedLocation.latitude >= 0 ? "N" : "S")
                                let lonStr = String(format: "%.4f° %@", abs(viewModel.inspectedLocation.longitude), viewModel.inspectedLocation.longitude >= 0 ? "E" : "W")
                                Text("\(latStr), \(lonStr)")
                                    .font(.caption.monospaced().monospacedDigit())
                                    .foregroundStyle(iRelocTheme.onSurface)
                                    .lineLimit(1)
                                    .environment(\.layoutDirection, .leftToRight)
                                Image(systemName: copiedCoordsToast ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(copiedCoordsToast ? iRelocTheme.tertiary : iRelocTheme.primary)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(iRelocTheme.cardSurface, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .transition(.opacity)
            }

            sharedSessionStatusBanners(showDistantWarning: !isBottomDeckCollapsed)

            iRelocSessionActionContainer(isRunning: viewModel.snapshot.isRunning) {
                if viewModel.snapshot.isRunning && viewModel.pendingLocation != nil {
                    iRelocLiquidGlassButton(
                        title: strings.tr("map.button.update_location"),
                        systemImage: "location.north.circle.fill"
                    ) {
                        viewModel.applyPendingLocationUpdate()
                    }
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .leading).combined(with: .opacity),
                            removal: .opacity
                        )
                    )
                }
                iRelocLiquidGlassButton(
                    title: viewModel.snapshot.isRunning
                        ? strings.tr("map.button.stop_restore")
                        : strings.tr("map.button.start"),
                    systemImage: viewModel.snapshot.isRunning ? "stop.circle.fill" : "scope",
                    destructive: viewModel.snapshot.isRunning,
                    disabled: !viewModel.snapshot.isRunning && !viewModel.canStartSession,
                    isBreathing: viewModel.snapshot.isRunning
                ) {
                    if viewModel.snapshot.isRunning {
                        showStopConfirm = true
                    } else {
                        viewModel.start(mode: .send)
                    }
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.82), value: viewModel.pendingLocation != nil)
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, isBottomDeckCollapsed ? 14 : 18)
        .irelocGlassCard(cornerRadius: 28, padding: 0)
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .gesture(bottomDeckDragGesture)
    }

    private var fixedLocationActions: some View {
        Menu {
            Button {
                viewModel.launchOneTapLocationRefresh()
            } label: {
                Label(strings.tr("map.live.force_refresh"), systemImage: "pip.enter")
            }
            .disabled(viewModel.isLocationRefreshGuideActive)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .frame(width: 34, height: 34)
                .background(iRelocTheme.cardSurface, in: Circle())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(strings.tr("common.actions"))
    }

    func distanceFromRealPill(_ meters: Double) -> some View {
        let distant = meters > 15_000.0
        return HStack(spacing: 3) {
            Image(systemName: distant ? "exclamationmark.triangle.fill" : "location.north")
                .font(.system(size: 9, weight: .bold))
            Text(RouteGeometry.formatDistance(meters))
                .monospacedDigit()
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(distant ? iRelocTheme.amber : iRelocTheme.onSurfaceVariant)
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(
            (distant ? iRelocTheme.amberSolid.opacity(0.15) : iRelocTheme.cardSurface),
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                distant ? iRelocTheme.amberSolid.opacity(0.30) : iRelocTheme.outlineVariant.opacity(0.45),
                lineWidth: 0.7
            )
        )
    }

    // MARK: - Bottom Joystick Control Card

    private var joystickControlCard: some View {
        let selectedPreset = RouteTransportPreset.allCases.first {
            abs(viewModel.joystickSpeedMps - $0.defaultSpeedMps) < 0.35
        }
        return VStack(alignment: .leading, spacing: isBottomDeckCollapsed ? 10 : 12) {
            sheetGrabber

            if !isBottomDeckCollapsed {
                modeTogglePill

                // Start / Live Position Tonal Card
                TelemetryObserved(telemetryStore: viewModel.telemetryStore) { telemetry in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                viewModel.isJoystickSessionActive
                                    ? joystickHeaderTitle
                                    : strings.tr("joystick.card.start_coords")
                            )
                            .font(.caption.weight(.medium))
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                            .lineLimit(1)

                            Text(viewModel.selectedPlaceName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(iRelocTheme.onSurface)
                                .lineLimit(1)

                            let live = viewModel.currentLiveCoordinateSummary
                            let lat = viewModel.isJoystickSessionActive ? live.latitude : viewModel.inspectedLocation.latitude
                            let lon = viewModel.isJoystickSessionActive ? live.longitude : viewModel.inspectedLocation.longitude
                            Text(String(format: "%.4f°%@, %.4f°%@", abs(lat), lat >= 0 ? "N" : "S", abs(lon), lon >= 0 ? "E" : "W"))
                                .font(.caption.monospaced().monospacedDigit())
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .lineLimit(1)
                                .environment(\.layoutDirection, .leftToRight)
                        }

                        Spacer(minLength: 4)

                        HStack(spacing: 10) {
                            if viewModel.isJoystickSessionActive, let joy = telemetry.joystickProgress {
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(strings.tr("joystick.card.traveled"))
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                    Text(RouteGeometry.formatDistance(joy.traveledMeters))
                                        .font(.headline.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(iRelocTheme.primary)
                                }
                            } else if let distMeters = viewModel.distanceFromRealLocationMeters {
                                distanceFromRealPill(distMeters)
                            }

                            Button {
                                iRelocTheme.hapticLight()
                                viewModel.toggleFavoriteForInspected()
                            } label: {
                                Image(systemName: viewModel.isCurrentInspectedFavorite ? "star.fill" : "star")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(viewModel.isCurrentInspectedFavorite ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                                    .frame(width: 32, height: 32)
                                    .background(iRelocTheme.surfaceLowest, in: Circle())
                                    .overlay(Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.8))
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(strings.tr(viewModel.isCurrentInspectedFavorite ? "search.action.favorited_current" : "search.action.favorite_current"))
                        }
                    }
                    .irelocTonalCard(cornerRadius: 18, padding: 14)
                }

                travelModeChipRow(selectedPreset: selectedPreset) { preset in
                    viewModel.joystickSpeedMps = preset.defaultSpeedMps
                }

                // Collapsible Speed Row
                VStack(spacing: 8) {
                    HStack {
                        Text(strings.tr("route.pace.title_compact"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        Spacer()
                        Button {
                            iRelocTheme.hapticLight()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                isJoystickSpeedDrawerExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(RouteGeometry.formatSpeedKmh(viewModel.joystickSpeedMps))
                                    .font(.caption.monospaced().monospacedDigit())
                                    .foregroundStyle(iRelocTheme.primary)
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(iRelocTheme.primary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(iRelocTheme.surfaceLowest, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    if isJoystickSpeedDrawerExpanded {
                        Slider(value: $viewModel.joystickSpeedMps, in: 0.5...25.0, step: 0.2)
                            .tint(iRelocTheme.cobaltBlue)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .irelocTonalCard(cornerRadius: 18, padding: 12)
                .transition(.opacity)
            }

            sharedSessionStatusBanners(showDistantWarning: !isBottomDeckCollapsed)

            iRelocSessionActionContainer(isRunning: viewModel.isJoystickSessionActive) {
                if viewModel.isJoystickSessionActive {
                    iRelocLiquidGlassButton(
                        title: viewModel.joystickCruiseLocked ? strings.tr("joystick.cruise.unlock") : strings.tr("joystick.cruise.lock"),
                        systemImage: viewModel.joystickCruiseLocked ? "lock.open.fill" : "lock.fill"
                    ) {
                        viewModel.toggleJoystickCruiseLock()
                    }
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .leading).combined(with: .opacity),
                            removal: .opacity
                        )
                    )
                }
                iRelocLiquidGlassButton(
                    title: viewModel.isJoystickSessionActive
                        ? strings.tr("map.button.stop_restore")
                        : strings.tr("joystick.button.start"),
                    systemImage: viewModel.isJoystickSessionActive ? "stop.circle.fill" : "safari",
                    destructive: viewModel.isJoystickSessionActive,
                    disabled: !viewModel.isJoystickSessionActive && !viewModel.canStartSession,
                    isBreathing: viewModel.isJoystickSessionActive
                ) {
                    if viewModel.isJoystickSessionActive {
                        showStopConfirm = true
                    } else {
                        viewModel.startJoystickSession()
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, isBottomDeckCollapsed ? 14 : 18)
        .irelocGlassCard(cornerRadius: 28, padding: 0)
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .gesture(bottomDeckDragGesture)
    }

    private var joystickHeaderTitle: String {
        if viewModel.isJoystickSessionActive, let joy = viewModel.joystickProgress {
            if joy.isWaitingForStartLock {
                return strings.tr("joystick.status.waiting_lock")
            } else if joy.isCruiseLocked {
                return strings.tr("joystick.status.cruising")
            } else if joy.isMoving {
                return strings.tr("joystick.status.moving")
            } else {
                return strings.tr("joystick.status.ready")
            }
        }
        return strings.format("joystick.idle.title", viewModel.selectedPlaceName)
    }
}
