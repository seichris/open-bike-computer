import Foundation

/// The language route instructions are asked in. The app's screens follow
/// the iPhone's language, but turn-by-turn text stays English for now: the
/// Bicino draws it, spoken directions read it with English phrasing and an
/// English voice, and the walk notice is written only in English. The
/// rider's region is kept, so "en_AR" is asked as before the app was
/// localized, when `Locale.current` reported the app's only language.
nonisolated enum RouteInstructionLanguage {
    static var localeIdentifier: String { localeIdentifier(for: .current) }

    static func localeIdentifier(for locale: Locale) -> String {
        guard let region = locale.region?.identifier, !region.isEmpty else { return "en_US" }
        return "en_\(region)"
    }
}
