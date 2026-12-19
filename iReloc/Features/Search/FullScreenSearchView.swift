import CoreLocation
import GeoKit
import MapKit
import SwiftUI

enum SearchSelectionTarget: Equatable {
    case inspectLocation
    case addWaypoint
    case replaceWaypoint(index: Int, currentName: String?)
}

enum SearchHistoryFilter: String, CaseIterable, Identifiable {
    case all
    case fixed
    case route
    case joystick

    var id: String { rawValue }

    func title(in strings: L10n.Resources) -> String {
        switch self {
        case .all: return strings.tr("logs.category.all")
        case .fixed: return strings.tr("search.history.filter.fixed")
        case .route: return strings.tr("mode.route")
        case .joystick: return strings.tr("mode.joystick")
        }
    }
}

/// Native iOS 16+ wrapping flow layout for recent search and favorite chips.
// MARK: - Full-Screen Animated Search View

struct FullScreenSearchView: View {
    @Environment(\.appStrings) private var strings
    @ObservedObject var viewModel: iRelocViewModel
    let target: SearchSelectionTarget
    let searchRegion: MKCoordinateRegion
    let wgsSearchRegion: MKCoordinateRegion
    let namespace: Namespace.ID
    let onDismiss: () -> Void
    let onOpenManageFavorites: () -> Void
    let onFocusCamera: (CLLocationCoordinate2D) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var searchText = ""
    @State private var searchScope: PlaceSearchScope = .global
    @State private var searchResults: [PlaceSearchResult] = []
    @State private var isSearching = false
    @State private var isResolvingMapLink = false
    @State private var searchStatusMessage: String?
    @State private var searchGeneration = 0
    @State private var activeSearch: MKLocalSearch?
    @State private var activeGlobalSearchTask: Task<Void, Never>?
    @StateObject private var searchCompleter = LocationSearchCompleter()
    @FocusState private var isSearchFocused: Bool

    @State private var historyFilter: SearchHistoryFilter = .all
    @State private var hasAppeared = false
    @State private var focusTask: Task<Void, Never>?
    @State private var pendingStopAndLoadRoute: SavedRoute?

