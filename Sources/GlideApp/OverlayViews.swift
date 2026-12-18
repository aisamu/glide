import GlideCore
import Observation
import SwiftUI

@Observable
@MainActor
final class OverlayModel {
    var isExpanded = false
    var isListening = false
    var isWorking = false
    var statusTitle = ""
    var transcript = ""
    var replyText = ""
    var inputText = ""
    var audioLevel: Float = 0
    var pendingCommand: String?
    var pendingReason: String?
    var numberedElements: [ScreenElement] = []
    var annotations: [GuideAnnotation] = []
    var activeMode: DelegationMode = .review
    var lastTierLabel = ""
    var lastTokens = 0
}

struct FloatingPillView: View {
    @Bindable var model: OverlayModel
    var onSubmit: (String) -> Void
    var onToggleVoice: () -> Void
    var onStop: () -> Void
    var onApprove: (String) -> Void
    var onDeny: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var allowEnabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button(action: onToggleVoice) {
                    OrbIndicator(
                        isListening: model.isListening,
                        isWorking: model.isWorking,
                        audioLevel: model.audioLevel
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.isListening ? "Stop listening" : "Start listening")

                if model.isExpanded {
                    TextField("Ask or command Glide…", text: $model.inputText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .onSubmit {
                            let q = model.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !q.isEmpty else { return }
                            model.inputText = ""
                            onSubmit(q)
                        }
                } else {
                    Text(pillCaption)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if !model.lastTierLabel.isEmpty && !model.isWorking {
                    Text("\(model.lastTierLabel) · \(model.lastTokens)t")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                if model.isWorking {
                    Button("Stop", systemImage: "stop.fill", action: onStop)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(pillBackground)
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
            .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
            .onTapGesture {
                model.isExpanded.toggle()
            }

            if !model.transcript.isEmpty && model.isListening {
                Text(model.transcript)
                    .font(.system(size: 12))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 10))
            }

            if let pending = model.pendingCommand {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.pendingReason ?? "Approve action?")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(pending)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(red: 0.91, green: 0.64, blue: 0.29))
                    HStack(spacing: 8) {
                        Button("Allow Once") { onApprove(pending) }
                            .buttonStyle(.borderedProminent)
                            .tint(Color(red: 0.91, green: 0.64, blue: 0.29))
                            .controlSize(.small)
                            .disabled(!allowEnabled)
                        Button("Cancel", action: onDeny)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .task(id: pending) {
                    allowEnabled = false
                    try? await Task.sleep(for: .milliseconds(500))
                    allowEnabled = true
                }
                .padding(10)
                .background(Color.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
            } else if !model.replyText.isEmpty {
                Text(model.replyText)
                    .font(.system(size: 12))
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .frame(width: model.isExpanded ? 380 : 220, alignment: .leading)
        .padding(8)
    }

    private var pillCaption: String {
        if model.isListening { return "Listening…" }
        if model.isWorking { return model.statusTitle.isEmpty ? "Working…" : model.statusTitle }
        return "Glide · \(model.activeMode.displayName)"
    }

    @ViewBuilder
    private var pillBackground: some View {
        if reduceTransparency {
            Color(nsColor: .windowBackgroundColor)
        } else {
            Rectangle().fill(.ultraThinMaterial)
        }
    }
}

struct OrbIndicator: View {
    var isListening: Bool
    var isWorking: Bool
    var audioLevel: Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color: Color = isListening ? .red : (isWorking ? Color(red: 0.91, green: 0.64, blue: 0.29) : .secondary)
        let scale: CGFloat = reduceMotion ? 1.0 : (isListening ? 1.0 + CGFloat(audioLevel) * 0.35 : (isWorking ? 1.15 : 1.0))
        Circle()
            .fill(color)
            .frame(width: 12, height: 12)
            .scaleEffect(scale)
            .animation(.easeOut(duration: 0.14), value: scale)
            .shadow(color: color.opacity(isListening || isWorking ? 0.6 : 0), radius: 6)
    }
}

/// Full-screen click-through canvas for Vimium-style numbered hints and guide annotations.
struct AnnotationsCanvasView: View {
    @Bindable var model: OverlayModel
    var screenOrigin: CGPoint

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(model.numberedElements.prefix(90)) { el in
                let x = el.frame.x - screenOrigin.x
                let y = el.frame.y - screenOrigin.y
                Text("\(el.index)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color(red: 0.91, green: 0.64, blue: 0.29), in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.black.opacity(0.6), lineWidth: 0.75))
                    .position(x: x + 10, y: y + 8)
            }

            ForEach(model.annotations) { ann in
                let x = ann.frame.x - screenOrigin.x
                let y = ann.frame.y - screenOrigin.y
                VStack(alignment: .leading, spacing: 2) {
                    RoundedRectangle(cornerRadius: ann.shape == .ring ? 999 : 8)
                        .strokeBorder(Color(red: 0.91, green: 0.64, blue: 0.29), lineWidth: 3)
                        .frame(width: max(28, ann.frame.width + 10), height: max(28, ann.frame.height + 10))
                        .shadow(color: .black.opacity(0.45), radius: 6)
                    if let note = ann.note, !note.isEmpty {
                        Text(note)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.85), in: Capsule())
                    }
                }
                .position(x: x + ann.frame.width / 2, y: y + ann.frame.height / 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea()
    }
}
