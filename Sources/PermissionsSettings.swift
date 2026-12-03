import SwiftUI

struct PermissionsSettings: View {
    @ObservedObject var permissions: CapturePermissions
    let blocked: CapturePermission?

    var body: some View {
        Form {
            if let blocked {
                Section {
                    if permissions.statuses[blocked] == .allowed {
                        Text("Start your capture again when you’re ready. Allow access if macOS asks to renew it.")
                    } else if blocked == .screen {
                        Text("Allow Framebar to capture your screen, then start your capture again.")
                    } else {
                        Text("Allow " + blocked.title + " or turn it off in Recording Options, then start your recording again.")
                    }
                }
            }
            Section("Capture access") {
                ForEach(CapturePermission.allCases, id: \.self) { permission in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(permission.title).fontWeight(.medium)
                            Spacer()
                            if let status = permissions.statuses[permission] {
                                Text(status.rawValue)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel(permission.title + " access: " + status.rawValue)
                            }
                        }
                        Text(permission.scope)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let status = permissions.statuses[permission] {
                            let action = permissions.action(for: permission, status: status)
                            let title = action == .request ? "Request Access" : "Open System Settings…"
                            Button(permissions.requesting == permission ? "Requesting…" : title) {
                                Task { await permissions.perform(action, for: permission) }
                            }
                            .disabled(permissions.requesting != nil)
                            .accessibilityLabel(title + " for " + permission.title)
                            if status == .restricted {
                                Text("Access is limited by this Mac’s restrictions.").font(.caption)
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            Section {
                Text("In System Settings → Privacy & Security, turn on Framebar in the matching list. If it’s missing from Screen & System Audio Recording, use the + button to add it.")
                Text("If macOS asks, finish any recording, then quit and reopen Framebar. macOS may ask again after a local rebuild or when screen access needs renewal.")
                if let message = permissions.settingsError { Text(message).foregroundStyle(.red) }
                Button("Refresh Status") { permissions.refresh() }
            }
            .font(.callout)
        }
        .formStyle(.grouped)
        .onAppear { permissions.refresh() }
    }
}
