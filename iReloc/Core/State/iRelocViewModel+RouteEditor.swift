import AppIntents
import CoreLocation
import Foundation
import SwiftUI

extension iRelocViewModel {
    // MARK: - Trajectory Route Planning & Saved Routes

    public func addRouteWaypoint(fromMapCoordinate mapCoord: CLLocationCoordinate2D, name: String? = nil) {
        guard !isRouteSessionActive else { return }
        let wgs = fromMapCoordinate(mapCoord)
        let defaultName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (defaultName?.isEmpty == false)
            ? defaultName!
            : String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
        addRouteWaypointWGS(
            RoutePoint(latitude: wgs.latitude, longitude: wgs.longitude, altitude: inspectedLocation.altitude),
            name: resolvedName
        )
    }

    public func addRouteWaypoint(
        fromSearchCoordinate searchCoord: CLLocationCoordinate2D,
        isoCountryCode: String? = nil,
        isPureWGS84: Bool = false,
        name: String? = nil
    ) {
        guard !isRouteSessionActive else { return }
        let wgs = resolveSearchCoordinateToWGS84(
            searchCoord,
            isoCountryCode: isoCountryCode,
            isPureWGS84: isPureWGS84
        )
        let defaultName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (defaultName?.isEmpty == false)
            ? defaultName!
            : String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
        addRouteWaypointWGS(
            RoutePoint(latitude: wgs.latitude, longitude: wgs.longitude, altitude: inspectedLocation.altitude),
            name: resolvedName
        )
    }

    /// Moves an existing road-route waypoint after dragging its pin on the map and replans the route.
    public func moveRouteWaypoint(at index: Int, toMapCoordinate mapCoord: CLLocationCoordinate2D) {
        guard !isRouteSessionActive,
              !routeEditor.hasTrack,
              routeWaypoints.indices.contains(index) else { return }
        let wgs = fromMapCoordinate(mapCoord)
        var updated = routeWaypoints[index]
        updated.latitude = wgs.latitude
        updated.longitude = wgs.longitude
        updated.name = String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
        routeWaypoints[index] = updated
        routeStartProgress = 0.0
        replanCurrentRoute()
    }

    public func replaceRouteWaypoint(
        at index: Int,
        fromSearchCoordinate searchCoord: CLLocationCoordinate2D,
        isoCountryCode: String? = nil,
        isPureWGS84: Bool = false,
        name: String? = nil
    ) {
        guard !isRouteSessionActive,
              !routeEditor.hasTrack,
              routeWaypoints.indices.contains(index) else { return }
        let wgs = resolveSearchCoordinateToWGS84(
            searchCoord,
            isoCountryCode: isoCountryCode,
            isPureWGS84: isPureWGS84
        )
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (trimmed?.isEmpty == false)
            ? trimmed!
            : String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
        replaceRouteWaypointWGS(
            at: index,
            point: RoutePoint(latitude: wgs.latitude, longitude: wgs.longitude, altitude: inspectedLocation.altitude),
            name: resolvedName
        )
    }

    public func replaceRouteWaypointWGS(at index: Int, point: RoutePoint, name: String) {
        guard !isRouteSessionActive,
              !routeEditor.hasTrack,
              routeWaypoints.indices.contains(index) else { return }
        activeSavedRouteID = nil
        routeCreationMode = .road
        routeWaypoints[index] = RouteWaypoint(
            id: routeWaypoints[index].id,
            name: name,
            latitude: point.latitude,
            longitude: point.longitude,
            altitude: point.altitude
        )
        routeStartProgress = 0.0
        replanCurrentRoute()
    }

    public func removeRouteWaypoint(at index: Int) {
        guard !isRouteSessionActive,
              !routeEditor.hasTrack,
              routeWaypoints.indices.contains(index) else { return }
        activeSavedRouteID = nil
        routeWaypoints.remove(at: index)
        routeStartProgress = 0.0
        replanCurrentRoute()
    }

    public func moveRouteWaypoints(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !isRouteSessionActive,
              !routeEditor.hasTrack,
              routeWaypoints.count >= 2 else { return }
        activeSavedRouteID = nil
        routeWaypoints.move(fromOffsets: source, toOffset: destination)
        routeStartProgress = 0.0
        replanCurrentRoute()
    }

