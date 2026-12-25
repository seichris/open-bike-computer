import Foundation

/// The rider's own short-lived Strava token, for one upload from the phone.
/// Bicino's server hands one out with every send grant; the app never stores it.
nonisolated struct StravaRideUploadToken: Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible {
    let accessToken: String
    /// When the server says the token expires, by the server's clock. Only
    /// for the record: the phone's clock may be hours off, so a token is
    /// never refused by it.
    let expiresAt: Date?

    /// Checks a token before it is used. The token goes into a request
    /// header, so anything but a plain token is refused.
    static func validated(accessToken: String, expiresAt: Date?) -> StravaRideUploadToken? {
        guard accessToken.range(of: #"^[A-Za-z0-9._~+/=-]{16,512}\z"#, options: .regularExpression) != nil else {
            return nil
        }
        return StravaRideUploadToken(accessToken: accessToken, expiresAt: expiresAt)
    }

    /// Never prints the token itself.
    var description: String { "StravaRideUploadToken(expiresAt: \(expiresAt.map { "\($0)" } ?? "unknown"))" }
    var debugDescription: String { description }
}

/// What one answer from Strava's uploads endpoint means, as Bicino's own code
/// and at most Strava's numbers. Nothing of Strava's wording is kept.
nonisolated struct StravaUploadAnswer: Equatable, Sendable {
    var outcome: StravaRideSendOutcome
    /// The created activity (on Strava), or the one a duplicate answer names.
    var activityID: String?
    /// The upload this answer is about, from a 2xx answer.
    var uploadID: String?
}

