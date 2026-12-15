import CoreLocation
import MapKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private final class MapRegionBox {
    var region: MKCoordinateRegion?
}

private struct TelemetryObserved<Content: View>: View {
    @ObservedObject var telemetryStore: LiveSessionTelemetryStore
    @ViewBuilder let content: (LiveSessionTelemetryStore) -> Content

    var body: some View {
        content(telemetryStore)
    }
}

struct MapPickerView: View {
    private enum PostPlacesAction {
        case importGPX
        case importBackup
        case exportBackup
        case exportRouteGPX(SavedRoute)
        case exportFavoriteGPX(FavoriteLocation)
    }

    @ObservedObject var viewModel: iRelocViewModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Namespace private var searchNamespace
    @State private var showFullScreenSearch = false
    @State private var searchTarget: SearchSelectionTarget = .inspectLocation
    @State private var selectedWaypointIndex: Int? = nil
    @State private var isRouteSpeedDrawerExpanded = false
    @State private var isJoystickSpeedDrawerExpanded = false
    @State private var isBottomDeckCollapsed = false
    @State private var bottomDeckDragOffset: CGFloat = 0
    @State private var cameraTarget: CLLocationCoordinate2D?
    @State private var pendingFlyToRealLocation = false
    @State private var cachedRealLocationWGS: CLLocationCoordinate2D?
    @State private var cachedRealLocationAt: Date?
    @State private var realLocationTimeoutWorkItem: DispatchWorkItem?
    @State private var visibleMapRegionBox = MapRegionBox()
    private let realLocationCacheTTL: TimeInterval = 300.0
    private enum ActiveMapSheet: Identifiable {
        case places
        case share(SharedFileItem)
        case proxyRules
        case settings
        case manualCoords
        case protocolLogs

        var id: String {
            switch self {
            case .places: return "places"
            case .share(let item): return "share-\(item.id.uuidString)"
            case .proxyRules: return "proxyRules"
            case .settings: return "settings"
            case .manualCoords: return "manualCoords"
            case .protocolLogs: return "protocolLogs"
            }
        }
    }

    @State private var activeSheet: ActiveMapSheet?
    @State private var pendingPostPlacesAction: PostPlacesAction?
    @State private var showStopConfirm = false
    @State private var showSaveRouteAlert = false
    @State private var saveRouteName = ""
    @State private var copiedCoordsToast = false
    @State private var copiedCoordsTask: Task<Void, Never>?

    private var pendingCameraFocusKey: String? {
        guard let c = viewModel.pendingCameraFocus else { return nil }
        return "\(c.latitude),\(c.longitude)"
    }

    private var realLocationMapCoordinate: CLLocationCoordinate2D? {
        guard let wgs = cachedRealLocationWGS else { return nil }
        return viewModel.toMapCoordinate(wgs)
    }

    private var floatingCardMaxWidth: CGFloat {
        horizontalSizeClass == .regular ? 520 : .infinity
    }

    private var isRouteMode: Bool {
        viewModel.controlMode == .route || viewModel.isRouteSessionActive
    }

    private var isJoystickMode: Bool {
        viewModel.controlMode == .joystick || viewModel.isJoystickSessionActive
    }

    private var currentSearchRegion: MKCoordinateRegion {
        if let region = visibleMapRegionBox.region {
            if viewModel.mapSource.isPureWGS84,
               viewModel.gcj02CorrectionEnabled,
               !CoordinateTransform.isOutsideChina(lat: region.center.latitude, lon: region.center.longitude) {
                let gcjCenter = CoordinateTransform.wgs84ToGCJ02(lat: region.center.latitude, lon: region.center.longitude)
                return MKCoordinateRegion(center: gcjCenter, span: region.span)
            }
            return region
        }
        return MKCoordinateRegion(
            center: viewModel.activeMapCoordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
        )
    }

