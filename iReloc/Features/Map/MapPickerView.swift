import Combine
import CoreLocation
import MapKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private final class MapRegionBox {
    var region: MKCoordinateRegion?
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

    @Namespace private var searchNamespace
    @State private var showFullScreenSearch = false
    @State private var searchTarget: SearchSelectionTarget = .inspectLocation
    @State private var selectedWaypointIndex: Int? = nil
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

            MapControlDeck(
                viewModel: viewModel,
                selectedWaypointIndex: $selectedWaypointIndex,
                cameraTarget: $cameraTarget,
                floatingCardMaxWidth: floatingCardMaxWidth,
                isRouteMode: isRouteMode,
                onSearch: { openFullScreenSearch(target: $0) },
                presentGPXImporter: { presentGPXImporter() },
                onShare: { activeSheet = .share(SharedFileItem(url: $0)) },
                onShowProxyRules: { activeSheet = .proxyRules }
            )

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

                    VStack(spacing: 10) {
                        HStack(alignment: .top, spacing: 12) {
                            MapSessionStatusPill(viewModel: viewModel) {
                                activeSheet = .protocolLogs
                            }
                            Spacer(minLength: 4)
                            rightControlDock
                        }

                        if let interrupted = viewModel.interruptedSession, !viewModel.snapshot.isRunning {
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
        .irelocOnChange(of: viewModel.snapshot.isRunning) { running in
            if running && pendingFlyToRealLocation { cancelPendingRealLocation() }
        }
        // A new subscription replays the previous fix. Only a fresh event can finish a pending request.
        .onReceive(viewModel.coreLocation.$latest.dropFirst()) { latest in
            guard !viewModel.snapshot.isRunning,
                  let latest, latest.isProducedByAccessory != true,
                  abs(latest.timestamp.timeIntervalSinceNow) < realLocationCacheTTL else { return }
            let wgsCoord = CLLocationCoordinate2D(latitude: latest.latitude, longitude: latest.longitude)
            if pendingFlyToRealLocation {
                completeFlyToRealLocation(with: wgsCoord, timestamp: latest.timestamp)
            } else if cachedRealLocationWGS != nil {
                cachedRealLocationWGS = wgsCoord
                cachedRealLocationAt = latest.timestamp
            }
        }
        .onReceive(viewModel.coreLocation.$isRequestingOneShot.dropFirst()) { requesting in
            guard !requesting, pendingFlyToRealLocation, !viewModel.snapshot.isRunning else { return }
            finishRealLocationFallbackIfNeeded()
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

        let work = DispatchWorkItem {
            guard pendingFlyToRealLocation else { return }
            finishRealLocationFallbackIfNeeded()
        }
        realLocationTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: work)
        viewModel.coreLocation.requestOneShot()
    }

    private func completeFlyToRealLocation(with wgsCoord: CLLocationCoordinate2D, timestamp: Date) {
        cancelPendingRealLocation()
        cachedRealLocationWGS = wgsCoord
        cachedRealLocationAt = timestamp
        cameraTarget = viewModel.toMapCoordinate(wgsCoord)
        iRelocTheme.hapticSuccess()
    }

    private func finishRealLocationFallbackIfNeeded() {
        cancelPendingRealLocation()
        guard !viewModel.snapshot.isRunning else { return }
        if let real = viewModel.coreLocation.latest, real.isProducedByAccessory != true,
           abs(real.timestamp.timeIntervalSinceNow) < realLocationCacheTTL {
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
