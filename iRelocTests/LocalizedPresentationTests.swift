import Foundation
import XCTest
@testable import iReloc

final class LocalizedPresentationTests: XCTestCase {
    func testSessionAndImportStringsStayInTheirOwnLanguage() {
        let original = L10n.currentLanguage
        let ja = L10n.resources(for: .ja)
        let en = L10n.resources(for: .en)
        XCTAssertEqual(FixedLocationStatus.confirmed.title(in: ja), "位置を確認済み ✓")
        XCTAssertEqual(FixedLocationStatus.confirmed.title(in: en), "Location Confirmed ✓")
        XCTAssertEqual(FixedLocationProgress.waitingForSecond.detail(in: ja), "次の測位を待機中 · 1/2")
        XCTAssertEqual(LocationControlMode.route.title(in: ja), "ルート")
        XCTAssertEqual(LocationControlMode.route.title(in: en), "Route")
        XCTAssertEqual(GPXCodecError.noCoordinates.message(in: ja), "このGPXファイルに有効な座標が見つかりませんでした。")
        XCTAssertEqual(iRelocBackupError.emptyArchive.message(in: en), "No valid places or routes found in this backup file.")
        XCTAssertEqual(L10n.currentLanguage, original)
    }

    func testAllSessionLabelsResolveForEachLocale() {
        for language in AppLanguage.allCases where language != .system {
            let strings = L10n.resources(for: language)
            for status in FixedLocationStatus.allCases {
                XCTAssertNotEqual(status.title(in: strings), "map.fixed.\(status.rawValue).title")
            }
            for notice in LocationNotice.allCases {
                XCTAssertNotEqual(notice.title(in: strings), "map.notice.\(notice.rawValue).title")
                XCTAssertNotEqual(notice.detail(in: strings), "map.notice.\(notice.rawValue).detail")
            }
        }
    }
}
