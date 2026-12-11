import Foundation

/// A staged save is memory-only. Drafts come from the GPX importer, a selected
/// canonical MapKit route, or an exact library read. Never serialize MKRoute.
struct OfflineRouteSaveDraft: Identifiable, Equatable {
    var id: UUID { archive.routeID }
    let archive: NavigationRouteArchiveV1
    let requiresExistingArchive: Bool
    /// Raw GPX `<ele>` values aligned with `archive.route.points`; saved in a
    /// route-elevation sidecar, never inside the hashed archive.
    let gpxVertexElevations: [Double?]?
    /// The climb Bicino's bicycle route service gave a Create a Route plan.
    /// Saved in the same sidecar, never inside the hashed archive.
    let plannedClimb: RouteClimbV1?
    /// Where that plan is walked or crosses by ferry, as ranges of
    /// `archive.route.points`. Saved in the same sidecar too.
    let plannedStretches: [SavedRouteStretchV1]

    private init(
        archive: NavigationRouteArchiveV1,
        requiresExistingArchive: Bool,
        gpxVertexElevations: [Double?]? = nil,
        plannedClimb: RouteClimbV1? = nil,
        plannedStretches: [SavedRouteStretchV1] = []
    ) {
        self.archive = archive
        self.requiresExistingArchive = requiresExistingArchive
        self.gpxVertexElevations = gpxVertexElevations
        self.plannedClimb = plannedClimb
        self.plannedStretches = plannedStretches
    }

    static func gpx(data: Data, fileName: String, now: Date) throws -> Self {
        let imported = try GPXRouteImporterV1.importRoute(
            data: data, fallbackName: fileName, source: .local(createdAt: now)
        )
        return Self(archive: imported.archive, requiresExistingArchive: false,
                    gpxVertexElevations: imported.vertexElevations)
    }

    /// Reads a GPX file chosen in Import GPX or opened from another app.
    /// The read is bounded; the parser rechecks the bound even if the file
    /// grew after stat.
    static func gpxFile(at url: URL, now: Date) throws -> Self {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let byteCount = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard byteCount > 0, byteCount <= GPXRouteImporterV1.maximumInputBytes else {
            throw GPXRouteImporterError.fileTooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: GPXRouteImporterV1.maximumInputBytes + 1) ?? Data()
        return try gpx(data: data, fileName: url.lastPathComponent, now: now)
    }

    /// Takes the already-validated canonical route selected in the planner,
    /// preserving its UUID, ordered geometry, instructions and normalization.
    /// This never converts Apple geometry to a user-GPX provider.
    static func plannedMapKit(_ route: NavigationRouteV1, createdAt: Date) throws -> Self {
        guard route.provider == RouteProviderPolicyV1.mapKit else {
            throw OfflineRouteSaveError.sourceNotApproved
        }
        return try planned(route, savedAs: RouteProviderPolicyV1.mapKitSavedOnPhone, createdAt: createdAt)
    }

    /// A Create a Route plan: Apple Maps legs keep Apple's saved scope and
    /// Bicino route service legs become a phone-only Bicino route. Nothing
    /// else is admitted, and the provider is never relabeled across sources.
    /// `climb` is the service's figure for the whole plan and `stretches`
    /// are its walks and ferries as ranges of the route's points; only a
    /// Bicino route keeps them.
    static func plannedRoute(
        _ route: NavigationRouteV1,
        createdAt: Date,
        climb: RouteClimbV1? = nil,
        stretches: [SavedRouteStretchV1] = []
    ) throws -> Self {
        switch route.provider {
        case RouteProviderPolicyV1.mapKit:
            return try plannedMapKit(route, createdAt: createdAt)
        case RouteProviderPolicyV1.valhallaDetour:
            return try planned(
                route,
                savedAs: RouteProviderPolicyV1.valhallaSavedOnPhone,
                createdAt: createdAt,
                climb: climb.flatMap { $0.isValid ? $0 : nil },
                stretches: stretches.filter { $0.isValid(pointCount: route.points.count) }
            )
        default:
            throw OfflineRouteSaveError.sourceNotApproved
        }
    }

