import CoreLocation
import Foundation
import MapKit

// MARK: - Road Route Planner (MKDirections + GCJ-02 <-> WGS-84 + Elevation Profile)

public enum RoadRoutePlanner {
    /// Plans a canonical WGS-84 road-aligned route across 2+ waypoints using Apple `MKDirections`.
    /// Automatically handles Mainland China GCJ-02 <-> WGS-84 conversion, falls back cleanly when
    /// road routing is unavailable for a segment, and enriches vertices with terrain elevation.
    public static func planRoute(
        waypoints: [RouteWaypoint],
        preset: RouteTransportPreset,
        loopMode: RouteLoopMode,
        gcj02CorrectionEnabled: Bool
    ) async -> RoutePlanningResult {
        guard waypoints.count >= 2 else {
            let pts = waypoints.map(\.routePoint)
            return RoutePlanningResult(
                points: pts,
                totalDistanceMeters: 0,
                usedRoadRouting: false,
                usedStraightFallback: false,
                isClosedCircuit: false
            )
        }

        // For closed loop with 3+ waypoints whose end isn't already next to start, route back to start
        // so the path forms a continuous road circuit with zero teleport jump.
        var routingStops = waypoints
        var isClosedCircuit = false
        if loopMode == .loop,
           waypoints.count >= 3,
           let first = waypoints.first,
           let last = waypoints.last,
           RouteGeometry.distanceMeters(from: first.routePoint, to: last.routePoint) > 25.0 {
            routingStops.append(first)
            isClosedCircuit = true
        } else if loopMode == .loop,
                  let first = waypoints.first,
                  let last = waypoints.last,
                  RouteGeometry.distanceMeters(from: first.routePoint, to: last.routePoint) <= 25.0 {
            isClosedCircuit = true
        }

        var stitched: [RoutePoint] = []
        var anyRoadRouted = false
        var anyFallback = false

        for idx in 0..<(routingStops.count - 1) {
            if Task.isCancelled { break }
            let start = routingStops[idx]
            let end = routingStops[idx + 1]

            let leg = await routeSingleLeg(
                from: start,
                to: end,
                preset: preset,
                gcj02CorrectionEnabled: gcj02CorrectionEnabled
            )
            if leg.usedRoad {
                anyRoadRouted = true
            } else {
                anyFallback = true
            }

            for pt in leg.points {
                if let prev = stitched.last,
                   RouteGeometry.distanceMeters(from: prev, to: pt) < 0.5 {
                    continue
                }
                stitched.append(pt)
            }
        }

        if stitched.count < 2 {
            stitched = routingStops.map(\.routePoint)
            anyFallback = true
        }

        // Enrich vertices with smooth terrain elevation profile (non-blocking best effort).
        if !Task.isCancelled {
            stitched = await enrichElevationProfile(for: stitched)
        }

        let total = RouteGeometry.totalDistance(of: stitched)
        return RoutePlanningResult(
            points: stitched,
            totalDistanceMeters: total,
            usedRoadRouting: anyRoadRouted,
            usedStraightFallback: anyFallback,
            isClosedCircuit: isClosedCircuit
        )
    }

    private static func toDirectionsCoord(_ wgs: CLLocationCoordinate2D, gcj02Enabled: Bool) -> CLLocationCoordinate2D {
        if gcj02Enabled && !CoordinateTransform.isOutsideChina(lat: wgs.latitude, lon: wgs.longitude) {
            return CoordinateTransform.wgs84ToGCJ02(lat: wgs.latitude, lon: wgs.longitude)
        }
        return wgs
    }

    private static func fromDirectionsCoord(_ dirCoord: CLLocationCoordinate2D, gcj02Enabled: Bool) -> CLLocationCoordinate2D {
        if gcj02Enabled {
            // Delegate border validation to gcj02ToWGS84 in canonical WGS-84 space so border
            // roads near HK/Macau whose GCJ-02 shift crosses an exclusion boundary invert cleanly.
            return CoordinateTransform.gcj02ToWGS84(lat: dirCoord.latitude, lon: dirCoord.longitude)
        }
        return dirCoord
    }

