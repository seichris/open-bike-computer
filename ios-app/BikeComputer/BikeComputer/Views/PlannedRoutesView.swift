import SwiftUI
import UniformTypeIdentifiers
import CoreLocation
import MapKit

struct SavedRoutesSettingsSection: View {
    @ObservedObject var routeLibrary: PhoneRouteLibrary
    @ObservedObject var stravaCoordinator: StravaIntegrationCoordinator
    @ObservedObject var destinationStore: SavedDestinationStore
    var layout: SettingsCollectionLayout = .list
    /// The route being renamed. The parent owns it, so it can make room for
    /// the keyboard.
    @FocusState.Binding var focusedRouteID: UUID?
    @Environment(\.savedRouteMapAction) private var mapAction
    /// Plans a route to a favorite on the main map (the single-destination flow).
    let onSaveOnlineRoute: (SavedDestination?) -> Void
    /// Creates a route through stops on the main map; only Create a Route uses it.
    let onCreateRoute: () -> Void
    let onImportFromKomoot: () -> Void
    let onImportFromStrava: () -> Void
    let onConfirmGPX: (OfflineRouteSaveDraft) -> Void
    /// The stable parent presents the larger map photo, as it does imports.
    let onShowRoutePhoto: (SavedRoutePhotoPresentation) -> Void
    let importFeedback: String?
    @State private var renameInteraction = SavedRouteRenameInteraction()
    @State private var errorMessage: String?
    /// The route whose trash button was tapped, until the rider answers.
    @State private var routePendingDeletion: UUID?
    @Environment(\.komootService) private var komootService
    @State private var isImportingGPX = false

    private enum GridItem: Identifiable {
        case route(PlannedRouteSummaryV1)
        case expiredStrava(StravaRouteReloadBookmarkV1)

        var id: UUID {
            switch self {
            case let .route(route): route.id
            case let .expiredStrava(bookmark): bookmark.routeID
            }
        }
    }

    var body: some View {
        let routes = routeLibrary.routes
        let expiredBookmarks = routeLibrary.expiredStravaBookmarks
        Section {
            if routes.isEmpty &&
                destinationStore.favoriteDestinations.isEmpty &&
                expiredBookmarks.isEmpty {
                Label(
                    "No Saved Routes",
                    systemImage:
                        "point.topleft.down.to.point.bottomright.curvepath"
                )
                .foregroundStyle(.secondary)
            } else {
                if layout == .grid {
                    let entries = routes.map(GridItem.route) + expiredBookmarks.map(GridItem.expiredStrava)
                    SettingsCollectionGrid(entries) { entry in
                        SettingsCollectionTile {
                            switch entry {
                            case let .route(route): routeRow(route)
                            case let .expiredStrava(bookmark): expiredStravaRow(bookmark)
                            }
                        }
                    }
                    ForEach(unlinkedFavorites) { favorite in
                        unlinkedFavoriteRow(favorite)
                    }
                } else {
                    ForEach(routes) { route in
                        routeRow(route)
                    }
                    ForEach(unlinkedFavorites) { favorite in
                        unlinkedFavoriteRow(favorite)
                    }
                    ForEach(expiredBookmarks) { bookmark in
                        expiredStravaRow(bookmark)
                    }
                }
            }

            routeActions(inMenu: false)

            if let importFeedback {
                Label(importFeedback, systemImage: "checkmark.circle")
                    .font(.caption)
                    .accessibilityIdentifier("offlineRouteSaveSuccess")
            }

            if let error = stravaCoordinator.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            HStack {
                Text("Saved Routes")
                Spacer()
                Menu {
                    routeActions(inMenu: true)
                } label: {
                    Image(systemName: "plus").font(.body).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Add Route")
                .accessibilityIdentifier("savedRoutes.add")
            }
        } footer: {
            Text("Create a route or preview a saved route. Watch-supported routes are queued automatically.")
        }
        .alert(
            "Saved Route Error",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? String(localized: "Unknown error"))
        }
        .onAppear {
            routeLibrary.reload()
        }
        .onChange(of: focusedRouteID) { newValue in
            scheduleRenameCommitIfNeeded(focusedRouteID: newValue)
        }
        .onDisappear { finishRenaming() }
        .fileImporter(
            isPresented: $isImportingGPX,
            allowedContentTypes: [
                UTType(filenameExtension: "gpx") ?? .xml,
            ],
            allowsMultipleSelection: false
        ) { result in
            importGPX(result)
        }
    }

