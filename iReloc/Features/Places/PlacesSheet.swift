import CoreLocation
import SwiftUI
import UIKit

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

        let minLat = sampled.map(\.latitude).min() ?? 0
        let maxLat = sampled.map(\.latitude).max() ?? 0
        let minLon = sampled.map(\.longitude).min() ?? 0
        let maxLon = sampled.map(\.longitude).max() ?? 0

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

private enum RouteTypeFilter: String, CaseIterable, Identifiable {
    case all
    case planned
    case freehand

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return L10n.tr("logs.category.all")
        case .planned: return L10n.tr("route.creation.road")
        case .freehand: return L10n.tr("route.creation.freehand")
        }
    }
}

struct PlacesSheet: View {
    @ObservedObject var viewModel: iRelocViewModel
    let onSelect: (CLLocationCoordinate2D) -> Void
    let onImportGPX: () -> Void
    let onExportGPX: (SavedRoute) -> Void
    let onExportFavoriteGPX: (FavoriteLocation) -> Void
    let onExportBackup: () -> Void
    let onImportBackup: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var tab = 0
    /// `nil` = all groups, `""` = ungrouped only, non-empty = specific group
    @State private var selectedGroupFilter: String? = nil
    @State private var routeFilter: RouteTypeFilter = .all

    @State private var isQuickSaveFavoriteExpanded = false
    @State private var newFavoriteName = ""
    @FocusState private var isFavoriteNameFocused: Bool

    @State private var isQuickSaveRouteExpanded = false
    @State private var newRouteName = ""

    @State private var editingFavorite: FavoriteLocation?
    @State private var renamingRoute: SavedRoute?
    @State private var renameText = ""
    @State private var copiedItemID: UUID?
    @State private var pendingStopAndLoadRoute: SavedRoute?

    private var filteredFavorites: [FavoriteLocation] {
        viewModel.favorites.filter { fav in
            if let groupFilter = selectedGroupFilter {
                if groupFilter.isEmpty {
                    if let g = fav.group, !g.isEmpty { return false }
                } else if fav.group != groupFilter {
                    return false
                }
            }
            return true
        }
    }

    private var filteredRoutes: [SavedRoute] {
        viewModel.savedRoutes.filter { route in
            switch routeFilter {
            case .all: return true
            case .planned: return !route.isFreehand
            case .freehand: return route.isFreehand
            }
        }
    }

