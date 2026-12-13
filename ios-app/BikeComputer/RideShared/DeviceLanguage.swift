import Foundation

// The Bicino's own language and letters (CAP2 record 7, map setting 42) and
// the two-part turn instruction on 2A6E (docs/ble-protocol.md, "Device
// language" and "Navigation instruction"). Shared by the iPhone and the Watch.

// MARK: - Languages

nonisolated extension RideBLEDeviceLanguageV1 {
    /// The device language for an app localization ("de", "zh-Hans",
    /// "zh-Hant", "zh-TW"); nil for one the device protocol does not know.
    init?(localization: String) {
        guard let value = NavigationInstructionLanguageV1(localization: localization),
              let match = Self.allCases.first(where: { $0.code == value.rawValue }) else { return nil }
        self = match
    }

    /// The language the app shows itself in, which the Bicino follows unless
    /// the rider chooses another. English when the app runs in a language the
    /// device protocol does not know.
    static func app(preferredLocalizations: [String] = Bundle.main.preferredLocalizations) -> Self {
        preferredLocalizations.lazy.compactMap(Self.init(localization:)).first ?? .en
    }
}

nonisolated extension RideBLEDeviceLetterSetV1 {
    func contains(_ scalar: Unicode.Scalar) -> Bool {
        codePointRanges.contains { $0.contains(scalar.value) }
    }
}

/// CAP2 record 7: the languages the device's image holds, the one it draws in
/// now, and the letters its fonts hold.
nonisolated struct DeviceLanguageRecordV1: Equatable, Sendable {
    /// Bit `1 << rawValue` per language; English is always there.
    let availableLanguages: UInt16
    /// Nil when the device reports a language this app does not know.
    let activeLanguage: RideBLEDeviceLanguageV1?
    let letterSet: RideBLEDeviceLetterSetV1

    init(availableLanguages: UInt16, activeLanguage: RideBLEDeviceLanguageV1?, letterSet: RideBLEDeviceLetterSetV1) {
        self.availableLanguages = availableLanguages
        self.activeLanguage = activeLanguage
        self.letterSet = letterSet
    }

    /// Nil for a malformed record. A letter set newer than this app is read as
    /// the largest one it knows: each set holds every letter of the sets
    /// before it.
    init?(payload: Data) {
        let bytes = [UInt8](payload)
        guard bytes.count == Int(RideBLEGeneratedProtocolV1.deviceLanguagePayloadBytes),
              bytes[0] == RideBLEGeneratedProtocolV1.deviceLanguageVersion else { return nil }
        let available = UInt16(bytes[1]) | UInt16(bytes[2]) << 8
        let active = bytes[3]
        guard available & 1 != 0, active < 16, available & (1 << UInt16(active)) != 0 else { return nil }
        self.availableLanguages = available
        self.activeLanguage = RideBLEDeviceLanguageV1(rawValue: active)
        self.letterSet = RideBLEDeviceLetterSetV1(rawValue: bytes[4])
            ?? RideBLEDeviceLetterSetV1.allCases.last!
    }

    func holds(_ language: RideBLEDeviceLanguageV1) -> Bool {
        availableLanguages & (1 << UInt16(language.rawValue)) != 0
    }

    /// The language the device draws after map setting 42 asks for `language`.
    func applying(_ language: RideBLEDeviceLanguageV1) -> Self {
        Self(availableLanguages: availableLanguages,
             activeLanguage: holds(language) ? language : .en,
             letterSet: letterSet)
    }
}

/// This app sends turn instructions as two parts in the device's language
/// and has no one-part path: a Bicino whose capabilities lack the device
/// language (extended bit 14) is asked to update its firmware before it shows
/// directions.
nonisolated enum DeviceLanguageNavigationGateV1 {
    static func requiresFirmwareUpdate(hasReceivedCapabilities: Bool, supportsDeviceLanguage: Bool) -> Bool {
        hasReceivedCapabilities && !supportsDeviceLanguage
    }

    /// Authentication can complete before CAP2. Hold the first turn until
    /// this connection positively confirms the two-field format.
    static func allowsTurns(hasReceivedCapabilities: Bool, supportsDeviceLanguage: Bool) -> Bool {
        hasReceivedCapabilities && supportsDeviceLanguage
    }
}

