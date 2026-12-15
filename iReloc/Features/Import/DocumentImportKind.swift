import Foundation
import UniformTypeIdentifiers

/// File categories selectable via `iRelocDocumentPicker`.
enum DocumentImportKind: Sendable {
    case gpx
    case backupOrGPX

    var contentTypes: [UTType] {
        var types: [UTType] = []
        func appendUnique(_ type: UTType?) {
            guard let type, !types.contains(type) else { return }
            types.append(type)
        }
        switch self {
        case .gpx:
            appendUnique(.irelocGPX)
            appendUnique(UTType(filenameExtension: "gpx"))
            appendUnique(.xml)
            appendUnique(.data)
        case .backupOrGPX:
            appendUnique(.json)
            appendUnique(UTType(filenameExtension: "json"))
            appendUnique(.irelocGPX)
            appendUnique(UTType(filenameExtension: "gpx"))
            appendUnique(.xml)
            appendUnique(.data)
        }
        return types
    }
}

extension iRelocDocumentPicker {
    static func present(
        kind: DocumentImportKind,
        onPick: @escaping (URL) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        present(contentTypes: kind.contentTypes, onPick: onPick, onCancel: onCancel)
    }
}