    public func addRouteWaypointWGS(_ point: RoutePoint, name: String) {
        guard !isRouteSessionActive else { return }
        if routeEditor.canUndo {
            routeEditor.clear()
            importedRouteTitle = nil
            routeWaypoints = []
            plannedRoutePoints = []
            plannedRouteDistanceMeters = 0
        }
        activeSavedRouteID = nil
        routeCreationMode = .road
        let wp = RouteWaypoint(
            name: name,
            latitude: point.latitude,
            longitude: point.longitude,
            altitude: point.altitude
        )
        routeWaypoints.append(wp)
        replanCurrentRoute()
    }

    // MARK: - Freehand and imported tracks

    public func beginFreehandDrawing(append: Bool = false) {
        guard !isRouteSessionActive else { return }
        controlMode = .route
        routeCreationMode = .freehand
        isFreehandAppending = append && routeEditor.hasTrack
        isFreehandDrawing = true
    }

    public func resetFreehandStrokeForRedraw() {
        guard !isRouteSessionActive else { return }
        routeEditor.resetForRedraw()
        resetRoutePreview()
        isFreehandDrawing = true
    }

    public func cancelFreehandDrawing() {
        isFreehandDrawing = false
    }

    public func commitFreehandStroke(mapCoordinates: [CLLocationCoordinate2D]) {
        guard !isRouteSessionActive,
              let result = routeEditor.commitStroke(
                mapCoordinates.map { fromMapCoordinate($0) },
                append: isFreehandAppending,
                altitude: inspectedLocation.altitude,
                loopMode: routeLoopMode
              ) else { return }

        isPlanningRoute = false
        importedRouteTitle = nil
        activeSavedRouteID = nil
        routeCreationMode = .freehand
        routePlanningNotice = nil
        routeStartProgress = 0.0

        if result.detectedClosedLoop && routeLoopMode != .loop {
            routeEditor.withoutReplanning { routeLoopMode = .loop }
        }
        // Keep the tail available for another stroke after panning or zooming.
        isFreehandDrawing = !result.detectedClosedLoop
        isFreehandAppending = !result.detectedClosedLoop
        applyFreehandPoints(result.points, closed: result.isClosedLoop)
        enrichFreehandElevation()
    }

    func applyImportedTrack(_ result: GPXImportResult) {
        routeEditor.importTrack(result)
        isPlanningRoute = false
        controlMode = .route
        activeSavedRouteID = nil
        routeCreationMode = .freehand
        isFreehandDrawing = false
        importedRouteTitle = routeEditor.title
        routePlanningNotice = nil
        routeStartProgress = 0.0

        routeEditor.withoutReplanning {
            routeLoopMode = result.isClosedLoop ? .loop : (routeLoopMode == .loop ? .once : routeLoopMode)
        }
        rebuildFreehandRouteForLoopMode()
        if let first = plannedRoutePoints.first {
            pendingCameraFocus = toMapCoordinate(first.coordinate)
        }
        if !result.hasElevation {
            enrichFreehandElevation(requireIdleSession: true)
        }
    }

    private func enrichFreehandElevation(requireIdleSession: Bool = false) {
        routeEditor.enrichElevation(when: { [weak self] in
            guard let self, !self.isRouteSessionActive else { return false }
            return !requireIdleSession || !self.snapshot.isRunning
        }) { [weak self] in
            self?.rebuildFreehandRouteForLoopMode()
        }
    }

    func rebuildFreehandRouteForLoopMode() {
        guard routeEditor.hasTrack else { return }
        let closed = routeLoopMode == .loop
        applyFreehandPoints(routeEditor.polyline(closed: closed), closed: closed)
    }

    private func applyFreehandPoints(_ points: [RoutePoint], closed: Bool) {
        plannedRoutePoints = points
        plannedRouteDistanceMeters = RouteGeometry.totalDistance(of: points)
        routeWaypoints = routeEditor.waypoints(for: points, closed: closed)
    }

    public func undoLastRouteWaypoint() {
        guard !isRouteSessionActive else { return }
        if routeEditor.canUndo {
            routeEditor.undo()
            guard routeEditor.hasTrack else {
                clearRoute()
                return
            }
            isPlanningRoute = false
            activeSavedRouteID = nil
            importedRouteTitle = routeEditor.title
            if isFreehandDrawing { isFreehandAppending = true }
            rebuildFreehandRouteForLoopMode()
            return
        }
        guard !routeWaypoints.isEmpty else { return }
        activeSavedRouteID = nil
        routeWaypoints.removeLast()
        replanCurrentRoute()
    }

    public func reverseRouteWaypoints() {
        guard !isRouteSessionActive else { return }
        routeStartProgress = 0.0
        if routeEditor.hasTrack {
            routeEditor.reverse()
            rebuildFreehandRouteForLoopMode()
            return
        }
        guard routeWaypoints.count >= 2 else { return }
        routeWaypoints.reverse()
        replanCurrentRoute()
    }