    private static func routeSingleLeg(
        from start: RouteWaypoint,
        to end: RouteWaypoint,
        preset: RouteTransportPreset,
        gcj02CorrectionEnabled: Bool
    ) async -> (points: [RoutePoint], usedRoad: Bool) {
        let straightDist = RouteGeometry.distanceMeters(from: start.routePoint, to: end.routePoint)
        if straightDist < 5.0 {
            return ([start.routePoint, end.routePoint], false)
        }

        // Try preferred transport type first; for cycling/walking on very long distances (> 40 km),
        // fall back to `.automobile` if `.walking` fails.
        var transportAttempts: [MKDirectionsTransportType] = [preset.directionsTransportType]
        if preset == .cycling && !transportAttempts.contains(.automobile) {
            transportAttempts.append(.automobile)
        } else if (preset == .walking || preset == .running) && straightDist > 30_000 {
            transportAttempts.append(.automobile)
        } else if preset == .driving {
            transportAttempts.append(.walking)
        }

        let srcCoord = toDirectionsCoord(start.coordinate, gcj02Enabled: gcj02CorrectionEnabled)
        let dstCoord = toDirectionsCoord(end.coordinate, gcj02Enabled: gcj02CorrectionEnabled)

        for transportType in transportAttempts {
            if Task.isCancelled { break }
            if let coords = await calculateDirections(from: srcCoord, to: dstCoord, transportType: transportType),
               coords.count >= 2 {
                let startAlt = start.altitude
                let endAlt = end.altitude
                let denom = Double(max(1, coords.count - 1))
                let pts = coords.enumerated().map { idx, coord -> RoutePoint in
                    let wgs = fromDirectionsCoord(coord, gcj02Enabled: gcj02CorrectionEnabled)
                    let t = Double(idx) / denom
                    let alt = startAlt + (endAlt - startAlt) * t
                    return RoutePoint(latitude: wgs.latitude, longitude: wgs.longitude, altitude: alt)
                }
                return (pts, true)
            }
        }

        // Graceful fallback: subdivide straight segment into smooth sub-points.
        let steps = max(2, min(40, Int(ceil(straightDist / 25.0))))
        var fallback: [RoutePoint] = []
        fallback.reserveCapacity(steps + 1)
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            fallback.append(RoutePoint(
                latitude: start.latitude + (end.latitude - start.latitude) * t,
                longitude: start.longitude + (end.longitude - start.longitude) * t,
                altitude: start.altitude + (end.altitude - start.altitude) * t
            ))
        }
        return (fallback, false)
    }

    private static func calculateDirections(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        transportType: MKDirectionsTransportType
    ) async -> [CLLocationCoordinate2D]? {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: start))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: end))
        request.transportType = transportType
        request.requestsAlternateRoutes = false

        let directions = MKDirections(request: request)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                directions.calculate { response, _ in
                    guard let route = response?.routes.first else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let count = route.polyline.pointCount
                    guard count >= 2 else {
                        continuation.resume(returning: nil)
                        return
                    }
                    var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
                    route.polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
                    continuation.resume(returning: coords)
                }
            }
        } onCancel: {
            directions.cancel()
        }
    }

    /// Samples up to 16 evenly spaced points along the route using Open-Meteo's batch elevation API
    /// in a single request and linearly interpolates altitudes across all polyline vertices.
    public static func enrichElevationProfile(for points: [RoutePoint]) async -> [RoutePoint] {
        guard points.count >= 2 else { return points }
        let sampleCount = min(16, points.count)
        var sampleIndices: [Int] = []
        sampleIndices.reserveCapacity(sampleCount)
        if sampleCount == points.count {
            sampleIndices = Array(0..<points.count)
        } else {
            for i in 0..<sampleCount {
                let idx = Int((Double(i) * Double(points.count - 1) / Double(sampleCount - 1)).rounded())
                if sampleIndices.last != idx {
                    sampleIndices.append(idx)
                }
            }
        }

        let lats = sampleIndices.map { String(format: "%.5f", points[$0].latitude) }.joined(separator: ",")
        let lons = sampleIndices.map { String(format: "%.5f", points[$0].longitude) }.joined(separator: ",")
        guard let url = URL(string: "https://api.open-meteo.com/v1/elevation?latitude=\(lats)&longitude=\(lons)") else {
            return points
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        req.setValue("iReloc/1.0 (iOS)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let values = json["elevation"] as? [NSNumber],
                  values.count == sampleIndices.count else {
                return points
            }

            let sampleAlts = values.map { min(50_000.0, max(-500.0, $0.doubleValue)) }
            guard sampleAlts.allSatisfy(\.isFinite) else { return points }

            var updated = points
            for seg in 0..<(sampleIndices.count - 1) {
                let i0 = sampleIndices[seg]
                let i1 = sampleIndices[seg + 1]
                let a0 = sampleAlts[seg]
                let a1 = sampleAlts[seg + 1]
                let span = Double(max(1, i1 - i0))
                for idx in i0...i1 {
                    let t = Double(idx - i0) / span
                    updated[idx].altitude = ((a0 + (a1 - a0) * t) * 10.0).rounded() / 10.0
                }
            }
            return updated
        } catch {
            return points
        }
    }
}

