import SwiftUI
import UserNotifications

/// General settings tab — API key, model, language, behavior toggles.
/// Matches Stitch "General Settings - SuperWhisper" screen.
struct GeneralSettingsView: View {
    @EnvironmentObject var settingsService: SettingsService
    @EnvironmentObject var microphoneGuardService: MicrophoneGuardService
    // The running updater (AppDelegate's): a second, never-started instance made "Check Now" do nothing.
    @EnvironmentObject var updateService: UpdateService
    @State private var apiKeyInput: String = ""
    @State private var isTestingKey: Bool = false
    @State private var keyTestResult: APIKeyTestResult?
    @State private var isKeySaved: Bool = false
    @State private var notificationAuthorization: UNAuthorizationStatus = .notDetermined
    @State private var isEditing: Bool = false
    @State private var testKeyTask: Task<Void, Never>?  // M7: Cancellable task


    /// Whether the user already has a saved API key and is NOT editing
    private var hasStoredKey: Bool {
        settingsService.hasAPIKey && !isEditing
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: AppSpacing.xl) {
                // API Connection Section
                SectionCard(title: "API Connection", icon: "key.fill") {
                    VStack(alignment: .leading, spacing: AppSpacing.md) {

                        if hasStoredKey {
                            // Saved state — show masked key + Change button
                            HStack(spacing: AppSpacing.md) {
                                HStack(spacing: AppSpacing.sm) {
                                    Image(systemName: "checkmark.seal.fill")
                                        .foregroundColor(AppColors.success)
                                    Text("API Key saved securely")
                                        .font(AppTypography.body)
                                        .foregroundColor(AppColors.textPrimary)
                                }

                                Spacer()

                                SecondaryButton("Change API Key", icon: "pencil") {
                                    isEditing = true
                                    apiKeyInput = settingsService.apiKey ?? ""
                                    isKeySaved = false
                                    keyTestResult = nil
                                }
                            }
                        } else {
                            // Editing / new key state
                            SecureInputField(
                                label: "API Key",
                                placeholder: "sk-...",
                                text: $apiKeyInput
                            )

                            HStack(spacing: AppSpacing.md) {
                                PrimaryButton(
                                    isKeySaved ? "✓ Saved" : "Save Key",
                                    icon: isKeySaved ? nil : "checkmark",
                                    isDisabled: apiKeyInput.isEmpty
                                ) {
                                    settingsService.apiKey = apiKeyInput
                                    withAnimation(.easeInOut(duration: 0.3)) {
                                        isKeySaved = true
                                    }
                                    // After a moment, switch to stored view
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                        withAnimation {
                                            isEditing = false
                                        }
                                    }
                                }

                                SecondaryButton("Test Key", icon: "bolt.fill") {
                                    testAPIKey()
                                }

                                if isTestingKey {
                                    ProgressView()
                                        .controlSize(.small)
                                }

                                Spacer()

                                if let result = keyTestResult {
                                    HStack(spacing: AppSpacing.xs) {
                                        Image(systemName: result == .valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        Text(result.message)
                                    }
                                    .font(AppTypography.caption)
                                    .foregroundColor(result == .valid ? AppColors.success : AppColors.error)
                                }

                                // Cancel editing if already had a key
                                if settingsService.hasAPIKey {
                                    Button("Cancel") {
                                        withAnimation {
                                            isEditing = false
                                        }
                                    }
                                    .font(AppTypography.caption)
                                    .foregroundColor(AppColors.textTertiary)
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                // Transcription Section
                SectionCard(title: "Transcription", icon: "translate") {
                    VStack(alignment: .leading, spacing: AppSpacing.md) {

                        HStack(spacing: AppSpacing.lg) {
                            DropdownField(
                                label: "Model",
                                options: TranscriptionModel.allCases,
                                selection: $settingsService.selectedModel
                            )

                            DropdownField(
                                label: "Language",
                                options: TranscriptionLanguage.allCases,
                                selection: $settingsService.selectedLanguage
                            )
                        }

                        VStack(alignment: .leading, spacing: AppSpacing.xs) {
                            Text("Vocabulary")
                                .font(AppTypography.captionMedium)
                                .foregroundColor(AppColors.textSecondary)
                                .help("Names and terms the transcription should spell right, separated by commas")
                            TextEditor(text: $settingsService.vocabularyTerms)
                                .font(AppTypography.caption)
                                .scrollContentBackground(.hidden)
                                .padding(AppSpacing.sm)
                                .frame(minHeight: 90)
                                .background(
                                    RoundedRectangle(cornerRadius: AppRadius.md)
                                        .fill(AppColors.surface)
                                )
                        }
                    }
                }

                // Microphone Section
                SectionCard(title: "Microphone", icon: "mic.fill") {
                    VStack(spacing: AppSpacing.sm) {
                        ToggleRow(
                            "Microphone Guard",
                            description: "Keeps AirPods and other just-connected mics from becoming the default input",
                            icon: "airpodspro",
                            isOn: $microphoneGuardService.isEnabled
                        )

                        Divider().opacity(0.2)

                        HStack(spacing: AppSpacing.md) {
                            Image(systemName: "mic")
                                .font(.system(size: 13))
                                .foregroundColor(AppColors.accent)
                                .frame(width: 20)
                            Text("Preferred input")
                                .font(AppTypography.bodyMedium)
                                .foregroundColor(AppColors.textPrimary)
                                .lineLimit(1)
                                .fixedSize()
                            Spacer(minLength: AppSpacing.md)
                            Picker("", selection: Binding(
                                get: { microphoneGuardService.preferredInputUID },
                                set: { microphoneGuardService.choosePreferredInput(deviceUID: $0) }
                            )) {
                                ForEach(microphoneGuardService.inputDevices, id: \.deviceUID) { inputDevice in
                                    Text(inputDevice.deviceName).tag(inputDevice.deviceUID)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                        .padding(.vertical, AppSpacing.xs)
                    }
                }

                // Behavior Section
                SectionCard(title: "Behavior", icon: "tune") {
                    VStack(spacing: AppSpacing.sm) {

                        ToggleRow(
                            "Auto-paste after transcription",
                            description: "Automatically paste text into your active app",
                            icon: "doc.on.clipboard",
                            isOn: $settingsService.autoPasteEnabled
                        )

                        ToggleRow(
                            "Show notification",
                            description: "Display a notification when transcription is complete",
                            icon: "bell.badge",
                            isOn: $settingsService.showNotification
                        )
                        .onChange(of: settingsService.showNotification) { _, enabled in
                            if enabled { requestNotifications() }
                        }
                        if settingsService.showNotification && notificationAuthorization != .authorized && notificationAuthorization != .provisional {
                            HStack {
                                if notificationAuthorization == .denied {
                                    Text("Notificações bloqueadas no macOS")
                                        .font(AppTypography.caption)
                                    Button("Abrir Ajustes") {
                                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications?id=com.superwhisper.app") {
                                            NSWorkspace.shared.open(url)
                                        }
                                    }
                                } else {
                                    Button("Permitir notificações") { requestNotifications() }
                                }
                            }
                        }

                        ToggleRow(
                            "Play sound on completion",
                            description: "Play a subtle sound when done",
                            icon: "speaker.wave.2",
                            isOn: $settingsService.playSoundOnCompletion
                        )
                    }
                }

                // Startup Section
                SectionCard(title: "Startup", icon: "power") {
                    VStack(spacing: AppSpacing.sm) {

                        ToggleRow(
                            "Launch at Login",
                            description: "Automatically start SuperWhisper when you log in",
                            icon: "arrow.right.circle",
                            isOn: $settingsService.launchAtLogin
                        )

                        ToggleRow(
                            "Show icon in menu bar",
                            description: "When hidden, dictation keeps working. Open SuperWhisper again (Spotlight or Finder) to get back here",
                            icon: "menubar.rectangle",
                            isOn: $settingsService.showMenuBarIcon
                        )
                    }
                }

                // Updates Section
                SectionCard(title: "Updates", icon: "arrow.triangle.2.circlepath") {
                    VStack(spacing: AppSpacing.sm) {

                        HStack {
                            VStack(alignment: .leading, spacing: AppSpacing.xxs) {
                                Text("Automatically check for updates")
                                    .font(AppTypography.bodyMedium)
                                    .foregroundColor(AppColors.textPrimary)
                                    .help("Check once every 24 hours in the background")
                            }

                            Spacer()

                            Toggle("", isOn: Binding(
                                get: { updateService.automaticallyChecksForUpdates },
                                set: { updateService.automaticallyChecksForUpdates = $0 }
                            ))
                            .toggleStyle(.switch)
                            .tint(AppColors.accent)
                        }

                        Divider().opacity(0.2)

                        HStack {
                            Text("Install updates automatically")
                                .font(AppTypography.bodyMedium)
                                .foregroundColor(AppColors.textPrimary)
                                .help("Downloads in the background and installs by itself when no dictation is running; the app reopens in a second")

                            Spacer()

                            Toggle("", isOn: Binding(
                                get: { updateService.automaticallyDownloadsUpdates },
                                set: { updateService.automaticallyDownloadsUpdates = $0 }
                            ))
                            .toggleStyle(.switch)
                            .tint(AppColors.accent)
                        }

                        Divider().opacity(0.2)

                        HStack {
                            VStack(alignment: .leading, spacing: AppSpacing.xxs) {
                                Text("Current version: \(UpdateService.currentVersion)")
                                    .font(AppTypography.bodyMedium)
                                    .foregroundColor(AppColors.textPrimary)
                                Text("Build \(UpdateService.currentBuild)")
                                    .font(AppTypography.caption)
                                    .foregroundColor(AppColors.textTertiary)
                            }

                            Spacer()

                            Button(action: {
                                updateService.checkForUpdates()
                            }) {
                                HStack(spacing: AppSpacing.xs) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11))
                                    Text("Check Now")
                                        .font(AppTypography.captionMedium)
                                }
                                .foregroundColor(AppColors.accent)
                                .padding(.horizontal, AppSpacing.md)
                                .padding(.vertical, AppSpacing.sm)
                                .background(
                                    RoundedRectangle(cornerRadius: AppRadius.md)
                                        .fill(AppColors.accent.opacity(0.15))
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(!updateService.canCheckForUpdates)
                            .opacity(updateService.canCheckForUpdates ? 1.0 : 0.5)
                        }
                    }
                }

                // Bottom padding so content isn't cut off
                Spacer().frame(height: AppSpacing.xl)
            }
            .padding(AppSpacing.xl)
        }
        .onAppear {
            apiKeyInput = settingsService.apiKey ?? ""
            isEditing = !settingsService.hasAPIKey
        }
        .onAppear { refreshNotificationAuthorization() }
        .onDisappear {
            testKeyTask?.cancel()
        }
    }

    // M7: Task is stored and cancelled on view disappear
    private func refreshNotificationAuthorization() {
        UNUserNotificationCenter.current().getNotificationSettings { notificationSettings in
            DispatchQueue.main.async { notificationAuthorization = notificationSettings.authorizationStatus }
        }
    }

    private func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in
            refreshNotificationAuthorization()
        }
    }

    private func testAPIKey() {
        testKeyTask?.cancel()
        isTestingKey = true
        keyTestResult = nil

        let service = TranscriptionService(settingsService: settingsService)
        testKeyTask = Task {
            let result = await service.testAPIKey(apiKeyInput)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                isTestingKey = false
                keyTestResult = result
            }
        }
    }
}