    private static func planned(
        _ route: NavigationRouteV1,
        savedAs provider: RouteProviderMetadataV1,
        createdAt: Date,
        climb: RouteClimbV1? = nil,
        stretches: [SavedRouteStretchV1] = []
    ) throws -> Self {
        try route.validate()
        let suggestedName = route.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = suggestedName.flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(route.source.label) → \(route.destination.label)"
        let saved = NavigationRouteV1(
            id: route.id, revision: route.revision,
            provider: provider,
            sourceReference: route.sourceReference,
            localeIdentifier: route.localeIdentifier, transportType: route.transportType,
            source: route.source, destination: route.destination, bounds: route.bounds,
            distanceMeters: route.distanceMeters,
            expectedTravelTimeSeconds: route.expectedTravelTimeSeconds,
            name: name, points: route.points, steps: route.steps,
            normalizationVersion: route.normalizationVersion
        )
        return Self(archive: try NavigationRouteArchiveV1.create(
            route: saved, createdAt: createdAt, purpose: .offlineNavigation
        ), requiresExistingArchive: false, plannedClimb: climb, plannedStretches: stretches)
    }

    static func installed(_ archive: NavigationRouteArchiveV1, now: Date) throws -> Self {
        try archive.validate(purpose: .offlineNavigation, now: now)
        return Self(archive: archive, requiresExistingArchive: true)
    }

    func isEligible(now: Date) -> Bool {
        (try? archive.validate(purpose: .offlineNavigation, now: now)) != nil
    }

    /// Local naming never relabels the provider, changes geometry, increments a
    /// revision, or renews a provider lease. This is for a new GPX/MapKit draft.
    func namedArchive(_ proposedName: String) throws -> NavigationRouteArchiveV1 {
        let trimmed = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512 else {
            throw OfflineRouteSaveError.invalidName
        }
        guard !requiresExistingArchive,
              [RouteProviderPolicyV1.importedGPX, RouteProviderPolicyV1.mapKitSavedOnPhone,
               RouteProviderPolicyV1.valhallaSavedOnPhone]
                .contains(archive.route.provider) else {
            throw OfflineRouteSaveError.sourceNotApproved
        }
        let route = archive.storedRoute
        return try NavigationRouteArchiveV1.create(
            route: NavigationRouteV1(
                id: route.id, revision: route.revision, provider: route.provider,
                sourceReference: route.sourceReference,
                localeIdentifier: route.localeIdentifier, transportType: route.transportType,
                source: route.source, destination: route.destination, bounds: route.bounds,
                distanceMeters: route.distanceMeters,
                expectedTravelTimeSeconds: route.expectedTravelTimeSeconds,
                name: trimmed, points: route.points, steps: route.steps,
                normalizationVersion: route.normalizationVersion
            ),
            createdAt: archive.createdAt, deleteAfter: archive.deleteAfter,
            purpose: .offlineNavigation
        )
    }

    /// Exact semantic duplicate, not proximity or an endpoint-only match. Ignore
    /// the import UUID, timestamp and editable name; preserve ordered geometry,
    /// navigation instructions, normalization and provenance. Never cross sources.
    static func sameGPXContent(_ lhs: NavigationRouteV1, _ rhs: NavigationRouteV1) -> Bool {
        lhs.provider == RouteProviderPolicyV1.importedGPX && sameSavableContent(lhs, rhs)
    }

    static func sameSavableContent(_ lhs: NavigationRouteV1, _ rhs: NavigationRouteV1) -> Bool {
        [RouteProviderPolicyV1.importedGPX, RouteProviderPolicyV1.mapKitSavedOnPhone,
               RouteProviderPolicyV1.valhallaSavedOnPhone]
            .contains(lhs.provider) && lhs.provider == rhs.provider &&
            lhs.localeIdentifier == rhs.localeIdentifier &&
            lhs.sourceReference == rhs.sourceReference &&
            lhs.normalizationVersion == rhs.normalizationVersion &&
            lhs.transportType == rhs.transportType && lhs.source == rhs.source &&
            lhs.destination == rhs.destination && lhs.points == rhs.points &&
            lhs.steps == rhs.steps && lhs.distanceMeters == rhs.distanceMeters &&
            lhs.expectedTravelTimeSeconds == rhs.expectedTravelTimeSeconds
    }
}

