import SwiftUI
import DTelecomRTC

@main
struct RoomsApp: App {
    var body: some Scene {
        WindowGroup { JoinView() }
    }
}

private struct JoinedRoom {
    let room: Room
    let name: String
    let role: RoomRole
    let encrypted: Bool
}

struct JoinView: View {
    @State private var link = ""
    @State private var name = ""
    @State private var encrypted = false
    @State private var key = ""
    @State private var issue: String?
    @State private var scanning = false
    @State private var joining: Task<Void, Never>?
    @State private var session: JoinedRoom?

    var body: some View {
        NavigationStack {
            if let session {
                MeetingView(room: session.room, name: session.name, role: session.role, encrypted: session.encrypted) {
                    self.session = nil
                }
            } else {
                Form {
                    Section("Meet or Live invite") {
                        TextField("Paste an invite link", text: $link)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .accessibilityIdentifier("invite")
                        Button { scanning = true } label: { Label("Scan QR", systemImage: "qrcode.viewfinder") }
                    }.disabled(joining != nil)
                    Section {
                        TextField("Your name", text: $name).accessibilityIdentifier("identity")
                        Toggle("End-to-end encrypted media", isOn: $encrypted)
                            .onChange(of: encrypted) { if !$0 { key = "" } }
                        if encrypted {
                            SecureField("Shared media key", text: $key)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                        }
                    }.disabled(joining != nil)
                    if let issue { Text(issue).foregroundStyle(.red) }
                    Section {
                        Button(joining == nil ? "Join room" : "Joining…") { join() }
                            .disabled(joining != nil || link.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (encrypted && key.isEmpty))
                        if joining != nil { Button("Cancel", role: .cancel) { joining?.cancel() } }
                    }
                }
                .navigationTitle("Join a room")
                .sheet(isPresented: $scanning) {
                    InviteScanner { value in
                        do {
                            _ = try RoomInvite(value)
                            link = value
                            issue = nil
                        } catch {
                            issue = error.localizedDescription
                        }
                        scanning = false
                    }
                }
            }
        }
    }

    private func join() {
        guard joining == nil else { return }
        issue = nil
        joining = Task { @MainActor in
            defer { joining = nil }
            let room = Room()
            do {
                let invite = try RoomInvite(link)
                let admission = try await invite.admission(name: name)
                try Task.checkCancellation()
                if encrypted { try room.setEncryptionKey(key) }
                try await withTaskCancellationHandler {
                    try await room.connect(url: admission.wsUrl, token: admission.token, fallbackURLs: admission.fallbackUrls ?? [])
                } onCancel: {
                    Task { @MainActor in await room.disconnect() }
                }
                try Task.checkCancellation()
                key = ""
                session = JoinedRoom(room: room, name: invite.room, role: admission.role, encrypted: encrypted)
            } catch {
                await room.disconnect()
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}
