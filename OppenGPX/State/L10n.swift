import Foundation

/// Looks up String Catalog strings for an explicit locale, so text built from data (kilometre
/// values, route counts) follows the same language as SwiftUI's `Text("key")`, which uses the
/// environment locale. Placeholders in catalog values are `{0}`, `{1}` ... (see `UIMessageArgument`).
public struct L10n: Sendable {
    public let locale: Locale
    private let bundle: Bundle

    public init(locale: Locale = .current, bundle: Bundle = .main) {
        self.locale = locale
        self.bundle = L10n.localizedBundle(for: locale, in: bundle)
    }

    /// The localized string for `key` (the key itself when it is missing).
    public func string(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: key, table: nil)
    }

    public func string(_ key: String, arguments: [UIMessageArgument]) -> String {
        Self.substitute(string(key), arguments: arguments, locale: locale)
    }

    public func string(_ message: UIMessage) -> String {
        string(message.key, arguments: message.arguments)
    }

    /// Replaces `{n}` with the n-th argument formatted for `locale`.
    public static func substitute(_ template: String, arguments: [UIMessageArgument], locale: Locale) -> String {
        var result = template
        for (index, argument) in arguments.enumerated() {
            let text: String
            switch argument {
            case let .count(value): text = value.formatted(.number.locale(locale))
            case let .kilometers(value): text = value.formatted(.number.precision(.fractionLength(1)).locale(locale))
            case let .ratio(value): text = value.formatted(.number.precision(.fractionLength(2)).locale(locale))
            case let .speed(value): text = PaceFormatting.kilometersPerHour(value, locale: locale)
            case let .percent(value): text = value.formatted(.percent.precision(.fractionLength(0)).locale(locale))
            case let .text(value): text = value
            }
            result = result.replacingOccurrences(of: "{\(index)}", with: text)
        }
        return result
    }

    private static func localizedBundle(for locale: Locale, in bundle: Bundle) -> Bundle {
        let code = locale.language.languageCode?.identifier ?? "en"
        if let path = bundle.path(forResource: code, ofType: "lproj"), let localized = Bundle(path: path) {
            return localized
        }
        return bundle
    }
}

/// Formatting of the size slider value.
public enum SizeFormatting {
    /// "5,0 km" in Turkish, "5.0 km" in English: one decimal, locale-aware separator.
    public static func kilometers(_ value: Double, locale: Locale) -> String {
        "\(value.formatted(.number.precision(.fractionLength(1)).locale(locale))) km"
    }
}
