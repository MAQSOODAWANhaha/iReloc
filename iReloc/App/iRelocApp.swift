import AppIntents
import SwiftUI

@main
struct iRelocApp: App {
    private static let isRunningUnitTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        if !Self.isRunningUnitTests {
            iRelocAppShortcuts.updateAppShortcutParameters()
            iRelocViewModel.shared.onShortcutItemsChanged = { iRelocAppShortcuts.updateAppShortcutParameters() }
            iRelocViewModel.applyLayoutDirection(isRTL: iRelocViewModel.shared.appLanguage.isRTL)
        }
    }

    var body: some Scene {
        WindowGroup {
            if Self.isRunningUnitTests {
                EmptyView()
            } else {
                iRelocAppRootView()
            }
        }
    }
}

private struct iRelocAppRootView: View {
    private let viewModel = iRelocViewModel.shared
    @ObservedObject private var chromeState = iRelocViewModel.shared.chromeState

    var body: some View {
        let isRTL = chromeState.appLanguage.isRTL
        ContentView(viewModel: viewModel)
            .id(isRTL)
            .tint(iRelocTheme.accent)
            .onAppear {
                iRelocViewModel.applyLayoutDirection(isRTL: isRTL)
            }
            .onOpenURL { url in
                viewModel.handleIncomingURL(url)
            }
    }
}

struct ContentView: View {
    let viewModel: iRelocViewModel
    @ObservedObject private var chromeState: AppChromeState
    @Environment(\.scenePhase) private var scenePhase

    init(viewModel: iRelocViewModel) {
        self.viewModel = viewModel
        _chromeState = ObservedObject(wrappedValue: viewModel.chromeState)
    }

    var body: some View {
        let strings = viewModel.strings
        let promptID = chromeState.promptID
        MapPickerView(viewModel: viewModel)
            .onAppear {
                viewModel.processPendingInboxFiles()
            }
        .irelocOnChange(of: scenePhase) { phase in
            if phase == .active {
                viewModel.processPendingInboxFiles()
            }
        }
        .alert(strings.tr("common.alert.title"), isPresented: Binding(
            get: { chromeState.alertMessage != nil },
            set: { if !$0 { chromeState.alertMessage = nil } }
        )) {
            Button(strings.tr("common.ok"), role: .cancel) {
                chromeState.alertMessage = nil
            }
        } message: {
            Text(chromeState.alertMessage ?? "")
        }
        .alert(
            externalActionAlertTitle,
            isPresented: Binding(
                get: { chromeState.pendingExternalAction != nil },
                set: { presented in
                    // Button handlers and the dismissal binding can both fire for the same alert.
                    guard !presented else { return }
                    DispatchQueue.main.async {
                        viewModel.cancelPendingExternalAction(for: promptID)
                    }
                }
            ),
            presenting: chromeState.pendingExternalAction
        ) { _ in
            Button(strings.tr("external.confirm.allow")) {
                viewModel.confirmPendingExternalAction(for: promptID)
            }
            Button(strings.tr("common.cancel"), role: .cancel) {
                viewModel.cancelPendingExternalAction(for: promptID)
            }
        } message: { action in
            switch action {
            case .command(_, let summary):
                Text(summary)
            case .incomingFile(_, let fileName):
                Text(strings.format("external.confirm.file_import", fileName))
            }
        }
        .preferredColorScheme(chromeState.appearanceMode.colorScheme)
        .environment(\.appStrings, strings)
        .environment(\.locale, strings.locale)
        .environment(\.layoutDirection, strings.isRTL ? .rightToLeft : .leftToRight)
    }

    private var externalActionAlertTitle: String {
        let strings = viewModel.strings
        switch chromeState.pendingExternalAction {
        case .incomingFile:
            return strings.tr("external.confirm.file_title")
        case .command, .none:
            return strings.tr("external.confirm.url_title")
        }
    }
}
