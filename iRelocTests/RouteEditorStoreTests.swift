import GeoKit
import XCTest
@testable import iReloc

final class RouteEditorStoreTests: XCTestCase {
    private let points = [
        RoutePoint(latitude: 37.33, longitude: -122.01, altitude: 10),
        RoutePoint(latitude: 37.331, longitude: -122.011, altitude: 12),
        RoutePoint(latitude: 37.332, longitude: -122.01, altitude: 14)
    ]

    private func track(_ title: String, pins: [RouteWaypoint] = []) -> GPXImportResult {
        GPXImportResult(
            name: title, points: points, waypoints: pins, hasElevation: true, isClosedLoop: false
        )
    }

    @MainActor
    func testUndoRestoresExactGPXVerticesAndWaypointsAfterRedraw() async throws {
        let editor = RouteEditorStore()
        let pins = [RouteWaypoint(name: "Summit", latitude: 37.331, longitude: -122.011)]
        editor.importTrack(track("Trail", pins: pins))
        editor.resetForRedraw()
        XCTAssertTrue(editor.canUndo)
        XCTAssertFalse(editor.hasTrack)
        _ = try XCTUnwrap(editor.commitStroke(
            points.map(\.coordinate), append: false, altitude: 23, loopMode: .once
        ))
        XCTAssertNil(editor.title)
        editor.undo()
        XCTAssertEqual(editor.title, "Trail")
        XCTAssertEqual(editor.polyline(closed: true), points + [points[0]])
        XCTAssertEqual(editor.polyline(closed: false), points)
        XCTAssertEqual(editor.waypoints(for: points, closed: false), pins)
    }

    @MainActor
    func testUndoHistoryIsBoundedAndInvalidStrokeDoesNotConsumeIt() async {
        let editor = RouteEditorStore()
        for index in 0...21 { editor.importTrack(track(String(index))) }
        XCTAssertNil(editor.commitStroke([], append: false, altitude: 0, loopMode: .once))
        XCTAssertEqual(editor.title, "21")
        for index in (1...20).reversed() {
            editor.undo()
            XCTAssertEqual(editor.title, String(index))
        }
        editor.undo()
        XCTAssertFalse(editor.canUndo)
        XCTAssertFalse(editor.hasTrack)
    }

    @MainActor
    func testReversingTrackDiscardsLatePlanAndReversesPins() async {
        let editor = RouteEditorStore()
        let pins = points.map { RouteWaypoint(name: "Pin", latitude: $0.latitude, longitude: $0.longitude) }
        editor.importTrack(track("Trail", pins: pins))
        // Cancel from within the running operation, then return a result despite cancellation.
        let stale = editor.schedulePlan({
            editor.reverse()
            await Task.yield()
            return 1
        }) { _ in
            XCTFail("A superseded plan was applied")
        }
        await stale.value
        let reversed = editor.polyline(closed: false)
        XCTAssertEqual(reversed, Array(points.reversed()))
        XCTAssertEqual(editor.waypoints(for: reversed, closed: false), Array(pins.reversed()))
    }

    @MainActor
    func testOnlyMostRecentPlanPublishesItsResult() async {
        let editor = RouteEditorStore()
        var applied: [Int] = []
        let first = editor.schedulePlan({ 1 }) { applied.append($0) }
        let second = editor.schedulePlan({ 2 }) { applied.append($0) }
        await first.value
        await second.value
        XCTAssertEqual(applied, [2])
    }

    @MainActor
    func testLoadingSavedTrackDiscardsHistoryAndKeepsGeometryWithoutPins() async {
        let editor = RouteEditorStore()
        editor.importTrack(track("Previous"))
        let saved = SavedRoute(
            name: "Saved", waypoints: [], points: points + [points[0]], preset: .walking,
            speedMetersPerSecond: 1, loopMode: .loop, totalDistanceMeters: 500, isFreehand: true
        )
        editor.load(saved)
        XCTAssertEqual(editor.polyline(closed: true), saved.points)
        XCTAssertEqual(editor.continuationTail, points.last)
        XCTAssertEqual(editor.waypoints(for: saved.points, closed: true).count, 1)
        editor.undo()
        XCTAssertFalse(editor.canUndo)
    }
}
