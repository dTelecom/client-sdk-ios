import AVFoundation
import DTelecomRTC
import SwiftUI

private struct ChatLine: Identifiable {
    let id = UUID()
    let sender: String
    let text: String
}

struct MeetingView: View {
    @ObservedObject var room: Room
    let name: String
    let role: RoomRole
    let encrypted: Bool
    let onLeave: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var issue: String?
    @State private var busy = false
    @State private var leaving = false
    @State private var frontCamera = true
    @State private var restoreCamera = false
    @State private var cameraTransition: Task<Void, Never>?
    @State private var outputName = RTCAudioRoute.currentOutputs.map(\.portName).joined(separator: ", ")
    @State private var draft = ""
    @State private var chat: [ChatLine] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("\(role.rawValue.capitalized) · \(String(describing: room.connectionState).capitalized)")
                    if encrypted { Image(systemName: "lock.fill").accessibilityLabel("Media encryption enabled") }
                    Spacer()
                    Button("Leave room", role: .destructive, action: leave)
                        .disabled(leaving)
                }
                if let warning = issue ?? room.lastEncryptionError ?? room.lastError {
                    Text(warning).foregroundStyle(.red)
                }
                if role != .viewer && room.localParticipant?.canPublish == true {
                    HStack {
                        Button(room.microphoneEnabled ? "Mute mic" : "Start mic") {
                            perform {
                                if !room.microphoneEnabled { try await requestPermission(.audio) }
                                try await room.setMicrophoneEnabled(!room.microphoneEnabled)
                            }
                        }
                        Button(room.cameraEnabled ? "Stop camera" : "Start camera") {
                            perform {
                                if !room.cameraEnabled { try await requestPermission(.video) }
                                try await room.setCameraEnabled(!room.cameraEnabled)
                            }
                        }
                        if room.cameraEnabled {
                            Button("Flip camera") { perform { try await room.switchCamera(); frontCamera.toggle() } }
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(controlsDisabled)
                }
                HStack {
                    Image(systemName: "speaker.wave.2")
                    Text(outputName).font(.subheadline)
                    Spacer()
                    RTCAudioRoutePicker().frame(width: 44, height: 44).accessibilityLabel("Audio outputs")
                }
                if let local = room.localParticipant {
                    ParticipantTile(room: room, participant: local, local: true, mirror: frontCamera)
                }
                ForEach(room.participants, id: \.id) { participant in
                    ParticipantTile(room: room, participant: participant, local: false, mirror: false)
                }
                Divider()
                Text("Room chat").font(.headline)
                ForEach(chat) { line in
                    VStack(alignment: .leading) {
                        Text(line.sender).font(.caption).foregroundStyle(.secondary)
                        Text(line.text)
                    }
                }
                if room.localParticipant?.canPublishData == true {
                    HStack {
                        TextField("Message", text: $draft).textFieldStyle(.roundedBorder)
                        Button("Send") {
                            let text = draft
                            perform {
                                let data = try JSONEncoder().encode(ChatMessage(text))
                                try await room.send(data: data, topic: ChatMessage.topic)
                                chat.append(ChatLine(sender: "You", text: text))
                                if draft == text { draft = "" }
                            }
                        }.disabled(controlsDisabled || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }.padding()
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            room.onData = { message in
                if let text = ChatMessage.read(message.data, topic: message.topic) {
                    let name = message.sender?.displayName ?? "Participant"
                    chat.append(ChatLine(sender: name, text: text))
                }
            }
        }
        .onDisappear { room.onData = nil }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            outputName = RTCAudioRoute.currentOutputs.map(\.portName).joined(separator: ", ")
        }
        .onChange(of: phase) { next in
            let previous = cameraTransition
            cameraTransition = Task { @MainActor in
                await previous?.value
                guard !leaving, room.connectionState == .connected else { return }
                do {
                    if next == .background && room.cameraEnabled {
                        try await room.setCameraEnabled(false)
                        restoreCamera = true
                    } else if next == .active && restoreCamera {
                        restoreCamera = false
                        try await room.setCameraEnabled(true)
                    }
                } catch { issue = error.localizedDescription }
            }
        }
    }

    private var controlsDisabled: Bool { busy || leaving || room.connectionState != .connected }
    private func perform(_ body: @escaping @MainActor () async throws -> Void) {
        guard !controlsDisabled else { return }
        busy = true
        issue = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await body() } catch { issue = error.localizedDescription }
        }
    }
    private func leave() {
        guard !leaving else { return }
        leaving = true
        Task { @MainActor in
            await cameraTransition?.value
            await room.disconnect()
            onLeave()
        }
    }

    private func requestPermission(_ type: AVMediaType) async throws {
        guard await AVCaptureDevice.requestAccess(for: type) else {
            let source = type == .video ? "camera" : "microphone"
            throw NSError(domain: "Rooms", code: 1, userInfo: [NSLocalizedDescriptionKey: "Enable \(source) access in Settings to publish."])
        }
    }
}

private extension RoomParticipant {
    var displayName: String { name.isEmpty ? identity : name }
}

private struct ParticipantTile: View {
    @ObservedObject var room: Room
    let participant: RoomParticipant
    let local: Bool
    let mirror: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(participant.displayName + (local ? " (you)" : "")).font(.headline)
                if participant.isSpeaking { Image(systemName: "waveform").accessibilityLabel("Speaking") }
            }
            ForEach(participant.publications.filter { !$0.muted && ($0.source == .camera || $0.source == .screenShare) }, id: \.id) { publication in
                if publication.source == .screenShare { Text("Shared screen").font(.caption) }
                RoomVideoTrackView(room: room, publicationID: publication.id,
                                   mirror: local && mirror && publication.source == .camera,
                                   fill: publication.source == .camera)
                .aspectRatio(16 / 9, contentMode: .fit)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding().frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}