    public func clearRoute() {
        guard !isRouteSessionActive else { return }
        routeEditor.clear()
        resetRoutePreview()
        if routeCreationMode == .freehand {
            isFreehandDrawing = true
        }
    }

    private func resetRoutePreview() {
        isPlanningRoute = false
        isFreehandAppending = false
        importedRouteTitle = nil
        activeSavedRouteID = nil
        routeWaypoints = []
        plannedRoutePoints = []
        plannedRouteDistanceMeters = 0
        routeStartProgress = 0.0
        routePlanningNotice = nil
    }

    public func replanCurrentRoute() {
        let waypoints = routeWaypoints
        guard waypoints.count >= 2 else {
            routeEditor.cancelPlanning()
            isPlanningRoute = false
            plannedRoutePoints = waypoints.map(\.routePoint)
            plannedRouteDistanceMeters = 0
            routePlanningNotice = nil
            return
        }

        isPlanningRoute = true
        routePlanningNotice = nil
        routeEditor.schedulePlan({ [routePreset, routeLoopMode, gcj02CorrectionEnabled] in
            await RoadRoutePlanner.planRoute(
                waypoints: waypoints,
                preset: routePreset,
                loopMode: routeLoopMode,
                gcj02CorrectionEnabled: gcj02CorrectionEnabled
            )
        }) { [weak self] result in
            guard let self else { return }
            self.isPlanningRoute = false
            self.plannedRoutePoints = result.points
            self.plannedRouteDistanceMeters = result.totalDistanceMeters
            if result.usedStraightFallback && !result.usedRoadRouting {
                self.routePlanningNotice = L10n.tr("route.notice.straight_fallback")
            } else if result.usedStraightFallback {
                self.routePlanningNotice = L10n.tr("route.notice.partial_fallback")
            } else {
                self.routePlanningNotice = nil
            }
        }
    }

    // MARK: - Saved routes

    public func saveCurrentRoute(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, plannedRoutePoints.count >= 2 else { return }
        let route = SavedRoute(
            name: trimmed,
            waypoints: routeWaypoints,
            points: plannedRoutePoints,
            preset: routePreset,
            speedMetersPerSecond: routeSpeedMps,
            loopMode: routeLoopMode,
            totalDistanceMeters: plannedRouteDistanceMeters,
            isFreehand: routeEditor.hasTrack,
            targetDistanceMeters: effectiveRouteTargetDistanceMeters,
            targetLaps: effectiveRouteTargetLaps
        )
        savedRoutes.insert(route, at: 0)
        activeSavedRouteID = route.id
        store.saveSavedRoutes(savedRoutes)
        iRelocAppShortcuts.updateAppShortcutParameters()
    }

    public func renameSavedRoute(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = savedRoutes.firstIndex(where: { $0.id == id }) else { return }
        savedRoutes[idx].name = trimmed
        store.saveSavedRoutes(savedRoutes)
        iRelocAppShortcuts.updateAppShortcutParameters()
    }

    public func deleteSavedRoute(id: UUID) {
        savedRoutes.removeAll { $0.id == id }
        if activeSavedRouteID == id {
            activeSavedRouteID = nil
        }
        store.saveSavedRoutes(savedRoutes)
        iRelocAppShortcuts.updateAppShortcutParameters()
    }

    public func loadSavedRoute(_ route: SavedRoute) {
        guard !snapshot.isRunning else { return }
        routeEditor.load(route)
        isPlanningRoute = false
        controlMode = .route
        routeCreationMode = route.isFreehand ? .freehand : .road
        isFreehandDrawing = false
        importedRouteTitle = routeEditor.title
        activeSavedRouteID = route.id
        routeWaypoints = route.waypoints
        plannedRoutePoints = route.points
        plannedRouteDistanceMeters = route.totalDistanceMeters
        routeEditor.withoutReplanning {
            routePreset = route.preset
            routeSpeedMps = route.speedMetersPerSecond
            routeLoopMode = route.loopMode
        }
        routeStartProgress = 0.0
        if let distGoal = route.targetDistanceMeters, distGoal >= 200.0 {
            routeStopGoalKind = .distance
            routeTargetDistanceKm = (distGoal / 100.0).rounded() / 10.0
        } else if let lapGoal = route.targetLaps, lapGoal >= 1 {
            routeStopGoalKind = .laps
            routeTargetLaps = lapGoal
        } else {
            routeStopGoalKind = .none
        }
        routePlanningNotice = nil
    }
}
