import CoreLocation
import GeoKit
import XCTest
@testable import iReloc

final class CoordinateTransformTests: XCTestCase {

    func testChinaBorderClassificationDistinguishesMainlandFromHKMacauTaiwanAndOverseas() {
        // Beijing & Shanghai (Mainland China -> GCJ-02 applies)
        XCTAssertTrue(CoordinateTransform.isInMainlandChina(lat: 39.9042, lon: 116.4074))
        XCTAssertFalse(CoordinateTransform.isOutsideChina(lat: 39.9042, lon: 116.4074))
        XCTAssertTrue(CoordinateTransform.isInMainlandChina(lat: 31.2304, lon: 121.4737))

        // Hong Kong, Macau, Taipei -> excluded from GCJ-02 transform
        XCTAssertFalse(CoordinateTransform.isInMainlandChina(lat: 22.3193, lon: 114.1694))
        XCTAssertFalse(CoordinateTransform.isInMainlandChina(lat: 22.1987, lon: 113.5439))
        XCTAssertFalse(CoordinateTransform.isInMainlandChina(lat: 25.0330, lon: 121.5654))

        // Croydon (UK) & US -> outside China
        XCTAssertFalse(CoordinateTransform.isInMainlandChina(lat: 51.3762, lon: -0.0982))
        XCTAssertTrue(CoordinateTransform.isOutsideChina(lat: 51.3762, lon: -0.0982))
        XCTAssertTrue(CoordinateTransform.isOutsideChina(lat: 37.3346, lon: -122.0090))
    }

    func testGCJ02AndBD09RoundTripsInMainlandChinaAndIdentityOutsideChina() {
        // Mainland China: Beijing Tiananmen
        let wgs = CLLocationCoordinate2D(latitude: 39.9087, longitude: 116.3975)
        let gcj = CoordinateTransform.wgs84ToGCJ02(lat: wgs.latitude, lon: wgs.longitude)
        XCTAssertGreaterThan(abs(gcj.latitude - wgs.latitude) + abs(gcj.longitude - wgs.longitude), 0.0005)

        let backFromGCJ = CoordinateTransform.gcj02ToWGS84(lat: gcj.latitude, lon: gcj.longitude)
        XCTAssertEqual(backFromGCJ.latitude, wgs.latitude, accuracy: 1e-4)
        XCTAssertEqual(backFromGCJ.longitude, wgs.longitude, accuracy: 1e-4)

        let bd = CoordinateTransform.wgs84ToBD09(lat: wgs.latitude, lon: wgs.longitude)
        let backFromBD = CoordinateTransform.bd09ToWGS84(lat: bd.latitude, lon: bd.longitude)
        XCTAssertEqual(backFromBD.latitude, wgs.latitude, accuracy: 1e-4)
        XCTAssertEqual(backFromBD.longitude, wgs.longitude, accuracy: 1e-4)

        // Overseas / HK: must remain identity across GCJ-02 and BD-09 conversion
        let londonLat = 51.3721
        let londonLon = -0.0728
        let londonGCJ = CoordinateTransform.wgs84ToGCJ02(lat: londonLat, lon: londonLon)
        XCTAssertEqual(londonGCJ.latitude, londonLat, accuracy: 1e-9)
        XCTAssertEqual(londonGCJ.longitude, londonLon, accuracy: 1e-9)

        let hkLat = 22.3193
        let hkLon = 114.1694
        let hkBD = CoordinateTransform.wgs84ToBD09(lat: hkLat, lon: hkLon)
        let hkBack = CoordinateTransform.bd09ToWGS84(lat: hkBD.latitude, lon: hkBD.longitude)
        XCTAssertEqual(hkBack.latitude, hkLat, accuracy: 1e-6)
        XCTAssertEqual(hkBack.longitude, hkLon, accuracy: 1e-6)
    }

    func testFormatHemisphereUsesCorrectNSEWMarkers() {
        XCTAssertEqual(
            CoordinateTransform.formatHemisphere(latitude: -33.8688, longitude: 151.2093, decimals: 4),
            "33.8688°S, 151.2093°E"
        )
        XCTAssertEqual(
            CoordinateTransform.formatHemisphere(latitude: 51.3721, longitude: -0.0728, decimals: 4),
            "51.3721°N, 0.0728°W"
        )
        XCTAssertEqual(
            CoordinateTransform.formatHemisphere(latitude: -0.00001, longitude: -0.00001, decimals: 4),
            "0.0000°N, 0.0000°E"
        )
    }
}
