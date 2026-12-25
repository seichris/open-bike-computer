import Foundation
import zlib
#if canImport(HealthKit)
import HealthKit
#endif

/// One finished ride as read from Apple Health, ready to be written as a file
/// for Strava. Health stays the only copy of the ride; this value lives just
/// long enough to build one upload.
nonisolated struct StravaRideUploadRide: Equatable, Sendable {
    struct Location: Equatable, Sendable {
        var time: Date
        var latitude: Double
        var longitude: Double
        var altitudeMeters: Double?
    }

    struct HeartRate: Equatable, Sendable {
        var time: Date
        var beatsPerMinute: Double
    }

    /// A Health distance sample: metres covered between two instants.
    struct Distance: Equatable, Sendable {
        var start: Date
        var end: Date
        var meters: Double
    }

    /// Health's own identifier of the workout. It names the upload at Strava,
    /// so the same workout can never become two activities.
    var workoutID: UUID
    var startDate: Date
    var endDate: Date
    /// Time spent riding, pauses excluded, as Fitness shows it.
    var activeDuration: TimeInterval
    var distanceMeters: Double?
    var activeKilocalories: Double?
    var pauses: [DateInterval] = []
    var locations: [Location] = []
    /// False while this phone holds fewer route points than Health says the
    /// route has, as while a Watch ride is still arriving.
    var routeIsComplete = true
    var heartRates: [HeartRate] = []
    var distances: [Distance] = []

    #if canImport(HealthKit)
    /// The Watch can report motionPaused while the workout clock keeps
    /// running. Only actual session transitions delimit the recorded tracks.
    @available(macOS 13, *)
    static func workoutPauses(from events: [(Date, HKWorkoutEventType)], end: Date) -> [DateInterval] {
        pauses(from: events.compactMap { time, type in
            switch type {
            case .pause: (time, true)
            case .resume: (time, false)
            default: nil
            }
        }, end: end)
    }
    #endif

    /// Pairs each pause with the next resume. A pause never resumed lasts to
    /// the end of the ride.
    static func pauses(from events: [(time: Date, isPause: Bool)], end: Date) -> [DateInterval] {
        var intervals: [DateInterval] = []
        var pausedSince: Date?
        for event in events.sorted(by: { $0.time < $1.time }) {
            if event.isPause {
                if pausedSince == nil { pausedSince = event.time }
            } else if let start = pausedSince {
                if event.time > start { intervals.append(DateInterval(start: start, end: event.time)) }
                pausedSince = nil
            }
        }
        if let start = pausedSince, end > start {
            intervals.append(DateInterval(start: start, end: end))
        }
        return intervals
    }
}

nonisolated enum StravaRideFileFormat: String, Codable, Sendable {
    case tcx
    case gpx

    /// Strava's `data_type` for the gzip-compressed file.
    var compressedDataType: String { rawValue + ".gz" }
}

/// Who recorded the ride, as Strava shows it under the activity.
nonisolated enum StravaRideCreator: String, Codable, Sendable {
    case bicinoOne = "Bicino One"
    /// Decode the label recorded by older versions for app-only rides.
    case appOnly = "Bicino"
}