    private var headerMaxWidth: CGFloat {
        horizontalSizeClass == .regular ? 520 : .infinity
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedInputCoordinate: (lat: Double, lon: Double, alt: Double?)? {
        Self.parseCoordinateInput(trimmedQuery)
    }

    private var detectedMapLinkURL: URL? {
        MapShareLinkResolver.extractSupportedURL(from: trimmedQuery)
    }

    private var filteredRecents: [RecentLocation] {
        viewModel.recents.filter { item in
            switch historyFilter {
            case .all: return true
            case .fixed: return item.kind == .fixed
            case .route: return item.kind == .route
            case .joystick: return item.kind == .joystick
            }
        }
    }

    private var isWaypointSelectionMode: Bool {
        switch target {
        case .addWaypoint, .replaceWaypoint:
            return true
        case .inspectLocation:
            return false
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            iRelocTheme.pageBackground
                .ignoresSafeArea()
                .opacity(hasAppeared ? 1 : 0)

            VStack(spacing: 0) {
                stickySearchHeader

                if hasAppeared {
                    Group {
                        ScrollView(.vertical, showsIndicators: false) {
                            if trimmedQuery.isEmpty {
                                overviewContent
                            } else {
                                resultsContent
                            }
                        }
                        .scrollDismissesKeyboard(.interactively)

                        if trimmedQuery.isEmpty && !isWaypointSelectionMode {
                            bottomActionBar
                        }
                    }
                    .transition(.opacity.combined(with: .offset(y: 12)))
                } else {
                    Spacer(minLength: 0)
                }
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onAppear {
            withAnimation(.easeOut(duration: 0.24)) {
                hasAppeared = true
            }
            focusTask?.cancel()
            focusTask = Task { @MainActor in
                // Defer keyboard focus until after the open transition settles so first-time
                // third-party IME extension cold-start does not stall the animation mid-flight.
                try? await Task.sleep(nanoseconds: 340_000_000)
                guard !Task.isCancelled else { return }
                isSearchFocused = true
            }
        }
        .onDisappear {
            focusTask?.cancel()
            focusTask = nil
            isSearchFocused = false
            cancelActiveSearches()
        }
        .irelocOnChange(of: searchText) { newValue in
            handleSearchTextChange(newValue)
        }
        .irelocOnChange(of: searchScope) { _ in
            guard !trimmedQuery.isEmpty, parsedInputCoordinate == nil else { return }
            if !searchResults.isEmpty || isSearching {
                performSearch()
            } else {
                searchCompleter.update(
                    query: trimmedQuery,
                    scope: searchScope,
                    appleRegion: searchRegion,
                    wgsRegion: wgsSearchRegion,
                    language: strings.language
                )
            }
        }
        .alert(
            strings.tr("places.routes.switch_confirm.title"),
            isPresented: Binding(
                get: { pendingStopAndLoadRoute != nil },
                set: { if !$0 { pendingStopAndLoadRoute = nil } }
            ),
            presenting: pendingStopAndLoadRoute
        ) { route in
            Button(strings.tr("common.cancel"), role: .cancel) {
                pendingStopAndLoadRoute = nil
            }
            Button(strings.tr("places.routes.switch_confirm.action"), role: .destructive) {
                pendingStopAndLoadRoute = nil
                viewModel.stopAndRestore()
                viewModel.controlMode = .route
                viewModel.loadSavedRoute(route)
                if let first = viewModel.routeMapPolylineCoordinates.first {
                    onFocusCamera(first)
                }
                onDismiss()
            }
        } message: { route in
            Text(strings.format("places.routes.switch_confirm.message", route.name))
        }
    }

    // MARK: - Sticky Search Header

    private var stickySearchHeader: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(iRelocTheme.primary)

                    TextField(strings.tr("search.placeholder.full"), text: $searchText)
                    .font(.subheadline)
                    .foregroundStyle(iRelocTheme.onSurface)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($isSearchFocused)
                    .onSubmit { performSearch() }

                    if isSearching {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 24, height: 24)
                    } else if !searchText.isEmpty {
                        Button {
                            searchText = ""
                            searchResults = []
                            searchStatusMessage = nil
                            searchCompleter.clear()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(iRelocTheme.onSurfaceVariant.opacity(0.85))
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(strings.tr("common.clear"))
                    }

                    Button {
                        iRelocTheme.hapticLight()
                        isSearchFocused = false
                        onDismiss()
                    } label: {
                        Text(strings.tr("common.cancel"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(iRelocTheme.primary)
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(
                                Color.adaptive(light: 0xF1F4F8, dark: 0x262A2E, lightAlpha: 0.90, darkAlpha: 0.85),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .opacity(hasAppeared ? 1 : 0)
                    .scaleEffect(hasAppeared ? 1 : 0.92, anchor: .trailing)
                }
                .padding(.leading, 14)
                .padding(.trailing, 8)
                .frame(height: 44)
                .background {
                    Capsule()
                        .fill(.regularMaterial)
                        .overlay(Capsule().fill(iRelocTheme.pillGlassTint))
                }
                .overlay(
                    Capsule()
                        .strokeBorder(
                            trimmedQuery.isEmpty
                                ? iRelocTheme.outlineVariant.opacity(0.60)
                                : iRelocTheme.cobaltBlue.opacity(0.65),
                            lineWidth: 0.9
                        )
                )
                .shadow(color: Color.black.opacity(0.08), radius: 8, y: 3)
                .matchedGeometryEffect(id: "searchPill", in: namespace)

                HStack(spacing: 6) {
                    ForEach(PlaceSearchScope.allCases, id: \.self) { scope in
                        let selected = (searchScope == scope)
                        Button {
                            guard searchScope != scope else { return }
                            iRelocTheme.hapticLight()
                            searchScope = scope
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: scope == .global ? "globe" : "location.circle")
                                    .font(.caption2.weight(.semibold))
                                Text(scope.localizedTitle(in: strings))
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(selected ? .white : iRelocTheme.onSurfaceVariant)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                selected ? iRelocTheme.cobaltBlue : iRelocTheme.surfaceLowest,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    selected ? Color.clear : iRelocTheme.outlineVariant.opacity(0.55),
                                    lineWidth: 0.75
                                )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                }

                if isWaypointSelectionMode {
                    Group {
                        if case .replaceWaypoint(let index, let currentName) = target {
                            HStack(spacing: 6) {
                                Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(iRelocTheme.primary)
                                Text(
                                    strings.format(
                                        "search.target.replace_node",
                                        index + 1,
                                        currentName ?? ""
                                    )
                                )
                                .font(.caption.weight(.medium))
                                .foregroundStyle(iRelocTheme.primary)
                                .lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(iRelocTheme.skyBlue.opacity(0.14), in: Capsule())
                        } else if case .addWaypoint = target {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(iRelocTheme.primary)
                                Text(strings.tr("search.target.add_node"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(iRelocTheme.primary)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(iRelocTheme.skyBlue.opacity(0.14), in: Capsule())
                        }
                    }
                    .opacity(hasAppeared ? 1 : 0)
                }
            }
            .frame(maxWidth: headerMaxWidth)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity)
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(iRelocTheme.headerSurface)
                .opacity(hasAppeared ? 1 : 0)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(iRelocTheme.outlineVariant.opacity(0.4))
                .frame(height: 0.5)
                .opacity(hasAppeared ? 1 : 0)
        }
    }

    // MARK: - Empty Overview (Recent Searches, Favorites, Simulation History)

    private var overviewContent: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Section 1: Recent Searches
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(strings.tr("search.section.recent_queries"))
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(iRelocTheme.onSurface)
                    Spacer()
                    if !viewModel.recentSearchQueries.isEmpty {
                        Button(strings.tr("common.clear")) {
                            iRelocTheme.hapticLight()
                            withAnimation(.easeInOut(duration: 0.18)) {
                                viewModel.clearSearchQueries()
                            }
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .buttonStyle(.plain)
                    }
                }

                if viewModel.recentSearchQueries.isEmpty {
                    Text(strings.tr("search.recent_queries.empty"))
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                } else {
                    FlowChipLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                        ForEach(viewModel.recentSearchQueries, id: \.self) { query in
                            let isCoord = Self.parseCoordinateInput(query) != nil
                            Button {
                                iRelocTheme.hapticLight()
                                searchText = query
                                performSearch()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: isCoord ? "mappin.and.ellipse" : "clock.arrow.circlepath")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(isCoord ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                                    Text(query)
                                        .font(isCoord ? .caption.monospaced().monospacedDigit() : .caption.weight(.medium))
                                        .foregroundStyle(iRelocTheme.onSurface)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(iRelocTheme.cardSurface, in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.45), lineWidth: 0.7)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Section 2: Favorites
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(strings.tr("places.tab.favorites_short"))
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(iRelocTheme.onSurface)

                    let totalFavCount = viewModel.favorites.count + (isWaypointSelectionMode ? 0 : viewModel.savedRoutes.count)
                    Text("\(totalFavCount)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(iRelocTheme.cardSurface, in: Capsule())

                    Spacer()

                    if !isWaypointSelectionMode {
                        Button {
                            iRelocTheme.hapticLight()
                            isSearchFocused = false
                            onOpenManageFavorites()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.caption.weight(.semibold))
                                Text(strings.tr("search.action.manage_favorites"))
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundStyle(iRelocTheme.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(iRelocTheme.surfaceLowest, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.70), lineWidth: 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                if viewModel.favorites.isEmpty && (isWaypointSelectionMode || viewModel.savedRoutes.isEmpty) {
                    Text(strings.tr("places.favorites.empty"))
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .padding(.vertical, 6)
                } else {
                    FlowChipLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                        ForEach(viewModel.favorites) { fav in
                            Button {
                                applyFavoriteSelection(fav)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: fav.group == nil ? "star.fill" : "bookmark.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(FavoriteGroupColor.color(for: fav.group))
                                    Text(fav.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(iRelocTheme.onSurface)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(iRelocTheme.cardSurface, in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.45), lineWidth: 0.7)
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        if !isWaypointSelectionMode {
                            ForEach(viewModel.savedRoutes) { route in
                                Button {
                                    iRelocTheme.hapticLight()
                                    if viewModel.snapshot.isRunning {
                                        pendingStopAndLoadRoute = route
                                    } else {
                                        viewModel.controlMode = .route
                                        viewModel.loadSavedRoute(route)
                                        if let first = viewModel.routeMapPolylineCoordinates.first {
                                            onFocusCamera(first)
                                        }
                                        onDismiss()
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: route.isFreehand ? "scribble.variable" : "point.topleft.down.curvedto.point.bottomright.up")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(route.isFreehand ? iRelocTheme.primary : iRelocTheme.tertiary)
                                        Text(route.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(iRelocTheme.onSurface)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(iRelocTheme.cardSurface, in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.45), lineWidth: 0.7)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            // Section 3: Recent Simulation History
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(strings.tr("search.section.simulation_history"))
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(iRelocTheme.onSurface)
                    Spacer()
                    if !viewModel.recents.isEmpty {
                        Button(strings.tr("common.clear")) {
                            iRelocTheme.hapticLight()
                            withAnimation(.easeInOut(duration: 0.18)) {
                                viewModel.clearRecents()
                            }
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 6) {
                    ForEach(SearchHistoryFilter.allCases) { filter in
                        let active = historyFilter == filter
                        Button {
                            iRelocTheme.hapticLight()
                            withAnimation(.easeInOut(duration: 0.15)) {
                                historyFilter = filter
                            }
                        } label: {
                            Text(filter.title(in: strings))
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(
                                    active ? iRelocTheme.skyBlue.opacity(0.16) : iRelocTheme.cardSurface,
                                    in: Capsule()
                                )
                                .foregroundStyle(active ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                                .overlay(
                                    Capsule().strokeBorder(
                                        active ? iRelocTheme.cobaltBlue.opacity(0.30) : iRelocTheme.outlineVariant.opacity(0.40),
                                        lineWidth: 0.8
                                    )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                if filteredRecents.isEmpty {
                    Text(strings.tr("places.recents.empty"))
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 24)
                        .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(filteredRecents.enumerated()), id: \.element.id) { idx, recent in
                            if idx > 0 {
                                Divider()
                                    .overlay(iRelocTheme.outlineVariant.opacity(0.35))
                                    .padding(.leading, 56)
                            }
                            historyRow(recent)
                        }
                    }
                    .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 18)
    }

    private func historyRow(_ recent: RecentLocation) -> some View {
        let badgeInfo: (icon: String, tint: Color, label: String) = {
            switch recent.kind {
            case .fixed:
                return ("location.fill", iRelocTheme.primary, strings.tr("search.history.filter.fixed"))
            case .route:
                return ("point.topleft.down.curvedto.point.bottomright.up", iRelocTheme.tertiary, strings.tr("mode.route"))
            case .joystick:
                return ("gamecontroller.fill", iRelocTheme.primary, strings.tr("mode.joystick"))
            }
        }()

        return HStack(spacing: 12) {
            SettingsIconBadge(systemName: badgeInfo.icon, color: badgeInfo.tint, size: 30)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(recent.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurface)
                        .lineLimit(1)

                    Text(badgeInfo.label)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(badgeInfo.tint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(iRelocTheme.surfaceLowest, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }

                Text(
                    "\(CoordinateTransform.formatHemisphere(latitude: recent.latitude, longitude: recent.longitude, decimals: 4)) · \(recent.usedAt.formatted(.relative(presentation: .named)))"
                )
                .font(.caption.monospaced().monospacedDigit())
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .lineLimit(1)
                .environment(\.layoutDirection, .leftToRight)
            }

            Spacer(minLength: 4)

            Button {
                applyRecentSelection(recent)
            } label: {
                Image(systemName: isWaypointSelectionMode ? "plus" : "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(iRelocTheme.primary)
                    .frame(width: 30, height: 30)
                    .background(iRelocTheme.surfaceLowest, in: Circle())
                    .overlay(
                        Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture {
            applyRecentSelection(recent)
        }
    }

    // MARK: - Search Results / Suggestions Content

    private var resultsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let coord = parsedInputCoordinate {
                Button {
                    applyCoordinateInput(coord, displayText: trimmedQuery)
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "mappin.and.ellipse", color: iRelocTheme.primary, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(strings.tr("search.direct_coord.title"))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(iRelocTheme.onSurface)
                            Text(CoordinateTransform.formatHemisphere(latitude: coord.lat, longitude: coord.lon, decimals: 5))
                                .font(.caption.monospaced().monospacedDigit())
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .environment(\.layoutDirection, .leftToRight)
                        }
                        Spacer()
                        Image(systemName: isWaypointSelectionMode ? "plus" : "location.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(iRelocTheme.primary)
                            .frame(width: 32, height: 32)
                            .background(iRelocTheme.surfaceLowest, in: Circle())
                            .overlay(
                                Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8)
                            )
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(iRelocTheme.cobaltBlue.opacity(0.35), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
            } else if let linkURL = detectedMapLinkURL {
                Button {
                    resolveMapShareLink(trimmedQuery)
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "link.circle.fill", color: iRelocTheme.tertiary, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(strings.tr("search.map_link.title"))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(iRelocTheme.onSurface)
                            Text(isResolvingMapLink ? strings.tr("search.map_link.resolving") : (linkURL.host ?? linkURL.absoluteString))
                                .font(.caption)
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .lineLimit(1)
                        }
                        Spacer()
                        if isResolvingMapLink {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 32, height: 32)
                        } else {
                            Image(systemName: isWaypointSelectionMode ? "plus" : "arrow.up.right.circle.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(iRelocTheme.tertiary)
                                .frame(width: 32, height: 32)
                                .background(iRelocTheme.surfaceLowest, in: Circle())
                                .overlay(
                                    Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8)
                                )
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(iRelocTheme.tertiary.opacity(0.40), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isResolvingMapLink)
            }

            if !searchResults.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(searchResults.enumerated()), id: \.element.id) { idx, result in
                        if idx > 0 {
                            Divider()
                                .overlay(iRelocTheme.outlineVariant.opacity(0.35))
                                .padding(.leading, 60)
                        }
                        resultRow(
                            icon: result.isOSMResult ? "globe" : "mappin.and.ellipse",
                            tint: result.isOSMResult ? iRelocTheme.tertiary : iRelocTheme.primary,
                            title: result.name,
                            subtitle: result.address,
                            badgeText: result.isOSMResult ? strings.tr("search.source.global") : nil
                        ) {
                            viewModel.recordSearchQuery(trimmedQuery)
                            applyPlaceResultSelection(result)
                        }
                    }
                }
                .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else if !searchCompleter.suggestions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(searchCompleter.suggestions.enumerated()), id: \.element.id) { idx, suggestion in
                        if idx > 0 {
                            Divider()
                                .overlay(iRelocTheme.outlineVariant.opacity(0.35))
                                .padding(.leading, 60)
                        }
                        resultRow(
                            icon: suggestion.isOSMResult ? "globe" : (suggestion.isDirectMapItem ? "mappin.and.ellipse" : "magnifyingglass"),
                            tint: suggestion.isOSMResult ? iRelocTheme.tertiary : iRelocTheme.primary,
                            title: suggestion.title,
                            subtitle: suggestion.subtitle,
                            badgeText: suggestion.isOSMResult ? strings.tr("search.source.global") : nil
                        ) {
                            viewModel.recordSearchQuery(trimmedQuery)
                            selectSuggestion(suggestion)
                        }
                    }
                }
                .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else if let msg = searchStatusMessage {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    Text(msg)
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    Spacer()
                }
                .irelocTonalCard(cornerRadius: 18, padding: 16)
            } else if isSearching {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(strings.tr("search.loading"))
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    Spacer()
                }
                .irelocTonalCard(cornerRadius: 18, padding: 16)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }

    private func resultRow(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String?,
        badgeText: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                SettingsIconBadge(systemName: icon, color: tint, size: 32)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(iRelocTheme.onSurface)
                            .lineLimit(1)
                        if let badgeText, !badgeText.isEmpty {
                            Text(badgeText)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(iRelocTheme.tertiary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(iRelocTheme.tertiary.opacity(0.12), in: Capsule())
                        }
                    }
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Image(systemName: isWaypointSelectionMode ? "plus" : "scope")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iRelocTheme.primary)
                    .frame(width: 32, height: 32)
                    .background(iRelocTheme.surfaceLowest, in: Circle())
                    .overlay(
                        Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8)
                    )
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Action Bar

    private var bottomActionBar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(iRelocTheme.outlineVariant.opacity(0.4))
                .frame(height: 0.5)
            iRelocLiquidGlassButton(
                title: viewModel.isCurrentInspectedFavorite
                    ? strings.tr("search.action.favorited_current")
                    : strings.tr("search.action.favorite_current"),
                systemImage: viewModel.isCurrentInspectedFavorite ? "star.fill" : "plus.circle"
            ) {
                viewModel.toggleFavoriteForInspected()
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(iRelocTheme.headerSurface)
        }
    }

    // MARK: - Selection & Search Logic

    private func applyFavoriteSelection(_ fav: FavoriteLocation) {
        iRelocTheme.hapticLight()
        let wgs = CLLocationCoordinate2D(latitude: fav.latitude, longitude: fav.longitude)
        switch target {
        case .replaceWaypoint(let index, _):
            viewModel.replaceRouteWaypointWGS(
                at: index,
                point: RoutePoint(latitude: fav.latitude, longitude: fav.longitude, altitude: fav.altitude),
                name: fav.name
            )
            onFocusCamera(viewModel.toMapCoordinate(wgs))
        case .addWaypoint:
            viewModel.addRouteWaypointWGS(
                RoutePoint(latitude: fav.latitude, longitude: fav.longitude, altitude: fav.altitude),
                name: fav.name
            )
            onFocusCamera(viewModel.toMapCoordinate(wgs))
        case .inspectLocation:
            viewModel.selectWGSLocation(
                TargetLocation(latitude: fav.latitude, longitude: fav.longitude, altitude: fav.altitude),
                name: fav.name,
                address: fav.subtitle,
                resolveAltitude: false
            )
            onFocusCamera(viewModel.toMapCoordinate(wgs))
        }
        onDismiss()
    }

    private func applyRecentSelection(_ recent: RecentLocation) {
        iRelocTheme.hapticLight()
        let wgs = CLLocationCoordinate2D(latitude: recent.latitude, longitude: recent.longitude)
        switch target {
        case .replaceWaypoint(let index, _):
            viewModel.replaceRouteWaypointWGS(
                at: index,
                point: RoutePoint(latitude: recent.latitude, longitude: recent.longitude, altitude: recent.altitude),
                name: recent.name
            )
            onFocusCamera(viewModel.toMapCoordinate(wgs))
        case .addWaypoint:
            viewModel.addRouteWaypointWGS(
                RoutePoint(latitude: recent.latitude, longitude: recent.longitude, altitude: recent.altitude),
                name: recent.name
            )
            onFocusCamera(viewModel.toMapCoordinate(wgs))
        case .inspectLocation:
            viewModel.selectWGSLocation(
                TargetLocation(latitude: recent.latitude, longitude: recent.longitude, altitude: recent.altitude),
                name: recent.name,
                address: recent.subtitle,
                resolveAltitude: false
            )
            onFocusCamera(viewModel.toMapCoordinate(wgs))
        }
        onDismiss()
    }

    private func applyCoordinateInput(_ coord: (lat: Double, lon: Double, alt: Double?), displayText: String) {
        iRelocTheme.hapticLight()
        viewModel.recordSearchQuery(displayText)
        let label = String(format: "%.5f, %.5f", coord.lat, coord.lon)
        let alt = coord.alt ?? viewModel.inspectedLocation.altitude
        switch target {
        case .replaceWaypoint(let index, _):
            viewModel.replaceRouteWaypointWGS(
                at: index,
                point: RoutePoint(latitude: coord.lat, longitude: coord.lon, altitude: alt),
                name: label
            )
            onFocusCamera(viewModel.toMapCoordinate(CLLocationCoordinate2D(latitude: coord.lat, longitude: coord.lon)))
        case .addWaypoint:
            viewModel.addRouteWaypointWGS(
                RoutePoint(latitude: coord.lat, longitude: coord.lon, altitude: alt),
                name: label
            )
            onFocusCamera(viewModel.toMapCoordinate(CLLocationCoordinate2D(latitude: coord.lat, longitude: coord.lon)))
        case .inspectLocation:
            viewModel.selectWGSLocation(
                TargetLocation(latitude: coord.lat, longitude: coord.lon, altitude: alt),
                resolveAltitude: coord.alt == nil
            )
            onFocusCamera(viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate)
        }
        onDismiss()
    }

    private func applyPlaceResultSelection(_ result: PlaceSearchResult) {
        iRelocTheme.hapticLight()
        cancelActiveSearches()
        let coord = result.coordinate
        switch target {
        case .replaceWaypoint(let index, _):
            viewModel.replaceRouteWaypoint(
                at: index,
                fromSearchCoordinate: coord,
                isoCountryCode: result.isoCountryCode,
                isPureWGS84: result.isPureWGS84,
                name: result.name
            )
            if viewModel.routeMapWaypointCoordinates.indices.contains(index) {
                onFocusCamera(viewModel.routeMapWaypointCoordinates[index])
            }
        case .addWaypoint:
            viewModel.addRouteWaypoint(
                fromSearchCoordinate: coord,
                isoCountryCode: result.isoCountryCode,
                isPureWGS84: result.isPureWGS84,
                name: result.name
            )
            if let last = viewModel.routeMapWaypointCoordinates.last {
                onFocusCamera(last)
            }
        case .inspectLocation:
            if viewModel.controlMode == .route && !viewModel.isRouteSessionActive && viewModel.routeCreationMode != .freehand {
                viewModel.addRouteWaypoint(
                    fromSearchCoordinate: coord,
                    isoCountryCode: result.isoCountryCode,
                    isPureWGS84: result.isPureWGS84,
                    name: result.name
                )
                if let last = viewModel.routeMapWaypointCoordinates.last {
                    onFocusCamera(last)
                }
            } else if viewModel.isJoystickSessionActive || viewModel.isRouteSessionActive {
                let wgs = viewModel.resolveSearchCoordinateToWGS84(
                    coord,
                    isoCountryCode: result.isoCountryCode,
                    isPureWGS84: result.isPureWGS84
                )
                onFocusCamera(viewModel.toMapCoordinate(wgs))
            } else {
                viewModel.selectSearchResultCoordinate(
                    coord,
                    isoCountryCode: result.isoCountryCode,
                    isPureWGS84: result.isPureWGS84,
                    name: result.name,
                    address: result.address
                )
                onFocusCamera(viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate)
            }
        }
        onDismiss()
    }

    private func handleSearchTextChange(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        searchStatusMessage = nil
        if !searchResults.isEmpty {
            searchResults = []
        }
        guard !trimmed.isEmpty,
              Self.parseCoordinateInput(trimmed) == nil,
              MapShareLinkResolver.extractSupportedURL(from: trimmed) == nil else {
            searchCompleter.clear()
            return
        }
        searchCompleter.update(
            query: trimmed,
            scope: searchScope,
            appleRegion: searchRegion,
            wgsRegion: wgsSearchRegion,
            language: strings.language
        )
    }

    private func selectSuggestion(_ suggestion: LocationSearchSuggestion) {
        switch suggestion {
        case .place(let result):
            applyPlaceResultSelection(result)
        case .completion(let completion, _):
            selectCompletion(completion)
        }
    }

    private func selectCompletion(_ completion: MKLocalSearchCompletion) {
        iRelocTheme.hapticLight()
        isSearchFocused = false
        searchGeneration += 1
        let gen = searchGeneration
        activeSearch?.cancel()
        activeGlobalSearchTask?.cancel()
        activeGlobalSearchTask = nil
        isSearching = true
        searchStatusMessage = nil
        searchResults = []
        searchCompleter.clear()

        let req = MKLocalSearch.Request(completion: completion)
        let search = MKLocalSearch(request: req)
        activeSearch = search
        let fallbackQuery = [completion.title, completion.subtitle].filter { !$0.isEmpty }.joined(separator: " ")
        let scopeSnapshot = searchScope
        let appleRegionSnapshot = searchRegion
        let wgsRegionSnapshot = wgsSearchRegion
        search.start { response, error in
            Task { @MainActor in
                guard activeSearch === search, searchGeneration == gen else { return }
                activeSearch = nil
                let items = response?.mapItems ?? []
                let mapped = items.enumerated().map { Self.makePlaceSearchResult(from: $1, index: $0, strings: strings) }
                if let first = mapped.first, mapped.count == 1 || !completion.subtitle.isEmpty {
                    isSearching = false
                    applyPlaceResultSelection(first)
                } else if !mapped.isEmpty {
                    isSearching = false
                    searchResults = mapped
                } else {
                    runGlobalSearchTask(
                        query: fallbackQuery,
                        scope: scopeSnapshot,
                        appleRegion: appleRegionSnapshot,
                        wgsRegion: wgsRegionSnapshot,
                        fallbackError: error
                    )
                }
            }
        }
    }

    private func performSearch() {
        let trimmed = trimmedQuery
        guard !trimmed.isEmpty else { return }
        isSearchFocused = false
        searchStatusMessage = nil
        searchCompleter.clear()

        if let coord = Self.parseCoordinateInput(trimmed) {
            applyCoordinateInput(coord, displayText: trimmed)
            return
        }
        if MapShareLinkResolver.extractSupportedURL(from: trimmed) != nil {
            resolveMapShareLink(trimmed)
            return
        }

        viewModel.recordSearchQuery(trimmed)
        runGlobalSearchTask(
            query: trimmed,
            scope: searchScope,
            appleRegion: searchRegion,
            wgsRegion: wgsSearchRegion,
            fallbackError: nil
        )
    }

    private func runGlobalSearchTask(
        query: String,
        scope: PlaceSearchScope,
        appleRegion: MKCoordinateRegion,
        wgsRegion: MKCoordinateRegion,
        fallbackError: Error?
    ) {
        searchGeneration += 1
        let gen = searchGeneration
        activeSearch?.cancel()
        activeSearch = nil
        activeGlobalSearchTask?.cancel()
        isSearching = true

        activeGlobalSearchTask = Task { @MainActor in
            defer {
                if searchGeneration == gen {
                    isSearching = false
                }
            }
            let (results, primaryError) = await GlobalPlaceSearchService.search(
                query: query,
                scope: scope,
                appleRegion: appleRegion,
                wgsRegion: wgsRegion,
                limit: 12,
                language: strings.language
            )
            guard !Task.isCancelled, searchGeneration == gen else { return }
            if !results.isEmpty {
                searchResults = results
                searchStatusMessage = nil
            } else {
                searchResults = []
                searchStatusMessage = searchErrorDescription(for: primaryError ?? fallbackError)
            }
        }
    }

    private func resolveMapShareLink(_ rawText: String) {
        iRelocTheme.hapticLight()
        isSearchFocused = false
        searchStatusMessage = nil
        searchResults = []
        searchCompleter.clear()

        searchGeneration += 1
        let gen = searchGeneration
        activeSearch?.cancel()
        activeSearch = nil
        activeGlobalSearchTask?.cancel()
        isSearching = true
        isResolvingMapLink = true

        activeGlobalSearchTask = Task { @MainActor in
            defer {
                if searchGeneration == gen {
                    isSearching = false
                    isResolvingMapLink = false
                }
            }
            let resolution = await MapShareLinkResolver.resolve(text: rawText)
            guard !Task.isCancelled, searchGeneration == gen else { return }
            switch resolution {
            case .place(let result):
                viewModel.recordSearchQuery(result.name)
                applyPlaceResultSelection(result)
            case .fallbackQuery(let query):
                viewModel.recordSearchQuery(query)
                runGlobalSearchTask(
                    query: query,
                    scope: .global,
                    appleRegion: searchRegion,
                    wgsRegion: wgsSearchRegion,
                    fallbackError: nil
                )
            case .none:
                searchStatusMessage = strings.tr("search.map_link.error")
            }
        }
    }

    private func cancelActiveSearches() {
        searchGeneration += 1
        activeSearch?.cancel()
        activeSearch = nil
        activeGlobalSearchTask?.cancel()
        activeGlobalSearchTask = nil
        isSearching = false
        isResolvingMapLink = false
        searchCompleter.clear()
    }

    private func searchErrorDescription(for error: Error?) -> String {
        if let mkError = error as? MKError {
            switch mkError.code {
            case .placemarkNotFound:
                return strings.tr("map.search.error.not_found")
            case .loadingThrottled:
                return strings.tr("map.search.error.throttled")
            default:
                return strings.tr("map.search.error.network")
            }
        }
        return error != nil ? strings.tr("map.search.error.network") : strings.tr("map.search.error.not_found")
    }

    static func parseCoordinateInput(_ input: String) -> (lat: Double, lon: Double, alt: Double?)? {
        let normalized = L10n.normalizeNumericString(input)
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "،", with: ",")
        let parts = normalized.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 || parts.count == 3,
              let lat = Double(parts[0]), let lon = Double(parts[1]),
              lat.isFinite, lon.isFinite,
              (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon) else {
            return nil
        }
        if parts.count == 3 {
            let altToken = parts[2].trimmingCharacters(in: CharacterSet(charactersIn: "mMم "))
            guard let alt = Double(altToken), alt.isFinite, (-500.0...50_000.0).contains(alt) else {
                return nil
            }
            return (lat, lon, alt)
        }
        return (lat, lon, nil)
    }

    static func formattedAddress(for item: MKMapItem) -> String? {
        if let title = item.placemark.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty, title != item.name {
            return title
        }
        let parts = [
            item.placemark.administrativeArea,
            item.placemark.locality,
            item.placemark.subLocality,
            item.placemark.thoroughfare,
            item.placemark.subThoroughfare
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        if !parts.isEmpty {
            return parts.joined(separator: " ")
        }
        let coord = item.placemark.coordinate
        return String(format: "%.5f, %.5f", coord.latitude, coord.longitude)
    }

    static func makePlaceSearchResult(from item: MKMapItem, index: Int, strings: L10n.Resources) -> PlaceSearchResult {
        let coord = item.placemark.coordinate
        let title = item.name ?? strings.tr("map.unknown_place")
        return PlaceSearchResult(
            id: "mk-\(index)-\(title)-\(coord.latitude)-\(coord.longitude)",
            name: title,
            address: formattedAddress(for: item),
            latitude: coord.latitude,
            longitude: coord.longitude,
            isoCountryCode: item.placemark.isoCountryCode,
            isPureWGS84: false,
            isOSMResult: false
        )
    }
}
