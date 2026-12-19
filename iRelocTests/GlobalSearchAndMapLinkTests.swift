import XCTest
@testable import iReloc

final class GlobalSearchAndMapLinkTests: XCTestCase {

    func testMixedLanguageAndBareStreetQueryNormalization() {
        // Mixed English address with attached CJK country suffix
        let normalizedUK = SearchQueryNormalizer.normalizeForGlobalSearch("85 Westcombe Ave, Croydon CR0 3DF英国")
        XCTAssertEqual(normalizedUK, "85 Westcombe Avenue, Croydon CR0 3DF, United Kingdom")

        // Bare UK street address without city or country
        let expandedUK = SearchQueryNormalizer.expandStreetAbbreviations("85 Westcombe Ave")
        XCTAssertEqual(expandedUK, "85 Westcombe Avenue")

        // Bare US street address without city or state
        let expandedUS = SearchQueryNormalizer.expandStreetAbbreviations("307 Towne Avenue South")
        XCTAssertEqual(expandedUS, "307 Towne Avenue South")

        // House number trailing unit + abbreviation expansion
        let expandedUnit = SearchQueryNormalizer.expandStreetAbbreviations("221B Baker St.")
        XCTAssertEqual(expandedUnit, "221B Baker Street")

        // Possessive / Saint prefix must NOT be mistaken for Street!
        let preservedSaint = SearchQueryNormalizer.expandStreetAbbreviations("St Paul's Cathedral")
        XCTAssertEqual(preservedSaint, "St Paul's Cathedral")
    }

    func testStripLeadingHouseNumberHandlesNumericAndUnitPrefixedStreets() {
        let bare = SearchQueryNormalizer.stripLeadingHouseNumber("85 Westcombe Ave")
        XCTAssertEqual(bare?.houseNumber, "85")
        XCTAssertEqual(bare?.streetQuery, "Westcombe Ave")

        let expandedBare = SearchQueryNormalizer.stripLeadingHouseNumber(
            SearchQueryNormalizer.expandStreetAbbreviations("85 Westcombe Ave")
        )
        XCTAssertEqual(expandedBare?.houseNumber, "85")
        XCTAssertEqual(expandedBare?.streetQuery, "Westcombe Avenue")

        let us = SearchQueryNormalizer.stripLeadingHouseNumber("307 Towne Avenue South")
        XCTAssertEqual(us?.houseNumber, "307")
        XCTAssertEqual(us?.streetQuery, "Towne Avenue South")

        let unit = SearchQueryNormalizer.stripLeadingHouseNumber("221B Baker St.")
        XCTAssertEqual(unit?.houseNumber, "221B")
        XCTAssertEqual(unit?.streetQuery, "Baker St.")

        XCTAssertNil(SearchQueryNormalizer.stripLeadingHouseNumber("Westcombe Avenue"))
    }

    func testSignificantTokensPreservesHouseNumbersAndDropsNoise() {
        let rawTokens = SearchQueryNormalizer.significantTokens(from: "85 Westcombe Ave, UK")
        XCTAssertTrue(rawTokens.contains("85"))
        XCTAssertTrue(rawTokens.contains("westcombe"))
        XCTAssertTrue(rawTokens.contains("ave"))

        let normalizedTokens = SearchQueryNormalizer.significantTokens(
            from: SearchQueryNormalizer.normalizeForGlobalSearch("85 Westcombe Ave, UK")
        )
        XCTAssertTrue(normalizedTokens.contains("85"))
        XCTAssertTrue(normalizedTokens.contains("westcombe"))
        XCTAssertTrue(normalizedTokens.contains("avenue"))
    }