    @ViewBuilder
    private func routeActions(inMenu: Bool) -> some View {
        Button {
            finishRenaming()
            focusedRouteID = nil
            onCreateRoute()
        } label: {
            Label("Create a Route", systemImage: "arrow.triangle.turn.up.right.diamond")
        }
        .disabled(mapAction?.isNavigationActive == true)
        .accessibilityIdentifier(inMenu ? "savedRoutes.create" : "saveOnlineRoute")
        .accessibilityHint("Plans a route through a start, stops and a destination on the map, then saves it on this iPhone")

        Button {
            finishRenaming()
            focusedRouteID = nil
            isImportingGPX = true
        } label: {
            Label("Import GPX", systemImage: "square.and.arrow.down")
        }

        if komootService != nil {
            Button {
                finishRenaming()
                focusedRouteID = nil
                onImportFromKomoot()
            } label: {
                if inMenu {
                    Text("Import from Komoot")
                } else {
                    routeImportLabel("Import from Komoot", logo: "KomootImportLogo")
                }
            }
        }

        if stravaCoordinator.shouldShowManagement {
            Button {
                finishRenaming()
                focusedRouteID = nil
                stravaCoordinator.clearError()
                onImportFromStrava()
            } label: {
                if inMenu {
                    Text("Import from Strava")
                } else {
                    routeImportLabel("Import from Strava", logo: "StravaImportLogo")
                }
            }
        }
    }