// MARK: - Freehand Route Processor (Smoothing, Auto-Loop Detection & Circuit Closure)

public struct FreehandRouteResult: Sendable {
    public let basePoints: [RoutePoint]
    public let points: [RoutePoint]
    public let totalDistanceMeters: Double
    public let isClosedLoop: Bool
    public let detectedClosedLoop: Bool
}

public enum FreehandRouteProcessor {
    /// Cleans, simplifies (geodesic Douglas-Peucker), trims loop-closure overshoots, smooths
    /// (cyclic Chaikin for closed loops, open Chaikin otherwise), and uniformly resamples a
    /// user-drawn WGS-84 stroke so hand-drawn tracks (e.g., stadium running ovals or park loops)
    /// run with C1-smooth curves, steady bearings, and zero seam kinks across lap boundaries.
    public static func processStroke(
        rawCoordinates: [CLLocationCoordinate2D],
        defaultAltitude: Double,
        preferredLoopMode: RouteLoopMode
    ) -> FreehandRouteResult? {
        guard rawCoordinates.count >= 2 else { return nil }

        // 1. Deduplicate micro-jitter samples while keeping endpoints.
        var deduped: [RoutePoint] = []
        deduped.reserveCapacity(rawCoordinates.count)
        for coord in rawCoordinates {
            guard coord.latitude.isFinite, coord.longitude.isFinite else { continue }
            let pt = RoutePoint(latitude: coord.latitude, longitude: coord.longitude, altitude: defaultAltitude)
            if let prev = deduped.last, RouteGeometry.distanceMeters(from: prev, to: pt) < 1.0 {
                continue
            }
            deduped.append(pt)
        }
        if let lastRaw = rawCoordinates.last,
           let lastKept = deduped.last,
           lastRaw.latitude.isFinite, lastRaw.longitude.isFinite {
            let endPt = RoutePoint(latitude: lastRaw.latitude, longitude: lastRaw.longitude, altitude: defaultAltitude)
            if RouteGeometry.distanceMeters(from: lastKept, to: endPt) >= 0.5 {
                deduped.append(endPt)
            }
        }
        guard deduped.count >= 2 else { return nil }

        let rawDist = RouteGeometry.totalDistance(of: deduped)
        // Reject accidental tiny finger brushes (< 10m).
        guard rawDist >= 10.0 else { return nil }

        // 2. Smart closed-loop detection + overshoot tail trimming:
        // When circling a track by hand, fingers often overshoot slightly past the start dot
        // before lifting. Trimming at the closest approach in the final 25% prevents a 180° fishhook.
        let closeThreshold = min(120.0, max(35.0, rawDist * 0.14))
        var detectedLoop = false
        var working = deduped
        if working.count >= 6 && rawDist >= 60.0 {
            let first = working[0]
            let tailStart = max(3, Int(Double(working.count) * 0.72))
            var bestIdx = working.count - 1
            var bestGap = RouteGeometry.distanceMeters(from: first, to: working[bestIdx])
            for idx in tailStart..<(working.count - 1) {
                let g = RouteGeometry.distanceMeters(from: first, to: working[idx])
                if g < bestGap {
                    bestGap = g
                    bestIdx = idx
                }
            }
            if bestGap <= closeThreshold {
                detectedLoop = true
                if bestIdx < working.count - 1 {
                    let trimmed = Array(working[0...bestIdx])
                    if trimmed.count >= 4 && RouteGeometry.totalDistance(of: trimmed) >= 50.0 {
                        working = trimmed
                    }
                }
            }
        }

        // 3. Adaptive geodesic Douglas-Peucker simplification removes raw finger micro-tremor
        // zigzags while faithfully preserving real curves and track geometry.
        let simplifiedDist = RouteGeometry.totalDistance(of: working)
        let dpEpsilon = min(5.0, max(2.2, simplifiedDist * 0.006))
        let simplified = douglasPeucker(working, epsilonMeters: dpEpsilon)
        let baseCleaned = simplified.count >= 2 ? simplified : working

        let shouldClose = detectedLoop || preferredLoopMode == .loop
        let finalPoints = buildPolyline(fromBase: baseCleaned, closed: shouldClose)
        let finalDist = RouteGeometry.totalDistance(of: finalPoints)
        guard finalPoints.count >= 2, finalDist >= 10.0 else { return nil }

        return FreehandRouteResult(
            basePoints: baseCleaned,
            points: finalPoints,
            totalDistanceMeters: finalDist,
            isClosedLoop: shouldClose,
            detectedClosedLoop: detectedLoop
        )
    }