/// Only the connected device that triggered a navigation warning may use
/// its shortcut. Keep the firmware screen scoped to that device even if
/// the phone reconnects to another Bicino while the warning is open.
nonisolated struct NavigationFirmwarePrompt: Equatable, Sendable {
    let deviceID: String

    init?(deviceID: String?, navigating: Bool, ready: Bool,
          receivedCapabilities: Bool, supportsDeviceLanguage: Bool) {
        guard let deviceID, !deviceID.isEmpty, navigating, ready,
              DeviceLanguageNavigationGateV1.requiresFirmwareUpdate(
                hasReceivedCapabilities: receivedCapabilities,
                supportsDeviceLanguage: supportsDeviceLanguage
              ) else { return nil }
        self.deviceID = deviceID
    }

    func isConnected(to connectedDeviceID: String?, ready: Bool) -> Bool {
        ready && deviceID == connectedDeviceID
    }
}

/// Each paired device has its own choice. Do not migrate one rider's
/// preference to a second bike or restore it after the bike was forgotten.
nonisolated struct DeviceLanguagePreferences {
    var defaults = UserDefaults.standard

    subscript(deviceID: String) -> RideBLEDeviceLanguageV1? {
        get {
            guard let code = defaults.string(forKey: "bicino.language.\(deviceID)") else { return nil }
            return RideBLEDeviceLanguageV1(localization: code)
        }
        nonmutating set {
            defaults.set(newValue?.code, forKey: "bicino.language.\(deviceID)")
        }
    }
}

// MARK: - Letters

/// Cyrillic in the letters English texts use for it ("Тверская улица" as
/// "Tverskaya ulitsa"). The system's transliteration is the scholarly one
/// ("Tverskaâ ulica", "Puškinʺ"), which reads wrongly once its marks are gone.
/// One table serves every language: a letter Russian does not have gets its
/// usual value, a letter the table does not hold is left for the system, and
/// a Ukrainian "и" or "г" comes out as the Russian letter does.
nonisolated enum CyrillicSpelling {
    private static let letters: [Unicode.Scalar: String] = [
        "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "yo", "ж": "zh", "з": "z",
        "и": "i", "й": "y", "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r",
        "с": "s", "т": "t", "у": "u", "ф": "f", "х": "kh", "ц": "ts", "ч": "ch", "ш": "sh",
        "щ": "shch", "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
        // Ukrainian and Belarusian
        "є": "ye", "і": "i", "ї": "yi", "ґ": "g", "ў": "u",
        // Serbian and Macedonian
        "ђ": "dj", "ј": "j", "љ": "lj", "њ": "nj", "ћ": "c", "џ": "dz", "ѓ": "gj", "ќ": "kj", "ѕ": "dz",
    ]
    private static let vowels: Set<Unicode.Scalar> = [
        "а", "е", "ё", "и", "о", "у", "ы", "э", "ю", "я", "є", "і", "ї",
    ]

    static func spelled(_ text: String) -> String {
        // Composed first: "й" and "ё" may arrive as a letter and a mark.
        let scalars = Array(text.precomposedStringWithCanonicalMapping.unicodeScalars)
        guard scalars.contains(where: { letters[lowercase($0)] != nil }) else { return text }

        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            let letter = lowercase(scalar)
            guard var latin = letters[letter] else {
                result.append(scalar)
                index += 1
                continue
            }
            let previous = index > 0 ? lowercase(scalars[index - 1]) : nil
            let next = index + 1 < scalars.count ? lowercase(scalars[index + 1]) : nil
            var taken = 1
            switch letter {
            case "ъ":
                // Bulgarian writes a vowel with it ("Търново"). In Russian it
                // stands before a vowel or, in old spelling, ends the word.
                if let next, letters[next] != nil, !vowels.contains(next) { latin = "a" }
            case "ь":
                if next == "о" { latin = "y" }
            case "е":
                if previous == "ъ" || previous == "ь" { latin = "ye" }
            case "и", "ы":
                // "Невский", "Красный": the ending is written with one "y".
                let afterNext = index + 2 < scalars.count ? scalars[index + 2] : nil
                if next == "й", !(afterNext?.properties.isAlphabetic ?? false) {
                    latin = "y"
                    taken = 2
                }
            default:
                break
            }
            if scalar.properties.isUppercase, let first = latin.first {
                let after = index + taken < scalars.count ? scalars[index + taken] : nil
                let before = index > 0 ? scalars[index - 1] : nil
                // "ШОССЕ" is "SHOSSE" and "Шоссе" is "Shosse": the next letter
                // decides, and the one before when the word ends here.
                let allCapitals: Bool
                if let after, after.properties.isAlphabetic {
                    allCapitals = after.properties.isUppercase
                } else {
                    allCapitals = before?.properties.isUppercase ?? false
                }
                latin = latin.count == 1 || allCapitals
                    ? latin.uppercased()
                    : first.uppercased() + latin.dropFirst()
            }
            result.append(contentsOf: latin.unicodeScalars)
            index += taken
        }
        return String(result)
    }

    private static func lowercase(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let mapped = scalar.properties.lowercaseMapping.unicodeScalars
        return mapped.count == 1 ? mapped[mapped.startIndex] : scalar
    }
}

