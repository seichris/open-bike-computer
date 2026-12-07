import Foundation

@MainActor
final class SocialCapabilityController {
    private(set) var capabilities = SocialCapabilities()
    private var friendSharingRevision = UUID()

    private let isSignedIn: @MainActor () -> Bool
    private let currentGeneration: @MainActor () -> UUID
    private let currentOwner: @MainActor () -> String?
    private let onCapabilitiesChanged: @MainActor (SocialCapabilities) -> Void
    private let clearPhotos: @MainActor () -> Void
    private let stopGroupSharing: @MainActor () async -> Void
    private let resetGroupRide: @MainActor () -> Void
    private let startFriendLive: @MainActor (String) -> Void
    private let stopFriendLive: @MainActor () async -> Void

    init(
        isSignedIn: @escaping @MainActor () -> Bool,
        currentGeneration: @escaping @MainActor () -> UUID,
        currentOwner: @escaping @MainActor () -> String?,
        onCapabilitiesChanged: @escaping @MainActor (SocialCapabilities) -> Void = { _ in },
        clearPhotos: @escaping @MainActor () -> Void,
        stopGroupSharing: @escaping @MainActor () async -> Void,
        resetGroupRide: @escaping @MainActor () -> Void,
        startFriendLive: @escaping @MainActor (String) -> Void,
        stopFriendLive: @escaping @MainActor () async -> Void
    ) {
        self.isSignedIn = isSignedIn
        self.currentGeneration = currentGeneration
        self.currentOwner = currentOwner
        self.onCapabilitiesChanged = onCapabilitiesChanged
        self.clearPhotos = clearPhotos
        self.stopGroupSharing = stopGroupSharing
        self.resetGroupRide = resetGroupRide
        self.startFriendLive = startFriendLive
        self.stopFriendLive = stopFriendLive
    }

    func reset() {
        friendSharingRevision = UUID()
        if capabilities != SocialCapabilities() {
            capabilities = SocialCapabilities()
            onCapabilitiesChanged(capabilities)
        }
    }

    func applyHTTP(_ incoming: SocialCapabilities, generation expected: UUID) async -> SocialCapabilities? {
        guard expected == currentGeneration(), isSignedIn() else { return nil }
        update(incoming)
        if !incoming.groups {
            await stopGroupSharing()
            guard expected == currentGeneration(), isSignedIn() else { return nil }
            if !capabilities.groups { resetGroupRide() }
        }
        if capabilities.friendSharing, let owner = currentOwner() {
            startFriendLive(owner)
        } else {
            await stopFriendLive()
        }
        guard expected == currentGeneration(), isSignedIn() else { return nil }
        return capabilities
    }

    func applyLiveSnapshot(_ incoming: SocialCapabilities) {
        guard isSignedIn(), capabilities != incoming else { return }
        let expected = currentGeneration()
        let friendSharingChanged = capabilities.friendSharing != incoming.friendSharing
        update(incoming)
        guard friendSharingChanged else { return }
        if incoming.friendSharing {
            if let owner = currentOwner() { startFriendLive(owner) }
        } else {
            let revision = friendSharingRevision
            Task { @MainActor [weak self] in
                guard let self, self.currentGeneration() == expected, self.isSignedIn(),
                      self.friendSharingRevision == revision, !self.capabilities.friendSharing else { return }
                await self.stopFriendLive()
            }
        }
    }

    private func update(_ incoming: SocialCapabilities) {
        if capabilities.friendSharing != incoming.friendSharing { friendSharingRevision = UUID() }
        if capabilities != incoming {
            capabilities = incoming
            onCapabilitiesChanged(incoming)
        }
        if !incoming.media { clearPhotos() }
    }
}