    /// Appends a new user-drawn stroke onto the tail of an existing freehand route,
    /// preserving earlier segments while smoothly bridging the junction and checking
    /// whether the extended tail now closes back onto the route's original start point.
    public static func appendStroke(
        to existingBase: [RoutePoint],
        rawCoordinates: [CLLocationCoordinate2D],
        defaultAltitude: Double,
        preferredLoopMode: RouteLoopMode
    ) -> FreehandRouteResult? {
        guard existingBase.count >= 2 else {
            return processStroke(
                rawCoordinates: rawCoordinates,
                defaultAltitude: defaultAltitude,
                preferredLoopMode: preferredLoopMode
            )
        }
        guard rawCoordinates.count >= 2 else { return nil }

        // Strip any accidental closing duplicate vertex from the existing base ring.
        var base = existingBase
        if base.count >= 3,
           let first = base.first,
           let last = base.last,
           RouteGeometry.distanceMeters(from: first, to: last) < 2.5 {
            base.removeLast()
        }
        guard let anchorTail = base.last else { return nil }

        // 1. Deduplicate the new stroke.
        let fallbackAlt = anchorTail.altitude.isFinite ? anchorTail.altitude : defaultAltitude
        var dedupedNew: [RoutePoint] = []
        dedupedNew.reserveCapacity(rawCoordinates.count)
        for coord in rawCoordinates {
            guard coord.latitude.isFinite, coord.longitude.isFinite else { continue }
            let pt = RoutePoint(latitude: coord.latitude, longitude: coord.longitude, altitude: fallbackAlt)
            if let prev = dedupedNew.last, RouteGeometry.distanceMeters(from: prev, to: pt) < 1.0 {
                continue
            }
            dedupedNew.append(pt)
        }
        if let lastRaw = rawCoordinates.last,
           let lastKept = dedupedNew.last,
           lastRaw.latitude.isFinite, lastRaw.longitude.isFinite {
            let endPt = RoutePoint(latitude: lastRaw.latitude, longitude: lastRaw.longitude, altitude: fallbackAlt)
            if RouteGeometry.distanceMeters(from: lastKept, to: endPt) >= 0.5 {
                dedupedNew.append(endPt)
            }
        }
        guard dedupedNew.count >= 2 else { return nil }

        // Drop leading vertices that duplicate the existing tail.
        while dedupedNew.count > 1,
              let firstNew = dedupedNew.first,
              RouteGeometry.distanceMeters(from: anchorTail, to: firstNew) < 2.0 {
            dedupedNew.removeFirst()
        }
        guard let firstNew = dedupedNew.first else { return nil }

        let newSegmentDist = RouteGeometry.distanceMeters(from: anchorTail, to: firstNew)
            + RouteGeometry.totalDistance(of: dedupedNew)
        guard newSegmentDist >= 6.0 else { return nil }

        // 2. Simplify only the newly drawn segment so prior segments stay faithful.
        let dpEpsilon = min(5.0, max(2.2, newSegmentDist * 0.006))
        let simplifiedNew = dedupedNew.count >= 3
            ? douglasPeucker(dedupedNew, epsilonMeters: dpEpsilon)
            : dedupedNew
        let cleanedNew = simplifiedNew.isEmpty ? dedupedNew : simplifiedNew

        // 3. Bridge smoothly if the user started a bit ahead of the previous tail.
        var combined = base
        let joinGap = RouteGeometry.distanceMeters(from: anchorTail, to: cleanedNew[0])
        if joinGap > 18.0 {
            let steps = max(2, min(12, Int(ceil(joinGap / 14.0))))
            for i in 1..<steps {
                let t = Double(i) / Double(steps)
                combined.append(RoutePoint(
                    latitude: anchorTail.latitude + (cleanedNew[0].latitude - anchorTail.latitude) * t,
                    longitude: anchorTail.longitude + (cleanedNew[0].longitude - anchorTail.longitude) * t,
                    altitude: anchorTail.altitude + (cleanedNew[0].altitude - anchorTail.altitude) * t
                ))
            }
        }
        let appendedStartIdx = combined.count
        combined.append(contentsOf: cleanedNew)

        // 4. Smart closed-loop detection checking whether the newly extended tail returns to start.
        let combinedDist = RouteGeometry.totalDistance(of: combined)
        let closeThreshold = min(120.0, max(35.0, combinedDist * 0.14))
        var detectedLoop = false
        if combined.count >= 6 && combinedDist >= 60.0 {
            let first = combined[0]
            let tailStart = max(3, max(appendedStartIdx, Int(Double(combined.count) * 0.72)))
            var bestIdx = combined.count - 1
            var bestGap = RouteGeometry.distanceMeters(from: first, to: combined[bestIdx])
            if tailStart < combined.count - 1 {
                for idx in tailStart..<(combined.count - 1) {
                    let g = RouteGeometry.distanceMeters(from: first, to: combined[idx])
                    if g < bestGap {
                        bestGap = g
                        bestIdx = idx
                    }
                }
            }
            if bestGap <= closeThreshold {
                detectedLoop = true
                if bestIdx < combined.count - 1 {
                    let trimmed = Array(combined[0...bestIdx])
                    if trimmed.count >= 4 && RouteGeometry.totalDistance(of: trimmed) >= 50.0 {
                        combined = trimmed
                    }
                }
            }
        }

        let shouldClose = detectedLoop || preferredLoopMode == .loop
        let finalPoints = buildPolyline(fromBase: combined, closed: shouldClose)
        let finalDist = RouteGeometry.totalDistance(of: finalPoints)
        guard finalPoints.count >= 2, finalDist >= 10.0 else { return nil }

        return FreehandRouteResult(
            basePoints: combined,
            points: finalPoints,
            totalDistanceMeters: finalDist,
            isClosedLoop: shouldClose,
            detectedClosedLoop: detectedLoop
        )
    }

