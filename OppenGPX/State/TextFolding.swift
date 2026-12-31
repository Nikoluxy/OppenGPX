import Foundation

/// Text normalisation for searching Turkish names.
public enum TextFolding {
    /// A case- and diacritic-insensitive key: "İstanbul", "istanbul" and "ISTANBUL" give the same key,
    /// and so do "Kırklareli" / "kirklareli", "Hakkâri" / "hakkari" and "Iğdır" / "igdir". The Turkish
    /// dotted and dotless i both fold to "i" (the default folding would leave "ı" alone).
    public static func fold(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "ı", with: "i")
            .replacingOccurrences(of: "İ", with: "i")
        return normalized.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
    }
}