    func testMapShareLinkResolverExtractsAndParsesDirectLinksSafely() {
        // SSRF / host allowlist rejection & HTTP -> HTTPS upgrade
        XCTAssertFalse(MapShareLinkResolver.isAllowedMapURL(URL(string: "ftp://maps.google.com/?q=1,2")!))
        XCTAssertFalse(MapShareLinkResolver.isAllowedMapURL(URL(string: "https://127.0.0.1/?q=1,2")!))
        XCTAssertFalse(MapShareLinkResolver.isAllowedMapURL(URL(string: "https://evil.example.com/@10,20,15z")!))
        XCTAssertTrue(MapShareLinkResolver.isAllowedMapURL(URL(string: "https://maps.app.goo.gl/S9ZmRrbr3PV1Wzbw8")!))

        let upgraded = MapShareLinkResolver.extractSupportedURL(from: "http://maps.google.com/?q=51.3721,-0.0728")
        XCTAssertEqual(upgraded?.scheme, "https")

        // Extract supported URL from shared surrounding text
        let extracted = MapShareLinkResolver.extractSupportedURL(
            from: "Check this place https://maps.app.goo.gl/S9ZmRrbr3PV1Wzbw8 right here"
        )
        XCTAssertEqual(extracted?.absoluteString, "https://maps.app.goo.gl/S9ZmRrbr3PV1Wzbw8")

        // Google URL with !3d!4d pin priority over @viewport
        let googleURL = URL(
            string: "https://www.google.com/maps/place/85+Westcombe+Ave/@51.3700,-0.0800,17z/data=!3m1!4b1!4m5!3m4!1s0x0:0x0!8m2!3d51.3721!4d-0.0728"
        )!
        let googleResult = MapShareLinkResolver.parseDirect(url: googleURL)
        XCTAssertNotNil(googleResult)
        XCTAssertEqual(googleResult?.latitude ?? 0, 51.3721, accuracy: 1e-4)
        XCTAssertEqual(googleResult?.longitude ?? 0, -0.0728, accuracy: 1e-4)
        XCTAssertEqual(googleResult?.source, .mapLink)

        // Google consent wrapper unwrap
        let consentURL = URL(
            string: "https://consent.google.com/m?continue=https%3A%2F%2Fwww.google.com%2Fmaps%2F%4034.0522%2C-118.2437%2C15z"
        )!
        let consentResult = MapShareLinkResolver.parseDirect(url: consentURL)
        XCTAssertEqual(consentResult?.latitude ?? 0, 34.0522, accuracy: 1e-4)
        XCTAssertEqual(consentResult?.longitude ?? 0, -118.2437, accuracy: 1e-4)

        // Apple Maps ll=
        let appleURL = URL(string: "https://maps.apple.com/?ll=37.3346,-122.0090&q=Apple%20Park")!
        let appleResult = MapShareLinkResolver.parseDirect(url: appleURL)
        XCTAssertEqual(appleResult?.latitude ?? 0, 37.3346, accuracy: 1e-4)
        XCTAssertEqual(appleResult?.longitude ?? 0, -122.0090, accuracy: 1e-4)

        // OSM #map=zoom/lat/lon
        let osmURL = URL(string: "https://www.openstreetmap.org/#map=18/51.5074/-0.1278")!
        let osmResult = MapShareLinkResolver.parseDirect(url: osmURL)
        XCTAssertEqual(osmResult?.latitude ?? 0, 51.5074, accuracy: 1e-4)
        XCTAssertEqual(osmResult?.longitude ?? 0, -0.1278, accuracy: 1e-4)

        // Amap position=lon,lat (already normalized from GCJ-02 -> WGS-84)
        let amapURL = URL(string: "https://uri.amap.com/marker?position=116.3975,39.9087&name=Test")!
        let amapResult = MapShareLinkResolver.parseDirect(url: amapURL)
        XCTAssertNotNil(amapResult)
        XCTAssertEqual(amapResult?.isPureWGS84, true)
        XCTAssertLessThan(amapResult?.latitude ?? 99, 39.9087)

        // Baidu location=lat,lon (already normalized from BD-09 -> WGS-84)
        let baiduURL = URL(string: "https://api.map.baidu.com/marker?location=39.9087,116.3975&title=Test")!
        let baiduResult = MapShareLinkResolver.parseDirect(url: baiduURL)
        XCTAssertNotNil(baiduResult)
        XCTAssertEqual(baiduResult?.isPureWGS84, true)
        XCTAssertLessThan(baiduResult?.latitude ?? 99, 39.9087)
    }

    func testGeoLinksPreferTheQueryPositionOverThePlaceholder() async throws {
        func parse(_ text: String) throws -> PlaceSearchResult? {
            MapShareLinkResolver.parseDirect(url: try XCTUnwrap(MapShareLinkResolver.extractSupportedURL(from: text)))
        }
        let pin = try XCTUnwrap(parse("geo:0,0?q=31.2304,121.4737(人民广场)"))
        XCTAssertEqual(pin.latitude, 31.2304, accuracy: 1e-9)
        XCTAssertEqual(pin.longitude, 121.4737, accuracy: 1e-9)
        XCTAssertEqual(pin.name, "人民广场")

        let encoded = try XCTUnwrap(parse("geo:0,0?z=15&q=-33.8568%2C151.2153(Opera+House)"))
        XCTAssertEqual(encoded.latitude, -33.8568, accuracy: 1e-9)
        XCTAssertEqual(encoded.name, "Opera House")

        let named = try XCTUnwrap(parse("geo:48.8584,2.2945?q=Eiffel%20Tower"))
        XCTAssertEqual(named.latitude, 48.8584, accuracy: 1e-9)
        XCTAssertEqual(named.name, "Eiffel Tower")

        let plain = try XCTUnwrap(parse("geo:37.786971,-122.399677;u=35"))
        XCTAssertEqual(plain.longitude, -122.399677, accuracy: 1e-9)

        XCTAssertNil(try parse("geo:0,0?q=Eiffel%20Tower"))
        guard case .fallbackQuery(let query) = await MapShareLinkResolver.resolve(text: "geo:0,0?q=Eiffel%20Tower") else {
            return XCTFail("An address needs a search, not the placeholder position")
        }
        XCTAssertEqual(query, "Eiffel Tower")
    }
}