    /// Rebuilds the active polyline from simplified base points when switching between open and
    /// closed loop modes, using cyclic Chaikin smoothing on closed loops for a seamless lap join.
    public static func buildPolyline(fromBase basePoints: [RoutePoint], closed: Bool) -> [RoutePoint] {
        guard basePoints.count >= 2 else { return basePoints }

        if !closed {
            let smoothed = smoothOpenPolyline(basePoints, passes: 2)
            let resampled = resampleUniform(smoothed, closed: false)
            return gaussianSmooth(resampled, closed: false, passes: 2)
        }

        // Build an open ring (without duplicating vertex 0 at the end) for cyclic Chaikin smoothing.
        var ring = basePoints
        if ring.count >= 3, RouteGeometry.distanceMeters(from: ring[0], to: ring[ring.count - 1]) < 2.5 {
            ring.removeLast()
        }
        guard ring.count >= 3 else {
            // Degenerate 2-point stroke: close back cleanly.
            var simple = basePoints
            if RouteGeometry.distanceMeters(from: simple[0], to: simple[simple.count - 1]) > 0.5 {
                simple.append(simple[0])
            }
            return resampleUniform(simple, closed: true)
        }

        // If the closing gap between last and first is large, add gentle intermediate control points
        // so cyclic Chaikin rounds both ends of the bridge smoothly without pulling the loop inward.
        let closingGap = RouteGeometry.distanceMeters(from: ring[ring.count - 1], to: ring[0])
        if closingGap > 18.0 {
            let last = ring[ring.count - 1]
            let first = ring[0]
            let steps = max(2, min(12, Int(ceil(closingGap / 14.0))))
            for i in 1..<steps {
                let t = Double(i) / Double(steps)
                ring.append(RoutePoint(
                    latitude: last.latitude + (first.latitude - last.latitude) * t,
                    longitude: last.longitude + (first.longitude - last.longitude) * t,
                    altitude: last.altitude + (first.altitude - last.altitude) * t
                ))
            }
        }

        let smoothedRing = smoothClosedRing(ring, passes: 2)
        var closedPoly = smoothedRing
        if let first = smoothedRing.first {
            closedPoly.append(first)
        }
        let resampled = resampleUniform(closedPoly, closed: true)
        return gaussianSmooth(resampled, closed: true, passes: 2)
    }

