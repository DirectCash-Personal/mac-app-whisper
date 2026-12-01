import SwiftUI

/// SwiftUI content for the dictation overlay — switches between Recording/Processing/Success states.
struct OverlayContentView: View {
    @EnvironmentObject var appState: AppStateManager
    @EnvironmentObject var settingsService: SettingsService

    var body: some View {
        ZStack {
            // Transparent background (vibrancy comes from NSVisualEffectView)
            Color.clear

            switch appState.currentState {
            case .recording:
                RecordingView()
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))

            case .processing:
                ProcessingView()
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))

            case .success:
                SuccessView()
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))

            case .error(let message):
                ErrorOverlayView(message: message)
                    .transition(.opacity)

            default:
                EmptyView()
            }
        }
        .frame(width: 360, height: 86)
        .animation(AppAnimation.spring, value: appState.currentState)
    }
}

/// Recording state — waveform + timer + cancel/send buttons.
/// Matches Stitch "Recording Overlay (Active State)" screen.
struct RecordingView: View {
    @EnvironmentObject var appState: AppStateManager

    var formattedDuration: String {
        let minutes = Int(appState.recordingDuration) / 60
        let seconds = Int(appState.recordingDuration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    var body: some View {
        HStack(spacing: AppSpacing.md) {
            // Waveform
            WaveformView(
                amplitudes: appState.waveformAmplitudes,
                barCount: 16,
                isAnimating: true
            )
            .frame(width: 100, height: 40)

            // Timer
            Text(formattedDuration)
                .font(AppTypography.timer)
                .foregroundColor(AppColors.textPrimary)
                .monospacedDigit()

            Spacer()

            // Cancel & Send buttons
            HStack(spacing: AppSpacing.md) {
                // Cancel button — discards audio, does NOT send to OpenAI
                VStack(spacing: 4) {
                    Button(action: {
                        NotificationCenter.default.post(name: .cancelRecording, object: nil)
                    }) {
                        ZStack {
                            Circle()
                                .fill(AppColors.error)
                                .frame(width: 40, height: 40)

                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.white)
                                .frame(width: 14, height: 14)
                        }
                    }
                    .buttonStyle(.plain)

                    Text("Cancel")
                        .font(AppTypography.caption)
                        .foregroundColor(AppColors.textTertiary)
                }

                // Send button — stops recording and sends audio to OpenAI
                VStack(spacing: 4) {
                    Button(action: {
                        NotificationCenter.default.post(name: .stopRecording, object: nil)
                    }) {
                        ZStack {
                            Circle()
                                .fill(AppColors.accent)
                                .frame(width: 40, height: 40)

                            Image(systemName: "arrow.up")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.white)
                        }
                    }
                    .buttonStyle(.plain)

                    Text("Send")
                        .font(AppTypography.caption)
                        .foregroundColor(AppColors.textTertiary)
                }
            }
        }
        .padding(.horizontal, AppSpacing.lg)
        .padding(.vertical, AppSpacing.md)
    }
}

/// Processing state — spinner + "Transcribing…" (shows retry info transparently).
/// Matches Stitch "Processing Overlay" screen.
struct ProcessingView: View {
    @EnvironmentObject var appState: AppStateManager

    var body: some View {
        HStack(spacing: AppSpacing.md) {
            ProgressView()
                .controlSize(.regular)
                .tint(AppColors.accent)

            VStack(alignment: .leading, spacing: 2) {
                Text("Transcribing…")
                    .font(AppTypography.headline)
                    .foregroundColor(AppColors.textPrimary)

                if let retryInfo = appState.retryInfo {
                    Text(retryInfo)
                        .font(AppTypography.caption)
                        .foregroundColor(AppColors.textTertiary)
                }
            }
        }
    }
}

/// Success state — checkmark + "Text pasted ✓".
/// Matches Stitch "Success Overlay" screen.
struct SuccessView: View {
    @EnvironmentObject var appState: AppStateManager
    @State private var copied = false

    static func copyRecoveryText(_ text: String, to pasteboard: NSPasteboard, onCopied: () -> Void) throws {
        try PasteService.copyText(text, to: pasteboard)
        onCopied()
    }

    var body: some View {
        HStack(spacing: AppSpacing.sm) {
            Image(systemName: appState.deliveryNeedsCopy ? "doc.text" : "checkmark.circle.fill")
                .foregroundColor(AppColors.success)
            Text(appState.completionMessage)
                .font(AppTypography.caption)
                .fixedSize(horizontal: false, vertical: true)
            if appState.deliveryNeedsCopy {
                Button(copied ? "Copiado" : "Copiar") {
                    do {
                        try Self.copyRecoveryText(appState.transcribedText, to: .general) {
                            copied = true
                            appState.deliveryNeedsCopy = false
                            appState.completionMessage = "Texto copiado"
                            NotificationCenter.default.post(name: .dismissOverlay, object: nil)
                        }
                    } catch {
                        copied = false
                        appState.completionMessage = error.localizedDescription
                    }
                }
                .buttonStyle(.bordered)
            }
            Button {
                NotificationCenter.default.post(name: .dismissOverlay, object: nil)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Fechar aviso")
        }
        .onChange(of: appState.transcribedText) { _, _ in copied = false }
    }
}

/// Error overlay state — auto-dismisses after 5 seconds, with a close button.
/// H9: Uses Task for cancellable auto-dismiss (prevents stale timer firing).
struct ErrorOverlayView: View {
    let message: String
    @State private var autoDismissTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: AppSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 20))
                .foregroundColor(AppColors.error)

            Text(message)
                .font(AppTypography.caption)
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(2)

            Spacer()

            Button(action: {
                autoDismissTask?.cancel()
                NotificationCenter.default.post(name: .dismissOverlay, object: nil)
            }) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(AppColors.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, AppSpacing.lg)
        .onAppear {
            autoDismissTask?.cancel()
            autoDismissTask = Task {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                NotificationCenter.default.post(name: .dismissOverlay, object: nil)
            }
        }
        .onDisappear {
            autoDismissTask?.cancel()
        }
    }
}

// MARK: - Notification Names

extension Notification.Name {
    static let stopRecording = Notification.Name("com.superwhisper.stopRecording")
    static let cancelRecording = Notification.Name("com.superwhisper.cancelRecording")
    static let dismissOverlay = Notification.Name("com.superwhisper.dismissOverlay")
}
