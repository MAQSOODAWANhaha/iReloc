import XCTest
@testable import iReloc

final class AppUpdateCheckerTests: XCTestCase {

    func testNormalizedVersionStripsWhitespaceAndLeadingV() {
        XCTAssertEqual(AppUpdateChecker.normalizedVersion("v1.2.3"), "1.2.3")
        XCTAssertEqual(AppUpdateChecker.normalizedVersion("  V2.0.1-beta.1 "), "2.0.1-beta.1")
        XCTAssertEqual(AppUpdateChecker.normalizedVersion("1.1.0"), "1.1.0")
    }

    func testSemVerComparisonDetectsNewerVersionsAccurately() {
        XCTAssertTrue(AppUpdateChecker.isVersion("v1.2.0", newerThan: "1.1.0"))
        XCTAssertTrue(AppUpdateChecker.isVersion("1.10.0", newerThan: "1.2.0"))
        XCTAssertTrue(AppUpdateChecker.isVersion("1.1.1", newerThan: "1.1"))
        XCTAssertTrue(AppUpdateChecker.isVersion("1.2.0", newerThan: "1.2.0-beta.1"))
        XCTAssertTrue(AppUpdateChecker.isVersion("1.2.0-beta.2", newerThan: "1.2.0-beta.1"))

        XCTAssertFalse(AppUpdateChecker.isVersion("1.1.0", newerThan: "1.1"))
        XCTAssertFalse(AppUpdateChecker.isVersion("1.1.0", newerThan: "1.2.0"))
        XCTAssertFalse(AppUpdateChecker.isVersion("1.2.0-beta.1", newerThan: "1.2.0"))
    }

    func testGitHubEndpointPointsToConfiguredRepository() {
        XCTAssertEqual(
            AppUpdateChecker.githubReleasesAPIURL.absoluteString,
            "https://api.github.com/repos/MAQSOODAWANhaha/iReloc/releases/latest"
        )
        XCTAssertEqual(
            AppUpdateChecker.githubReleasesPageURL.absoluteString,
            "https://github.com/MAQSOODAWANhaha/iReloc/releases"
        )
    }
}
