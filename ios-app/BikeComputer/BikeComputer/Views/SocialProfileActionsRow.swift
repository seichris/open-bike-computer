import SwiftUI

struct SocialProfileActionsRow: View {
    let profileURL: URL
    let showQRCode: () -> Void

    var body: some View {
        Group {
            ShareLink(item: profileURL) {
                Label("Share my profile", systemImage: "square.and.arrow.up")
                    .labelStyle(.titleAndIcon)
            }
            Button(action: showQRCode) {
                Label("Show my QR code", systemImage: "qrcode")
                    .labelStyle(.titleAndIcon)
            }
        }
        .tint(.blue)
    }
}

struct SocialLoginProviderIcon: View {
    let provider: BicinoUserSession.LoginProvider
    var size: CGFloat = 18

    var body: some View {
        Group {
            switch provider {
            case .apple:
                Image(systemName: "apple.logo")
                    .font(.system(size: size))
                    .foregroundStyle(Color.primary)
            case .google:
                Image(decorative: "GoogleLogo")
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct SocialLoginEmails: View {
    let entries: [BicinoUserSession.LoginEmail]

    var body: some View {
        ForEach(entries) { entry in
            HStack(spacing: 6) {
                SocialLoginProviderIcon(provider: entry.provider, size: 14)
                Text(entry.address)
            }
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(entry.provider == .apple ? Text("Apple email") : Text("Google email"))
            .accessibilityValue(Text(entry.address))
        }
        StravaProfileIdentity()
    }
}

struct SocialRiderSearchRow: View {
    @Binding var username: String
    let search: () -> Void

    var body: some View {
        HStack {
            TextField("@username", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(search)
                .accessibilityLabel("Rider username")
            Button("Search", action: search)
                .fixedSize()
                .buttonStyle(.borderless)
                .disabled(SocialUsername.normalized(username).isEmpty)
        }
    }
}

#Preview("Profile actions") {
    Form {
        SocialProfileActionsRow(profileURL: URL(string: "https://bicino.com/social/profile/preview")!,
            showQRCode: {})
        SocialRiderSearchRow(username: .constant(""), search: {})
    }
}
