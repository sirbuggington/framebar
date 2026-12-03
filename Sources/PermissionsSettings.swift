import SwiftUI

struct PermissionsSettings: View {
    @ObservedObject var permissions: CapturePermissions
    let blocked: CapturePermission?
    let recoveryFolder: URL?

    var body: some View {
        Form {
            if let blocked {
                Section {
                    if permissions.statuses[blocked] == .allowed {
                        Text("Start your capture again when you’re ready. Allow access if macOS asks to renew it.")
                    } else if blocked == .screen {
                        Text("Check screen access, then start your capture again when it’s allowed.")
                    } else {
                        Text("Allow " + blocked.title + " or turn it off in Recording Options, then start your recording again.")
                    }
                    if let recoveryFolder {
                        Text("Framebar kept the partial recording files on this Mac.")
                        Button("Show Recovery Folder…") {
                            NSWorkspace.shared.activateFileViewerSelecting([recoveryFolder])
                        }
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
                            HStack {
                                if permission == .screen {
                                    Button(permissions.checkingScreen ? "Cancel Check" : "Check Access") {
                                        if permissions.checkingScreen { permissions.cancelScreenCheck() }
                                        else { Task { await permissions.verifyScreenAccess() } }
                                    }
                                    .accessibilityLabel(permissions.checkingScreen ? "Cancel screen access check" : "Check screen access")
                                } else if permissions.action(for: permission, status: status) == .request {
                                    Button(permissions.requestingInput == permission ? "Requesting…" : "Request Access") {
                                        Task { await permissions.perform(.request, for: permission) }
                                    }
                                    .disabled(permissions.requestingInput != nil)
                                    .accessibilityLabel("Request Access for " + permission.title)
                                }
                                Button("Open System Settings…") {
                                    Task { await permissions.perform(.settings, for: permission) }
                                }
                                .accessibilityLabel("Open System Settings for " + permission.title)
                            }
                            if permission == .screen && permissions.checkingScreen {
                                Text("Waiting for macOS. If no prompt appears, open System Settings. You can cancel this check and reopen Framebar if it stays here.")
                                    .font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if permission == .screen && status == .denied {
                                Text("Turn on Framebar in System Settings. If it’s already on, quit and reopen this copy, then check again. If macOS still denies access, remove only Framebar from the list and use + to add the copy shown below.")
                                    .font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(Bundle.main.bundleURL.path)
                                    .font(.caption)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if status == .restricted {
                                Text("Access is limited by this Mac’s restrictions.").font(.caption)
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            Section {
                Text("You can start a capture at any time. Check Access tests your screen permission without taking a screenshot or recording.")
                if let message = permissions.settingsError { Text(message).foregroundStyle(.red) }
            }
            .font(.callout)
        }
        .formStyle(.grouped)
        .onAppear { permissions.refresh() }
    }
}
