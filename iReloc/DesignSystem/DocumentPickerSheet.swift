import Foundation
import UIKit
import UniformTypeIdentifiers

/// Presents native UIKit `UIDocumentPickerViewController(asCopy: true)` directly from the active
/// key window's topmost view controller, avoiding SwiftUI `.fileImporter` multi-modifier conflicts,
/// sheet dismissal races, and external security-scoped file read failures.
@MainActor
final class iRelocDocumentPicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private static var activeSession: iRelocDocumentPicker?

    private let onPick: (URL) -> Void
    private let onCancel: (() -> Void)?

    private init(onPick: @escaping (URL) -> Void, onCancel: (() -> Void)?) {
        self.onPick = onPick
        self.onCancel = onCancel
        super.init()
    }

    static func present(
        contentTypes: [UTType],
        onPick: @escaping (URL) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        guard Self.activeSession == nil else {
            onCancel?()
            return
        }
        guard let presenter = topmostPresenter() else {
            onCancel?()
            return
        }

        // If a sheet (e.g. PlacesSheet) is mid-dismissal, wait for its transition to finish first.
        if let dismissing = presenter.presentedViewController, dismissing.isBeingDismissed {
            if let coordinator = dismissing.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in
                    Task { @MainActor in
                        Self.present(contentTypes: contentTypes, onPick: onPick, onCancel: onCancel)
                    }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    Self.present(contentTypes: contentTypes, onPick: onPick, onCancel: onCancel)
                }
            }
            return
        }

        let session = iRelocDocumentPicker(onPick: onPick, onCancel: onCancel)
        Self.activeSession = session

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.delegate = session
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.modalPresentationStyle = .formSheet
        picker.presentationController?.delegate = session

        presenter.present(picker, animated: true)
    }

    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let pickedURL = urls.first else {
            Task { @MainActor in
                Self.activeSession?.finishCancelled()
            }
            return
        }

        let accessed = pickedURL.startAccessingSecurityScopedResource()
        Task.detached(priority: .userInitiated) {
            let stagedURL = Self.stageTemporaryCopy(from: pickedURL)
            if accessed {
                pickedURL.stopAccessingSecurityScopedResource()
            }
            await MainActor.run {
                guard let session = Self.activeSession else { return }
                Self.activeSession = nil
                guard let stagedURL else {
                    session.onCancel?()
                    return
                }
                // Wait for UIKit's picker dismissal animation to complete so any SwiftUI alert presents cleanly.
                if let coordinator = controller.transitionCoordinator {
                    coordinator.animate(alongsideTransition: nil) { _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            session.onPick(stagedURL)
                        }
                    }
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) {
                        session.onPick(stagedURL)
                    }
                }
            }
        }
    }

    nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        Task { @MainActor in
            Self.activeSession?.finishCancelled()
        }
    }

    nonisolated func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        Task { @MainActor in
            Self.activeSession?.finishCancelled()
        }
    }

    private func finishCancelled() {
        let cancel = onCancel
        if Self.activeSession === self {
            Self.activeSession = nil
        }
        cancel?()
    }

    private static func topmostPresenter() -> UIViewController? {
        let keyWindow = UIApplication.shared.irelocActiveKeyWindow
        guard var top = keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    private nonisolated static func stageTemporaryCopy(from sourceURL: URL) -> URL? {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("iRelocImport", isDirectory: true)
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let originalName = sourceURL.lastPathComponent.isEmpty ? "imported_file" : sourceURL.lastPathComponent
            let destURL = stagingDir.appendingPathComponent("\(UUID().uuidString)_\(originalName)")
            if fm.fileExists(atPath: destURL.path) {
                try? fm.removeItem(at: destURL)
            }
            do {
                try fm.copyItem(at: sourceURL, to: destURL)
                return destURL
            } catch {
                // Coordinated read fallback for FileProvider / iCloud items.
                var coordError: NSError?
                var copied: URL?
                let coordinator = NSFileCoordinator()
                coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordError) { readableURL in
                    do {
                        try fm.copyItem(at: readableURL, to: destURL)
                        copied = destURL
                    } catch {
                        if let data = try? Data(contentsOf: readableURL) {
                            do {
                                try data.write(to: destURL, options: .atomic)
                                copied = destURL
                            } catch {
                                copied = nil
                            }
                        }
                    }
                }
                return copied
            }
        } catch {
            return nil
        }
    }
}
