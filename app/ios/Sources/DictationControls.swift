import AVFoundation
import SwiftUI

/// Keep the microphone mounted throughout a press, even while the other controls change.
struct DictationControls: View {
    let voice: VoiceDraft
    @Binding var draft: String
    var showsTitle = false
    @Environment(\.scenePhase) private var scene
    @GestureState private var pressing = false
    @State private var pressedAt: Date?
    @AppStorage("PCodeSpeechCleanup") private var cleanup = true

    var body: some View {
        HStack(spacing: 8) {
            if voice.active {
                Button("Cancel dictation", systemImage: "xmark.circle", action: voice.cancel)
                    .labelStyle(.iconOnly)
                if voice.listening {
                    HStack(spacing: 2) {
                        ForEach(0..<16, id: \.self) { index in
                            let level = voice.levels.indices.contains(index) ? voice.levels[index] : 0
                            Capsule().frame(maxWidth: 4).frame(height: 3 + 22 * CGFloat(level))
                        }
                    }
                    .foregroundStyle(.red)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Listening")
                    // Only the user can turn Voice Isolation on; iOS then remembers it for Pcode.
                    Button("Microphone mode", systemImage: "person.wave.2") {
                        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
                    }
                    .labelStyle(.iconOnly)
                    Toggle("Clean up dictation", systemImage: "wand.and.stars", isOn: $cleanup)
                        .toggleStyle(.button).labelStyle(.iconOnly)
                } else {
                    ProgressView()
                    Text(voice.phase == .preparing ? "Preparing…" : "Finishing…").font(.caption)
                    Spacer(minLength: 0)
                }
            }
            HStack {
                Image(systemName: voice.active ? "checkmark.circle.fill" : "mic.fill")
                    .font(voice.active ? .title : .title3)
                    .frame(width: 36, height: 40)
                if showsTitle && !voice.active { Text("Dictate") }
            }
            .foregroundStyle(.tint)
            .opacity(voice.active && !voice.listening ? 0.4 : 1)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($pressing) { _, pressing, _ in pressing = true }
                .onChanged { value in
                    guard pressedAt == nil else { return }
                    pressedAt = value.time
                    toggle()
                }
                .onEnded { value in
                    defer { pressedAt = nil }
                    guard let pressedAt, value.time.timeIntervalSince(pressedAt) >= 0.35 else { return }
                    if voice.listening { toggle() }
                    else if voice.phase == .preparing { voice.cancel() }
                })
            .onChange(of: pressing) {
                // A scroll or system gesture can take the touch without delivering onEnded.
                if !pressing, pressedAt != nil {
                    pressedAt = nil
                    voice.interrupt()
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(voice.active ? "Finish dictation" : "Dictate")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { toggle() }
        }
        .buttonStyle(.borderless)
        .onDisappear { voice.cancel() }
        .onChange(of: scene) { _, phase in
            if phase == .background { voice.interrupt() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                voice.interrupt()
            }
        }
    }

    private func toggle() {
        if !voice.active { voice.start(draft: $draft) }
        else if voice.listening {
            Task { await voice.finish(cleanup: cleanup) { _ in draft = voice.preview(draft) } }
        }
    }
}