/// Strava's upload endpoint: the request Bicino sends and what the answer to
/// it means. See https://developers.strava.com/docs/uploads/.
nonisolated enum StravaRideUploadAPI {
    static let host = "www.strava.com"
    static let uploadsURL = URL(string: "https://www.strava.com/api/v3/uploads")!
    /// A gzip file above this is not sent. Strava accepts up to 25 MB.
    static let maximumFileBytes = 20 * 1_024 * 1_024

    static func uploadRequest(accessToken: String, boundary: String) -> URLRequest {
        var request = URLRequest(url: uploadsURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(
            "multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type"
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpShouldHandleCookies = false
        return request
    }

    /// The multipart body. The ride goes under the `external_id` the server
    /// named for it, so every phone sends one ride under one name. No name or
    /// description is sent, so Strava titles the activity as it does for any
    /// device, and `trainer` and `commute` are left out because a zero there
    /// overrides Strava's own detection.
    static func uploadBody(
        compressedFile: Data,
        externalID: String,
        format: StravaRideFileFormat,
        boundary: String
    ) -> Data {
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        field("data_type", format.compressedDataType)
        field("external_id", externalID)
        field("sport_type", "Ride")
        let fileName = "\(externalID).\(format.compressedDataType)"
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data(
            "Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".utf8
        ))
        body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(compressedFile)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// Which of Strava's windows a 429 names: the one whose usage reached its
    /// limit in the answer's own headers (`X-RateLimit-Usage` and
    /// `X-RateLimit-Limit`, the quarter hour first, then the day). Without
    /// usable headers, none: the server then decides the wait.
    static func limitWindow(usage: String?, limit: String?) -> StravaLimitWindow? {
        func pair(_ header: String?) -> (Int, Int)? {
            guard let header, header.utf8.count <= 64 else { return nil }
            let parts = header.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2,
                  parts.allSatisfy({ (1...12).contains($0.count) && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                  let first = Int(parts[0]), let second = Int(parts[1]) else { return nil }
            return (first, second)
        }
        guard let used = pair(usage), let allowed = pair(limit) else { return nil }
        if allowed.1 > 0, used.1 >= allowed.1 { return .day }
        if allowed.0 > 0, used.0 >= allowed.0 { return .quarterHour }
        return nil
    }

    // MARK: What Strava's answers mean

    /// Strava's answers are flat. Anything nested deeper is no answer.
    static let maximumAnswerDepth = 32
    static let maximumAnswerBytes = 64 * 1_024
    /// Wording Strava uses for a file it cannot read. None is known yet, so an
    /// unknown wording is unclear: it could be a duplicate or a deletion in
    /// new words. Shared with the server through the outcome fixture.
    static let knownFileProblems: [String] = []
    private static let deletedWording = Array("the created activity has been deleted.".unicodeScalars)
    private static let duplicateWording = Array("duplicate of".unicodeScalars)
    private static let refusedPostStatuses: Set<Int> = [400, 409, 413, 415, 422]
    /// A whole number only: 21 digits or more is no Strava ID, and
    /// "inactivity 5" names no activity.
    private static let activityNumber = try! NSRegularExpression(
        pattern: #"(?:/activities/|(?<![a-z])activity\s+)([1-9][0-9]{0,19})(?![0-9])"#
    )

    /// Bicino's meaning of Strava's answer to an upload post. The same table
    /// is built on the map server for upload status reads
    /// (`map_platform/strava_outcomes.py`); the shared answers in
    /// `protocol/fixtures/strava-upload-outcomes-v1.json` keep the two alike.
    /// The first row that fits decides.
    static func classifyPost(httpStatus: Int, body: Data) -> StravaUploadAnswer {
        let document = answerDocument(body)
        let error = text(document["error"])
        let statusText = text(document["status"])
        let envelope = envelopeText(document["errors"])
        let successful = (200..<300).contains(httpStatus)
        // A refused answer may describe its problem in `status` instead.
        let problem = !error.isEmpty ? error : (successful ? [] : statusText)

        if contains(deletedWording, in: error) || contains(deletedWording, in: statusText) {
            return StravaUploadAnswer(outcome: .deletedOnStrava)
        }
        for candidate in [error, statusText, envelope] {
            guard let start = firstIndex(of: duplicateWording, in: candidate) else { continue }
            var tail = String.UnicodeScalarView()
            tail.append(contentsOf: candidate[(start + duplicateWording.count)...])
            return StravaUploadAnswer(outcome: .duplicate, activityID: activityNumber(in: String(tail)))
        }
        let uploadID = successful ? identifier(text: document["id_str"], number: document["id"]) : nil
        if successful {
            if let activityID = identifier(text: nil, number: document["activity_id"]) {
                return StravaUploadAnswer(outcome: .onStrava, activityID: activityID, uploadID: uploadID)
            }
            if let uploadID, error.isEmpty {
                return StravaUploadAnswer(outcome: .beingConfirmed, uploadID: uploadID)
            }
        }
        if !problem.isEmpty {
            let known = knownFileProblems.contains { contains(Array($0.unicodeScalars), in: problem) }
            return StravaUploadAnswer(outcome: known ? .fileUnreadable : .unclear, uploadID: uploadID)
        }
        if refusedPostStatuses.contains(httpStatus) { return StravaUploadAnswer(outcome: .fileNotAccepted) }
        if httpStatus == 401 || httpStatus == 403 { return StravaUploadAnswer(outcome: .tokenRefused) }
        if httpStatus == 429 { return StravaUploadAnswer(outcome: .rateLimited) }
        // A 404, a 5xx, a 2xx without an upload ID: unclear.
        return StravaUploadAnswer(outcome: .unclear)
    }

    /// The upload a 2xx answer names, whatever it means otherwise. The
    /// shared table leaves it out of a duplicate, but the server's duplicate
    /// rule follows the send's upload, so the report carries it.
    static func uploadID(httpStatus: Int, body: Data) -> String? {
        guard (200..<300).contains(httpStatus) else { return nil }
        let document = answerDocument(body)
        return identifier(text: document["id_str"], number: document["id"])
    }

    /// The answer as a JSON object, or an empty one when it is no answer: not
    /// UTF-8 JSON, over 64 KiB, nested too deep, or not an object.
    static func answerDocument(_ body: Data) -> [String: StravaAnswerJSON] {
        guard body.count <= maximumAnswerBytes,
              String(data: body, encoding: .utf8) != nil else { return [:] }
        let bytes = [UInt8](body)
        guard nestingDepth(bytes) <= maximumAnswerDepth,
              case .object(let object)? = StravaAnswerJSON.parse(bytes) else { return [:] }
        return object
    }

    /// How deeply arrays and objects nest, outside strings. Counted over UTF-8
    /// bytes before parsing, so every parser gives the same result: a quote or
    /// bracket is a single byte that no multi-byte character contains, while
    /// counting `Character`s would join a quote and a combining mark after it.
    static func nestingDepth(_ bytes: [UInt8]) -> Int {
        var depth = 0
        var deepest = 0
        var inString = false
        var escaped = false
        for byte in bytes {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else if byte == UInt8(ascii: "\"") {
                inString = true
            } else if byte == UInt8(ascii: "[") || byte == UInt8(ascii: "{") {
                depth += 1
                deepest = max(deepest, depth)
            } else if byte == UInt8(ascii: "]") || byte == UInt8(ascii: "}") {
                depth -= 1
            }
        }
        return deepest
    }

    /// The codes and fields of Strava's error envelope (`errors`), as text.
    private static func envelopeText(_ value: StravaAnswerJSON?) -> [Unicode.Scalar] {
        guard case .array(let items)? = value else { return [] }
        var parts: [[Unicode.Scalar]] = []
        for item in items.prefix(16) {
            guard case .object(let object) = item else { continue }
            parts.append(text(object["code"]))
            parts.append(text(object["field"]))
        }
        return Array(parts.map { String(String.UnicodeScalarView($0)) }.joined(separator: " ").unicodeScalars)
    }

    /// Strava's text with JSON and HTML escapes undone, in lower case, as
    /// Unicode scalars (the server compares code points).
    private static func text(_ value: StravaAnswerJSON?) -> [Unicode.Scalar] {
        guard case .string(var text)? = value else { return [] }
        // Escapes can be nested (HTML inside a JSON-escaped string, or the
        // other way round). Undo both until the text stops changing.
        for _ in 0..<4 {
            let undone = StravaAnswerText.htmlUnescaped(StravaAnswerText.jsonUnescaped(text))
            if undone.unicodeScalars.elementsEqual(text.unicodeScalars) { break }
            text = undone
        }
        return Array(text.lowercased().unicodeScalars)
    }

    private static func identifier(text: StravaAnswerJSON?, number: StravaAnswerJSON?) -> String? {
        if case .string(let value)? = text, StravaRideServerAPI.isStravaID(value) { return value }
        // A whole JSON number from 1 to 10^20 - 1, kept as its digits.
        if case .integer(let digits)? = number, StravaRideServerAPI.isStravaID(digits) { return digits }
        return nil
    }

    private static func activityNumber(in tail: String) -> String? {
        let range = NSRange(tail.startIndex..., in: tail)
        guard let match = activityNumber.firstMatch(in: tail, range: range),
              let number = Range(match.range(at: 1), in: tail) else { return nil }
        return String(tail[number])
    }

    private static func contains(_ needle: [Unicode.Scalar], in haystack: [Unicode.Scalar]) -> Bool {
        firstIndex(of: needle, in: haystack) != nil
    }

    private static func firstIndex(of needle: [Unicode.Scalar], in haystack: [Unicode.Scalar]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        for start in 0...(haystack.count - needle.count)
        where haystack[start] == needle[0] && haystack[start..<(start + needle.count)].elementsEqual(needle) {
            return start
        }
        return nil
    }
}

/// A JSON value as Strava's answers need it: whole numbers keep their digits,
/// because Strava's IDs exceed 53 bits. Read like Python's `json.loads`, which
/// the map server uses: the last of two equal keys wins, and `NaN` and
/// `Infinity` are numbers.
nonisolated indirect enum StravaAnswerJSON: Equatable, Sendable {
    case object([String: StravaAnswerJSON])
    case array([StravaAnswerJSON])
    case string(String)
    /// A whole number, as its canonical digits (with a leading `-` if negative).
    case integer(String)
    /// Any other number.
    case number
    case bool(Bool)
    case null

    /// The value, or nil when the bytes are not one JSON value. The caller
    /// limits nesting first.
    static func parse(_ bytes: [UInt8]) -> StravaAnswerJSON? {
        var parser = Parser(bytes: bytes)
        parser.skipWhitespace()
        guard let value = parser.value(depth: 0) else { return nil }
        parser.skipWhitespace()
        return parser.index == bytes.count ? value : nil
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        func peek(_ literal: String) -> Bool {
            let expected = Array(literal.utf8)
            return index + expected.count <= bytes.count
                && Array(bytes[index..<(index + expected.count)]) == expected
        }

        mutating func value(depth: Int) -> StravaAnswerJSON? {
            guard index < bytes.count, depth <= 64 else { return nil }
            switch bytes[index] {
            case UInt8(ascii: "{"): return object(depth: depth)
            case UInt8(ascii: "["): return array(depth: depth)
            case UInt8(ascii: "\""): return string().map(StravaAnswerJSON.string)
            case UInt8(ascii: "t") where peek("true"): index += 4; return .bool(true)
            case UInt8(ascii: "f") where peek("false"): index += 5; return .bool(false)
            case UInt8(ascii: "n") where peek("null"): index += 4; return .null
            case UInt8(ascii: "N") where peek("NaN"): index += 3; return .number
            case UInt8(ascii: "I") where peek("Infinity"): index += 8; return .number
            case UInt8(ascii: "-") where peek("-Infinity"): index += 9; return .number
            default: return number()
            }
        }

        mutating func object(depth: Int) -> StravaAnswerJSON? {
            index += 1
            var members: [String: StravaAnswerJSON] = [:]
            skipWhitespace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
                index += 1
                return .object(members)
            }
            while true {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\""), let key = string() else { return nil }
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { return nil }
                index += 1
                skipWhitespace()
                guard let member = value(depth: depth + 1) else { return nil }
                members[key] = member
                skipWhitespace()
                guard index < bytes.count else { return nil }
                if bytes[index] == UInt8(ascii: ",") {
                    index += 1
                } else if bytes[index] == UInt8(ascii: "}") {
                    index += 1
                    return .object(members)
                } else {
                    return nil
                }
            }
        }

        mutating func array(depth: Int) -> StravaAnswerJSON? {
            index += 1
            var items: [StravaAnswerJSON] = []
            skipWhitespace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
                index += 1
                return .array(items)
            }
            while true {
                skipWhitespace()
                guard let item = value(depth: depth + 1) else { return nil }
                items.append(item)
                skipWhitespace()
                guard index < bytes.count else { return nil }
                if bytes[index] == UInt8(ascii: ",") {
                    index += 1
                } else if bytes[index] == UInt8(ascii: "]") {
                    index += 1
                    return .array(items)
                } else {
                    return nil
                }
            }
        }

        mutating func string() -> String? {
            index += 1
            var output: [UInt8] = []
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\"") {
                    index += 1
                    return String(decoding: output, as: UTF8.self)
                }
                // Control characters must be escaped.
                guard byte >= 0x20 else { return nil }
                guard byte == UInt8(ascii: "\\") else {
                    output.append(byte)
                    index += 1
                    continue
                }
                guard index + 1 < bytes.count else { return nil }
                let escape = bytes[index + 1]
                index += 2
                switch escape {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): output.append(escape)
                case UInt8(ascii: "b"): output.append(0x08)
                case UInt8(ascii: "f"): output.append(0x0C)
                case UInt8(ascii: "n"): output.append(0x0A)
                case UInt8(ascii: "r"): output.append(0x0D)
                case UInt8(ascii: "t"): output.append(0x09)
                case UInt8(ascii: "u"):
                    guard var code = hex4() else { return nil }
                    if (0xD800...0xDBFF).contains(code), peek("\\u") {
                        let saved = index
                        index += 2
                        if let low = hex4(), (0xDC00...0xDFFF).contains(low) {
                            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        } else {
                            index = saved
                        }
                    }
                    // A lone surrogate cannot be held by a Swift string.
                    let scalar = Unicode.Scalar(code) ?? "\u{FFFD}"
                    output.append(contentsOf: Array(String(Character(scalar)).utf8))
                default:
                    return nil
                }
            }
            return nil
        }

        mutating func hex4() -> UInt32? {
            guard index + 4 <= bytes.count,
                  let text = String(bytes: bytes[index..<(index + 4)], encoding: .ascii),
                  text.allSatisfy(\.isHexDigit),
                  let value = UInt32(text, radix: 16) else { return nil }
            index += 4
            return value
        }

        mutating func number() -> StravaAnswerJSON? {
            let start = index
            if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard index < bytes.count, isDigit(bytes[index]) else { return nil }
            if bytes[index] == UInt8(ascii: "0") {
                index += 1
            } else {
                while index < bytes.count, isDigit(bytes[index]) { index += 1 }
            }
            let integerEnd = index
            var whole = true
            if index + 1 < bytes.count, bytes[index] == UInt8(ascii: "."), isDigit(bytes[index + 1]) {
                whole = false
                index += 1
                while index < bytes.count, isDigit(bytes[index]) { index += 1 }
            }
            if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
                var probe = index + 1
                if probe < bytes.count, bytes[probe] == UInt8(ascii: "+") || bytes[probe] == UInt8(ascii: "-") {
                    probe += 1
                }
                if probe < bytes.count, isDigit(bytes[probe]) {
                    whole = false
                    index = probe
                    while index < bytes.count, isDigit(bytes[index]) { index += 1 }
                }
            }
            guard whole else { return .number }
            var digits = String(decoding: bytes[start..<integerEnd], as: UTF8.self)
            if digits == "-0" { digits = "0" }
            return .integer(digits)
        }

        func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    }
}