    /// Light 3-tap `[0.25, 0.50, 0.25]` curvature low-pass filter applied on uniformly resampled points
    /// so hand-drawn tracks have silky-smooth heading transitions without shrinkage.
    private static func gaussianSmooth(_ points: [RoutePoint], closed: Bool, passes: Int) -> [RoutePoint] {
        guard passes > 0 else { return points }
        if closed {
            guard points.count >= 5 else { return points }
            var ring = Array(points.dropLast()) // strip duplicate closing endpoint
            let n = ring.count
            for _ in 0..<passes {
                var next = ring
                for i in 0..<n {
                    let prev = ring[(i - 1 + n) % n]
                    let curr = ring[i]
                    let nxt = ring[(i + 1) % n]
                    next[i] = RoutePoint(
                        latitude: 0.25 * prev.latitude + 0.50 * curr.latitude + 0.25 * nxt.latitude,
                        longitude: 0.25 * prev.longitude + 0.50 * curr.longitude + 0.25 * nxt.longitude,
                        altitude: 0.25 * prev.altitude + 0.50 * curr.altitude + 0.25 * nxt.altitude
                    )
                }
                ring = next
            }
            ring.append(ring[0])
            return ring
        } else {
            guard points.count >= 4 else { return points }
            var current = points
            let n = current.count
            for _ in 0..<passes {
                var next = current
                for i in 1..<(n - 1) {
                    let prev = current[i - 1]
                    let curr = current[i]
                    let nxt = current[i + 1]
                    next[i] = RoutePoint(
                        latitude: 0.25 * prev.latitude + 0.50 * curr.latitude + 0.25 * nxt.latitude,
                        longitude: 0.25 * prev.longitude + 0.50 * curr.longitude + 0.25 * nxt.longitude,
                        altitude: 0.25 * prev.altitude + 0.50 * curr.altitude + 0.25 * nxt.altitude
                    )
                }
                current = next
            }
            return current
        }
    }

    /// Geodesic Douglas-Peucker simplification (local equirectangular projection in meters).
    private static func douglasPeucker(_ points: [RoutePoint], epsilonMeters: Double) -> [RoutePoint] {
        RouteGeometry.rdp(points, epsilonMeters: epsilonMeters)
    }

    private static func smoothOpenPolyline(_ points: [RoutePoint], passes: Int) -> [RoutePoint] {
        guard points.count >= 3, passes > 0 else { return points }
        var current = points
        for _ in 0..<passes {
            var next: [RoutePoint] = []
            next.reserveCapacity(current.count * 2)
            next.append(current[0])
            for i in 0..<(current.count - 1) {
                let a = current[i]
                let b = current[i + 1]
                let q = RoutePoint(
                    latitude: 0.75 * a.latitude + 0.25 * b.latitude,
                    longitude: 0.75 * a.longitude + 0.25 * b.longitude,
                    altitude: 0.75 * a.altitude + 0.25 * b.altitude
                )
                let r = RoutePoint(
                    latitude: 0.25 * a.latitude + 0.75 * b.latitude,
                    longitude: 0.25 * a.longitude + 0.75 * b.longitude,
                    altitude: 0.25 * a.altitude + 0.75 * b.altitude
                )
                if let prev = next.last, RouteGeometry.distanceMeters(from: prev, to: q) >= 0.8 {
                    next.append(q)
                }
                if let prev = next.last, RouteGeometry.distanceMeters(from: prev, to: r) >= 0.8 {
                    next.append(r)
                }
            }
            if let last = current.last {
                if let prev = next.last, RouteGeometry.distanceMeters(from: prev, to: last) < 0.5 {
                    next[next.count - 1] = last
                } else {
                    next.append(last)
                }
            }
            current = next
        }
        return current
    }