/// Text the Bicino can draw. Letters its fonts hold (`RideBLEDeviceLetterSetV1`)
/// stay as written; every other character is spelled in ASCII first
/// ("Тверская улица" as "Tverskaya ulitsa", "北京" as "bei jing") and left out
/// when it has no spelling. With the ASCII set, "Straße" is "Strasse"; with the
/// European sets it is drawn as written. The phone's own screens keep the
/// text as it is.
nonisolated enum DeviceText {
    private static let spelling = StringTransform("Any-Latin; Latin-ASCII")

    static func drawable(_ text: String) -> String {
        drawable(text, letterSet: .ascii)
    }

    static func drawable(_ text: String, letterSet: RideBLEDeviceLetterSetV1) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.utf8.allSatisfy({ $0 < 0x80 }) else { return trimmed }
        let composed = trimmed.precomposedStringWithCanonicalMapping
        let cyrillic = CyrillicSpelling.spelled(composed)
        var drawn = String.UnicodeScalarView()
        if letterSet == .ascii {
            let spelled = cyrillic.applyingTransform(spelling, reverse: false) ?? cyrillic
            for scalar in spelled.unicodeScalars where letterSet.contains(scalar) {
                drawn.append(scalar)
            }
        } else {
            // Spell only what the fonts lack, a run at a time, so a name keeps
            // its own letters and a run of ideographs keeps its spacing.
            var run = String.UnicodeScalarView()
            func flush() {
                guard !run.isEmpty else { return }
                let spelled = String(run).applyingTransform(spelling, reverse: false) ?? String(run)
                for scalar in spelled.unicodeScalars where letterSet.contains(scalar) {
                    drawn.append(scalar)
                }
                run.removeAll()
            }
            for character in cyrillic {
                if character.unicodeScalars.allSatisfy(letterSet.contains) {
                    flush()
                    drawn.append(contentsOf: character.unicodeScalars)
                } else {
                    run.append(contentsOf: character.unicodeScalars)
                }
            }
            flush()
        }
        // A character that was left out, or spelled with a space of its own,
        // must not leave two spaces behind.
        return String(drawn).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }
}

// MARK: - Turn instructions

/// A turn instruction as the device draws it: the action, and the street the
/// turn leads onto. The Navigation screen draws the street on its own line
/// below the action; Map + Navigation shows the street, or the whole action
/// when the turn names none. Both are written in the device's language.
nonisolated struct DeviceInstructionPartsV1: Equatable, Sendable {
    let action: String
    let street: String

    init(action: String, street: String = "") {
        self.action = action
        self.street = street
    }

    /// Reads the street out of an English sentence, as the device did before
    /// the two parts: "Turn left onto Main Street" is "Turn left" and "Main
    /// Street". A sentence without " onto ", or with nothing after it, is an
    /// action alone. Apple Maps steps and route-service turns without a
    /// `street` field are such sentences.
    init(englishSentence sentence: String) {
        guard let onto = sentence.range(of: " onto ") else {
            self.init(action: sentence)
            return
        }
        let street = String(sentence[onto.upperBound...])
        var named = street.trimmingCharacters(in: .whitespaces)
        if named.hasSuffix(".") { named.removeLast() }
        guard !named.trimmingCharacters(in: .whitespaces).isEmpty else {
            self.init(action: sentence)
            return
        }
        self.init(action: String(sentence[..<onto.lowerBound]), street: street)
    }

    /// The parts of a packet's instruction text: split at the separator when
    /// it has one, otherwise read as an English sentence.
    init(packetText text: String) {
        let separator = Character(Unicode.Scalar(RideBLEGeneratedProtocolV1.instructionPartSeparator))
        if let index = text.firstIndex(of: separator) {
            self.init(action: String(text[..<index]),
                      street: String(text[text.index(after: index)...]))
        } else {
            self.init(englishSentence: text)
        }
    }

    /// The instruction text of a packet, separator included when there is a
    /// street.
    var packetText: String {
        guard !street.isEmpty else { return action }
        let separator = Character(Unicode.Scalar(RideBLEGeneratedProtocolV1.instructionPartSeparator))
        return action + String(separator) + street
    }
}

