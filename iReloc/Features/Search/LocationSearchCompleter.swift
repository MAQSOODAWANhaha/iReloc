import Combine
import CoreLocation
import Foundation
import MapKit

// MARK: - Live Viewport-Scoped Location Search Completer

enum LocationSearchSuggestion: Identifiable {
    case completion(MKLocalSearchCompletion, Int)
    case place(PlaceSearchResult)

    var id: String {
        switch self {
        case .completion(let c, let idx):
            return "c-\(idx)-\(c.title)-\(c.subtitle)"
        case .place(let p):
            return p.id
        }
    }

    var isDirectMapItem: Bool {
        if case .place = self { return true }
        return false
    }

    var isOSMResult: Bool {
        if case .place(let p) = self { return p.isOSMResult }
        return false
    }

    var title: String {
        switch self {
        case .completion(let c, _): return c.title
        case .place(let p): return p.name
        }
    }

    var subtitle: String? {
        switch self {
        case .completion(let c, _):
            let trimmed = c.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .place(let p):
            return p.address
        }
    }
}

@MainActor
final class LocationSearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published private(set) var suggestions: [LocationSearchSuggestion] = []

    private var completer: MKLocalSearchCompleter?
    private var debounceTask: Task<Void, Never>?
    private var photonTask: Task<Void, Never>?
    private var fallbackTask: Task<Void, Never>?
    private var geocodeTask: Task<Void, Never>?
    private var fallbackSearch: MKLocalSearch?
    private var activeQuery = ""
    private var activeLanguage: AppLanguage = .system
    private var activeScope: PlaceSearchScope = .global
    private var activeRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 37.334606, longitude: -122.009102),
        span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
    )
    private var activeWGSRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 37.334606, longitude: -122.009102),
        span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
    )
    private var appleSuggestions: [LocationSearchSuggestion] = []
    private var photonSuggestions: [LocationSearchSuggestion] = []
    private var completerRespondedForActiveQuery = false

    override init() {
        super.init()
    }

    private func ensureCompleter() -> MKLocalSearchCompleter {
        if let existing = completer {
            return existing
        }
        let created = MKLocalSearchCompleter()
        created.delegate = self
        created.resultTypes = [.address, .pointOfInterest, .query]
        completer = created
        return created
    }

    func update(
        query: String,
        scope: PlaceSearchScope,
        appleRegion: MKCoordinateRegion,
        wgsRegion: MKCoordinateRegion,
        language: AppLanguage
    ) {
        debounceTask?.cancel()
        photonTask?.cancel()
        photonTask = nil
        fallbackTask?.cancel()
        geocodeTask?.cancel()
        geocodeTask = nil
        fallbackSearch?.cancel()
        fallbackSearch = nil

        activeQuery = query
        activeLanguage = language
        activeScope = scope
        activeRegion = appleRegion
        activeWGSRegion = wgsRegion
        appleSuggestions = []
        photonSuggestions = []
        completerRespondedForActiveQuery = false

        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self, self.activeQuery == query else { return }
            let normalized = SearchQueryNormalizer.normalizeForGlobalSearch(query)
            let effectiveQuery = normalized.isEmpty ? query : normalized
            let comp = self.ensureCompleter()
            comp.region = scope == .global ? MKCoordinateRegion(MKMapRect.world) : appleRegion
            comp.queryFragment = query
            self.schedulePhotonAutocomplete(for: query, effectiveQuery: effectiveQuery, scope: scope, wgsRegion: wgsRegion)
            self.scheduleFallbackSearch(for: query, effectiveQuery: effectiveQuery, scope: scope, region: appleRegion, delayNanoseconds: 450_000_000)
        }
    }

    func clear() {
        debounceTask?.cancel()
        debounceTask = nil
        photonTask?.cancel()
        photonTask = nil
        fallbackTask?.cancel()
        fallbackTask = nil
        geocodeTask?.cancel()
        geocodeTask = nil
        fallbackSearch?.cancel()
        fallbackSearch = nil
        activeQuery = ""
        appleSuggestions = []
        photonSuggestions = []
        completerRespondedForActiveQuery = false
        if let completer, !completer.queryFragment.isEmpty {
            completer.queryFragment = ""
        }
        if !suggestions.isEmpty {
            suggestions = []
        }
    }

    private func schedulePhotonAutocomplete(
        for query: String,
        effectiveQuery: String,
        scope: PlaceSearchScope,
        wgsRegion: MKCoordinateRegion
    ) {
        photonTask?.cancel()
        photonTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self, self.activeQuery == query else { return }
            let bias: CLLocationCoordinate2D? = (scope == .nearby && wgsRegion.center.latitude.isFinite && wgsRegion.center.longitude.isFinite)
                ? wgsRegion.center
                : nil
            let results = await PhotonSearchClient.search(
                query: effectiveQuery,
                scope: scope,
                biasCoordinate: bias,
                limit: 6,
                language: self.activeLanguage
            )
            guard !Task.isCancelled, self.activeQuery == query else { return }
            self.photonSuggestions = results.map { .place($0) }
            self.publishMergedSuggestions()
        }
    }

    private func scheduleFallbackSearch(
        for query: String,
        effectiveQuery: String? = nil,
        scope: PlaceSearchScope,
        region: MKCoordinateRegion,
        delayNanoseconds: UInt64
    ) {
        let resolvedEffective = effectiveQuery ?? {
            let norm = SearchQueryNormalizer.normalizeForGlobalSearch(query)
            return norm.isEmpty ? query : norm
        }()
        fallbackTask?.cancel()
        fallbackTask = Task { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled, let self, self.activeQuery == query else { return }
            if self.completerRespondedForActiveQuery && !self.appleSuggestions.isEmpty {
                return
            }
            self.runFallbackLocalSearch(query: query, effectiveQuery: resolvedEffective, scope: scope, region: region)
        }
    }

    private func runFallbackLocalSearch(query: String, effectiveQuery: String, scope: PlaceSearchScope, region: MKCoordinateRegion) {
        fallbackSearch?.cancel()
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = effectiveQuery
        req.region = scope == .global ? MKCoordinateRegion(MKMapRect.world) : region
        let search = MKLocalSearch(request: req)
        fallbackSearch = search
        search.start { [weak self] response, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.fallbackSearch === search,
                      self.activeQuery == query else { return }
                self.fallbackSearch = nil
                guard !(self.completerRespondedForActiveQuery && !self.appleSuggestions.isEmpty) else { return }
                let items = response?.mapItems ?? []
                if !items.isEmpty {
                    let strings = L10n.resources(for: self.activeLanguage)
                    self.appleSuggestions = items.prefix(6).enumerated().map { idx, item in
                        .place(FullScreenSearchView.makePlaceSearchResult(from: item, index: idx, strings: strings))
                    }
                    self.publishMergedSuggestions()
                } else if SearchQueryNormalizer.stripLeadingHouseNumber(effectiveQuery) != nil {
                    self.geocodeTask?.cancel()
                    self.geocodeTask = Task { @MainActor [weak self] in
                        let geocoded = await GlobalPlaceSearchService.geocodeAddress(effectiveQuery)
                        guard !Task.isCancelled,
                              let self,
                              self.activeQuery == query,
                              !(self.completerRespondedForActiveQuery && !self.appleSuggestions.isEmpty),
                              !geocoded.isEmpty else { return }
                        self.appleSuggestions = Array(geocoded.prefix(4)).map { .place($0) }
                        self.publishMergedSuggestions()
                    }
                }
            }
        }
    }

    private func publishMergedSuggestions() {
        var merged: [LocationSearchSuggestion] = []
        var seenKeys = Set<String>()
        let maxCount = 10

        func appendIfUnique(_ item: LocationSearchSuggestion) {
            guard merged.count < maxCount else { return }
            let key = "\(item.title.lowercased())|\((item.subtitle ?? "").lowercased())"
            if seenKeys.insert(key).inserted {
                merged.append(item)
            }
        }

        if activeScope == .global {
            let rounds = max(appleSuggestions.count, photonSuggestions.count)
            for idx in 0..<rounds {
                if idx < appleSuggestions.count { appendIfUnique(appleSuggestions[idx]) }
                if idx < photonSuggestions.count { appendIfUnique(photonSuggestions[idx]) }
            }
        } else {
            appleSuggestions.forEach(appendIfUnique)
            photonSuggestions.forEach(appendIfUnique)
        }
        suggestions = merged
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let results = completer.results
        let fragment = completer.queryFragment
        Task { @MainActor [weak self] in
            guard let self, !self.activeQuery.isEmpty, fragment == self.activeQuery else { return }
            if !results.isEmpty {
                self.completerRespondedForActiveQuery = true
                self.fallbackTask?.cancel()
                self.fallbackSearch?.cancel()
                self.fallbackSearch = nil
                self.appleSuggestions = results.prefix(6).enumerated().map { .completion($1, $0) }
                self.publishMergedSuggestions()
            } else {
                self.scheduleFallbackSearch(
                    for: self.activeQuery,
                    scope: self.activeScope,
                    region: self.activeRegion,
                    delayNanoseconds: 0
                )
            }
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        let fragment = completer.queryFragment
        Task { @MainActor [weak self] in
            guard let self, !self.activeQuery.isEmpty, fragment == self.activeQuery else { return }
            self.scheduleFallbackSearch(
                for: self.activeQuery,
                scope: self.activeScope,
                region: self.activeRegion,
                delayNanoseconds: 0
            )
        }
    }
}
