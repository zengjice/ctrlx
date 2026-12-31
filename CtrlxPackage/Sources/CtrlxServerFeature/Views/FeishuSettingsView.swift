#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxServerRuntime
    import AppKit
    import CoreImage.CIFilterBuiltins
    import CtrlxCommon
    import SwiftUI

    @MainActor
    struct FeishuSettingsView: View {
        @Environment(AppCoordinator.self) private var coordinator
        @State private var appID = ""
        @State private var appSecret = ""
        @State private var confirmsUnlink = false

        var body: some View {
            Form {
                if let service = coordinator.feishu {
                    Section {
                        Text("Message the existing Orbie conversation from your personal Feishu chat. Your Mac must be online.")
                        Text("The bound account can operate this Mac through Orbie. Replies may include project and conversation content shared with Feishu.")
                            .font(.caption).foregroundStyle(.secondary)
                        LabeledContent("Connection", value: service.status)
                        LabeledContent("Orbie", value: coordinator.orbie?.availability ?? "Ready")
                        LabeledContent("Account", value: service.state.binding?.ownerID ?? "Not bound")
                        if let issue = service.issue {
                            Text(issue).foregroundStyle(.red).textSelection(.enabled)
                        }
                        HStack {
                            Button("Connect / Retry") { Task { await service.reconnect() } }
                            Button("Disconnect") { Task { await service.disable() } }
                            Button("Unlink…", role: .destructive) { confirmsUnlink = true }
                        }
                    } header: { Text("Orbie · Feishu") }
                    Section("Application") {
                        Button("Register with Feishu") { Task { await service.register() } }
                        if let url = service.registrationURL, let expiry = service.registrationExpiry {
                            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                                if timeline.date < expiry {
                                    if let image = qrImage(url.absoluteString) {
                                        Image(nsImage: image).interpolation(.none).resizable().frame(width: 180, height: 180)
                                            .accessibilityLabel("Feishu application authorization QR code")
                                    }
                                    Link("Open Feishu authorization", destination: url)
                                    Text("Expires \(expiry, style: .relative)").font(.caption)
                                } else {
                                    Text("Authorization expired. Register again.")
                                }
                            }
                        }
                        DisclosureGroup("Use an existing application") {
                            TextField("App ID", text: $appID)
                            SecureField("App Secret", text: $appSecret)
                            Button("Save and Connect") {
                                let secret = appSecret
                                appSecret = ""
                                Task { await service.configure(appID: appID.trimmingCharacters(in: .whitespacesAndNewlines), secret: secret) }
                            }.disabled(appID.isEmpty || appSecret.isEmpty || service.state.binding != nil)
                            Text("Enable the bot, subscribe to im.message.receive_v1 using a persistent connection, and grant direct-message read and send permissions. Use one dedicated application per Mac.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let code = service.pairingCode {
                        Section("Bind your account") {
                            Text("Send this command in a private chat with your bot, then confirm the account here.")
                            Text("/pair " + code).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            if let candidate = service.candidate {
                                Text(candidate.senderId).textSelection(.enabled)
                                Button("Allow This Account to Use Orbie") { Task { await service.confirmPairing() } }
                            }
                            Text("Pairing expires after five minutes. Reconnect to get a new code. Group chats are disabled.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Section("Using the bot") {
                        Text("Send text to Orbie. Quote your request or its reply and send /status to check progress, or /stop to stop waiting. Stopping the wait does not terminate the Agent. Answer questions and approvals in CtrlX.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Orbie is starting. Retry Orbie startup before connecting Feishu.")
                }
            }
            .formStyle(.grouped)
            .disabled(coordinator.feishu?.isConfiguring == true)
            .confirmationDialog("Unlink the Feishu application and account?", isPresented: $confirmsUnlink) {
                Button("Unlink", role: .destructive) { Task { await coordinator.feishu?.unlink() } }
            } message: { Text("The Agent keeps working. Already delivered Feishu messages remain in Feishu.") }
        }

        private func qrImage(_ text: String) -> NSImage? {
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(text.utf8)
            guard
                let output = filter.outputImage,
                let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
            return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }
    }
#endif
