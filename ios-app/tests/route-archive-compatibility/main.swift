import Foundation

// Route archives across app versions. Built twice by
// ios-app/scripts/check-route-archive-compatibility.py: against an earlier
// commit's shared sources and against this tree's. Only API both have is
// used here.
//
//   route-archive-compatibility make <bicycle-detour-v1 dir> <output dir>
//       writes imported-gpx.json and saved-route.json, archives this
//       version's code makes from fixed inputs;
//   route-archive-compatibility check <archive.json>...
//       decodes each archive for offline navigation (and an imported one
//       for a Watch transfer), as this
//       version reads them, and prints each step's English.

let now = Date(timeIntervalSince1970: 1_765_500_000)

// "Rua Dr. Silva Jr." ends in a period and "Dropped Pin" is the app's own
// stop name, so this code stores both in quotation marks: every version's
// reader checks an archive with quoted sentences.
let gpx = """
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="Bicino fixture" xmlns="http://www.topografix.com/GPX/1/1">
  <metadata><name>Lisbon river loop</name></metadata>
  <wpt lat="38.7060" lon="-9.1450"><name>Praça do Comércio</name></wpt>
  <rte><name>Lisbon river loop</name>
    <rtept lat="38.7071" lon="-9.1355"/>
    <rtept lat="38.7068" lon="-9.1400"/>
    <rtept lat="38.7060" lon="-9.1450"><name>Praça do Comércio</name></rtept>
    <rtept lat="38.7055" lon="-9.1500"><name>Rua Dr. Silva Jr.</name></rtept>
    <rtept lat="38.7050" lon="-9.1550"/>
    <rtept lat="38.7045" lon="-9.1600"><name>Dropped Pin</name></rtept>
  </rte>
</gpx>
"""

func make(fixtures: URL, output: URL) throws {
    let imported = try GPXRouteImporterV1.importRoute(
        data: Data(gpx.utf8),
        fallbackName: "Lisbon river loop",
        routeID: UUID(uuidString: "6F1D3C1E-1C55-4E54-9C41-7C5B8A0B5E01")!,
        source: .local(createdAt: now),
        localeIdentifier: "en_PT"
    )
    try imported.archive.encoded(purpose: .watchTransfer, now: now)
        .write(to: output.appendingPathComponent("imported-gpx.json"))

    let body = try Data(contentsOf: fixtures.appendingPathComponent("dubai-ready-response.json"))
    let response = BicycleDetourHTTPResponseV1(
        statusCode: 200, cacheControl: "private, no-store",
        contentType: "application/json; charset=utf-8", retryAfter: nil, body: body
    )
    guard case .route(let route) = BicycleDetourServiceDecoderV1.outcome(for: response, localeIdentifier: "en_AE") else {
        throw CocoaError(.coderInvalidValue)
    }
    // As OfflineRouteSaveDraft.plannedRoute saves it on the phone.
    let saved = NavigationRouteV1(
        id: UUID(uuidString: "6F1D3C1E-1C55-4E54-9C41-7C5B8A0B5E02")!, revision: route.revision,
        provider: RouteProviderPolicyV1.valhallaSavedOnPhone,
        sourceReference: route.sourceReference,
        localeIdentifier: route.localeIdentifier, transportType: route.transportType,
        source: route.source, destination: route.destination, bounds: route.bounds,
        distanceMeters: route.distanceMeters,
        expectedTravelTimeSeconds: route.expectedTravelTimeSeconds,
        name: "Dubai saved route", points: route.points, steps: route.steps,
        normalizationVersion: route.normalizationVersion
    )
    let archive = try NavigationRouteArchiveV1.create(route: saved, createdAt: now, purpose: .offlineNavigation)
    try archive.encoded(purpose: .offlineNavigation, now: now)
        .write(to: output.appendingPathComponent("saved-route.json"))
}

func check(_ paths: [String]) -> Bool {
    var passed = true
    for path in paths {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            // A route saved on the phone stays there; an imported one also
            // goes to the Watch.
            let archive = try NavigationRouteArchiveV1.decode(data, purpose: .offlineNavigation, now: now)
            if path.hasSuffix("imported-gpx.json") {
                _ = try NavigationRouteArchiveV1.decode(data, purpose: .watchTransfer, now: now)
            }
            let steps = archive.storedRoute.steps.map(\.instruction)
            print("OK \(path): \(steps.count) steps: \(steps.joined(separator: " | "))")
        } catch {
            print("FAIL \(path): \(error)")
            passed = false
        }
    }
    return passed
}

let arguments = CommandLine.arguments
switch arguments.dropFirst().first {
case "make" where arguments.count == 4:
    do {
        try make(fixtures: URL(fileURLWithPath: arguments[2]), output: URL(fileURLWithPath: arguments[3]))
    } catch {
        print("FAIL make: \(error)")
        exit(1)
    }
case "check" where arguments.count > 2:
    exit(check(Array(arguments.dropFirst(2))) ? 0 : 1)
default:
    print("usage: route-archive-compatibility make <fixtures> <output> | check <archive.json>...")
    exit(64)
}
