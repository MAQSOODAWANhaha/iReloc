import Combine
import CoreLocation
import Foundation
import XCTest
@testable import iReloc

final class LiveCoreLocationMonitorTests: XCTestCase {
    @MainActor
    func testCompletionSubscriberSeesTheNewFixOnFirstAndSubsequentUpdates() async {
        let monitor = LiveCoreLocationMonitor()
        let manager = CLLocationManager()
        let first = CLLocation(latitude: 37, longitude: -122)
        let second = CLLocation(latitude: 38, longitude: -121)

        // Mirror the map's synchronous fallback read without requesting device permission.
        var latitudesAtCompletion: [Double?] = []
        let observation = monitor.$isRequestingOneShot.dropFirst().sink { requesting in
            guard !requesting else { return }
            latitudesAtCompletion.append(monitor.latest?.latitude)
        }
        defer { observation.cancel() }

        monitor.locationManager(manager, didUpdateLocations: [first])
        monitor.locationManager(manager, didUpdateLocations: [first, second])
        XCTAssertEqual(latitudesAtCompletion, [37, 38])
        XCTAssertEqual(monitor.latestRaw, monitor.latest)
    }

    @MainActor
    func testFailureAndLateStandaloneCallbacksPreserveTheExternalFix() async {
        let monitor = LiveCoreLocationMonitor()
        let manager = CLLocationManager()
        monitor.setExternalFeedActive(true)
        monitor.ingestExternalLocation(CLLocation(latitude: 37, longitude: -122), publishToUI: true)
        let externalFix = monitor.latest
        let observation = monitor.$isRequestingOneShot.dropFirst().sink { _ in
            XCTFail("The standalone manager reported a completion after the external feed took over")
        }
        defer { observation.cancel() }

        monitor.locationManager(manager, didFailWithError: NSError(domain: "LiveCoreLocationMonitorTests", code: 1))
        monitor.locationManager(manager, didUpdateLocations: [CLLocation(latitude: 38, longitude: -121)])

        XCTAssertEqual(monitor.latest, externalFix)
        XCTAssertEqual(monitor.latestRaw, externalFix)
        XCTAssertFalse(monitor.isRequestingOneShot)
    }
}
