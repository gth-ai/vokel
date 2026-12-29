import Foundation
import SwiftUI

/// Centralized localization helper backed by `App/Resources/Localization/Localizable.xcstrings`
/// across all 6 supported interface languages (en, fr, es, de, it, pt).
enum L10n {
    static func tr(_ key: String, _ args: CVarArg...) -> String {
        let format = NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: "")
        guard !args.isEmpty else { return format }
        return String(format: format, locale: Locale.current, arguments: args)
    }

    static func tr(_ key: String, in bundle: Bundle, _ args: CVarArg...) -> String {
        let format = NSLocalizedString(key, tableName: nil, bundle: bundle, value: key, comment: "")
        guard !args.isEmpty else { return format }
        return String(format: format, locale: Locale.current, arguments: args)
    }
}
