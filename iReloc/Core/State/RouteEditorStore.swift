import CoreLocation
import Foundation
import GeoKit

/// Owns editable source geometry and its history. The view model publishes the rendered
/// polyline and pins, which can be regenerated without smoothing an imported track twice.
@MainActor
final class RouteEditorStore {
    private struct Track {
        var points: [RoutePoint] = []
        // nil means a raw stroke. An imported track without named pins still needs exact geometry.
        var originalWaypoints: [RouteWaypoint]?
        var title: String?
    }

    private var track = Track()
    private var history: [Track] = []
    private var planningTask: Task<Void, Never>?
    private(set) var suppressReplan = false

    deinit {
        planningTask?.cancel()
    }

    var hasTrack: Bool { !track.points.isEmpty }
    var canUndo: Bool { hasTrack || !history.isEmpty }
    var title: String? { track.title }
    var head: RoutePoint? { track.points.first }
    var continuationTail: RoutePoint? {
        let points = track.points
        guard points.count >= 2, let first = points.first, let last = points.last else { return nil }
        if points.count >= 3, RouteGeometry.distanceMeters(from: first, to: last) < 2.5 {
            return points[points.count - 2]
        }
        return last
    }

    func withoutReplanning(_ updates: () -> Void) {
        let previous = suppressReplan
        suppressReplan = true
        defer { suppressReplan = previous }
        updates()
    }

    func commitStroke(
        _ coordinates: [CLLocationCoordinate2D],
        append: Bool,
        altitude: Double,
        loopMode: RouteLoopMode
    ) -> FreehandRouteResult? {
        let result: FreehandRouteResult?
        if append && hasTrack {
            result = FreehandRouteProcessor.appendStroke(
                to: track.points, rawCoordinates: coordinates,
                defaultAltitude: altitude, preferredLoopMode: loopMode
            )
        } else {
            result = FreehandRouteProcessor.processStroke(
                rawCoordinates: coordinates, defaultAltitude: altitude, preferredLoopMode: loopMode
            )
        }
        guard let result else { return nil }
        replaceTrack(Track(points: result.basePoints))
        return result
    }

    func importTrack(_ result: GPXImportResult) {
        replaceTrack(Track(points: result.points, originalWaypoints: result.waypoints, title: result.name))
    }

    func load(_ route: SavedRoute) {
        clear()
        if route.isFreehand {
            track = Track(points: route.points, originalWaypoints: route.waypoints, title: route.name)
        }
    }

    func resetForRedraw() {
        replaceTrack(Track())
    }

    private func replaceTrack(_ replacement: Track) {
        cancelPlanning()
        if hasTrack {
            history.append(track)
            if history.count > 20 { history.removeFirst() }
        }
        track = replacement
    }

    func undo() {
        cancelPlanning()
        track = history.popLast() ?? Track()
    }

    func reverse() {
        cancelPlanning()
        track.points.reverse()
        track.originalWaypoints?.reverse()
    }

    func clear() {
        cancelPlanning()
        history.removeAll()
        track = Track()
    }

    func polyline(closed: Bool) -> [RoutePoint] {
        let points = track.points
        if track.originalWaypoints == nil {
            return FreehandRouteProcessor.buildPolyline(fromBase: points, closed: closed)
        }
        if closed, let first = points.first, let last = points.last,
           RouteGeometry.distanceMeters(from: first, to: last) > 1.0 {
            return points + [first]
        }
        return points
    }

    func waypoints(for points: [RoutePoint], closed: Bool, strings: L10n.Resources = L10n.resources()) -> [RouteWaypoint] {
        if let original = track.originalWaypoints, !original.isEmpty { return original }
        guard let first = points.first, let last = points.last else { return [] }
        let start = RouteWaypoint(
            name: strings.tr("route.pin.start"),
            latitude: first.latitude, longitude: first.longitude, altitude: first.altitude
        )
        guard !closed, RouteGeometry.distanceMeters(from: first, to: last) > 20.0 else { return [start] }
        let end = RouteWaypoint(
            name: strings.tr("route.pin.end"),
            latitude: last.latitude, longitude: last.longitude, altitude: last.altitude
        )
        return [start, end]
    }

    // Road routing and terrain enrichment share one slot. Cancellation is checked on
    // the main actor *after* awaiting even for providers that finish cancelled requests.
    func cancelPlanning() {
        planningTask?.cancel()
        planningTask = nil
    }

    @discardableResult
    func schedulePlan<Result: Sendable>(
        _ operation: @escaping @MainActor () async -> Result,
        apply: @escaping @MainActor (Result) -> Void
    ) -> Task<Void, Never> {
        cancelPlanning()
        let task = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let result = await operation()
            guard !Task.isCancelled, let self else { return }
            self.planningTask = nil
            apply(result)
        }
        planningTask = task
        return task
    }

    func enrichElevation(when canApply: @escaping () -> Bool, onChange: @escaping () -> Void) {
        let points = track.points
        schedulePlan({
            await RoadRoutePlanner.enrichElevationProfile(for: points)
        }) { [weak self] enriched in
            guard let self, canApply() else { return }
            self.track.points = enriched
            onChange()
        }
    }
}