    private func routeImportLabel(_ title: LocalizedStringKey, logo: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(logo)
                .resizable()
                .scaledToFit()
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
        }
    }

    private func importGPX(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            onConfirmGPX(try OfflineRouteSaveDraft.gpxFile(at: url, now: Date()))
        } catch {
            let cocoa = error as NSError
            if cocoa.domain == NSCocoaErrorDomain && cocoa.code == NSUserCancelledError { return }
            errorMessage = (error as? LocalizedError)?.errorDescription ??
                String(localized: "The GPX route could not be imported.")
        }
    }

    /// A route on its way to the Watch, or being deleted, is left alone
    /// until that has finished.
    private func isBusy(_ status: PhoneRouteWatchSyncStateV1) -> Bool {
        status == .transferring || status == .deleting
    }

    /// Runs after the rider confirmed the deletion. The question may have
    /// been open for a while, so the route's state is read again.
    private func delete(_ route: PlannedRouteSummaryV1) {
        let identity = WatchRouteIdentityV1(
            routeID: route.id,
            revision: route.revision,
            contentHash: route.contentHash
        )
        guard !isBusy(routeLibrary.watchSyncState[identity] ?? .localOnly) else { return }
        do {
            try routeLibrary.delete(route)
        } catch {
            errorMessage =
                String(localized: "Deletion could not be completed safely. Reopen Saved Routes to retry cleanup.")
        }
    }

    private func routeRow(_ route: PlannedRouteSummaryV1) -> some View {
        let identity = WatchRouteIdentityV1(
            routeID: route.id,
            revision: route.revision,
            contentHash: route.contentHash
        )
        let status = routeLibrary.watchSyncState[identity] ?? .localOnly
        let displayName = routeLibrary.displayName(for: route)

        let summary = VStack(alignment: .leading, spacing: 2) {
            routeName(route, displayName: displayName)
            Text(MKDistanceFormatter().string(fromDistance: route.distanceMeters))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("savedRouteDistance-\(route.id.uuidString)")
        }
        .layoutPriority(1)
        let photo = photoButton(route: route, displayName: displayName)

        return VStack(alignment: .leading, spacing: 6) {
            if layout == .grid {
                photo
                summary
                HStack(spacing: 3) {
                    favoriteButton(for: route, displayName: displayName)
                    Spacer(minLength: 0)
                    savedRouteActions(route, displayName: displayName, status: status)
                }
            } else {
                HStack(spacing: 12) {
                    favoriteButton(for: route, displayName: displayName)
                    photo
                    summary

                    Spacer()
                        .contentShape(Rectangle())
                        .onTapGesture { focusedRouteID = nil }

                    savedRouteActions(route, displayName: displayName, status: status)
                }
            }

            if route.providerID == RouteProviderPolicyV1.strava.providerID {
                stravaAttribution(
                    sourceReference: route.sourceReference,
                    deleteAfter: route.deleteAfter
                )
            }

            if AccountRouteSyncPlannerV1.syncedProviderIDs.contains(route.providerID),
               routeLibrary.canAttachAccountRoute?(route.id) == true {
                Button("Sync privately to my Bicino account") {
                    routeLibrary.onAttachAccountRoute?(route.id, route.contentHash)
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }

            if let transientStatus = transientStatus(status) {
                Label(transientStatus.label, systemImage: transientStatus.icon)
                    .font(.caption)
                    .foregroundStyle(transientStatus.color)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func savedRouteActions(
        _ route: PlannedRouteSummaryV1,
        displayName: String,
        status: PhoneRouteWatchSyncStateV1
    ) -> some View {
        if route.providerID != RouteProviderPolicyV1.mapKit.providerID {
            watchStatusControl(
                status,
                route: route,
                displayName: displayName
            )
        }

        if route.providerID ==
            RouteProviderPolicyV1.strava.providerID {
            stravaReloadButton(
                routeID: route.id,
                displayName: displayName
            ) {
                stravaCoordinator.reload(route)
            }
        }

        Button(role: .destructive) {
            finishRenaming()
            focusedRouteID = nil
            routePendingDeletion = route.id
        } label: {
            Image(systemName: "trash")
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.borderless)
        .disabled(isBusy(status))
        .accessibilityLabel("Delete \(displayName)")
        // The question closes when the route gets busy under it.
        .onChange(of: status) { status in
            if isBusy(status), routePendingDeletion == route.id {
                routePendingDeletion = nil
            }
        }
        // On the button, so the question opens beside the route
        // it is about.
        .confirmationDialog(
            "Delete “\(displayName)”?",
            isPresented: Binding(
                get: { routePendingDeletion == route.id },
                set: { isPresented in
                    if !isPresented, routePendingDeletion == route.id {
                        routePendingDeletion = nil
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Route", role: .destructive) { delete(route) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can’t be undone.")
        }
    }

    private var unlinkedFavorites: [SavedDestination] {
        let installedRouteIDs = Set(routeLibrary.routes.map(\.id))
        return destinationStore.favoriteDestinations.filter { favorite in
            guard let routeID = favorite.savedRouteID else { return true }
            return !installedRouteIDs.contains(routeID)
        }
    }

    private func unlinkedFavoriteRow(
        _ favorite: SavedDestination
    ) -> some View {
        HStack(spacing: 12) {
            Button {
                destinationStore.removeFavorite(favorite)
            } label: {
                Image(systemName: "star.fill")
                    .foregroundStyle(.yellow)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove \(favorite.name) from favorites")

            Text(favorite.name)
                .font(.headline)
                .lineLimit(2)

            Spacer()

            Button {
                finishRenaming()
                focusedRouteID = nil
                onSaveOnlineRoute(favorite)
            } label: {
                Image(systemName: "map")
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Plan a route to \(favorite.name)")
        }
        .padding(.vertical, 4)
    }

    private func favoriteButton(
        for route: PlannedRouteSummaryV1,
        displayName: String
    ) -> some View {
        let favorite = destinationStore.favorite(savedRouteID: route.id)
        return Button {
            if let favorite {
                destinationStore.removeFavorite(favorite)
            } else {
                destinationStore.addFavorite(
                    SavedRouteFavoritePolicy.favorite(for: route),
                    savedRouteID: route.id
                )
            }
        } label: {
            Image(systemName: favorite == nil ? "star" : "star.fill")
                .foregroundStyle(favorite == nil ? Color.secondary : .yellow)
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(
            favorite == nil
                ? "Add \(displayName) to favorites"
                : "Remove \(displayName) from favorites"
        )
    }

    /// The map photo of this exact revision. It is a local read, independent
    /// of navigation and Watch transfer; its sheet keeps Show on Map.
    private func photoButton(
        route: PlannedRouteSummaryV1,
        displayName: String
    ) -> some View {
        let identity = WatchRouteIdentityV1(
            routeID: route.id,
            revision: route.revision,
            contentHash: route.contentHash
        )
        let request = routeLibrary.photoGeometryRequest(for: route)
        let kind: SavedRoutePhotoKind = layout == .grid ? .grid : .thumbnail
        return Button {
            finishRenaming()
            focusedRouteID = nil
            onShowRoutePhoto(SavedRoutePhotoPresentation(route: route, displayName: displayName))
        } label: {
            SavedRouteThumbnail(
                store: SavedRoutePhotos.store, identity: identity, kind: kind, request: request
            )
            .id(SavedRoutePhotoKey(identity: identity, kind: kind))
        }
        .buttonStyle(.borderless)
        .disabled(request == nil)
        .accessibilityLabel("Show preview for \(displayName)")
        .accessibilityHint("Opens a larger map image of the route")
        .accessibilityIdentifier("savedRoutePhoto-\(route.id.uuidString)")
    }

    private func expiredStravaRow(
        _ bookmark: StravaRouteReloadBookmarkV1
    ) -> some View {
        let displayName = bookmark.localAlias ?? String(localized: "Strava route")
        return VStack(alignment: .leading, spacing: 6) {
            if layout == .grid {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemFill))
                    .aspectRatio(SavedRoutePhotoRenderer.detailAspectRatio, contentMode: .fit)
                    .overlay {
                        Image("StravaImportLogo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 32, height: 32)
                    }
                    .accessibilityHidden(true)
                Text(displayName)
                    .font(.headline)
                    .lineLimit(2)
                Label("Expired", systemImage: "clock.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 3) {
                    expiredStravaActions(bookmark, displayName: displayName)
                }
            } else {
                HStack(spacing: 12) {
                    Text(displayName)
                        .font(.headline)
                        .lineLimit(2)
                    Spacer()
                    Image(systemName: "clock.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .accessibilityLabel("Expired")
                    expiredStravaActions(bookmark, displayName: displayName)
                }
            }

            HStack(spacing: 10) {
                if let url = URL(string: bookmark.canonicalURL) {
                    Link("View on Strava", destination: url)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func expiredStravaActions(
        _ bookmark: StravaRouteReloadBookmarkV1,
        displayName: String
    ) -> some View {
        stravaReloadButton(routeID: bookmark.routeID, displayName: displayName) {
            stravaCoordinator.reload(bookmark)
        }
        Button(role: .destructive) {
            do {
                try routeLibrary.deleteExpiredStravaBookmark(bookmark)
            } catch {
                errorMessage = String(localized: "The expired route reference could not be deleted safely.")
            }
        } label: {
            Image(systemName: "trash")
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Delete \(displayName)")
    }

    @ViewBuilder
    private func stravaAttribution(
        sourceReference: RouteSourceReferenceV1?,
        deleteAfter: Date?
    ) -> some View {
        HStack(spacing: 10) {
            if let sourceReference,
               let url = URL(string: sourceReference.canonicalURL) {
                Link("View on Strava", destination: url)
            }
            if let deleteAfter {
                Text(
                    "Expires \(deleteAfter.formatted(date: .abbreviated, time: .shortened))"
                )
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func stravaReloadButton(
        routeID: UUID,
        displayName: String,
        action: @escaping () -> Void
    ) -> some View {
        if stravaCoordinator.isReloading(routeID: routeID) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 32, height: 32)
                .accessibilityLabel("Reloading \(displayName) from Strava")
        } else {
            Button(action: action) {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.borderless)
            .disabled(
                !stravaCoordinator.isImportAvailable ||
                    stravaCoordinator.activity.isBusy
            )
            .accessibilityLabel("Reload \(displayName) from Strava")
        }
    }

    @ViewBuilder
    private func routeName(
        _ route: PlannedRouteSummaryV1,
        displayName: String
    ) -> some View {
        if renameInteraction.editingRouteID == route.id {
            TextField(
                "Route name",
                text: Binding(
                    get: { renameInteraction.draftName },
                    set: { renameInteraction.updateDraft($0) }
                )
            )
            .font(.headline)
            .focused($focusedRouteID, equals: route.id)
            .submitLabel(.done)
            .onSubmit { focusedRouteID = nil }
            .simultaneousGesture(TapGesture().onEnded {
                DispatchQueue.main.async { focusedRouteID = route.id }
            })
            .accessibilityLabel("Route name")
            .layoutPriority(1)
        } else {
            Button {
                if let commit = renameInteraction.begin(
                    routeID: route.id,
                    currentName: displayName
                ) {
                    commitRename(commit)
                }
                DispatchQueue.main.async { focusedRouteID = route.id }
            } label: {
                Text(displayName)
                    .font(.headline)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Rename \(displayName)")
            .disabled(routeLibrary.canEditAccountRoute?(route.id) == false)
            .accessibilityHint("Edits this saved route name")
            .layoutPriority(1)
        }
    }

    @ViewBuilder
    private func watchStatusControl(
        _ status: PhoneRouteWatchSyncStateV1,
        route: PlannedRouteSummaryV1,
        displayName: String
    ) -> some View {
        switch status {
        case .ready:
            EmptyView()
        case .transferring:
            EmptyView()
        case .deleting:
            ProgressView()
                .controlSize(.small)
                .frame(width: 32, height: 32)
                .accessibilityLabel("Deleting \(displayName) from Apple Watch")
        case .localOnly:
            EmptyView()
        case .rejected:
            retrySendButton(route, displayName: displayName)
        }
    }

    private func retrySendButton(
        _ route: PlannedRouteSummaryV1,
        displayName: String
    ) -> some View {
        Button {
            finishRenaming()
            focusedRouteID = nil
            do {
                try routeLibrary.retryWatchSync(route)
            } catch {
                errorMessage = error.localizedDescription
            }
        } label: {
            Image(systemName: "arrow.clockwise.circle")
                .foregroundStyle(.red)
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Retry sending \(displayName) to Apple Watch")
    }

    private func transientStatus(
        _ status: PhoneRouteWatchSyncStateV1
    ) -> (label: String, icon: String, color: Color)? {
        switch status {
        case .transferring:
            (String(localized: "Queued"), "clock", .secondary)
        case .deleting:
            (String(localized: "Deleting"), "clock", .secondary)
        case .rejected(let reason):
            (reason == "watch_update_required" ? String(localized: "Update Watch app") : String(localized: "Sync failed"),
             "exclamationmark.triangle.fill", .red)
        case .localOnly, .ready:
            nil
        }
    }

    private func scheduleRenameCommitIfNeeded(focusedRouteID: UUID?) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard self.focusedRouteID == focusedRouteID,
                  let commit = renameInteraction.finishIfFocusMoved(
                    to: self.focusedRouteID
                  ) else {
                return
            }
            commitRename(commit)
        }
    }

    private func finishRenaming() {
        if let commit = renameInteraction.finish() {
            commitRename(commit)
        }
    }

    private func commitRename(_ commit: SavedRouteRenameCommit) {
        guard let route = routeLibrary.routes.first(where: {
            $0.id == commit.routeID
        }) else { return }
        routeLibrary.rename(route, to: commit.proposedName)
    }
}