    private var defaultCurrentRouteName: String {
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

    var body: some View {
        ZStack {
            iRelocTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                stickyHeader

                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 18) {
                            Color.clear
                                .frame(height: 0)
                                .id("placesTopAnchor")

                            if tab == 0 {
                                favoritesTabContent(scrollProxy: scrollProxy)
                            } else {
                                routesTabContent
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 16)
                    }
                    .scrollDismissesKeyboard(.interactively)

                    stickyFooter(scrollProxy: scrollProxy)
                }
            }
        }
        .onAppear {
            if viewModel.controlMode == .route {
                tab = 1
            }
        }
        .irelocOnChange(of: viewModel.favoriteGroups) { groups in
            if let selected = selectedGroupFilter, !selected.isEmpty, !groups.contains(selected) {
                selectedGroupFilter = nil
            } else if groups.isEmpty && selectedGroupFilter != nil {
                selectedGroupFilter = nil
            }
        }
        .alert(L10n.tr("places.rename.title"), isPresented: Binding(
            get: { renamingRoute != nil },
            set: { if !$0 { renamingRoute = nil } }
        )) {
            TextField(L10n.tr("places.rename.placeholder"), text: $renameText)
            Button(L10n.tr("common.cancel"), role: .cancel) {
                renamingRoute = nil
            }
            Button(L10n.tr("common.save")) {
                if let route = renamingRoute {
                    viewModel.renameSavedRoute(id: route.id, newName: renameText)
                }
                renamingRoute = nil
            }
        }
        .alert(
            L10n.tr("places.routes.switch_confirm.title"),
            isPresented: Binding(
                get: { pendingStopAndLoadRoute != nil },
                set: { if !$0 { pendingStopAndLoadRoute = nil } }
            ),
            presenting: pendingStopAndLoadRoute
        ) { route in
            Button(L10n.tr("common.cancel"), role: .cancel) {
                pendingStopAndLoadRoute = nil
            }
            Button(L10n.tr("places.routes.switch_confirm.action"), role: .destructive) {
                pendingStopAndLoadRoute = nil
                viewModel.stopAndRestore()
                loadRouteImmediately(route)
            }
        } message: { route in
            Text(L10n.format("places.routes.switch_confirm.message", route.name))
        }
    }

    // MARK: - Sticky Header

    private var stickyHeader: some View {
        iRelocModalHeader(title: L10n.tr("places.title"), onDismiss: { dismiss() }) {
            Menu {
                Button {
                    dismiss()
                    onExportBackup()
                } label: {
                    Label(L10n.tr("backup.action.export"), systemImage: "square.and.arrow.up")
                }
                Button {
                    dismiss()
                    onImportBackup()
                } label: {
                    Label(L10n.tr("backup.action.import"), systemImage: "square.and.arrow.down")
                }
                if !viewModel.isRouteSessionActive {
                    Divider()
                    Button {
                        dismiss()
                        onImportGPX()
                    } label: {
                        Label(L10n.tr("gpx.action.import"), systemImage: "map")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                    .frame(width: 40, height: 40)
                    .background {
                        Circle()
                            .fill(.regularMaterial)
                            .overlay(Circle().fill(iRelocTheme.pillGlassTint))
                    }
                    .overlay(
                        Circle()
                            .strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.9)
                    )
                    .shadow(color: Color.black.opacity(0.08), radius: 8, y: 3)
            }
            .buttonStyle(.plain)
            .tint(iRelocTheme.onSurface)
            .accessibilityLabel(L10n.tr("common.actions"))
        } bottomContent: {
            // Segmented Tabs: Pins vs Routes
            HStack(spacing: 4) {
                tabButton(index: 0, title: L10n.tr("places.tab.points_only"), systemImage: "mappin.and.ellipse")
                tabButton(index: 1, title: L10n.tr("places.tab.routes_only"), systemImage: "point.topleft.down.curvedto.point.bottomright.up")
            }
            .padding(4)
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func tabButton(index: Int, title: String, systemImage: String) -> some View {
        let active = tab == index
        return Button {
            iRelocTheme.hapticLight()
            withAnimation(.easeInOut(duration: 0.16)) {
                tab = index
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                active ? iRelocTheme.surfaceLowest : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .shadow(color: active ? Color.black.opacity(0.06) : .clear, radius: 3, y: 1)
            .foregroundStyle(active ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Tab 0: Saved Pins

    @ViewBuilder
    private func favoritesTabContent(scrollProxy: ScrollViewProxy) -> some View {
        if !viewModel.favoriteGroups.isEmpty {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        groupFilterPill(
                            title: L10n.tr("places.group.all"),
                            dotColor: nil,
                            value: nil
                        )
                        ForEach(viewModel.favoriteGroups, id: \.self) { grp in
                            groupFilterPill(
                                title: grp,
                                dotColor: FavoriteGroupColor.color(for: grp),
                                value: grp
                            )
                        }
                        let ungroupedCount = viewModel.favorites.filter { ($0.group ?? "").isEmpty }.count
                        if ungroupedCount > 0 {
                            groupFilterPill(
                                title: L10n.tr("places.group.ungrouped"),
                                dotColor: iRelocTheme.onSurfaceVariant,
                                value: ""
                            )
                        }
                    }
                }

                Text(L10n.format("places.count.items", filteredFavorites.count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .fixedSize()
            }
        }

        if isQuickSaveFavoriteExpanded {
            quickSaveFavoriteEditorCard
        }

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.tr("places.favorites.header"))
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                Spacer()
                if viewModel.favoriteGroups.isEmpty {
                    Text(L10n.format("places.count.items", filteredFavorites.count))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                }
            }

            if filteredFavorites.isEmpty {
                emptyStateCard(
                    icon: "star",
                    title: L10n.tr("places.favorites.empty")
                )
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(filteredFavorites.enumerated()), id: \.element.id) { idx, fav in
                        if idx > 0 {
                            Divider()
                                .overlay(iRelocTheme.outlineVariant.opacity(0.35))
                                .padding(.leading, 60)
                        }
                        favoriteRow(fav, scrollProxy: scrollProxy)
                    }
                }
                .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
    }

    private func groupFilterPill(title: String, dotColor: Color?, value: String?) -> some View {
        let selected = selectedGroupFilter == value
        return Button {
            iRelocTheme.hapticLight()
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedGroupFilter = value
            }
        } label: {
            HStack(spacing: 5) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                }
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                selected ? iRelocTheme.skyBlue.opacity(0.16) : iRelocTheme.cardSurface,
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    selected ? iRelocTheme.cobaltBlue.opacity(0.35) : iRelocTheme.outlineVariant.opacity(0.45),
                    lineWidth: 0.8
                )
            )
            .foregroundStyle(selected ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
        }
        .buttonStyle(.plain)
    }

    private var quickSaveFavoriteEditorCard: some View {
        let inspected = viewModel.inspectedLocation
        let targetLat = editingFavorite?.latitude ?? inspected.latitude
        let targetLon = editingFavorite?.longitude ?? inspected.longitude
        let targetAlt = editingFavorite?.altitude ?? inspected.altitude
        let trimmedName = newFavoriteName.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(editingFavorite != nil ? L10n.tr("places.edit.title") : L10n.tr("places.action.add_favorite"))
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                Spacer()
                Button {
                    closeInlineFavoriteEditor()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .frame(width: 28, height: 28)
                        .background(iRelocTheme.surfaceLowest, in: Circle())
                        .overlay(Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("\(CoordinateTransform.formatHemisphere(latitude: targetLat, longitude: targetLon, decimals: 5)) · \(String(format: "%.1fm", targetAlt))")
                    .font(.caption.monospaced().monospacedDigit())
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .environment(\.layoutDirection, .leftToRight)

                TextField(L10n.tr("places.name.placeholder"), text: $newFavoriteName)
                    .font(.subheadline)
                    .focused($isFavoriteNameFocused)
                    .submitLabel(.done)
                    .onSubmit {
                        if !trimmedName.isEmpty {
                            saveInlineFavorite(trimmedName: trimmedName)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(iRelocTheme.surfaceLowest, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
            }

            HStack {
                Spacer()
                Button(L10n.tr("common.cancel")) {
                    closeInlineFavoriteEditor()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(iRelocTheme.surfaceLowest, in: Capsule())
                .overlay(Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
                .buttonStyle(.plain)

                Button(L10n.tr("common.save")) {
                    saveInlineFavorite(trimmedName: trimmedName)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(iRelocTheme.primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(iRelocTheme.skyBlue.opacity(0.20), in: Capsule())
                .overlay(Capsule().strokeBorder(iRelocTheme.cobaltBlue.opacity(0.45), lineWidth: 0.85))
                .buttonStyle(.plain)
                .disabled(trimmedName.isEmpty)
            }
        }
        .irelocTonalCard(cornerRadius: 18, padding: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(iRelocTheme.cobaltBlue.opacity(0.40), lineWidth: 1.0)
        )
    }

    private func beginInlineAddFavorite(scrollProxy: ScrollViewProxy) {
        iRelocTheme.hapticLight()
        editingFavorite = nil
        newFavoriteName = viewModel.selectedPlaceName
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            isQuickSaveFavoriteExpanded = true
            scrollProxy.scrollTo("placesTopAnchor", anchor: .top)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            isFavoriteNameFocused = true
        }
    }

    private func beginInlineEditFavorite(_ fav: FavoriteLocation, scrollProxy: ScrollViewProxy) {
        iRelocTheme.hapticLight()
        editingFavorite = fav
        newFavoriteName = fav.name
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            isQuickSaveFavoriteExpanded = true
            scrollProxy.scrollTo("placesTopAnchor", anchor: .top)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            isFavoriteNameFocused = true
        }
    }

    private func saveInlineFavorite(trimmedName: String) {
        if let editing = editingFavorite {
            viewModel.updateFavorite(
                id: editing.id,
                name: trimmedName,
                subtitle: editing.subtitle,
                group: editing.group,
                note: editing.note,
                latitude: editing.latitude,
                longitude: editing.longitude,
                altitude: editing.altitude
            )
        } else {
            viewModel.saveCurrentAsFavorite(name: trimmedName)
        }
        closeInlineFavoriteEditor()
        iRelocTheme.hapticSuccess()
    }

    private func closeInlineFavoriteEditor() {
        isFavoriteNameFocused = false
        editingFavorite = nil
        newFavoriteName = ""
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            isQuickSaveFavoriteExpanded = false
        }
    }

    private func favoriteRow(_ fav: FavoriteLocation, scrollProxy: ScrollViewProxy) -> some View {
        let groupTint = FavoriteGroupColor.color(for: fav.group)
        let active = isActiveTarget(fav.latitude, fav.longitude)
        let isBeingEdited = editingFavorite?.id == fav.id && isQuickSaveFavoriteExpanded

        return HStack(spacing: 12) {
            Button {
                selectFavorite(fav)
            } label: {
                HStack(spacing: 12) {
                    SettingsIconBadge(
                        systemName: active ? "location.fill" : (fav.group?.isEmpty == false ? "bookmark.fill" : "star.fill"),
                        color: active ? iRelocTheme.routeGreen : groupTint,
                        size: 32
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(fav.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(isBeingEdited ? iRelocTheme.primary : iRelocTheme.onSurface)
                                .lineLimit(1)

                            if let grp = fav.group, !grp.isEmpty {
                                Text(grp)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(groupTint)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(iRelocTheme.surfaceLowest, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    .lineLimit(1)
                            }
                        }

                        Text(CoordinateTransform.formatHemisphere(latitude: fav.latitude, longitude: fav.longitude, decimals: 4))
                            .font(.caption.monospaced().monospacedDigit())
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                            .lineLimit(1)
                            .environment(\.layoutDirection, .leftToRight)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 6) {
                Button {
                    beginInlineEditFavorite(fav, scrollProxy: scrollProxy)
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isBeingEdited ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                        .frame(width: 32, height: 32)
                        .background(
                            isBeingEdited ? iRelocTheme.skyBlue.opacity(0.16) : iRelocTheme.surfaceLowest,
                            in: Circle()
                        )
                        .overlay(
                            Circle().strokeBorder(
                                isBeingEdited ? iRelocTheme.cobaltBlue.opacity(0.45) : iRelocTheme.outlineVariant.opacity(0.60),
                                lineWidth: 0.8
                            )
                        )
                }
                .buttonStyle(.plain)

                Button {
                    iRelocTheme.hapticLight()
                    if editingFavorite?.id == fav.id {
                        closeInlineFavoriteEditor()
                    }
                    viewModel.deleteFavorite(id: fav.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(iRelocTheme.error)
                        .frame(width: 32, height: 32)
                        .background(iRelocTheme.surfaceLowest, in: Circle())
                        .overlay(Circle().strokeBorder(iRelocTheme.error.opacity(0.40), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contextMenu {
            Button { selectFavorite(fav) } label: {
                Label(L10n.tr("places.action.locate"), systemImage: "location.fill")
            }
            Button {
                beginInlineEditFavorite(fav, scrollProxy: scrollProxy)
            } label: {
                Label(L10n.tr("places.action.edit"), systemImage: "pencil")
            }
            Button {
                copyCoordinates(id: fav.id, name: fav.name, lat: fav.latitude, lon: fav.longitude, alt: fav.altitude)
            } label: {
                Label(L10n.tr("places.action.copy_coords"), systemImage: "doc.on.doc")
            }
            Button {
                dismiss()
                onExportFavoriteGPX(fav)
            } label: {
                Label(L10n.tr("gpx.action.export"), systemImage: "square.and.arrow.up")
            }
            Divider()
            Button(role: .destructive) {
                if editingFavorite?.id == fav.id {
                    closeInlineFavoriteEditor()
                }
                viewModel.deleteFavorite(id: fav.id)
            } label: {
                Label(L10n.tr("common.delete"), systemImage: "trash")
            }
        }
    }

    // MARK: - Tab 1: Saved Routes

    @ViewBuilder
    private var routesTabContent: some View {
        // Dashed-border GPX Import Dropzone Card
        if !viewModel.isRouteSessionActive {
            HStack(spacing: 12) {
                SettingsIconBadge(systemName: "square.and.arrow.down", color: iRelocTheme.primary, size: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("gpx.action.import"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(iRelocTheme.onSurface)
                    Text(L10n.tr("places.gpx.import_subtitle"))
                        .font(.caption)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    iRelocTheme.hapticLight()
                    dismiss()
                    onImportGPX()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.caption.weight(.bold))
                        Text(L10n.tr("places.gpx.select_file"))
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(iRelocTheme.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(iRelocTheme.surfaceLowest, in: Capsule())
                    .overlay(Capsule().strokeBorder(iRelocTheme.cobaltBlue.opacity(0.45), lineWidth: 0.9))
                }
                .buttonStyle(.plain)
            }
            .irelocTonalCard(cornerRadius: 18, padding: 16)
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.cobaltBlue.opacity(0.45), style: StrokeStyle(lineWidth: 1.0, dash: [5, 4]))
            )
        }

        if viewModel.plannedRoutePoints.count >= 2 && !viewModel.isPlanningRoute {
            quickSaveCurrentRouteCard
        }

        // Route Filter Pills + Count
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(RouteTypeFilter.allCases) { filter in
                        let selected = routeFilter == filter
                        Button {
                            iRelocTheme.hapticLight()
                            withAnimation(.easeInOut(duration: 0.15)) {
                                routeFilter = filter
                            }
                        } label: {
                            Text(filter.title)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    selected ? iRelocTheme.skyBlue.opacity(0.16) : iRelocTheme.cardSurface,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        selected ? iRelocTheme.cobaltBlue.opacity(0.35) : iRelocTheme.outlineVariant.opacity(0.45),
                                        lineWidth: 0.8
                                    )
                                )
                                .foregroundStyle(selected ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Text(L10n.format("places.count.items", filteredRoutes.count))
                .font(.caption.monospacedDigit())
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .fixedSize()
        }

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.tr("places.routes.header"))
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                Spacer()
            }

            if filteredRoutes.isEmpty {
                emptyStateCard(
                    icon: "point.topleft.down.curvedto.point.bottomright.up",
                    title: L10n.tr("places.routes.empty")
                )
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(filteredRoutes.enumerated()), id: \.element.id) { idx, route in
                        if idx > 0 {
                            Divider()
                                .overlay(iRelocTheme.outlineVariant.opacity(0.35))
                                .padding(.leading, 68)
                        }
                        savedRouteRow(route)
                    }
                }
                .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
    }

    private var quickSaveCurrentRouteCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                RoutePolylineThumbnail(
                    points: viewModel.plannedRoutePoints,
                    isFreehand: viewModel.isCurrentRouteFreehand,
                    isClosedLoop: viewModel.routeLoopMode == .loop,
                    size: 42
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("places.routes.save_current"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(iRelocTheme.onSurface)
                        .lineLimit(1)
                    Text("\(viewModel.routePreset.title) · \(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters)) · \(viewModel.routeLoopMode.title)")
                        .font(.caption)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    iRelocTheme.hapticLight()
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        if !isQuickSaveRouteExpanded {
                            if newRouteName.isEmpty {
                                newRouteName = defaultCurrentRouteName
                            }
                            isQuickSaveRouteExpanded = true
                        } else {
                            isQuickSaveRouteExpanded = false
                        }
                    }
                } label: {
                    Text(isQuickSaveRouteExpanded ? L10n.tr("common.cancel") : L10n.tr("common.save"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(iRelocTheme.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(iRelocTheme.surfaceLowest, in: Capsule())
                        .overlay(Capsule().strokeBorder(iRelocTheme.cobaltBlue.opacity(0.40), lineWidth: 0.85))
                }
                .buttonStyle(.plain)
            }

            if isQuickSaveRouteExpanded {
                HStack(spacing: 8) {
                    TextField(L10n.tr("route.save.placeholder"), text: $newRouteName)
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(iRelocTheme.surfaceLowest, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))

                    let trimmed = newRouteName.trimmingCharacters(in: .whitespacesAndNewlines)
                    Button(L10n.tr("common.save")) {
                        viewModel.saveCurrentRoute(name: trimmed)
                        newRouteName = ""
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            isQuickSaveRouteExpanded = false
                        }
                        iRelocTheme.hapticSuccess()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(iRelocTheme.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(iRelocTheme.skyBlue.opacity(0.20), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(iRelocTheme.cobaltBlue.opacity(0.40), lineWidth: 0.85))
                    .buttonStyle(.plain)
                    .disabled(trimmed.isEmpty)
                }
            }
        }
        .irelocTonalCard(cornerRadius: 18, padding: 14)
    }

    private func savedRouteRow(_ route: SavedRoute) -> some View {
        let typeTint: Color = route.isFreehand ? iRelocTheme.tertiary : iRelocTheme.primary

        return HStack(spacing: 12) {
            RoutePolylineThumbnail(
                points: route.points,
                isFreehand: route.isFreehand,
                isClosedLoop: route.loopMode == .loop,
                size: 42
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(route.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurface)
                        .lineLimit(1)

                    Text(route.isFreehand ? L10n.tr("route.creation.freehand") : L10n.tr("route.creation.road"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(typeTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(iRelocTheme.surfaceLowest, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .lineLimit(1)
                }

                Text("\(RouteGeometry.formatDistance(route.totalDistanceMeters)) · \(routeSpeedOrPaceText(route)) · \(route.loopMode.title)")
                    .font(.caption.monospaced().monospacedDigit())
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                Button {
                    loadRoute(route)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(iRelocTheme.primary)
                        .frame(width: 32, height: 32)
                        .background(iRelocTheme.surfaceLowest, in: Circle())
                        .overlay(Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
                }
                .buttonStyle(.plain)

                Button {
                    iRelocTheme.hapticLight()
                    viewModel.deleteSavedRoute(id: route.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(iRelocTheme.error)
                        .frame(width: 32, height: 32)
                        .background(iRelocTheme.surfaceLowest, in: Circle())
                        .overlay(Circle().strokeBorder(iRelocTheme.error.opacity(0.40), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture {
            loadRoute(route)
        }
        .contextMenu {
            Button { loadRoute(route) } label: {
                Label(L10n.tr("places.action.load_route"), systemImage: "play.circle")
            }
            Button {
                dismiss()
                onExportGPX(route)
            } label: {
                Label(L10n.tr("gpx.action.export"), systemImage: "square.and.arrow.up")
            }
            Button {
                renameText = route.name
                renamingRoute = route
            } label: {
                Label(L10n.tr("common.rename"), systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                viewModel.deleteSavedRoute(id: route.id)
            } label: {
                Label(L10n.tr("common.delete"), systemImage: "trash")
            }
        }
    }

    // MARK: - Sticky Footer

    private func stickyFooter(scrollProxy: ScrollViewProxy) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(iRelocTheme.outlineVariant.opacity(0.4))
                .frame(height: 0.5)

            if tab == 0 {
                iRelocLiquidGlassButton(
                    title: L10n.tr("places.action.add_favorite"),
                    systemImage: "plus.circle"
                ) {
                    beginInlineAddFavorite(scrollProxy: scrollProxy)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 16)
            } else {
                iRelocLiquidGlassButton(
                    title: L10n.tr("gpx.action.import"),
                    systemImage: "square.and.arrow.down",
                    disabled: viewModel.isRouteSessionActive
                ) {
                    dismiss()
                    onImportGPX()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
        }
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(iRelocTheme.headerSurface)
        }
    }

    // MARK: - Helpers

    private func isActiveTarget(_ lat: Double, _ lon: Double) -> Bool {
        let loc = viewModel.inspectedLocation
        return abs(loc.latitude - lat) < 1e-4 && abs(loc.longitude - lon) < 1e-4
    }

    private func selectFavorite(_ fav: FavoriteLocation) {
        iRelocTheme.hapticLight()
        if viewModel.controlMode == .route && !viewModel.isRouteSessionActive {
            if viewModel.routeCreationMode == .freehand {
                onSelect(viewModel.toMapCoordinate(CLLocationCoordinate2D(latitude: fav.latitude, longitude: fav.longitude)))
            } else {
                viewModel.addRouteWaypointWGS(
                    RoutePoint(latitude: fav.latitude, longitude: fav.longitude, altitude: fav.altitude),
                    name: fav.name
                )
                if let last = viewModel.routeMapWaypointCoordinates.last {
                    onSelect(last)
                }
            }
        } else if viewModel.isJoystickSessionActive {
            onSelect(viewModel.toMapCoordinate(CLLocationCoordinate2D(latitude: fav.latitude, longitude: fav.longitude)))
        } else {
            viewModel.selectWGSLocation(
                TargetLocation(latitude: fav.latitude, longitude: fav.longitude, altitude: fav.altitude),
                name: fav.name,
                address: fav.subtitle
            )
            onSelect(viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate)
        }
        dismiss()
    }

    private func copyCoordinates(id: UUID, name: String, lat: Double, lon: Double, alt: Double) {
        UIPasteboard.general.string = "\(name) (\(String(format: "%.6f, %.6f, %.1fm", lat, lon, alt)))"
        iRelocTheme.hapticSuccess()
        copiedItemID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedItemID == id {
                copiedItemID = nil
            }
        }
    }

    private func routeSpeedOrPaceText(_ route: SavedRoute) -> String {
        if (route.preset == .walking || route.preset == .running),
           let pace = RouteGeometry.formatPacePerKm(route.speedMetersPerSecond) {
            return pace
        }
        return RouteGeometry.formatSpeedKmh(route.speedMetersPerSecond)
    }

    private func loadRoute(_ route: SavedRoute) {
        if viewModel.snapshot.isRunning {
            iRelocTheme.hapticMedium()
            pendingStopAndLoadRoute = route
            return
        }
        loadRouteImmediately(route)
    }

    private func loadRouteImmediately(_ route: SavedRoute) {
        iRelocTheme.hapticLight()
        viewModel.loadSavedRoute(route)
        if let first = viewModel.routeMapWaypointCoordinates.first ?? viewModel.routeMapPolylineCoordinates.first {
            onSelect(first)
        }
        dismiss()
    }

    private func emptyStateCard(icon: String, title: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(iRelocTheme.onSurfaceVariant.opacity(0.65))
            Text(title)
                .font(.subheadline)
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .irelocTonalCard(cornerRadius: 18, padding: 16)
    }
}
