import SwiftUI

/// Resolve once at the root of each view hierarchy, including sheets and map bridges.
private enum AppStringsKey: EnvironmentKey {
    static var defaultValue: L10n.Resources { L10n.resources() }
}

extension EnvironmentValues {
    var appStrings: L10n.Resources {
        get { self[AppStringsKey.self] }
        set { self[AppStringsKey.self] = newValue }
    }
}