/// Undoing the escapes in Strava's wording, as the map server does with
/// Python's `html.unescape` and a JSON escape pattern.
nonisolated enum StravaAnswerText {
    /// `\"`, `\\`, `\/`, `\b`, `\f`, `\n`, `\r`, `\t` and `\uXXXX` left in
    /// the text.
    static func jsonUnescaped(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            guard scalar == "\\", index + 1 < scalars.count else {
                output.append(scalar)
                index += 1
                continue
            }
            let next = scalars[index + 1]
            if next == "u", index + 6 <= scalars.count,
               scalars[(index + 2)..<(index + 6)].allSatisfy({ $0.properties.isASCIIHexDigit }),
               let code = UInt32(String(String.UnicodeScalarView(scalars[(index + 2)..<(index + 6)])), radix: 16) {
                output.append(Unicode.Scalar(code) ?? "\u{FFFD}")
                index += 6
                continue
            }
            switch next {
            case "\"", "\\", "/": output.append(next)
            case "b": output.append("\u{08}")
            case "f": output.append("\u{0C}")
            case "n": output.append("\n")
            case "r": output.append("\r")
            case "t": output.append("\t")
            default:
                output.append(scalar)
                index += 1
                continue
            }
            index += 2
        }
        return String(output)
    }

    /// Character references, as Python's `html.unescape` reads them: numeric
    /// ones in full, and the named ones Strava's wording may use.
    static func htmlUnescaped(_ text: String) -> String {
        guard text.unicodeScalars.contains("&") else { return text }
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            guard scalars[index] == "&", let (replacement, length) = reference(scalars, at: index + 1) else {
                output.append(scalars[index])
                index += 1
                continue
            }
            output.append(contentsOf: replacement.unicodeScalars)
            index += 1 + length
        }
        return String(output)
    }

    /// The text that replaces the reference after an `&`, and how many
    /// scalars it took.
    private static func reference(_ scalars: [Unicode.Scalar], at start: Int) -> (String, Int)? {
        guard start < scalars.count else { return nil }
        var index = start
        if scalars[index] == "#" {
            index += 1
            var hex = false
            if index < scalars.count, scalars[index] == "x" || scalars[index] == "X" {
                hex = true
                index += 1
            }
            let digitsStart = index
            while index < scalars.count,
                  hex ? scalars[index].properties.isASCIIHexDigit : ("0"..."9").contains(scalars[index]) {
                index += 1
            }
            guard index > digitsStart else { return nil }
            let digits = String(String.UnicodeScalarView(scalars[digitsStart..<index]))
            if index < scalars.count, scalars[index] == ";" { index += 1 }
            return (numericReference(digits, hex: hex), index - start)
        }
        let excluded: Set<Unicode.Scalar> = ["\t", "\n", "\u{0C}", " ", "<", "&", "#", ";"]
        while index < scalars.count, index - start < 32, !excluded.contains(scalars[index]) { index += 1 }
        guard index > start else { return nil }
        if index < scalars.count, scalars[index] == ";" { index += 1 }
        let name = String(String.UnicodeScalarView(scalars[start..<index]))
        if let value = namedReferences[name] { return (value, index - start) }
        // The longest known name at the start, as the HTML standard reads it.
        let nameScalars = Array(name.unicodeScalars)
        var length = nameScalars.count - 1
        while length > 1 {
            let prefix = String(String.UnicodeScalarView(nameScalars[0..<length]))
            if let value = namedReferences[prefix] {
                return (value + String(String.UnicodeScalarView(nameScalars[length...])), index - start)
            }
            length -= 1
        }
        return ("&" + name, index - start)
    }

    private static func numericReference(_ digits: String, hex: Bool) -> String {
        // Python reads any number of leading zeros. What is left past 12
        // digits is beyond every code point.
        let significant = digits.drop { $0 == "0" }
        guard significant.count <= 12 else { return "\u{FFFD}" }
        guard let number = significant.isEmpty ? 0 : UInt64(significant, radix: hex ? 16 : 10) else {
            return "\u{FFFD}"
        }
        if let replacement = invalidCharacterReferences[number] { return replacement }
        if (0xD800...0xDFFF).contains(number) || number > 0x10FFFF { return "\u{FFFD}" }
        if (0x1...0x8).contains(number) || (0xE...0x1F).contains(number) || (0x7F...0x9F).contains(number)
            || (0xFDD0...0xFDEF).contains(number) || number == 0xB || number & 0xFFFE == 0xFFFE {
            return ""
        }
        return Unicode.Scalar(UInt32(number)).map { String(Character($0)) } ?? "\u{FFFD}"
    }

    /// Python's replacements for references that HTML forbids.
    private static let invalidCharacterReferences: [UInt64: String] = [
        0x00: "\u{FFFD}", 0x0D: "\r", 0x80: "\u{20AC}", 0x81: "\u{81}", 0x82: "\u{201A}",
        0x83: "\u{0192}", 0x84: "\u{201E}", 0x85: "\u{2026}", 0x86: "\u{2020}", 0x87: "\u{2021}",
        0x88: "\u{02C6}", 0x89: "\u{2030}", 0x8A: "\u{0160}", 0x8B: "\u{2039}", 0x8C: "\u{0152}",
        0x8D: "\u{8D}", 0x8E: "\u{017D}", 0x8F: "\u{8F}", 0x90: "\u{90}", 0x91: "\u{2018}",
        0x92: "\u{2019}", 0x93: "\u{201C}", 0x94: "\u{201D}", 0x95: "\u{2022}", 0x96: "\u{2013}",
        0x97: "\u{2014}", 0x98: "\u{02DC}", 0x99: "\u{2122}", 0x9A: "\u{0161}", 0x9B: "\u{203A}",
        0x9C: "\u{0153}", 0x9D: "\u{9D}", 0x9E: "\u{017E}", 0x9F: "\u{0178}",
    ]

    /// The named references Strava's wording and links may carry, with and
    /// without the closing semicolon where HTML allows that.
    private static let namedReferences: [String: String] = [
        "amp;": "&", "amp": "&", "AMP;": "&", "AMP": "&",
        "lt;": "<", "lt": "<", "LT;": "<", "LT": "<",
        "gt;": ">", "gt": ">", "GT;": ">", "GT": ">",
        "quot;": "\"", "quot": "\"", "QUOT;": "\"", "QUOT": "\"",
        "apos;": "'", "nbsp;": "\u{A0}", "nbsp": "\u{A0}",
        "sol;": "/", "colon;": ":", "period;": ".", "comma;": ",", "num;": "#", "excl;": "!",
        "quest;": "?", "equals;": "=", "lowbar;": "_", "lpar;": "(", "rpar;": ")", "semi;": ";",
        "hyphen;": "\u{2010}", "dash;": "\u{2010}", "ndash;": "\u{2013}", "mdash;": "\u{2014}",
        "lsquo;": "\u{2018}", "rsquo;": "\u{2019}", "ldquo;": "\u{201C}", "rdquo;": "\u{201D}",
        "hellip;": "\u{2026}", "copy;": "\u{A9}", "copy": "\u{A9}", "reg;": "\u{AE}", "reg": "\u{AE}",
    ]
}