nonisolated enum StravaRideFileWriter {
    /// All Bicino workouts share one Strava device name, including rides
    /// recorded by the Watch or iPhone alone and retries of older uploads.
    static let creator = StravaRideCreator.bicinoOne

    struct Point: Equatable, Sendable {
        var time: Date
        var latitude: Double?
        var longitude: Double?
        var altitudeMeters: Double?
        var distanceMeters: Double?
        var heartRate: Int?
    }

    /// Heart-rate samples further than this from a point are not attached.
    static let heartRateToleranceSeconds: TimeInterval = 10

    /// The ride as an uncompressed XML document, or nil when the format cannot
    /// carry it: GPX needs a position on every point.
    static func document(
        for ride: StravaRideUploadRide,
        format: StravaRideFileFormat
    ) -> Data? {
        let segments = segments(for: ride)
        switch format {
        case .tcx:
            guard segments.contains(where: { !$0.isEmpty }) else { return nil }
            return Data(tcx(ride: ride, segments: segments).utf8)
        case .gpx:
            let located = segments.map { $0.filter { $0.latitude != nil } }.filter { !$0.isEmpty }
            guard !located.isEmpty else { return nil }
            return Data(gpx(ride: ride, segments: located).utf8)
        }
    }

    /// The ride's points, one list per stretch between pauses. Points outside
    /// the workout, inside a pause, without a valid position or out of time
    /// order are left out. A ride without a route yields its heart-rate times.
    static func segments(for ride: StravaRideUploadRide) -> [[Point]] {
        let pauses = ride.pauses
            .filter { $0.end > ride.startDate && $0.start < ride.endDate }
            .sorted { $0.start < $1.start }
        let heartRates = ride.heartRates
            .filter { $0.beatsPerMinute.isFinite && $0.beatsPerMinute > 0 && $0.beatsPerMinute < 300 }
            .sorted { $0.time < $1.time }
        let distance = DistanceCurve(ride.distances)

        var points: [Point]
        let located = ride.locations.filter {
            $0.latitude.isFinite && $0.longitude.isFinite
                && abs($0.latitude) <= 90 && abs($0.longitude) <= 180
                && !($0.latitude == 0 && $0.longitude == 0)
        }.sorted { $0.time < $1.time }
        if located.isEmpty {
            points = heartRates.map { Point(time: $0.time, heartRate: Int($0.beatsPerMinute.rounded())) }
        } else {
            points = located.map { location in
                Point(
                    time: location.time,
                    latitude: location.latitude,
                    longitude: location.longitude,
                    altitudeMeters: location.altitudeMeters.flatMap { $0.isFinite ? $0 : nil },
                    heartRate: nearestHeartRate(to: location.time, in: heartRates)
                )
            }
        }

        var segments: [[Point]] = [[]]
        var pauseIndex = 0
        var lastTime: Date?
        for var point in points {
            guard point.time >= ride.startDate, point.time <= ride.endDate else { continue }
            if let lastTime, point.time <= lastTime { continue }
            var crossedPause = false
            while pauseIndex < pauses.count, pauses[pauseIndex].end <= point.time {
                pauseIndex += 1
                crossedPause = true
            }
            if pauseIndex < pauses.count, pauses[pauseIndex].start <= point.time { continue }
            if crossedPause, !(segments.last ?? []).isEmpty { segments.append([]) }
            point.distanceMeters = distance.meters(at: point.time)
            segments[segments.count - 1].append(point)
            lastTime = point.time
        }
        return segments.filter { !$0.isEmpty }
    }

    /// Gzip, as Strava accepts for `tcx.gz` and `gpx.gz`.
    static func gzip(_ data: Data) -> Data? {
        var stream = z_stream()
        guard deflateInit2_(
            &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, MAX_WBITS + 16, 8, Z_DEFAULT_STRATEGY,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        var output = Data(count: Int(deflateBound(&stream, UInt(data.count))))
        let capacity = output.count
        let status: Int32 = data.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> Int32 in
            output.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int32 in
                stream.next_in = UnsafeMutablePointer(
                    mutating: input.bindMemory(to: Bytef.self).baseAddress
                )
                stream.avail_in = uInt(data.count)
                stream.next_out = buffer.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(capacity)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { return nil }
        output.count = Int(stream.total_out)
        return output
    }

    // MARK: TCX

    private static func tcx(
        ride: StravaRideUploadRide, segments: [[Point]]
    ) -> String {
        let start = timestamp(ride.startDate)
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <TrainingCenterDatabase xmlns="http://www.garmin.com/xmlschemas/TrainingCenterDatabase/v2" \
        xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" \
        xsi:schemaLocation="http://www.garmin.com/xmlschemas/TrainingCenterDatabase/v2 \
        http://www.garmin.com/xmlschemas/TrainingCenterDatabasev2.xsd">
        <Activities>
        <Activity Sport="Biking">
        <Id>\(start)</Id>
        <Lap StartTime="\(start)">
        <TotalTimeSeconds>\(decimal(max(0, activeDuration(of: ride)), places: 1))</TotalTimeSeconds>
        <DistanceMeters>\(decimal(totalDistance(of: ride, segments: segments), places: 1))</DistanceMeters>
        <Calories>\(Int(max(0, min(ride.activeKilocalories ?? 0, 65_535)).rounded()))</Calories>
        <Intensity>Active</Intensity>
        <TriggerMethod>Manual</TriggerMethod>

        """
        for segment in segments {
            xml += "<Track>\n"
            for point in segment {
                xml += "<Trackpoint><Time>\(timestamp(point.time))</Time>"
                if let latitude = point.latitude, let longitude = point.longitude {
                    xml += "<Position><LatitudeDegrees>\(decimal(latitude, places: 7))</LatitudeDegrees>"
                    xml += "<LongitudeDegrees>\(decimal(longitude, places: 7))</LongitudeDegrees></Position>"
                }
                if let altitude = point.altitudeMeters {
                    xml += "<AltitudeMeters>\(decimal(altitude, places: 1))</AltitudeMeters>"
                }
                if let distance = point.distanceMeters {
                    xml += "<DistanceMeters>\(decimal(distance, places: 1))</DistanceMeters>"
                }
                if let heartRate = point.heartRate {
                    xml += "<HeartRateBpm><Value>\(heartRate)</Value></HeartRateBpm>"
                }
                xml += "</Trackpoint>\n"
            }
            xml += "</Track>\n"
        }
        xml += """
        </Lap>
        <Creator xsi:type="Device_t"><Name>\(escaped(creator.rawValue))</Name><UnitId>0</UnitId>\
        <ProductID>0</ProductID><Version><VersionMajor>0</VersionMajor><VersionMinor>0</VersionMinor>\
        <BuildMajor>0</BuildMajor><BuildMinor>0</BuildMinor></Version></Creator>
        </Activity>
        </Activities>
        </TrainingCenterDatabase>

        """
        return xml
    }

    // MARK: GPX

    private static func gpx(
        ride: StravaRideUploadRide, segments: [[Point]]
    ) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="\(escaped(creator.rawValue))" \
        xmlns="http://www.topografix.com/GPX/1/1" \
        xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1">
        <metadata><time>\(timestamp(ride.startDate))</time></metadata>
        <trk><type>cycling</type>

        """
        for segment in segments {
            xml += "<trkseg>\n"
            for point in segment {
                guard let latitude = point.latitude, let longitude = point.longitude else { continue }
                xml += "<trkpt lat=\"\(decimal(latitude, places: 7))\" lon=\"\(decimal(longitude, places: 7))\">"
                if let altitude = point.altitudeMeters {
                    xml += "<ele>\(decimal(altitude, places: 1))</ele>"
                }
                xml += "<time>\(timestamp(point.time))</time>"
                if let heartRate = point.heartRate {
                    xml += "<extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>\(heartRate)</gpxtpx:hr>"
                    xml += "</gpxtpx:TrackPointExtension></extensions>"
                }
                xml += "</trkpt>\n"
            }
            xml += "</trkseg>\n"
        }
        xml += "</trk>\n</gpx>\n"
        return xml
    }

    // MARK: Values

    private static func activeDuration(of ride: StravaRideUploadRide) -> TimeInterval {
        if ride.activeDuration.isFinite, ride.activeDuration > 0 { return ride.activeDuration }
        let paused = ride.pauses.reduce(0) { $0 + $1.duration }
        return ride.endDate.timeIntervalSince(ride.startDate) - paused
    }

    /// Health's total when it has one, else the length of the recorded route.
    private static func totalDistance(of ride: StravaRideUploadRide, segments: [[Point]]) -> Double {
        if let meters = ride.distanceMeters, meters.isFinite, meters >= 0 { return meters }
        if let last = segments.last?.last?.distanceMeters { return last }
        var total = 0.0
        for segment in segments {
            for (a, b) in zip(segment, segment.dropFirst()) {
                guard let lat1 = a.latitude, let lon1 = a.longitude,
                      let lat2 = b.latitude, let lon2 = b.longitude else { continue }
                total += haversineMeters(lat1, lon1, lat2, lon2)
            }
        }
        return total
    }

    private static func haversineMeters(
        _ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double
    ) -> Double {
        let radians = Double.pi / 180
        let dLat = (lat2 - lat1) * radians
        let dLon = (lon2 - lon1) * radians
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * radians) * cos(lat2 * radians) * sin(dLon / 2) * sin(dLon / 2)
        return 6_371_008.8 * 2 * atan2(sqrt(a), sqrt(max(0, 1 - a)))
    }

    private static func nearestHeartRate(
        to time: Date, in samples: [StravaRideUploadRide.HeartRate]
    ) -> Int? {
        guard !samples.isEmpty else { return nil }
        var low = 0
        var high = samples.count
        while low < high {
            let middle = (low + high) / 2
            if samples[middle].time < time { low = middle + 1 } else { high = middle }
        }
        let candidates = [low - 1, low].filter { samples.indices.contains($0) }
        guard let nearest = candidates.min(by: {
            abs(samples[$0].time.timeIntervalSince(time)) < abs(samples[$1].time.timeIntervalSince(time))
        }), abs(samples[nearest].time.timeIntervalSince(time)) <= heartRateToleranceSeconds else {
            return nil
        }
        return Int(samples[nearest].beatsPerMinute.rounded())
    }

    /// 2026-12-10T08:15:30.250Z. Built by hand: a ride has tens of thousands of
    /// points, and the result must not depend on the phone's region settings.
    static func timestamp(_ date: Date) -> String {
        let milliseconds = Int64((date.timeIntervalSince1970 * 1_000).rounded())
        var seconds = milliseconds / 1_000
        var fraction = milliseconds % 1_000
        if fraction < 0 {
            fraction += 1_000
            seconds -= 1
        }
        var days = seconds / 86_400
        var secondOfDay = seconds % 86_400
        if secondOfDay < 0 {
            secondOfDay += 86_400
            days -= 1
        }
        // Civil date from days since 1970-01-01 (proleptic Gregorian).
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
        let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        func pad(_ value: Int64, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))T\(pad(secondOfDay / 3_600, 2)):"
            + "\(pad(secondOfDay % 3_600 / 60, 2)):\(pad(secondOfDay % 60, 2)).\(pad(fraction, 3))Z"
    }

    private static func decimal(_ value: Double, places: Int) -> String {
        String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Health's distance samples as one rising curve over time.
    private struct DistanceCurve {
        private var times: [Date] = []
        private var meters: [Double] = []

        init(_ samples: [StravaRideUploadRide.Distance]) {
            var total = 0.0
            var lastEnd: Date?
            for sample in samples.sorted(by: { $0.start < $1.start }) {
                guard sample.meters.isFinite, sample.meters >= 0, sample.end >= sample.start else { continue }
                // Two sources covering the same stretch would count it twice.
                if let lastEnd, sample.start < lastEnd { continue }
                if times.last != sample.start {
                    times.append(sample.start)
                    meters.append(total)
                }
                total += sample.meters
                if sample.end > sample.start {
                    times.append(sample.end)
                    meters.append(total)
                } else {
                    meters[meters.count - 1] = total
                }
                lastEnd = sample.end
            }
        }

        func meters(at time: Date) -> Double? {
            guard let first = times.first, let last = times.last else { return nil }
            if time <= first { return meters[0] }
            if time >= last { return meters[meters.count - 1] }
            var low = 0
            var high = times.count - 1
            while high - low > 1 {
                let middle = (low + high) / 2
                if times[middle] <= time { low = middle } else { high = middle }
            }
            let span = times[high].timeIntervalSince(times[low])
            guard span > 0 else { return meters[high] }
            let share = time.timeIntervalSince(times[low]) / span
            return meters[low] + (meters[high] - meters[low]) * share
        }
    }
}
