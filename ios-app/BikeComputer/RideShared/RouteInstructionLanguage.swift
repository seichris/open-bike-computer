import Foundation

/// The language route-service instructions are asked in. The app no longer
/// shows or speaks the service's text: each maneuver's kind, `street` and
/// `exit` become step data, written into the app's language (and English
/// for the Bicino) by `NavigationInstructionWriterV1`. English is still
/// asked because a maneuver without those fields has its street read from
/// the English sentence (`NavigationTurnReaderV1`). The rider's region is
/// kept, so "en_AR" is asked as before the app was localized.
nonisolated enum RouteInstructionLanguage {
    static var localeIdentifier: String { localeIdentifier(for: .current) }

    static func localeIdentifier(for locale: Locale) -> String {
        guard let region = locale.region?.identifier, !region.isEmpty else { return "en_US" }
        return "en_\(region)"
    }
}
