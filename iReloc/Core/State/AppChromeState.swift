import Combine
import Foundation

/// Pending external command or file import waiting for user confirmation in the root view.
enum PendingExternalAction: Identifiable, Equatable {
    case command(ExternalCommand, summary: String)
    case incomingFile(url: URL, fileName: String)

    var id: String {
        switch self {
        case .command(let command, _):
            return "command:\(command)"
        case .incomingFile(let url, _):
            return "file:\(url.resolvingSymlinksInPath().standardizedFileURL.path)"
        }
    }
}

/// Lightweight root UI chrome state isolated from `iRelocViewModel` so language, appearance,
/// alert, and external-action changes only invalidate the root shell that observes them.
@MainActor
public final class AppChromeState: ObservableObject {
    @Published public internal(set) var appLanguage: AppLanguage
    @Published public internal(set) var appearanceMode: AppAppearanceMode
    @Published public var alertMessage: String?
    @Published private(set) var pendingExternalAction: PendingExternalAction?
    private var queuedActions: [PendingExternalAction] = []
    private var bound = false
    private(set) var promptID = UUID()

    public init(appLanguage: AppLanguage, appearanceMode: AppAppearanceMode) {
        self.appLanguage = appLanguage
        self.appearanceMode = appearanceMode
    }

    /// An alert belongs to the model that receives its response, even between presentations.
    static func bind(_ candidate: AppChromeState?, language: AppLanguage, appearance: AppAppearanceMode) -> AppChromeState {
        let state: AppChromeState
        if let candidate, !candidate.bound, candidate.pendingExternalAction == nil,
           candidate.queuedActions.isEmpty, candidate.alertMessage == nil {
            state = candidate
        } else {
            state = AppChromeState(appLanguage: language, appearanceMode: appearance)
        }
        state.bound = true
        return state
    }

    func enqueue(_ action: PendingExternalAction) {
        guard pendingExternalAction?.id != action.id,
              !queuedActions.contains(where: { $0.id == action.id }) else { return }
        queuedActions.append(action)
        if queuedActions.count == 1 { presentNext() }
    }

    func takeAction(for id: UUID) -> PendingExternalAction? {
        guard id == promptID, let action = pendingExternalAction else { return nil }
        pendingExternalAction = nil
        // Give SwiftUI a dismissal before publishing the next alert.
        if !queuedActions.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.presentNext() }
        }
        return action
    }

    private func presentNext() {
        guard pendingExternalAction == nil, !queuedActions.isEmpty else { return }
        promptID = UUID()
        pendingExternalAction = queuedActions.removeFirst()
    }
}
