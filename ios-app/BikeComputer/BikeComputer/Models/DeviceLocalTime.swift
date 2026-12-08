import Foundation

/// Map setting 41: the phone's local wall-clock rule for the device's Clock
/// screen. The device keeps UTC and has no time-zone database, so the phone
/// sends its current UTC offset (daylight saving included) and clock style.
nonisolated enum DeviceLocalTime {
    static let settingID: UInt8 = 41
    static let twelveHourFlag: Int32 = 1 << 16
    static let utcOffsetMinutes = -720...840

    /// `nil` when the offset is outside what the device accepts.
    static func settingValue(utcOffsetSeconds: Int, usesTwelveHourClock: Bool) -> Int32? {
        // Real zones sit on whole minutes; round rather than truncate so a
        // historical odd-second offset cannot land on the wrong minute.
        let minutes = Int((Double(utcOffsetSeconds) / 60).rounded())
        guard utcOffsetMinutes.contains(minutes) else { return nil }
        let offsetBits = Int32(UInt16(bitPattern: Int16(minutes)))
        return offsetBits | (usesTwelveHourClock ? twelveHourFlag : 0)
    }

    static func settingValue(
        timeZone: TimeZone = .current,
        locale: Locale = .current,
        at date: Date = Date()
    ) -> Int32? {
        settingValue(
            utcOffsetSeconds: timeZone.secondsFromGMT(for: date),
            usesTwelveHourClock: usesTwelveHourClock(locale: locale)
        )
    }

    /// Follows the phone's Date & Time setting: the "j" skeleton resolves to an
    /// hour pattern with an AM/PM marker only on a 12-hour clock.
    static func usesTwelveHourClock(locale: Locale) -> Bool {
        DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale)?
            .contains("a") ?? false
    }
}
