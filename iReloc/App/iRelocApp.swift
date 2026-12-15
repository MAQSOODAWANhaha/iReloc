import AppIntents
import SwiftUI

@main
struct iRelocApp: App {
    private static let isRunningUnitTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        if !Self.isRunningUnitTests {
            iRelocAppShortcuts.updateAppShortcutParameters()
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
            .preferredColorScheme(chromeState.appearanceMode.colorScheme)
            .environment(\.locale, chromeState.appLanguage.locale)
            .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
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
        MapPickerView(viewModel: viewModel)
            .onAppear {
                viewModel.processPendingInboxFiles()
            }
        .irelocOnChange(of: scenePhase) { phase in
            if phase == .active {
                viewModel.processPendingInboxFiles()
            }
        }
        .alert(L10n.tr("common.alert.title"), isPresented: Binding(
            get: { chromeState.alertMessage != nil },
            set: { if !$0 { chromeState.alertMessage = nil } }
        )) {
            Button(L10n.tr("common.ok"), role: .cancel) {
                chromeState.alertMessage = nil
            }
        } message: {
            Text(chromeState.alertMessage ?? "")
        }
        .alert(
            externalActionAlertTitle,
            isPresented: Binding(
                get: { chromeState.pendingExternalAction != nil },
                set: { if !$0 { viewModel.cancelPendingExternalAction() } }
            ),
            presenting: chromeState.pendingExternalAction
        ) { _ in
            Button(L10n.tr("external.confirm.allow")) {
                viewModel.confirmPendingExternalAction()
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {
                viewModel.cancelPendingExternalAction()
            }
        } message: { action in
            switch action {
            case .urlCommand(_, let summary):
                Text(summary)
            case .incomingFile(_, let fileName):
                Text(L10n.format("external.confirm.file_import", fileName))
            }
        }
    }

    private var externalActionAlertTitle: String {
        switch chromeState.pendingExternalAction {
        case .incomingFile:
            return L10n.tr("external.confirm.file_title")
        case .urlCommand, .none:
            return L10n.tr("external.confirm.url_title")
        }
    }
}