    private var currentWGSSearchRegion: MKCoordinateRegion {
        if let region = visibleMapRegionBox.region {
            if !viewModel.mapSource.isPureWGS84,
               viewModel.gcj02CorrectionEnabled,
               !CoordinateTransform.isOutsideChina(lat: region.center.latitude, lon: region.center.longitude) {
                let wgsCenter = CoordinateTransform.gcj02ToWGS84(lat: region.center.latitude, lon: region.center.longitude)
                return MKCoordinateRegion(center: wgsCenter, span: region.span)
            }
            return region
        }
        let loc = viewModel.inspectedLocation
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude),
            span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
        )
    }

    init(viewModel: iRelocViewModel) {
        self.viewModel = viewModel
    }

    var body: some View {
        ZStack(alignment: .top) {
            TelemetryObserved(telemetryStore: viewModel.telemetryStore) { telemetry in
                if viewModel.mapSource.isPureWGS84 {
                    WebMercatorMapView(
                        activeCoordinate: viewModel.activeMapCoordinate,
                        activeHeadingDegrees: viewModel.activeHeadingDegrees,
                        isSessionRunning: telemetry.snapshot.isRunning,
                        pendingCoordinate: (isRouteMode || viewModel.isJoystickSessionActive) ? nil : viewModel.pendingMapCoordinate,
                        realLocationCoordinate: telemetry.snapshot.isRunning ? nil : realLocationMapCoordinate,
                        routePolyline: viewModel.routeMapPolylineCoordinates,
                        routeWaypoints: viewModel.routeMapWaypointCoordinates,
                        routeRevision: viewModel.routeRevision,
                        showActivePin: !isRouteMode || viewModel.isRouteSessionActive || viewModel.routeStartPreviewCoordinate != nil,
                        isFreehandDrawing: viewModel.isFreehandDrawing,
                        freehandHeadCoordinate: viewModel.freehandContinuationHeadMapCoordinate,
                        freehandTailCoordinate: viewModel.freehandContinuationTailMapCoordinate,
                        canDragRouteWaypoints: viewModel.canDragRouteWaypoints,
                        mapSource: viewModel.mapSource,
                        cameraTarget: $cameraTarget,
                        onTapCoordinate: { coord in
                            handleMapTap(coord)
                        },
                        onRegionChange: { region in
                            visibleMapRegionBox.region = region
                        },
                        onFinishFreehandStroke: { coords in
                            iRelocTheme.hapticMedium()
                            viewModel.commitFreehandStroke(mapCoordinates: coords)
                        },
                        onMoveRouteWaypoint: { index, coord in
                            iRelocTheme.hapticMedium()
                            viewModel.moveRouteWaypoint(at: index, toMapCoordinate: coord)
                        }
                    )
                    .ignoresSafeArea()
                } else {
                    InteractiveMKMapView(
                        activeCoordinate: viewModel.activeMapCoordinate,
                        activeHeadingDegrees: viewModel.activeHeadingDegrees,
                        isSessionRunning: telemetry.snapshot.isRunning,
                        pendingCoordinate: (isRouteMode || viewModel.isJoystickSessionActive) ? nil : viewModel.pendingMapCoordinate,
                        realLocationCoordinate: telemetry.snapshot.isRunning ? nil : realLocationMapCoordinate,
                        routePolyline: viewModel.routeMapPolylineCoordinates,
                        routeWaypoints: viewModel.routeMapWaypointCoordinates,
                        routeRevision: viewModel.routeRevision,
                        showActivePin: !isRouteMode || viewModel.isRouteSessionActive || viewModel.routeStartPreviewCoordinate != nil,
                        isFreehandDrawing: viewModel.isFreehandDrawing,
                        freehandHeadCoordinate: viewModel.freehandContinuationHeadMapCoordinate,
                        freehandTailCoordinate: viewModel.freehandContinuationTailMapCoordinate,
                        canDragRouteWaypoints: viewModel.canDragRouteWaypoints,
                        mapStyle: viewModel.mapStyle,
                        cameraTarget: $cameraTarget,
                        onTapCoordinate: { coord in
                            handleMapTap(coord)
                        },
                        onRegionChange: { region in
                            visibleMapRegionBox.region = region
                        },
                        onFinishFreehandStroke: { coords in
                            iRelocTheme.hapticMedium()
                            viewModel.commitFreehandStroke(mapCoordinates: coords)
                        },
                        onMoveRouteWaypoint: { index, coord in
                            iRelocTheme.hapticMedium()
                            viewModel.moveRouteWaypoint(at: index, toMapCoordinate: coord)
                        }
                    )
                    .ignoresSafeArea()
                }
            }

            TelemetryObserved(telemetryStore: viewModel.telemetryStore) { telemetry in
                VStack(spacing: 12) {
                    Spacer(minLength: 0)

                    if !viewModel.isFreehandDrawing && viewModel.isJoystickSessionActive {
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
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .ignoresSafeArea(.keyboard, edges: .bottom)

            VStack(spacing: 10) {
                if viewModel.isFreehandDrawing && !viewModel.isRouteSessionActive {
                    freehandDrawingBanner
                } else {
                    Color.clear
                        .frame(height: 44)
                        .overlay {
                            if !showFullScreenSearch {
                                searchBar
                                    .matchedGeometryEffect(id: "searchPill", in: searchNamespace)
                                    .transition(.opacity)
                            }
                        }

                    TelemetryObserved(telemetryStore: viewModel.telemetryStore) { telemetry in
                        VStack(spacing: 10) {
                            HStack(alignment: .top, spacing: 12) {
                                statusPillButton
                                Spacer(minLength: 4)
                                rightControlDock
                            }

                            if let interrupted = viewModel.interruptedSession, !telemetry.snapshot.isRunning {
                                interruptedRecoveryBanner(interrupted)
                                    .transition(
                                        .asymmetric(
                                            insertion: .move(edge: .top).combined(with: .opacity),
                                            removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .top))
                                        )
                                    )
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: floatingCardMaxWidth)
            .padding(.horizontal, 16)
            .padding(.top, 10)

            if showFullScreenSearch {
                FullScreenSearchView(
                    viewModel: viewModel,
                    target: searchTarget,
                    searchRegion: currentSearchRegion,
                    wgsSearchRegion: currentWGSSearchRegion,
                    namespace: searchNamespace,
                    onDismiss: {
                        closeFullScreenSearch()
                    },
                    onOpenManageFavorites: {
                        closeFullScreenSearch()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            activeSheet = .places
                        }
                    },
                    onFocusCamera: { coord in
                        cameraTarget = coord
                    }
                )
                .transition(.opacity)
                .zIndex(50)
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .sheet(item: $activeSheet, onDismiss: {
            DispatchQueue.main.async {
                executePendingPostPlacesAction()
            }
        }) { sheet in
            switch sheet {
            case .places:
                PlacesSheet(
                    viewModel: viewModel,
                    onSelect: { coord in
                        cameraTarget = coord
                    },
                    onImportGPX: {
                        pendingPostPlacesAction = .importGPX
                    },
                    onExportGPX: { route in
                        pendingPostPlacesAction = .exportRouteGPX(route)
                    },
                    onExportFavoriteGPX: { fav in
                        pendingPostPlacesAction = .exportFavoriteGPX(fav)
                    },
                    onExportBackup: {
                        pendingPostPlacesAction = .exportBackup
                    },
                    onImportBackup: {
                        pendingPostPlacesAction = .importBackup
                    }
                )
            case .share(let item):
                ActivityShareSheet(url: item.url)
            case .proxyRules:
                AntiSnapbackRulesSheet()
            case .settings:
                ConfigurationView(viewModel: viewModel)
            case .manualCoords:
                ManualCoordinateSheet(viewModel: viewModel) { coord in
                    cameraTarget = coord
                }
            case .protocolLogs:
                ProtocolLogsView(viewModel: viewModel)
            }
        }
        .onAppear {
            if let coord = viewModel.pendingCameraFocus {
                cameraTarget = coord
                viewModel.pendingCameraFocus = nil
            }
        }
        .irelocOnChange(of: pendingCameraFocusKey) { _ in
            if let coord = viewModel.pendingCameraFocus {
                cameraTarget = coord
                viewModel.pendingCameraFocus = nil
            }
        }
        .onReceive(viewModel.coreLocation.$latest) { latest in
            guard !viewModel.snapshot.isRunning,
                  let latest, latest.isProducedByAccessory != true else { return }
            let wgsCoord = CLLocationCoordinate2D(latitude: latest.latitude, longitude: latest.longitude)
            if pendingFlyToRealLocation {
                completeFlyToRealLocation(with: wgsCoord)
            } else if cachedRealLocationWGS != nil {
                cachedRealLocationWGS = wgsCoord
                cachedRealLocationAt = latest.timestamp
            }
        }
        .onReceive(viewModel.coreLocation.$isRequestingOneShot) { requesting in
            guard !requesting, pendingFlyToRealLocation, !viewModel.snapshot.isRunning else { return }
            finishRealLocationFallbackIfNeeded()
        }
        .confirmationDialog(L10n.tr("map.stop_confirm.title"), isPresented: $showStopConfirm, titleVisibility: .visible) {
            Button(L10n.tr("map.stop_confirm.button"), role: .destructive) {
                iRelocTheme.hapticMedium()
                viewModel.stopAndRestore()
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.tr("map.stop_confirm.message"))
        }
        .alert(L10n.tr("route.save.title"), isPresented: $showSaveRouteAlert) {
            TextField(L10n.tr("route.save.placeholder"), text: $saveRouteName)
            Button(L10n.tr("common.cancel"), role: .cancel) {
                saveRouteName = ""
            }
            Button(L10n.tr("common.save")) {
                viewModel.saveCurrentRoute(name: saveRouteName)
                saveRouteName = ""
                iRelocTheme.hapticSuccess()
            }
        } message: {
            Text(L10n.tr("route.save.message"))
        }
    }

    // MARK: - Top Search Bar & Status Row

    private func executePendingPostPlacesAction() {
        guard let action = pendingPostPlacesAction else { return }
        pendingPostPlacesAction = nil
        switch action {
        case .importGPX:
            presentGPXImporter()
        case .importBackup:
            presentDataImporter()
        case .exportBackup:
            if let url = viewModel.exportBackupArchive() {
                activeSheet = .share(SharedFileItem(url: url))
            }
        case .exportRouteGPX(let route):
            if let url = viewModel.exportSavedRouteToGPX(route) {
                activeSheet = .share(SharedFileItem(url: url))
            }
        case .exportFavoriteGPX(let fav):
            if let url = viewModel.exportFavoriteToGPX(fav) {
                activeSheet = .share(SharedFileItem(url: url))
            }
        }
    }

    private func presentGPXImporter() {
        iRelocDocumentPicker.present(kind: .gpx) { url in
            Task { @MainActor in
                if await viewModel.importGPXFileAsync(from: url) {
                    iRelocTheme.hapticSuccess()
                }
            }
        }
    }

    private func presentDataImporter() {
        iRelocDocumentPicker.present(kind: .backupOrGPX) { url in
            Task { @MainActor in
                if await viewModel.importDataFileAsync(from: url) {
                    iRelocTheme.hapticSuccess()
                }
            }
        }
    }

    private func openFullScreenSearch(target: SearchSelectionTarget = .inspectLocation) {
        iRelocTheme.hapticLight()
        searchTarget = target
        withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
            showFullScreenSearch = true
        }
    }

    private func closeFullScreenSearch() {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.90)) {
            showFullScreenSearch = false
        }
        selectedWaypointIndex = nil
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Button {
                openFullScreenSearch(target: .inspectLocation)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(iRelocTheme.primary)

                    Text(
                        isRouteMode
                            ? L10n.tr("route.search.placeholder")
                            : L10n.tr("map.search.placeholder")
                    )
                    .font(.subheadline)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Rectangle()
                .fill(iRelocTheme.outlineVariant.opacity(0.42))
                .frame(width: 0.6, height: 16)

            Button {
                iRelocTheme.hapticLight()
                activeSheet = .manualCoords
            } label: {
                Image(systemName: "location.viewfinder")
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(iRelocTheme.primary)
                    .frame(width: 32, height: 32)
                    .background(iRelocTheme.skyBlue.opacity(0.12), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("manual.title"))
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(height: 44)
        .background {
            Capsule()
                .fill(.regularMaterial)
                .overlay(Capsule().fill(iRelocTheme.pillGlassTint))
        }
        .overlay(
            Capsule()
                .strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.9)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 8, y: 3)
    }

    private var statusPillButton: some View {
        let cornerRadius: CGFloat = viewModel.snapshot.isRunning ? 16 : 999
        return Button {
            iRelocTheme.hapticLight()
            activeSheet = .protocolLogs
        } label: {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        PulsingStatusDot(
                            color: statusDotColor,
                            isPulsing: viewModel.snapshot.isRunning
                        )
                        Text(statusPillTitle)
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(iRelocTheme.onSurface)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }

                    if viewModel.snapshot.isRunning {
                        liveSimulationStatusLine
                    }
                }

                Image(systemName: "chevron.forward")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, viewModel.snapshot.isRunning ? 8 : 6)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(iRelocTheme.pillGlassTint)
                    )
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
            )
            .shadow(color: Color.black.opacity(0.07), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.tr("tab.logs"))
    }

    private var liveSimulationStatusLine: some View {
        let live = viewModel.currentLiveCoordinateSummary
        return HStack(spacing: 5) {
            Image(
                systemName: viewModel.isRouteSessionActive
                    ? viewModel.routePreset.systemImage
                    : (viewModel.isJoystickSessionActive ? "gamecontroller.fill" : "location.fill")
            )
            .font(.caption2.weight(.semibold))
            .foregroundStyle(iRelocTheme.routeGreen)

            if viewModel.isRouteSessionActive, let prog = viewModel.trajectoryProgress {
                if viewModel.routePreset == .running,
                   let pace = RouteGeometry.formatPacePerKm(prog.currentSpeedMps) {
                    Text("\(pace) · \(Int((prog.progress * 100).rounded()))%")
                        .font(.caption2.monospaced().monospacedDigit().weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                } else {
                    Text("\(RouteGeometry.formatSpeedKmh(prog.currentSpeedMps)) · \(Int((prog.progress * 100).rounded()))%")
                        .font(.caption2.monospaced().monospacedDigit().weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            } else if viewModel.isJoystickSessionActive, let joy = viewModel.joystickProgress {
                Text("\(RouteGeometry.formatHeading(joy.headingDegrees)) · \(RouteGeometry.formatSpeedKmh(joy.currentSpeedMps))")
                    .font(.caption2.monospaced().monospacedDigit().weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            } else {
                Text(String(format: "%.4f, %.4f · %.0fm", live.latitude, live.longitude, live.altitude))
                    .font(.caption2.monospaced().monospacedDigit().weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .environment(\.layoutDirection, .leftToRight)
            }
        }
    }

    private var modeTogglePill: some View {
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
                    Text(mode.title)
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

    private var rightControlDock: some View {
        VStack(spacing: 0) {
            Button {
                iRelocTheme.hapticLight()
                activeSheet = .settings
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("settings.title"))

            Rectangle()
                .fill(iRelocTheme.outlineVariant.opacity(0.35))
                .frame(height: 0.7)

            Menu {
                Section(L10n.tr("map.menu.source")) {
                    ForEach(MapSource.allCases) { source in
                        Button {
                            viewModel.mapSource = source
                        } label: {
                            Label(source.shortTitle, systemImage: viewModel.mapSource == source ? "checkmark" : "globe")
                        }
                    }
                }
                if viewModel.mapSource == .appleNative {
                    Section(L10n.tr("map.menu.style")) {
                        ForEach(MapDisplayStyle.allCases) { style in
                            Button {
                                viewModel.mapStyle = style
                            } label: {
                                Label(style.title, systemImage: viewModel.mapStyle == style ? "checkmark" : "map")
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "square.3.layers.3d")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tint(iRelocTheme.onSurface)
            .accessibilityLabel(L10n.tr("map.menu.source"))

            Rectangle()
                .fill(iRelocTheme.outlineVariant.opacity(0.35))
                .frame(height: 0.7)

            Button {
                iRelocTheme.hapticLight()
                if viewModel.snapshot.isRunning {
                    cancelPendingRealLocation()
                    cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
                } else {
                    beginLocateRealLocation()
                }
            } label: {
                ZStack {
                    if pendingFlyToRealLocation && !viewModel.snapshot.isRunning {
                        ProgressView()
                            .controlSize(.small)
                            .tint(iRelocTheme.primary)
                            .transition(.opacity.combined(with: .scale(scale: 0.85)))
                    } else {
                        Image(systemName: viewModel.snapshot.isRunning ? "scope" : "location.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(iRelocTheme.primary)
                            .transition(.opacity.combined(with: .scale(scale: 0.85)))
                    }
                }
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
                .animation(.easeInOut(duration: 0.20), value: pendingFlyToRealLocation)
            }
            .buttonStyle(.plain)
            .disabled(pendingFlyToRealLocation && !viewModel.snapshot.isRunning)
            .accessibilityLabel(viewModel.snapshot.isRunning ? L10n.tr("map.pin.active") : L10n.tr("tab.location"))
        }
        .frame(width: 40)
        .background {
            Capsule()
                .fill(.regularMaterial)
                .overlay(Capsule().fill(iRelocTheme.pillGlassTint))
        }
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(iRelocTheme.outlineVariant.opacity(0.55), lineWidth: 0.9)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 10, y: 4)
    }

    private func joystickHeadingChip(telemetry: LiveSessionTelemetryStore) -> some View {
        let rawDeg = Int((telemetry.joystickProgress?.headingDegrees ?? 0).rounded())
        let headingDeg = ((rawDeg % 360) + 360) % 360
        return VStack(alignment: .trailing, spacing: 2) {
            Text(L10n.tr("joystick.heading.live"))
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

    private var freehandDrawingBanner: some View {
        let hasDrawn = viewModel.plannedRoutePoints.count >= 2 && viewModel.isFreehandAppending
        let accentTint = hasDrawn ? iRelocTheme.routeGreen : iRelocTheme.cobaltBlue
        return HStack(spacing: 10) {
            Image(systemName: hasDrawn ? "point.topleft.down.curvedto.point.bottomright.up" : "scribble.variable")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(hasDrawn ? iRelocTheme.routeGreen : iRelocTheme.cobaltBlue, in: Circle())
            Text(hasDrawn ? L10n.tr("route.freehand.continue_banner") : L10n.tr("route.freehand.banner"))
                .font(.caption.weight(.medium))
                .foregroundStyle(iRelocTheme.onSurface)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(hasDrawn ? L10n.tr("route.freehand.done") : L10n.tr("route.freehand.stop_draw")) {
                iRelocTheme.hapticLight()
                viewModel.cancelFreehandDrawing()
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                (hasDrawn ? iRelocTheme.routeGreen : iRelocTheme.amberSolid).opacity(0.16),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    (hasDrawn ? iRelocTheme.routeGreen : iRelocTheme.amberSolid).opacity(0.35),
                    lineWidth: 0.8
                )
            )
            .foregroundStyle(hasDrawn ? iRelocTheme.tertiary : iRelocTheme.amber)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(iRelocTheme.pillGlassTint))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(accentTint.opacity(0.40), lineWidth: 0.9)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 8, y: 3)
    }

    private var compactFreehandDrawingCard: some View {
        let hasDrawn = viewModel.plannedRoutePoints.count >= 2
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    hasDrawn
                        ? L10n.format("route.freehand.drawn_distance", RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))
                        : L10n.tr("route.freehand.drawing_title")
                )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                    .monospacedDigit()
                    .lineLimit(1)
                Text(
                    hasDrawn
                        ? L10n.tr("route.freehand.continue_subtitle")
                        : L10n.tr("route.freehand.drawing_subtitle")
                )
                    .font(.caption2)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if viewModel.canUndoFreehandRoute {
                routeMiniIconButton("arrow.uturn.backward", accessibilityLabel: L10n.tr("accessibility.undo")) {
                    viewModel.undoLastRouteWaypoint()
                }
            }
            if hasDrawn {
                routeMiniIconButton("arrow.counterclockwise", accessibilityLabel: L10n.tr("route.freehand.redraw")) {
                    viewModel.resetFreehandStrokeForRedraw()
                }
            }
            Button(hasDrawn ? L10n.tr("route.freehand.done") : L10n.tr("route.freehand.stop_draw")) {
                iRelocTheme.hapticLight()
                viewModel.cancelFreehandDrawing()
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                hasDrawn ? iRelocTheme.routeGreen.opacity(0.16) : iRelocTheme.cardSurface,
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    hasDrawn ? iRelocTheme.routeGreen.opacity(0.35) : iRelocTheme.outlineVariant.opacity(0.55),
                    lineWidth: 0.85
                )
            )
            .foregroundStyle(hasDrawn ? iRelocTheme.tertiary : iRelocTheme.onSurface)
            .buttonStyle(.plain)
        }
        .irelocGlassCard(cornerRadius: 24, padding: 14)
    }

    private var statusDotColor: Color {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            return iRelocTheme.emerald
        case .injectingPendingLock, .waitingSubscription:
            return viewModel.needsLocationServiceRefresh ? iRelocTheme.amber : iRelocTheme.accent
        case .connecting:
            return iRelocTheme.amber
        case .idle:
            return iRelocTheme.accent
        }
    }

    private var statusPillTitle: String {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            return L10n.tr("map.status.confirmed")
        case .injectingPendingLock:
            return viewModel.needsLocationServiceRefresh
                ? L10n.format("map.status.pending_refresh", viewModel.snapshot.packetsAcknowledged)
                : L10n.format("map.status.switching", viewModel.snapshot.packetsAcknowledged)
        case .waitingSubscription:
            return viewModel.needsLocationServiceRefresh ? L10n.tr("map.status.auth_refresh") : L10n.tr("map.status.auth_waking")
        case .connecting:
            return L10n.tr("map.status.connecting")
        case .idle:
            return L10n.tr("map.status.idle")
        }
    }

    private func interruptedRecoveryBanner(_ record: InterruptedSessionRecord) -> some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(iRelocTheme.amberSolid.opacity(0.14))
                Circle()
                    .strokeBorder(iRelocTheme.amberSolid.opacity(0.24), lineWidth: 0.8)
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iRelocTheme.amber)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.tr("map.interrupted.title"))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                    .lineLimit(1)
                Text(L10n.format("map.interrupted.subtitle", record.placeName))
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Button {
                    iRelocTheme.hapticMedium()
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                        viewModel.resumeInterruptedSession()
                    }
                    cameraTarget = viewModel.activeMapCoordinate
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(L10n.tr("common.restore"))
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(iRelocTheme.amber)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(iRelocTheme.amberSolid.opacity(0.16), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(iRelocTheme.amberSolid.opacity(0.36), lineWidth: 0.85)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()

                Button {
                    iRelocTheme.hapticLight()
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                        viewModel.dismissInterruptedSession()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .frame(width: 28, height: 28)
                        .background(iRelocTheme.cardSurface.opacity(0.85), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("common.close"))
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.regularMaterial)
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(iRelocTheme.pillGlassTint))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [iRelocTheme.amberSolid.opacity(0.08), Color.clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(iRelocTheme.amberSolid.opacity(0.28), lineWidth: 0.85)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 10, y: 4)
    }

    // MARK: - Shared Bottom Control Deck Helpers

    private var isDraggingBottomDeck: Bool {
        abs(bottomDeckDragOffset) > 1.0
    }

    private var sheetGrabber: some View {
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

    private var bottomDeckDragGesture: some Gesture {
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

    private var statusBannerAnimation: Animation {
        reduceMotion
            ? .easeInOut(duration: 0.20)
            : .spring(response: 0.36, dampingFraction: 0.84)
    }

    private var activeStatusBannerAnimationKey: String {
        let showDistant = !isBottomDeckCollapsed && (!isRouteMode || viewModel.plannedRoutePoints.count >= 2)
        return statusBannerStateKey(showDistantWarning: showDistant)
    }

    private var statusBannerTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)),
            removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .bottom))
        )
    }

    private func statusBannerStateKey(showDistantWarning: Bool) -> String {
        if viewModel.locationAuthorizationStatus == .denied || viewModel.locationAuthorizationStatus == .restricted {
            return "denied"
        } else if viewModel.isLocationReducedAccuracy {
            return "reduced"
        } else if viewModel.snapshot.isRunning {
            return "running-\(viewModel.injectionPhase)-\(viewModel.needsLocationServiceRefresh)"
        } else if viewModel.isRestoringRealLocation {
            return "restoring-\(viewModel.needsRestoreLocationRefresh)"
        } else if viewModel.realLocationRestoredNotice && !isRouteMode && !isJoystickMode {
            return "restored"
        } else if let err = viewModel.snapshot.lastError {
            return "error-\(err)"
        } else if showDistantWarning,
                  viewModel.isInspectedLocationDistant,
                  viewModel.distanceFromRealLocationMeters != nil {
            return "distant"
        }
        return "none"
    }

    @ViewBuilder
    private func sharedSessionStatusBanners(showDistantWarning: Bool) -> some View {
        let bannerKey = statusBannerStateKey(showDistantWarning: showDistantWarning)
        if bannerKey != "none" {
            ZStack {
                Group {
                    if viewModel.locationAuthorizationStatus == .denied || viewModel.locationAuthorizationStatus == .restricted {
                        HStack(spacing: 8) {
                            Image(systemName: "location.slash.fill")
                                .foregroundStyle(iRelocTheme.error)
                            Text(L10n.tr("map.permission.denied"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(iRelocTheme.onSurface)
                            Spacer()
                            Button(L10n.tr("common.enable")) {
                                viewModel.openAppSettings()
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(iRelocTheme.crimson, in: Capsule())
                            .foregroundStyle(.white)
                        }
                        .padding(10)
                        .background(iRelocTheme.crimson.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else if viewModel.isLocationReducedAccuracy {
                        HStack(spacing: 8) {
                            Image(systemName: "scope")
                                .foregroundStyle(iRelocTheme.amberSolid)
                            Text(L10n.tr("map.permission.reduced"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(iRelocTheme.onSurface)
                            Spacer()
                            Button(L10n.tr("common.enable")) {
                                viewModel.openAppSettings()
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(iRelocTheme.amberSolid, in: Capsule())
                            .foregroundStyle(.white)
                        }
                        .padding(10)
                        .background(iRelocTheme.amberSolid.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else if viewModel.snapshot.isRunning {
                        liveTriggerStatusBanner
                    } else if viewModel.isRestoringRealLocation {
                        restoreLocationStatusBanner
                    } else if viewModel.realLocationRestoredNotice && !isRouteMode && !isJoystickMode {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(iRelocTheme.tertiary)
                            Text(L10n.tr("map.restored.notice"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(iRelocTheme.tertiary)
                            Spacer()
                        }
                        .padding(10)
                        .background(iRelocTheme.routeGreen.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else if let err = viewModel.snapshot.lastError {
                        Text(L10n.format("map.last_error", err))
                            .font(.caption)
                            .foregroundStyle(iRelocTheme.error)
                            .lineLimit(2)
                    } else if showDistantWarning,
                              viewModel.isInspectedLocationDistant,
                              let distMeters = viewModel.distanceFromRealLocationMeters {
                        distantLocationWarningBanner(distMeters)
                    }
                }
                .id(bannerKey)
                .transition(statusBannerTransition)
            }
            .animation(statusBannerAnimation, value: bannerKey)
            .transition(statusBannerTransition)
        }
    }

    private func travelModeChipRow(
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
                        Text(preset.title)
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
                                        Text(L10n.tr("map.pin.active"))
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(iRelocTheme.onSurfaceVariant)

                                        if let distMeters = viewModel.distanceFromRealLocationMeters {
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
                                .accessibilityLabel(L10n.tr(viewModel.isCurrentInspectedFavorite ? "search.action.favorited_current" : "search.action.favorite_current"))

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
                                    .accessibilityLabel(L10n.tr("common.clear"))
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
                            .environment(\.layoutDirection, hasAddress ? (L10n.isRTL ? .rightToLeft : .leftToRight) : .leftToRight)
                        }
                        .buttonStyle(.plain)
                    }

                    // Compact Telemetry Row: Altitude + Copyable Coordinates
                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            if viewModel.isResolvingAltitude {
                                ProgressView().controlSize(.mini)
                                Text(L10n.tr("map.altitude.resolving"))
                            } else {
                                if #available(iOS 16.1, *) {
                                    Image(systemName: "mountain.2.fill")
                                        .font(.system(size: 10, weight: .semibold))
                                } else {
                                    Image(systemName: "arrow.up.and.down")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                Text(L10n.format("map.altitude.value", viewModel.inspectedLocation.altitude))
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
                        title: L10n.tr("map.button.update_location"),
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
                        ? L10n.tr("map.button.stop_restore")
                        : L10n.tr("map.button.start"),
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

    private func distanceFromRealPill(_ meters: Double) -> some View {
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

    private func distantLocationWarningBanner(_ meters: Double) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "airplane")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(iRelocTheme.amberSolid, in: Circle())
            Text(L10n.format("map.distant.warning", RouteGeometry.formatDistance(meters)))
                .font(.caption)
                .foregroundStyle(iRelocTheme.onSurface)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(L10n.tr("map.distant.rules_button")) {
                iRelocTheme.hapticLight()
                activeSheet = .proxyRules
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(iRelocTheme.amberSolid.opacity(0.20), in: Capsule())
            .foregroundStyle(iRelocTheme.amber)
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(iRelocTheme.amberSolid.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(iRelocTheme.amberSolid.opacity(0.26), lineWidth: 0.8)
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
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            viewModel.isJoystickSessionActive
                                ? joystickHeaderTitle
                                : L10n.tr("joystick.card.start_coords")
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
                        if viewModel.isJoystickSessionActive, let joy = viewModel.joystickProgress {
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(L10n.tr("joystick.card.traveled"))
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
                        .accessibilityLabel(L10n.tr(viewModel.isCurrentInspectedFavorite ? "search.action.favorited_current" : "search.action.favorite_current"))
                    }
                }
                .irelocTonalCard(cornerRadius: 18, padding: 14)

                travelModeChipRow(selectedPreset: selectedPreset) { preset in
                    viewModel.joystickSpeedMps = preset.defaultSpeedMps
                }

                // Collapsible Speed Row
                VStack(spacing: 8) {
                    HStack {
                        Text(L10n.tr("route.pace.title_compact"))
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
                        title: viewModel.joystickCruiseLocked ? L10n.tr("joystick.cruise.unlock") : L10n.tr("joystick.cruise.lock"),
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
                        ? L10n.tr("map.button.stop_restore")
                        : L10n.tr("joystick.button.start"),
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
                return L10n.tr("joystick.status.waiting_lock")
            } else if joy.isCruiseLocked {
                return L10n.tr("joystick.status.cruising")
            } else if joy.isMoving {
                return L10n.tr("joystick.status.moving")
            } else {
                return L10n.tr("joystick.status.ready")
            }
        }
        return L10n.format("joystick.idle.title", viewModel.selectedPlaceName)
    }

    // MARK: - Bottom Trajectory / Route Control Card

    @ViewBuilder
    private var routeControlCard: some View {
        let cardInner = VStack(alignment: .leading, spacing: isBottomDeckCollapsed ? 10 : 12) {
            sheetGrabber

            if !isBottomDeckCollapsed {
                modeTogglePill

                if !viewModel.isRouteSessionActive {
                    // Sub-mode Switcher: Centered-Pill Underline Tabs (Road | Freehand)
                    HStack(spacing: 0) {
                        ForEach(RouteCreationMode.allCases) { mode in
                            let selected = viewModel.routeCreationMode == mode
                            Button {
                                iRelocTheme.hapticLight()
                                selectedWaypointIndex = nil
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    viewModel.routeCreationMode = mode
                                }
                            } label: {
                                VStack(spacing: 7) {
                                    HStack(spacing: 5) {
                                        Image(systemName: mode.systemImage)
                                            .font(.system(size: 13, weight: .semibold))
                                        Text(mode.title)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(selected ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)

                                    Capsule()
                                        .fill(iRelocTheme.cobaltBlue)
                                        .frame(width: 32, height: 2)
                                        .opacity(selected ? 1 : 0)
                                }
                                .frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(iRelocTheme.outlineVariant.opacity(0.40))
                            .frame(height: 0.5)
                    }
                }

                // Route Summary & Quick Actions
                HStack(alignment: .center, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill((viewModel.isRouteSessionActive ? iRelocTheme.routeGreen : iRelocTheme.skyBlue).opacity(0.15))
                            .frame(width: 36, height: 36)
                        if viewModel.isPlanningRoute {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: viewModel.isRouteSessionActive ? viewModel.routePreset.systemImage : viewModel.routeCreationMode.systemImage)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(viewModel.isRouteSessionActive ? iRelocTheme.tertiary : iRelocTheme.primary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(routeHeaderTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(iRelocTheme.onSurface)
                            .lineLimit(1)
                        Text(routeHeaderSubtitle)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if !viewModel.isRouteSessionActive {
                        HStack(spacing: 6) {
                            if viewModel.plannedRoutePoints.count >= 2 && !viewModel.isPlanningRoute {
                                routeMiniIconButton(
                                    viewModel.activeSavedRouteID != nil ? "star.fill" : "star",
                                    tint: viewModel.activeSavedRouteID != nil ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant,
                                    accessibilityLabel: L10n.tr("accessibility.save_route")
                                ) {
                                    saveRouteName = defaultRouteSaveName
                                    showSaveRouteAlert = true
                                }
                            }
                            if !viewModel.routeWaypoints.isEmpty || viewModel.plannedRoutePoints.count >= 2 {
                                routeMiniIconButton("arrow.uturn.backward", accessibilityLabel: L10n.tr("accessibility.undo")) {
                                    selectedWaypointIndex = nil
                                    viewModel.undoLastRouteWaypoint()
                                }
                                Menu {
                                    if viewModel.plannedRoutePoints.count >= 2 || viewModel.routeWaypoints.count >= 2 {
                                        Button {
                                            iRelocTheme.hapticLight()
                                            selectedWaypointIndex = nil
                                            viewModel.reverseRouteWaypoints()
                                        } label: {
                                            Label(L10n.tr("route.action.reverse"), systemImage: "arrow.up.arrow.down")
                                        }
                                    }
                                    if viewModel.plannedRoutePoints.count >= 2 && !viewModel.isPlanningRoute {
                                        Button {
                                            saveRouteName = defaultRouteSaveName
                                            showSaveRouteAlert = true
                                        } label: {
                                            Label(L10n.tr("route.save.title"), systemImage: "star")
                                        }
                                        Button {
                                            if let url = viewModel.exportCurrentRouteToGPX(suggestedName: defaultRouteSaveName) {
                                                activeSheet = .share(SharedFileItem(url: url))
                                            }
                                        } label: {
                                            Label(L10n.tr("gpx.action.export"), systemImage: "square.and.arrow.up")
                                        }
                                    }
                                    Button {
                                        presentGPXImporter()
                                    } label: {
                                        Label(L10n.tr("gpx.action.import"), systemImage: "square.and.arrow.down")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        iRelocTheme.hapticMedium()
                                        selectedWaypointIndex = nil
                                        viewModel.clearRoute()
                                    } label: {
                                        Label(L10n.tr("common.clear"), systemImage: "trash")
                                    }
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                        .frame(width: 32, height: 32)
                                        .background(iRelocTheme.cardSurface, in: Circle())
                                        .overlay(
                                            Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.8)
                                        )
                                }
                                .tint(iRelocTheme.onSurface)
                            }
                        }
                    }
                }

                if !viewModel.isRouteSessionActive {
                    if viewModel.routeCreationMode == .road {
                        routeWaypointListSection
                    } else {
                        routeFreehandStatusBox
                    }
                }

                if let notice = viewModel.routePlanningNotice, !viewModel.isRouteSessionActive {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(iRelocTheme.amberSolid)
                        Text(notice)
                            .font(.caption2)
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                            .lineLimit(2)
                    }
                }

                if viewModel.isRouteSessionActive, let prog = viewModel.trajectoryProgress {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: prog.progress)
                            .tint(prog.isPaused ? iRelocTheme.amberSolid : iRelocTheme.routeGreen)

                        routeSpeedControlRow(liveSpeedMps: prog.currentSpeedMps)
                    }
                } else {
                    travelModeChipRow(selectedPreset: viewModel.routePreset) { preset in
                        viewModel.routePreset = preset
                    }

                    routeSpeedControlRow(liveSpeedMps: nil)

                    // Loop Mode Radio + Realistic Motion Pill
                    HStack(spacing: 6) {
                        ForEach(RouteLoopMode.allCases) { loop in
                            let selected = viewModel.routeLoopMode == loop
                            Button {
                                iRelocTheme.hapticLight()
                                viewModel.routeLoopMode = loop
                            } label: {
                                Text(loop.title)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5)
                                    .background(
                                        selected ? iRelocTheme.skyBlue.opacity(0.12) : Color.clear,
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(
                                            selected ? iRelocTheme.cobaltBlue : iRelocTheme.outlineVariant.opacity(0.60),
                                            lineWidth: 0.9
                                        )
                                    )
                                    .foregroundStyle(selected ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer(minLength: 4)

                        if let distMeters = viewModel.distanceFromRealLocationMeters {
                            distanceFromRealPill(distMeters)
                        }

                        Button {
                            iRelocTheme.hapticLight()
                            viewModel.routeRealisticMotionEnabled.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 10, weight: .bold))
                                Text(L10n.tr("route.realistic.short"))
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                viewModel.routeRealisticMotionEnabled ? iRelocTheme.skyBlue.opacity(0.12) : iRelocTheme.cardSurface.opacity(0.6),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    viewModel.routeRealisticMotionEnabled ? iRelocTheme.cobaltBlue : iRelocTheme.outlineVariant.opacity(0.60),
                                    lineWidth: 0.9
                                )
                            )
                            .foregroundStyle(viewModel.routeRealisticMotionEnabled ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            sharedSessionStatusBanners(
                showDistantWarning: !isBottomDeckCollapsed && viewModel.plannedRoutePoints.count >= 2
            )

            let isPaused = viewModel.trajectoryProgress?.isPaused ?? false
            iRelocSessionActionContainer(isRunning: viewModel.isRouteSessionActive) {
                if viewModel.isRouteSessionActive {
                    iRelocLiquidGlassButton(
                        title: isPaused ? L10n.tr("route.button.resume") : L10n.tr("route.button.pause"),
                        systemImage: isPaused ? "play.fill" : "pause.fill"
                    ) {
                        viewModel.toggleTrajectoryPause()
                    }
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .leading).combined(with: .opacity),
                            removal: .opacity
                        )
                    )
                }
                iRelocLiquidGlassButton(
                    title: viewModel.isRouteSessionActive
                        ? L10n.tr("map.button.stop_restore")
                        : (viewModel.routeCreationMode == .freehand
                            ? L10n.tr("route.freehand.start_sim")
                            : L10n.tr("route.button.start")),
                    systemImage: viewModel.isRouteSessionActive ? "stop.circle.fill" : "play.fill",
                    destructive: viewModel.isRouteSessionActive,
                    disabled: !viewModel.isRouteSessionActive && !viewModel.canStartRouteSession,
                    isBreathing: viewModel.isRouteSessionActive && !isPaused
                ) {
                    if viewModel.isRouteSessionActive {
                        showStopConfirm = true
                    } else {
                        viewModel.startRouteSession()
                    }
                }
            }
        }
        if verticalSizeClass == .compact && !isBottomDeckCollapsed {
            ScrollView(.vertical, showsIndicators: false) {
                cardInner
            }
            .frame(maxHeight: 240)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 16)
            .irelocGlassCard(cornerRadius: 28, padding: 0)
        } else {
            cardInner
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, isBottomDeckCollapsed ? 14 : 18)
                .irelocGlassCard(cornerRadius: 28, padding: 0)
                .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .gesture(bottomDeckDragGesture)
        }
    }

    // MARK: - Route Waypoint Nodes List & Freehand Status

    private var routeWaypointListSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L10n.tr("route.nodes.header"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)

                Spacer()

                Button {
                    selectedWaypointIndex = nil
                    openFullScreenSearch(target: .addWaypoint)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(iRelocTheme.primary)
                        Text(L10n.tr("route.nodes.add"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(iRelocTheme.onSurface)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(iRelocTheme.surfaceLowest, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    iRelocTheme.hapticLight()
                    presentGPXImporter()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.down.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(L10n.tr("gpx.action.import_short"))
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(iRelocTheme.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(iRelocTheme.skyBlue.opacity(0.12), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(iRelocTheme.cobaltBlue.opacity(0.25), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
            }

            if viewModel.routeWaypoints.isEmpty {
                Button {
                    selectedWaypointIndex = nil
                    openFullScreenSearch(target: .addWaypoint)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(iRelocTheme.primary)
                        Text(L10n.tr("route.nodes.empty_hint"))
                            .font(.caption)
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        Spacer()
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(iRelocTheme.primary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            } else {
                let rowsContent = VStack(spacing: 6) {
                    ForEach(Array(viewModel.routeWaypoints.enumerated()), id: \.element.id) { idx, wp in
                        waypointNodeRow(index: idx, waypoint: wp, total: viewModel.routeWaypoints.count)
                    }
                }
                if viewModel.routeWaypoints.count > 3 {
                    ScrollView(.vertical, showsIndicators: false) {
                        rowsContent
                    }
                    .frame(maxHeight: 146)
                } else {
                    rowsContent
                }
            }
        }
    }

    private func waypointNodeRow(index: Int, waypoint: RouteWaypoint, total: Int) -> some View {
        let isStart = index == 0
        let isEnd = total >= 2 && index == total - 1
        let dotColor: Color = isStart ? iRelocTheme.routeGreen : (isEnd ? iRelocTheme.cobaltBlue : iRelocTheme.routeCyan)
        let rolePrefix: String = {
            if isStart { return L10n.tr("route.pin.start") }
            if isEnd { return L10n.tr("route.pin.end") }
            return L10n.format("route.pin.via", index)
        }()
        let isSelected = selectedWaypointIndex == index

        return HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 9, height: 9)

            Text("\(rolePrefix) · \(waypoint.name)")
                .font(.subheadline)
                .foregroundStyle(isSelected ? iRelocTheme.primary : iRelocTheme.onSurface)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            if total >= 2 {
                HStack(spacing: 0) {
                    if index > 0 {
                        Button {
                            iRelocTheme.hapticLight()
                            selectedWaypointIndex = nil
                            viewModel.moveRouteWaypoints(fromOffsets: IndexSet(integer: index), toOffset: index - 1)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .frame(width: 30, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.tr("accessibility.move_up"))
                    }
                    if index < total - 1 {
                        Button {
                            iRelocTheme.hapticLight()
                            selectedWaypointIndex = nil
                            viewModel.moveRouteWaypoints(fromOffsets: IndexSet(integer: index), toOffset: index + 2)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .frame(width: 30, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.tr("accessibility.move_down"))
                    }
                }
            }

            Button {
                iRelocTheme.hapticLight()
                if selectedWaypointIndex == index {
                    selectedWaypointIndex = nil
                }
                viewModel.removeRouteWaypoint(at: index)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("common.delete"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            isSelected ? iRelocTheme.skyBlue.opacity(0.14) : iRelocTheme.cardSurface,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isSelected ? iRelocTheme.cobaltBlue : Color.clear,
                    lineWidth: 1.2
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            iRelocTheme.hapticLight()
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedWaypointIndex = index
            }
            openFullScreenSearch(target: .replaceWaypoint(index: index, currentName: waypoint.name))
        }
    }

    private var routeFreehandStatusBox: some View {
        let hasDrawn = viewModel.plannedRoutePoints.count >= 2 && !viewModel.isFreehandDrawing
        return HStack(spacing: 8) {
            Image(systemName: hasDrawn ? "checkmark.circle.fill" : "scribble.variable")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(hasDrawn ? iRelocTheme.routeGreen : iRelocTheme.primary)

            Text(
                hasDrawn
                    ? L10n.tr("route.freehand.drawn_compact")
                    : L10n.tr("route.freehand.empty_title")
            )
            .font(.caption.weight(.medium))
            .foregroundStyle(iRelocTheme.onSurface)
            .lineLimit(1)

            Spacer(minLength: 4)

            if viewModel.canContinueFreehandRoute && !viewModel.isFreehandDrawing {
                Button {
                    iRelocTheme.hapticLight()
                    viewModel.beginFreehandDrawing(append: true)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "pencil")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(iRelocTheme.primary)
                        Text(L10n.tr("route.freehand.continue"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(iRelocTheme.onSurface)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(iRelocTheme.surfaceLowest, in: Capsule())
                    .overlay(Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            }

            Button {
                iRelocTheme.hapticLight()
                if viewModel.isFreehandDrawing {
                    viewModel.cancelFreehandDrawing()
                } else {
                    viewModel.beginFreehandDrawing(append: false)
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: viewModel.isFreehandDrawing ? "xmark" : (hasDrawn ? "arrow.counterclockwise" : "pencil"))
                        .font(.system(size: 10, weight: .semibold))
                    Text(
                        viewModel.isFreehandDrawing
                            ? L10n.tr("route.freehand.stop_draw")
                            : (hasDrawn ? L10n.tr("route.freehand.redraw") : L10n.tr("route.freehand.start_draw"))
                    )
                    .font(.caption.weight(.medium))
                }
                .foregroundStyle(hasDrawn ? iRelocTheme.onSurfaceVariant : iRelocTheme.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(iRelocTheme.surfaceLowest, in: Capsule())
                .overlay(Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
        }
        .irelocTonalCard(cornerRadius: 16, padding: 12)
    }

    private func routeMiniIconButton(_ systemName: String, tint: Color = iRelocTheme.onSurfaceVariant, accessibilityLabel: String? = nil, action: @escaping () -> Void) -> some View {
        Button {
            iRelocTheme.hapticLight()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(iRelocTheme.cardSurface, in: Circle())
                .overlay(Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.8))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel ?? systemName)
    }

    private func routeSpeedControlRow(liveSpeedMps: Double?) -> some View {
        let preset = viewModel.routePreset
        let isPaceMode = preset.usesPaceControl
        let displayValue: String = {
            if let liveMps = liveSpeedMps {
                return liveSpeedLabel(liveMps)
            }
            if isPaceMode, let pace = RouteGeometry.formatPacePerKm(viewModel.routeSpeedMps) {
                return pace
            }
            return RouteGeometry.formatSpeedKmh(viewModel.routeSpeedMps)
        }()
        let isExpanded = liveSpeedMps != nil || isRouteSpeedDrawerExpanded

        return VStack(spacing: 8) {
            HStack(spacing: 6) {
                if liveSpeedMps != nil {
                    Image(systemName: "speedometer")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iRelocTheme.tertiary)
                }
                Text(liveSpeedMps != nil ? L10n.tr("route.speed.live_label") : L10n.tr("route.pace.title_compact"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    iRelocTheme.hapticLight()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        isRouteSpeedDrawerExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(displayValue)
                            .font(.caption.monospaced().monospacedDigit())
                            .foregroundStyle(iRelocTheme.primary)
                            .lineLimit(1)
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

            if isExpanded {
                HStack(spacing: 8) {
                    routeSpeedStepButton(
                        systemName: "minus",
                        accessibilityLabel: L10n.tr("accessibility.decrease_speed")
                    ) {
                        nudgeRouteSpeed(faster: false)
                    }
                    if isPaceMode {
                        Slider(
                            value: paceSliderBinding,
                            in: 0...(preset.paceRangeSecondsPerKm.upperBound - preset.paceRangeSecondsPerKm.lowerBound),
                            step: 5.0
                        )
                        .tint(iRelocTheme.cobaltBlue)
                    } else {
                        Slider(
                            value: kmhSliderBinding,
                            in: preset.speedRangeKmh,
                            step: preset.speedStepKmh
                        )
                        .tint(iRelocTheme.cobaltBlue)
                    }
                    routeSpeedStepButton(
                        systemName: "plus",
                        accessibilityLabel: L10n.tr("accessibility.increase_speed")
                    ) {
                        nudgeRouteSpeed(faster: true)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .irelocTonalCard(cornerRadius: 18, padding: 12)
    }

    private func routeSpeedStepButton(systemName: String, accessibilityLabel: String, action: @escaping () -> Void) -> some View {
        Button {
            iRelocTheme.hapticLight()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(iRelocTheme.onSurface)
                .frame(width: 24, height: 24)
                .background(iRelocTheme.surfaceLowest, in: Circle())
                .overlay(
                    Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.55), lineWidth: 0.75)
                )
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    /// Inverted pace slider binding for walking/running: moving right increases speed (decreases s/km).
    private var paceSliderBinding: Binding<Double> {
        let range = viewModel.routePreset.paceRangeSecondsPerKm
        let span = range.upperBound - range.lowerBound
        return Binding<Double>(
            get: {
                let currentPace = 1000.0 / max(0.3, viewModel.routeSpeedMps)
                let clamped = min(range.upperBound, max(range.lowerBound, currentPace))
                return range.upperBound - clamped
            },
            set: { newSliderValue in
                let clampedSlider = min(span, max(0.0, newSliderValue))
                let targetPace = max(30.0, range.upperBound - clampedSlider)
                viewModel.routeSpeedMps = min(50.0, max(0.3, 1000.0 / targetPace))
            }
        )
    }

    /// Clamped km/h slider binding for cycling/driving.
    private var kmhSliderBinding: Binding<Double> {
        let range = viewModel.routePreset.speedRangeKmh
        return Binding<Double>(
            get: {
                let kmh = viewModel.routeSpeedMps * 3.6
                return min(range.upperBound, max(range.lowerBound, kmh))
            },
            set: { newKmh in
                viewModel.routeSpeedMps = min(50.0, max(0.3, newKmh / 3.6))
            }
        )
    }

    private func nudgeRouteSpeed(faster: Bool) {
        let preset = viewModel.routePreset
        if preset.usesPaceControl {
            let currentPaceSec = Int((1000.0 / max(0.3, viewModel.routeSpeedMps)).rounded())
            let nextPaceSec = faster
                ? max(60, currentPaceSec - 5)
                : min(1800, currentPaceSec + 5)
            viewModel.routeSpeedMps = min(50.0, max(0.3, 1000.0 / Double(nextPaceSec)))
        } else {
            let stepKmh: Double = preset == .driving ? 5.0 : 1.0
            let currentKmh = (viewModel.routeSpeedMps * 3.6).rounded()
            let nextKmh = faster
                ? min(180.0, currentKmh + stepKmh)
                : max(2.0, currentKmh - stepKmh)
            viewModel.routeSpeedMps = min(50.0, max(0.3, nextKmh / 3.6))
        }
    }

    private var defaultRouteSaveName: String {
        if let imported = viewModel.importedRouteTitle, !imported.isEmpty {
            return imported
        }
        if viewModel.isCurrentRouteFreehand {
            return "\(L10n.tr("route.creation.freehand")) \(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))"
        }
        if let first = viewModel.routeWaypoints.first?.name,
           let last = viewModel.routeWaypoints.last?.name,
           first != last {
            return "\(first) → \(last)"
        }
        return "\(viewModel.routePreset.title) \(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))"
    }

    private var routeHeaderTitle: String {
        if viewModel.isRouteSessionActive, let prog = viewModel.trajectoryProgress {
            if prog.isCompleted {
                return L10n.tr("route.status.completed")
            } else if prog.isPaused {
                return L10n.tr("route.status.paused")
            } else if prog.isWaitingForStartLock {
                return prog.cumulativeTraveledMeters > 1.0
                    ? L10n.tr("route.status.waiting_relock")
                    : L10n.tr("route.status.waiting_lock")
            } else if prog.isBriefStopping {
                return L10n.tr("route.status.brief_stop")
            } else if let maxLaps = prog.targetLaps, viewModel.routeLoopMode != .once {
                return L10n.format("route.status.moving_lap_goal", prog.lapCount, maxLaps)
            } else if viewModel.routeLoopMode != .once {
                return L10n.format("route.status.moving_lap", prog.lapCount)
            } else {
                return L10n.tr("route.status.moving")
            }
        }
        if viewModel.isPlanningRoute {
            return L10n.tr("route.planning.calculating")
        }
        if viewModel.isFreehandDrawing {
            return L10n.tr("route.freehand.drawing_title")
        }
        if viewModel.isCurrentRouteFreehand {
            if viewModel.plannedRoutePoints.count >= 2 {
                if let imported = viewModel.importedRouteTitle, !imported.isEmpty {
                    return "\(imported) · \(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))"
                }
                let key = viewModel.routeLoopMode == .loop
                    ? "route.freehand.ready_loop_title"
                    : "route.freehand.ready_title"
                return L10n.format(key, RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))
            }
            return L10n.tr("route.freehand.empty_title")
        }
        switch viewModel.routeWaypoints.count {
        case 0:
            return L10n.tr("route.planning.empty_title")
        case 1:
            return L10n.tr("route.planning.need_end_title")
        default:
            return L10n.format("route.planning.ready_title", RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))
        }
    }

    private var routeHeaderSubtitle: String {
        if viewModel.isRouteSessionActive, let prog = viewModel.trajectoryProgress {
            let pct = Int((prog.progress * 100).rounded())
            let speedForETA = max(prog.currentSpeedMps, viewModel.routeSpeedMps)
            if let goalDist = prog.targetTotalDistanceMeters, goalDist > 0 {
                let traveled = RouteGeometry.formatDistance(prog.cumulativeTraveledMeters)
                let target = RouteGeometry.formatDistance(goalDist)
                let rem = max(0, goalDist - prog.cumulativeTraveledMeters)
                let eta = prog.isCompleted ? L10n.tr("route.eta.done") : RouteGeometry.formatETA(seconds: rem / max(0.3, speedForETA))
                return "\(traveled) / \(target) · \(pct)% · ETA \(eta)"
            }
            let traveled = RouteGeometry.formatDistance(prog.traveledMeters)
            let total = RouteGeometry.formatDistance(prog.totalDistanceMeters)
            let remainingMeters = prog.isReversing ? prog.traveledMeters : max(0, prog.totalDistanceMeters - prog.traveledMeters)
            let eta = prog.isCompleted ? L10n.tr("route.eta.done") : RouteGeometry.formatETA(seconds: remainingMeters / max(0.3, speedForETA))
            return "\(traveled) / \(total) · \(pct)% · ETA \(eta)"
        }
        if viewModel.isFreehandDrawing {
            return L10n.tr("route.freehand.drawing_subtitle")
        }
        if viewModel.isCurrentRouteFreehand {
            if viewModel.plannedRoutePoints.count >= 2 {
                let eta = RouteGeometry.formatETA(seconds: viewModel.plannedRouteDistanceMeters / max(0.3, viewModel.routeSpeedMps))
                return L10n.format("route.freehand.ready_subtitle", viewModel.routeLoopMode.title, eta)
            }
            return L10n.tr("route.freehand.empty_subtitle")
        }
        switch viewModel.routeWaypoints.count {
        case 0:
            return L10n.tr("route.planning.empty_subtitle")
        case 1:
            return L10n.format("route.planning.start_selected", viewModel.routeWaypoints[0].name)
        default:
            let eta = RouteGeometry.formatETA(seconds: viewModel.plannedRouteDistanceMeters / max(0.3, viewModel.routeSpeedMps))
            return L10n.format("route.planning.ready_subtitle", viewModel.routeWaypoints.count, eta)
        }
    }

    private func liveSpeedLabel(_ mps: Double) -> String {
        let kmh = RouteGeometry.formatSpeedKmh(mps)
        if (viewModel.routePreset == .running || viewModel.routePreset == .walking),
           let pace = RouteGeometry.formatPacePerKm(mps) {
            return "\(kmh) · \(pace)"
        }
        return kmh
    }

    @ViewBuilder
    private var restoreLocationStatusBanner: some View {
        if viewModel.needsRestoreLocationRefresh {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .foregroundStyle(iRelocTheme.amberSolid)
                    Text(L10n.tr("map.restore.banner.stale"))
                        .font(.caption)
                        .foregroundStyle(iRelocTheme.onSurface)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button {
                    iRelocTheme.hapticMedium()
                    viewModel.launchOneTapRestoreRefresh()
                } label: {
                    Label(L10n.tr("map.restore.banner.button"), systemImage: "pip.enter")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(iRelocTheme.amberSolid, in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(12)
            .background(iRelocTheme.amberSolid.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.amberSolid.opacity(0.28), lineWidth: 0.85)
            )
        } else {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.tr("map.restore.banner.working"))
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(L10n.tr("map.restore.banner.refresh_now")) {
                    iRelocTheme.hapticLight()
                    viewModel.launchOneTapRestoreRefresh()
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(iRelocTheme.surfaceLowest, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.55), lineWidth: 0.8)
                )
                .foregroundStyle(iRelocTheme.primary)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
            )
        }
    }

    @ViewBuilder
    private var liveTriggerStatusBanner: some View {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(iRelocTheme.tertiary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("map.live.confirmed.title"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iRelocTheme.tertiary)
                    Text(L10n.tr("map.live.confirmed.subtitle"))
                        .font(.caption2)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(iRelocTheme.routeGreen.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.routeGreen.opacity(0.28), lineWidth: 0.85)
            )

        case .injectingPendingLock where viewModel.needsLocationServiceRefresh,
             .waitingSubscription where viewModel.needsLocationServiceRefresh:
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "bolt.circle.fill")
                        .foregroundStyle(iRelocTheme.amberSolid)
                    Text(
                        viewModel.injectionPhase == .waitingSubscription
                            ? L10n.tr("map.live.waiting_sub.detail")
                            : (viewModel.isDistantFromRealLocation
                                ? L10n.tr("map.live.pending_lock.distant_detail")
                                : L10n.tr("map.live.pending_lock.detail"))
                    )
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurface)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 8) {
                    Button {
                        iRelocTheme.hapticMedium()
                        viewModel.launchOneTapLocationRefresh()
                    } label: {
                        Label(L10n.tr("map.live.refresh_button"), systemImage: "pip.enter")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(iRelocTheme.amberSolid, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    Button {
                        iRelocTheme.hapticLight()
                        viewModel.retryAutoLock()
                    } label: {
                        Text(L10n.tr("common.retry"))
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(iRelocTheme.surfaceLowest, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.55), lineWidth: 0.8)
                            )
                            .foregroundStyle(iRelocTheme.onSurface)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
            .background(iRelocTheme.amberSolid.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.amberSolid.opacity(0.28), lineWidth: 0.85)
            )

        default:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(iRelocTheme.primary)
                Text(
                    viewModel.injectionPhase == .connecting
                        ? L10n.tr("map.live.connecting")
                        : (viewModel.injectionPhase == .waitingSubscription
                            ? L10n.tr("map.live.waking_sub")
                            : L10n.tr("map.live.injecting"))
                )
                .font(.caption)
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if viewModel.snapshot.authenticated {
                    Button(L10n.tr("map.live.force_refresh")) {
                        iRelocTheme.hapticLight()
                        viewModel.launchOneTapLocationRefresh()
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(iRelocTheme.surfaceLowest, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.55), lineWidth: 0.8)
                    )
                    .foregroundStyle(iRelocTheme.primary)
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
            )
        }
    }

    // MARK: - Real Location Locate Helpers

    private func beginLocateRealLocation() {
        if let cachedWGS = cachedRealLocationWGS,
           let updatedAt = cachedRealLocationAt,
           abs(updatedAt.timeIntervalSinceNow) < realLocationCacheTTL {
            cancelPendingRealLocation()
            cameraTarget = viewModel.toMapCoordinate(cachedWGS)
            return
        }
        if let latest = viewModel.coreLocation.latest,
           latest.isProducedByAccessory != true,
           abs(latest.timestamp.timeIntervalSinceNow) < realLocationCacheTTL {
            let wgs = CLLocationCoordinate2D(latitude: latest.latitude, longitude: latest.longitude)
            cachedRealLocationWGS = wgs
            cachedRealLocationAt = latest.timestamp
            cancelPendingRealLocation()
            cameraTarget = viewModel.toMapCoordinate(wgs)
            return
        }

        let status = viewModel.locationAuthorizationStatus
        if status == .denied || status == .restricted {
            cancelPendingRealLocation()
            viewModel.openAppSettings()
            return
        }
        realLocationTimeoutWorkItem?.cancel()
        pendingFlyToRealLocation = true
        viewModel.coreLocation.requestOneShot()

        let work = DispatchWorkItem {
            guard pendingFlyToRealLocation else { return }
            finishRealLocationFallbackIfNeeded()
        }
        realLocationTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: work)
    }

    private func completeFlyToRealLocation(with wgsCoord: CLLocationCoordinate2D) {
        realLocationTimeoutWorkItem?.cancel()
        realLocationTimeoutWorkItem = nil
        pendingFlyToRealLocation = false
        cachedRealLocationWGS = wgsCoord
        cachedRealLocationAt = Date()
        cameraTarget = viewModel.toMapCoordinate(wgsCoord)
        iRelocTheme.hapticSuccess()
    }

    private func finishRealLocationFallbackIfNeeded() {
        realLocationTimeoutWorkItem?.cancel()
        realLocationTimeoutWorkItem = nil
        pendingFlyToRealLocation = false
        if let real = viewModel.coreLocation.latest, real.isProducedByAccessory != true {
            let wgs = CLLocationCoordinate2D(latitude: real.latitude, longitude: real.longitude)
            cachedRealLocationWGS = wgs
            cachedRealLocationAt = real.timestamp
            cameraTarget = viewModel.toMapCoordinate(wgs)
        }
    }

    private func cancelPendingRealLocation() {
        realLocationTimeoutWorkItem?.cancel()
        realLocationTimeoutWorkItem = nil
        pendingFlyToRealLocation = false
    }

    // MARK: - Map Tap Action

    private func handleMapTap(_ coord: CLLocationCoordinate2D) {
        selectedWaypointIndex = nil
        iRelocTheme.hapticLight()
        if isRouteMode {
            guard !viewModel.isRouteSessionActive else { return }
            if viewModel.routeCreationMode == .freehand {
                return
            }
            viewModel.addRouteWaypoint(fromMapCoordinate: coord)
        } else if viewModel.isJoystickSessionActive {
            return
        } else {
            viewModel.selectLocationFromMap(coord)
        }
    }
}