struct OfflineRouteSaveResult: Equatable {
    let summary: PlannedRouteSummaryV1
    let alreadySaved: Bool

    var message: String {
        alreadySaved ? String(localized: "Already saved on this iPhone. The existing route was kept.") :
            String(localized: "Saved on this iPhone. You can start this route without an internet connection.")
    }
}

nonisolated enum OfflineRouteSaveError: LocalizedError {
    case invalidName
    case sourceNotApproved
    case noSelection
    case storageFailure

    var errorDescription: String? {
        switch self {
        case .invalidName: String(localized: "Enter a route name of at most 512 UTF-8 bytes.")
        case .sourceNotApproved: String(localized: "This route cannot be saved offline. Select a valid planned or saved route, or import a GPX file.")
        case .noSelection: String(localized: "Select or import a route first.")
        case .storageFailure: String(localized: "The route could not be saved. Check available iPhone storage and try again.")
        }
    }
}

/// Synchronous commit boundary: cancellation before Save has no disk effects;
/// success is published only after the library's verified atomic write/read.
/// A failed save keeps its draft and identity for an explicit retry.
struct OfflineRouteSaveInteraction {
    private(set) var draft: OfflineRouteSaveDraft?
    var proposedName = ""
    private(set) var result: OfflineRouteSaveResult?
    private(set) var errorMessage: String?

    mutating func select(_ draft: OfflineRouteSaveDraft, displayName: String? = nil) {
        self.draft = draft
        proposedName = displayName ?? draft.archive.route.name ?? draft.archive.route.destination.label
        result = nil
        errorMessage = nil
    }

    func canSave(now: Date) -> Bool {
        guard result == nil, let draft, draft.isEligible(now: now) else { return false }
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        return draft.requiresExistingArchive || (!name.isEmpty && name.utf8.count <= 512)
    }

    mutating func save(
        now: Date,
        commit: (OfflineRouteSaveDraft, String) throws -> OfflineRouteSaveResult
    ) {
        guard result == nil else { return }
        guard let draft else {
            errorMessage = OfflineRouteSaveError.noSelection.localizedDescription
            return
        }
        guard draft.isEligible(now: now) else {
            errorMessage = OfflineRouteSaveError.sourceNotApproved.localizedDescription
            return
        }
        guard canSave(now: now) else {
            errorMessage = OfflineRouteSaveError.invalidName.localizedDescription
            return
        }
        do {
            result = try commit(draft, proposedName)
            errorMessage = nil
        } catch {
            result = nil
            errorMessage = (error as? LocalizedError)?.errorDescription ??
                OfflineRouteSaveError.storageFailure.localizedDescription
        }
    }

    mutating func cancel() { self = Self() }
}

/// A GPX file another app hands to Bicino: "Open in Bicino" from Komoot,
/// Files or a Safari download. Bicino does not open documents in place, so
/// iOS copies the file into Documents/Inbox first; that copy is read once
/// and removed, and the rider confirms the import like Import GPX.
enum OpenedGPXFile {
    static func isGPX(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "gpx"
    }

    /// Only a direct child of this app's Documents/Inbox is iOS's copy.
    static func isInboxCopy(_ url: URL, documentsDirectory: URL?) -> Bool {
        guard url.isFileURL, let documentsDirectory else { return false }
        let inbox = documentsDirectory
            .appendingPathComponent("Inbox", isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let file = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return file.count == inbox.count + 1 && Array(file.prefix(inbox.count)) == inbox
    }

    static func draft(
        from url: URL,
        documentsDirectory: URL?,
        now: Date
    ) throws -> OfflineRouteSaveDraft {
        defer {
            if isInboxCopy(url, documentsDirectory: documentsDirectory) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return try OfflineRouteSaveDraft.gpxFile(at: url, now: now)
    }
}
