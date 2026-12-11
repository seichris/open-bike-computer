import PhotosUI
import SwiftUI

struct SocialProfileEditor: View {
    @ObservedObject var store: SocialCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var generation: UUID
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
    @State private var latestSave: Task<Void, Never>?
    @State private var error: String?
    @State private var accountError: String?
    @State private var accountActionInProgress = false
    @State private var confirmsDeletion = false
    @State private var setupProfile: SocialProfile?

    init(store: SocialCoordinator) {
        self.store = store
        _generation = State(initialValue: store.session.generation)
        let profile = store.profile
        _name = State(initialValue: profile?.displayName ?? "")
        _username = State(initialValue: profile?.username ?? "")
        _submittedName = State(initialValue: profile?.displayName ?? "")
        _submittedUsername = State(initialValue: profile?.username ?? "")
    }

    private var editableProfile: SocialProfile? {
        guard store.session.generation == generation, let profile = store.profile,
              !profile.needsProfileSetup else { return nil }
        return profile
    }

    var body: some View {
        Form {
            if editableProfile != nil {
                profileDetails
            } else {
                Section("Profile") {
                    if let profile = store.profile, profile.needsProfileSetup {
                        Button("Complete your profile") { setupProfile = profile }
                    }
                    SocialLoginEmails(entries: store.session.loginEmails)
                }
            }
            Section {
                Button("Sign Out") { performAccountAction(saveEdits: true) { try await store.signOut() } }
                Button("Delete Bicino account", role: .destructive) { confirmsDeletion = true }
                    .disabled(store.session.state != .signedIn)
            } footer: {
                Text("Account deletion applies to bicino.com and social riding. It removes shared content and photos. Your private Health workouts and local routes are not deleted.")
                if let accountError { Text(accountError).foregroundStyle(.red) }
            }
            .disabled(savingPhoto)
        }
        .navigationTitle("Your Profile")
        .onChange(of: store.session.generation) { next in
            if next != generation { dismiss() }
        }
        .onChange(of: editableProfile?.id) { _ in
            guard let profile = editableProfile else { return }
            name = profile.displayName
            username = profile.username ?? ""
            submittedName = name
            submittedUsername = username
        }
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
        .sheet(item: $setupProfile) { profile in
            NavigationStack {
                SocialProfileSetupView(store: store, profile: profile, generation: generation)
            }
        }
        .confirmationDialog("Delete your Bicino account and shared data?", isPresented: $confirmsDeletion) {
            Button("Delete account", role: .destructive) {
                performAccountAction(saveEdits: false) { try await store.deleteAccount() }
            }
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

    private func performAccountAction(saveEdits: Bool, _ work: @escaping @MainActor () async throws -> Void) {
        guard !accountActionInProgress, !savingPhoto, store.session.generation == generation else { return }
        if saveEdits {
            save(.name)
            save(.username)
        }
        let inFlightSave = latestSave
        accountActionInProgress = true
        focusedField = nil
        accountError = nil
        Task { @MainActor in
            defer { accountActionInProgress = false }
            await inFlightSave?.value
            guard store.session.generation == generation else { return }
            do { try await work() }
            catch {
                guard store.session.generation == generation, !SocialFailure.isCancellation(error) else { return }
                accountError = error.localizedDescription
            }
        }
    }

    private func save(_ field: Field) {
        guard !accountActionInProgress, let profile = editableProfile else { return }
        let value = field == .name
            ? name.trimmingCharacters(in: .whitespacesAndNewlines) : SocialUsername.normalized(username)
        let submitted = field == .name ? submittedName : submittedUsername
        guard value != submitted else { return }
        guard (field == .name && !value.isEmpty && value.count <= 80)
            || (field == .username && value.range(of: "^[a-z][a-z0-9_]{2,29}$", options: .regularExpression) != nil) else {
            error = field == .name ? String(localized: "Enter a name of 1–80 characters.")
                : String(localized: "Usernames use 3–30 letters, numbers or underscores and start with a letter.")
            return
        }
        if field == .name { submittedName = value } else { submittedUsername = value }
        pendingSaves += 1
        error = nil
        let previousSave = latestSave
        latestSave = Task { @MainActor in
            await previousSave?.value
            defer {
                pendingSaves -= 1
                if pendingSaves == 0 { latestSave = nil }
            }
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
                self.error = String(localized: "Couldn’t save this change. \(error.localizedDescription)")
                store.error = self.error
            }
        }
    }

    private func saveSelectedPhoto() async {
        guard let selected, let profile = editableProfile, !accountActionInProgress else { return }
        savingPhoto = true
        error = nil
        defer { savingPhoto = false }
        do {
            guard let data = try await selected.loadTransferable(type: Data.self) else { throw SocialFailure.invalidResponse }
            try Task.checkCancellation()
            guard store.session.generation == generation, store.profile?.id == profile.id else { throw SocialFailure.accountChanged }
            try await store.setPhoto(data)
        } catch where SocialFailure.isCancellation(error) {
        } catch { self.error = String(localized: "Couldn’t save this photo. \(error.localizedDescription)") }
    }

    private func removePhoto() {
        guard let profile = editableProfile, !accountActionInProgress else { return }
        savingPhoto = true
        error = nil
        Task { @MainActor in
            defer { savingPhoto = false }
            do {
                guard store.session.generation == generation, store.profile?.id == profile.id else {
                    throw SocialFailure.accountChanged
                }
                try await store.removePhoto()
            }
            catch where SocialFailure.isCancellation(error) { }
            catch { self.error = String(localized: "Couldn’t remove this photo. \(error.localizedDescription)") }
        }
    }
}