    /// Cyclic Chaikin corner-cutting over a closed ring (no duplicate closing endpoint).
    /// Smooths the `(last -> first)` seam identically to every interior corner.
    private static func smoothClosedRing(_ ring: [RoutePoint], passes: Int) -> [RoutePoint] {
        guard ring.count >= 3, passes > 0 else { return ring }
        var current = ring
        for _ in 0..<passes {
            let count = current.count
            var next: [RoutePoint] = []
            next.reserveCapacity(count * 2)
            for i in 0..<count {
                let a = current[i]
                let b = current[(i + 1) % count]
                let q = RoutePoint(
                    latitude: 0.75 * a.latitude + 0.25 * b.latitude,
                    longitude: 0.75 * a.longitude + 0.25 * b.longitude,
                    altitude: 0.75 * a.altitude + 0.25 * b.altitude
                )
                let r = RoutePoint(
                    latitude: 0.25 * a.latitude + 0.75 * b.latitude,
                    longitude: 0.25 * a.longitude + 0.75 * b.longitude,
                    altitude: 0.25 * a.altitude + 0.75 * b.altitude
                )
                if let prev = next.last {
                    if RouteGeometry.distanceMeters(from: prev, to: q) >= 0.8 {
                        next.append(q)
                    }
                } else {
                    next.append(q)
                }
                if let prev = next.last, RouteGeometry.distanceMeters(from: prev, to: r) >= 0.8 {
                    next.append(r)
                }
            }
            if next.count >= 3,
               RouteGeometry.distanceMeters(from: next[0], to: next[next.count - 1]) < 0.8 {
                next.removeLast()
            }
            if next.count >= 3 {
                current = next
            }
        }
        return current
    }

    /// Uniform arc-length resampling (~4–8m spacing, capped to ~700 vertices) so bearings and
    /// curvature evolve smoothly at 1 Hz without hyper-dense micro-segments.
    private static func resampleUniform(_ points: [RoutePoint], closed: Bool) -> [RoutePoint] {
        guard points.count >= 3 else { return points }
        let total = RouteGeometry.totalDistance(of: points)
        guard total >= 8.0 else { return points }

        let baseSpacing = min(10.0, max(4.0, total / 180.0))
        let spacing = max(baseSpacing, total / 700.0)
        let segmentCount = max(4, Int((total / spacing).rounded()))
        let actualStep = total / Double(segmentCount)

        var resampled: [RoutePoint] = []
        resampled.reserveCapacity(segmentCount + 1)
        resampled.append(points[0])

        var segIdx = 0
        var segStartDist = 0.0
        var segLen = RouteGeometry.distanceMeters(from: points[0], to: points[1])

        for step in 1..<segmentCount {
            let targetDist = Double(step) * actualStep
            while segIdx < points.count - 2 && segStartDist + segLen < targetDist {
                segStartDist += segLen
                segIdx += 1
                segLen = RouteGeometry.distanceMeters(from: points[segIdx], to: points[segIdx + 1])
            }
            let frac = segLen > 1e-6 ? min(1.0, max(0.0, (targetDist - segStartDist) / segLen)) : 0.0
            let a = points[segIdx]
            let b = points[segIdx + 1]
            resampled.append(RoutePoint(
                latitude: a.latitude + (b.latitude - a.latitude) * frac,
                longitude: a.longitude + (b.longitude - a.longitude) * frac,
                altitude: a.altitude + (b.altitude - a.altitude) * frac
            ))
        }

        if closed {
            resampled.append(points[0])
        } else if let last = points.last {
            resampled.append(last)
        }
        return resampled
    }
}