/// The maneuver packet on 2A6E: "IconID|Distance|Action", then the separator
/// byte 0x1F and the street when the turn names one. Each part is spelled to
/// the device's letters and holds at most 120 bytes of UTF-8, cut between
/// characters. The whole packet fits the negotiated write length.
nonisolated enum DeviceInstructionPacketV1 {
    static let maximumPartBytes = RideBLEGeneratedProtocolV1.maximumInstructionPartBytes
    /// Two 120-byte fields, a separator and up to 15 bytes of prefix.
    static let maximumPacketBytes = 256
    static let emptyAction = "Continue"

    /// `packet` is "IconID|Distance|Instruction"; the instruction may hold the
    /// separator already, else it is read as an English sentence.
    static func data(
        packet: String,
        letterSet: RideBLEDeviceLetterSetV1,
        maximumBytes: Int,
        turn: NavigationTurnV1? = nil,
        language: RideBLEDeviceLanguageV1 = .en
    ) -> Data? {
        let fields = packet.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count == 3 else { return nil }
        let prefix = "\(fields[0])|\(fields[1])|"
        let locale = NavigationInstructionLanguageV1(rawValue: language.code) ?? .english
        let budget = min(maximumPartBytes, min(maximumBytes, maximumPacketBytes) - prefix.utf8.count)
        guard budget > 0 else { return nil }
        let parts: DeviceInstructionPartsV1
        if let original = turn?.verbatim {
            // A saved provider sentence can contain arbitrary names, glyphs
            // and control bytes. Treat it as a single open-ended field.
            parts = drawable(.init(action: original), letterSet: letterSet)
        } else if var turn {
            // Only names are open-ended. The template glyphs are built into
            // the firmware, including Chinese, and must never be romanized.
            func name(_ text: String?) -> String? {
                NavigationTurnV1.name(DeviceText.drawable(singleLine(text ?? ""), letterSet: letterSet))
            }
            let street = name(turn.street) ?? ""
            turn.street = nil
            turn.place = name(turn.place)
            turn.toward = name(turn.toward)
            let action = NavigationInstructionWriterV1.fitted(turn, maximumBytes: budget) {
                NavigationInstructionWriterV1.sentence(for: $0, in: locale)
            }
            parts = .init(action: action, street: street)
        } else if fields[2] == NavigationInstructionWriterV1.offRoute(in: .english) {
            parts = .init(action: NavigationInstructionWriterV1.offRoute(in: locale))
        } else {
            parts = drawable(.init(packetText: String(fields[2])), letterSet: letterSet)
        }
        return data(prefix: prefix, parts: parts, maximumBytes: maximumBytes)
    }

    static func data(
        iconID: Int,
        distance: Int,
        parts: DeviceInstructionPartsV1,
        letterSet: RideBLEDeviceLetterSetV1,
        maximumBytes: Int
    ) -> Data? {
        let transportDistance = min(max(distance, 0), Int(UInt16.max))
        return data(prefix: "\(iconID)|\(transportDistance)|", parts: drawable(parts, letterSet: letterSet),
                    maximumBytes: maximumBytes)
    }

    /// The parts as the device receives them, before the byte budget.
    static func drawable(
        _ parts: DeviceInstructionPartsV1,
        letterSet: RideBLEDeviceLetterSetV1
    ) -> DeviceInstructionPartsV1 {
        var action = DeviceText.drawable(singleLine(parts.action), letterSet: letterSet)
        var street = DeviceText.drawable(singleLine(parts.street), letterSet: letterSet)
        if action.isEmpty {
            // A street alone is drawn whole, as the action.
            action = street
            street = ""
        }
        if action.isEmpty { action = emptyAction }
        return DeviceInstructionPartsV1(action: action, street: street)
    }

    private static func data(
        prefix: String,
        parts: DeviceInstructionPartsV1,
        maximumBytes: Int
    ) -> Data? {
        let available = min(maximumBytes, maximumPacketBytes) - prefix.utf8.count
        guard available > 0 else { return nil }
        // Keep the maneuver and its exit before spending bytes on the name.
        let action = cut(parts.action, toBytes: min(available, maximumPartBytes))
        let remaining = available - action.utf8.count - 1
        let street = remaining > 0 ? cut(parts.street, toBytes: min(remaining, maximumPartBytes)) : ""
        guard !action.isEmpty else { return nil }
        return Data((prefix + DeviceInstructionPartsV1(action: action, street: street).packetText).utf8)
    }

    /// The longest prefix of whole characters within `limit` bytes, without
    /// spaces at either end.
    static func cut(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var result = ""
        var bytes = 0
        for character in text {
            let size = character.utf8.count
            guard bytes + size <= limit else { break }
            result.append(character)
            bytes += size
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Control characters, the separator among them, become spaces: each part
    /// is one line of text.
    private static func singleLine(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            result.append(CharacterSet.controlCharacters.contains(scalar) ? " " : scalar)
        }
        return String(result)
    }
}
