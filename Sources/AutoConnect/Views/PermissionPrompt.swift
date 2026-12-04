import SwiftUI

/// What the panel shows in place of the VPN row until the helper is approved.
///
/// The panel is where the connection lives, so it is where the one thing standing between the
/// user and a connection gets asked for, rather than a section buried in Settings. It says what
/// the approval is for before asking, because a permission nobody can explain does not get
/// granted, and it goes away by itself the moment macOS reports the helper enabled.
struct PermissionPrompt: View {
    @ObservedObject private var permission = PrivilegedAccessModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The title introduces the list, so neither repeats the other.
            Text("Allow AutoConnect to:")
                .font(.system(size: 11, weight: .semibold))

            VStack(alignment: .leading, spacing: 6) {
                use(systemImage: "network", title: "Start the VPN")
                use(systemImage: "hand.raised", title: "Block internet while reconnecting")
            }

            if let error = permission.errorMessage {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }

            Button {
                permission.requestApproval()
            } label: {
                // One macOS password prompt, then nothing more: no System Settings, no Terminal.
                Text(permission.isInstalling ? "Waiting for your password…" : "Allow…")
                    .font(.system(size: 11, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(permission.isInstalling)
            .controlSize(.regular)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .onAppear { permission.refresh() }
    }

    private func use(systemImage: String, title: String) -> some View {
        HStack(spacing: 8) {
            // Plain and neutral: colour would make two lines of explanation louder than the
            // button they explain.
            Image(systemName: systemImage)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(title)
                .font(.system(size: 11))
        }
    }
}
