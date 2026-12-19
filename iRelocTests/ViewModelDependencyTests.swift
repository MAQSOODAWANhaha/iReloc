import CoreLocation
import Foundation
import GeoKit
import XCTest
@testable import iReloc

final class ViewModelDependencyTests: XCTestCase {
    @MainActor
    private func makeModel(
        monitor: LiveCoreLocationMonitor? = nil,
        telemetry: LiveSessionTelemetryStore? = nil,
        keepAlive: BackgroundKeepAlive? = nil,
        chromeState: AppChromeState? = nil,
        display: TestRefreshGuideDisplay? = nil,
        language: AppLanguage = .system
    ) throws -> iRelocViewModel {
        let name = "com.ireloc.tests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let routes = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: routes)
        }
        let store = AppDataStore(defaults: suite, savedRoutesFileURL: routes)
        store.appLanguage = language
        return iRelocViewModel(
            store: store,
            coreLocation: monitor, telemetryStore: telemetry, keepAlive: keepAlive,
            chromeState: chromeState, resolveInitialAddress: false, refreshDisplay: display ?? TestRefreshGuideDisplay()
        )
    }

    @MainActor
    func testNewModelRejectsStaleSessionStateWithoutMutatingIt() async throws {
        let old = LiveSessionTelemetryStore()
        old.snapshot.isRunning = true
        old.injectionPhase = .activeConfirmed
        old.isAccessoryLocationConfirmed = true
        let model = try makeModel(telemetry: old)
        XCTAssertFalse(model.telemetryStore === old)
        XCTAssertEqual(model.snapshot, SessionSnapshot())
        XCTAssertEqual(model.injectionPhase, .idle)
        XCTAssertFalse(model.isAccessoryLocationConfirmed)
        XCTAssertTrue(old.snapshot.isRunning)
        XCTAssertTrue(old.isAccessoryLocationConfirmed)

        let stopping = LiveSessionTelemetryStore()
        stopping.isStoppingSession = true
        let replacement = try makeModel(telemetry: stopping)
        XCTAssertFalse(replacement.isStoppingSession)
        XCTAssertTrue(stopping.isStoppingSession)
    }

    @MainActor
    func testSnapshotAloneCannotReportSuccessfulTargetChange() async throws {
        let model = try makeModel()
        let previous = model.targetLocation
        model.snapshot.isRunning = true
        XCTAssertFalse(model.ownsSessionCommand(model.sessionCommandID, restoring: false))
        let result = await model.startFixedLocationCommand(
            wgsLocation: TargetLocation(latitude: 10, longitude: 20), name: "Test"
        )
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(model.targetLocation, previous)
        XCTAssertNil(model.store.loadInterruptedSession())
    }

    @MainActor
    func testInjectedPreferencesDoNotChangeTheApplicationLanguage() async throws {
        let standard = L10n.currentLanguage
        let japanese = try makeModel(language: .ja)
        let english = try makeModel(language: .en)
        XCTAssertEqual(japanese.selectedPlaceName, "選択中の場所")
        XCTAssertEqual(english.selectedPlaceName, "Selected Location")
        XCTAssertEqual(japanese.refreshPresenter.language, .ja)
        XCTAssertEqual(english.chromeState.appLanguage, .en)
        XCTAssertEqual(japanese.locationStatusTitle, "待機中")
        XCTAssertEqual(english.locationStatusTitle, "Ready")
        japanese.telemetryStore.fixedPresentation = FixedLocationPresentation(detail: .confirmed)
        english.telemetryStore.fixedPresentation = FixedLocationPresentation(detail: .confirmed)
        XCTAssertEqual(japanese.locationStatusTitle, "位置を確認済み ✓")
        XCTAssertEqual(english.locationStatusTitle, "Location Confirmed ✓")
        XCTAssertEqual(L10n.currentLanguage, standard)
    }

    @MainActor
    func testSharedChromeDoesNotTransferActionsOrLanguage() async throws {
        let shared = AppChromeState(appLanguage: .system, appearanceMode: .system)
        let first = try makeModel(chromeState: shared, language: .ja)
        let second = try makeModel(chromeState: shared, language: .en)
        first.handleIncomingURL(try XCTUnwrap(URL(string: "ireloc://stop")))
        XCTAssertTrue(first.chromeState === shared)
        XCTAssertFalse(second.chromeState === shared)
        XCTAssertEqual(shared.appLanguage, .ja)
        second.cancelPendingExternalAction()
        XCTAssertNotNil(first.chromeState.pendingExternalAction)
        XCTAssertNil(second.chromeState.pendingExternalAction)
        first.cancelPendingExternalAction()
        XCTAssertNil(shared.pendingExternalAction)
    }

    @MainActor
    func testSecondModelCannotTakeOverListeners() async throws {
        let monitor = LiveCoreLocationMonitor()
        let telemetry = LiveSessionTelemetryStore()
        let keepAlive = BackgroundKeepAlive()
        let first = try makeModel(monitor: monitor, telemetry: telemetry, keepAlive: keepAlive)
        let second = try makeModel(monitor: monitor, telemetry: telemetry, keepAlive: keepAlive)
        XCTAssertTrue(first.coreLocation === monitor)
        XCTAssertTrue(first.telemetryStore === telemetry)
        XCTAssertFalse(second.coreLocation === monitor)
        XCTAssertFalse(second.telemetryStore === telemetry)
        let location = CLLocation(latitude: 1, longitude: 2)
        keepAlive.onLocationUpdate?(location)
        XCTAssertEqual(first.coreLocation.latestRaw?.timestamp, location.timestamp)
        XCTAssertNil(second.coreLocation.latestRaw)
    }

    @MainActor
    func testForegroundReleasesPendingGuideWhileActivePiPAndNextOwnerArePreserved() async throws {
        let first = TestRefreshGuideDisplay()
        let second = TestRefreshGuideDisplay()
        let a = try makeModel(display: first)
        let b = try makeModel(display: second)
        defer { a.refreshPresenter.teardown(); b.refreshPresenter.teardown() }
        a.snapshot.isRunning = true
        a.launchOneTapLocationRefresh(skipAutoSettingsJump: true)
        let id = a.refreshGuideID
        XCTAssertTrue(a.isLocationRefreshGuideActive)
        first.isActive = true
        a.handleAppEnteredForeground()
        XCTAssertTrue(a.isLocationRefreshGuideActive)
        XCTAssertEqual(first.teardowns, 0)

        b.launchOneTapRestoreRefresh(skipAutoSettingsJump: true)
        XCTAssertEqual(second.starts, 0)
        XCTAssertFalse(b.isRestoringRealLocation)
        XCTAssertTrue(a.isLocationRefreshGuideActive)
        first.isActive = false
        a.handleAppEnteredForeground()
        XCTAssertEqual(first.teardowns, 1)
        XCTAssertFalse(a.isLocationRefreshGuideActive)
        XCTAssertEqual(a.completedRefreshGuideID, id)

        b.launchOneTapRestoreRefresh(skipAutoSettingsJump: true)
        XCTAssertTrue(b.isRestoringRealLocation)
        XCTAssertEqual(second.starts, 1)
        a.cancelShortcutRefresh(commandID: a.sessionCommandID, guideID: id, restoring: false)
        XCTAssertEqual(second.teardowns, 0)
        b.handleAppEnteredForeground()
        XCTAssertEqual(second.teardowns, 1)
        XCTAssertFalse(b.isRestoringRealLocation)
    }

    @MainActor
    func testUnreadableFavoritesAreReportedAtLaunch() async throws {
        XCTAssertNil(try makeModel().alertMessage)
        let name = "com.ireloc.tests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        suite.set(Data("damaged".utf8), forKey: "ireloc.favorites")
        let routes = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let model = iRelocViewModel(
            store: AppDataStore(defaults: suite, savedRoutesFileURL: routes),
            resolveInitialAddress: false, refreshDisplay: TestRefreshGuideDisplay()
        )
        XCTAssertEqual(model.alertMessage, model.strings.tr("storage.unreadable.message"))
    }

    @MainActor
    func testGuideThatCannotStartLeavesNoActiveWork() async throws {
        let display = TestRefreshGuideDisplay()
        display.canStart = false
        let model = try makeModel(display: display)
        model.snapshot.isRunning = true
        model.launchOneTapLocationRefresh(skipAutoSettingsJump: true)
        XCTAssertFalse(model.isLocationRefreshGuideActive)
        XCTAssertFalse(model.refreshPresenter.hasStarted(.countdown))
        XCTAssertEqual(display.teardowns, 1)
        model.snapshot.isRunning = false
    }

    @MainActor
    func testFavoritesAreCleanedStoredAndReportedToShortcuts() async throws {
        let model = try makeModel()
        model.favorites = []
        var updates = 0
        model.onShortcutItemsChanged = { updates += 1 }
        model.addFavorite(name: "  ", location: TargetLocation(latitude: 1, longitude: 2))
        model.addFavorite(name: "Invalid", location: TargetLocation(latitude: 91, longitude: 2))
        XCTAssertTrue(model.favorites.isEmpty)
        XCTAssertEqual(updates, 0)

        model.addFavorite(name: " First ", subtitle: " ", group: " Work ",
                          location: TargetLocation(latitude: 1, longitude: 2, altitude: .infinity))
        let first = try XCTUnwrap(model.favorites.first)
        XCTAssertEqual(first.name, "First")
        XCTAssertNil(first.subtitle)
        XCTAssertEqual(first.group, "Work")
        XCTAssertEqual(first.altitude, 10)

        model.addFavorite(name: "Same place", location: TargetLocation(latitude: 1.00001, longitude: 2))
        XCTAssertEqual(model.favorites.map(\.name), ["Same place"])
        let id = model.favorites[0].id
        model.updateFavorite(id: id, name: "Moved", subtitle: nil, group: "", note: nil,
                             latitude: 5, longitude: 6, altitude: 90_000)
        XCTAssertEqual(model.favorites[0].id, id)
        XCTAssertEqual(model.favorites[0].altitude, 50_000)
        model.updateFavorite(id: id, name: "Rejected", subtitle: nil, group: nil, note: nil,
                             latitude: 91, longitude: 6, altitude: 0)
        XCTAssertEqual(model.favorites[0].name, "Moved")
        XCTAssertEqual(model.store.loadFavorites(), model.favorites)
        model.deleteFavorite(id: id)
        XCTAssertTrue(model.store.loadFavorites().isEmpty)
        XCTAssertEqual(updates, 4)
    }
}
