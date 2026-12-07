import PhotosUI
import SwiftUI

struct SocialProfileEditor: View {
    @ObservedObject var store: SocialCoordinator
    let profile: SocialProfile?
    private enum Field { case name, username }
    @FocusState private var focusedField: Field?
    @State private var previousField: Field?
    @State private var name: String
    @State private var username: String
    @State private var submittedName: String
    @State private var submittedUsername: String
    @State private var selected: PhotosPickerItem?
    @State private var savingPhoto = false
    @State private var pendingSaves = 0
    @State private var error: String?
    @State private var accountError: String?
    @State private var accountActionInProgress = false
    @State private var confirmsDeletion = false

    init(store: SocialCoordinator, profile: SocialProfile?) {
        self.store = store
        self.profile = profile
        _name = State(initialValue: profile?.displayName ?? "")
        _username = State(initialValue: profile?.username ?? "")
        _submittedName = State(initialValue: profile?.displayName ?? "")
        _submittedUsername = State(initialValue: profile?.username ?? "")
    }

    var body: some View {
        Form {
            if let profile, !profile.needsProfileSetup {
                profileDetails
            } else {
                Section("Profile") {
                    if let profile {
                        NavigationLink("Complete your profile") {
                            SocialProfileSetupView(store: store, profile: profile, generation: store.session.generation)
                        }
                    }
                    SocialLoginEmails(entries: store.session.loginEmails)
                }
            }
            Section {
                Button("Sign Out") { performAccountAction { try await store.signOut() } }
                Button("Delete Bicino account", role: .destructive) { confirmsDeletion = true }
                    .disabled(store.profile == nil)
            } footer: {
                Text("Account deletion applies to bicino.com and social riding. It removes shared content and photos. Your private Health workouts and local routes are not deleted.")
                if let accountError { Text(accountError).foregroundStyle(.red) }
            }
            .disabled(pendingSaves > 0 || savingPhoto)
        }
        .navigationTitle("Your Profile")
        .onChange(of: focusedField) { next in
            if let previousField { save(previousField) }
            previousField = next
        }
        .onSubmit { focusedField = focusedField == .name ? .username : nil }
        .onDisappear {
            save(.name)
            save(.username)
        }
        .task(id: selected) { await saveSelectedPhoto() }
        .disabled(accountActionInProgress)
        .overlay { if accountActionInProgress { ProgressView() } }
        .confirmationDialog("Delete your Bicino account and shared data?", isPresented: $confirmsDeletion) {
            Button("Delete account", role: .destructive) { performAccountAction { try await store.deleteAccount() } }
        }
    }

    private var profileDetails: some View {
        Section {
            TextField("Display name", text: $name)
                .textContentType(.name)
                .focused($focusedField, equals: .name)
                .submitLabel(.next)
            TextField("Username", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .username)
                .submitLabel(.done)
            SocialLoginEmails(entries: store.session.loginEmails)
            HStack {
                if store.capabilities.media {
                    PhotosPicker("Choose photo", selection: $selected, matching: .images)
                }
                Button("Remove photo", role: .destructive, action: removePhoto)
                    .disabled(store.profile?.avatarID == nil)
            }
            .buttonStyle(.borderless)
            .disabled(savingPhoto)
            if let avatar = store.profile?.avatarID, let image = store.photos[avatar] {
                HStack {
                    Spacer()
                    SocialProfilePortrait(profile: store.profile, image: image, size: 120)
                    Spacer()
                }
            }
        } header: {
            Text("Profile")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Your name and photo are visible to riders who look up your exact profile, friends, and accepted ride members. Your location stays private until you share it in a ride.")
                Text(pendingSaves > 0 || savingPhoto ? "Saving…" : "Changes save automatically.")
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
    }

    private func performAccountAction(_ work: @escaping @MainActor () async throws -> Void) {
        guard !accountActionInProgress, pendingSaves == 0, !savingPhoto else { return }
        let nameSave = save(.name)
        let usernameSave = save(.username)
        accountActionInProgress = true
        accountError = nil
        let generation = store.session.generation
        Task { @MainActor in
            defer { accountActionInProgress = false }
            await nameSave?.value
            await usernameSave?.value
            guard store.session.generation == generation else { return }
            do { try await work() }
            catch {
                guard store.session.generation == generation, !SocialFailure.isCancellation(error) else { return }
                accountError = error.localizedDescription
            }
        }
    }

    @discardableResult
    private func save(_ field: Field) -> Task<Void, Never>? {
        guard !accountActionInProgress, let profile, !profile.needsProfileSetup, store.profile?.id == profile.id else {
            return nil
        }
        let value = field == .name
            ? name.trimmingCharacters(in: .whitespacesAndNewlines) : SocialUsername.normalized(username)
        let submitted = field == .name ? submittedName : submittedUsername
        guard value != submitted else { return nil }
        guard (field == .name && !value.isEmpty && value.count <= 80)
            || (field == .username && value.range(of: "^[a-z][a-z0-9_]{2,29}$", options: .regularExpression) != nil) else {
            error = field == .name ? "Enter a name of 1–80 characters."
                : "Usernames use 3–30 letters, numbers or underscores and start with a letter."
            return nil
        }
        if field == .name { submittedName = value } else { submittedUsername = value }
        let generation = store.session.generation
        pendingSaves += 1
        error = nil
        return Task { @MainActor in
            defer { pendingSaves -= 1 }
            do {
                guard store.session.generation == generation, store.profile?.id == profile.id else {
                    throw SocialFailure.accountChanged
                }
                if field == .name { try await store.saveProfileName(value) }
                else { try await store.saveProfileUsername(value) }
            } catch {
                if field == .name, submittedName == value { submittedName = store.profile?.displayName ?? "" }
                if field == .username, submittedUsername == value { submittedUsername = store.profile?.username ?? "" }
                guard store.session.generation == generation, !SocialFailure.isCancellation(error) else { return }
                self.error = "Couldn’t save this change. \(error.localizedDescription)"
                store.error = self.error
            }
        }
    }

    private func saveSelectedPhoto() async {
        guard let selected, let profile, !accountActionInProgress else { return }
        savingPhoto = true
        error = nil
        let generation = store.session.generation
        defer { savingPhoto = false }
        do {
            guard let data = try await selected.loadTransferable(type: Data.self) else { throw SocialFailure.invalidResponse }
            try Task.checkCancellation()
            guard store.session.generation == generation, store.profile?.id == profile.id else { throw SocialFailure.accountChanged }
            try await store.setPhoto(data)
        } catch where SocialFailure.isCancellation(error) {
        } catch { self.error = "Couldn’t save this photo. \(error.localizedDescription)" }
    }

    private func removePhoto() {
        guard let profile, store.profile?.id == profile.id, !accountActionInProgress else { return }
        savingPhoto = true
        error = nil
        let generation = store.session.generation
        Task { @MainActor in
            defer { savingPhoto = false }
            do {
                guard store.session.generation == generation, store.profile?.id == profile.id else {
                    throw SocialFailure.accountChanged
                }
                try await store.removePhoto()
            }
            catch where SocialFailure.isCancellation(error) { }
            catch { self.error = "Couldn’t remove this photo. \(error.localizedDescription)" }
        }
    }
}
