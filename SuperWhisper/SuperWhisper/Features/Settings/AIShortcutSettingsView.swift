import SwiftUI

struct AIShortcutSettingsView: View {
    @EnvironmentObject private var settingsService: SettingsService
    @ObservedObject private var shortcutPreferences = AIShortcutPreferences.shared
    @State private var openAIKeyInput = ""
    @State private var anthropicKeyInput = ""
    @State private var credentialStatus = ""
    @State private var credentialError = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.lg) {
                Toggle("Atalhos de IA", isOn: $shortcutPreferences.enabled)
                    .toggleStyle(.switch)
                    .help("Ativa Option+D, Option+T e Option+P no SuperWhisper.")

                if !shortcutPreferences.shortcutStatus.isEmpty {
                    Text(shortcutPreferences.shortcutStatus)
                        .font(AppTypography.caption)
                        .foregroundColor(AppColors.textSecondary)
                        .textSelection(.enabled)
                }

                SectionCard(title: "Chaves de API", icon: "key.fill") {
                    VStack(spacing: AppSpacing.sm) {
                        SecureInputField(label: "OpenAI", placeholder: "sk-…", text: $openAIKeyInput)
                            .help("A mesma chave usada na transcrição.")
                        SecureInputField(label: "Anthropic", placeholder: "sk-ant-…", text: $anthropicKeyInput)
                            .help("Armazenada no Chaves do macOS.")
                        HStack {
                            Button("Salvar chaves") { saveCredentials() }
                            if !credentialStatus.isEmpty {
                                Text(credentialStatus)
                                    .font(AppTypography.caption)
                                    .foregroundStyle(credentialError ? AppColors.error : AppColors.success)
                            }
                            Spacer()
                        }
                    }
                }

                ForEach($shortcutPreferences.actions) { $shortcutAction in
                    AIShortcutActionEditor(shortcutAction: $shortcutAction)
                }
            }
            .padding(AppSpacing.lg)
        }
        .onAppear {
            openAIKeyInput = settingsService.apiKey ?? ""
            anthropicKeyInput = shortcutPreferences.anthropicAPIKey ?? ""
        }
    }

    private func saveCredentials() {
        do {
            try shortcutPreferences.saveAnthropicAPIKey(anthropicKeyInput)
            settingsService.apiKey = openAIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            credentialError = false
            credentialStatus = "Chaves salvas"
        } catch {
            credentialError = true
            credentialStatus = error.localizedDescription
        }
    }
}

private struct AIShortcutActionEditor: View {
    @Binding var shortcutAction: AIShortcutAction

    private var availableEfforts: [String] {
        AIActionClient.availableEfforts(model: shortcutAction.model, anthropic: shortcutAction.anthropic)
    }

    var body: some View {
        SectionCard(title: "Option+\(shortcutAction.id.uppercased())", icon: "keyboard") {
            VStack(alignment: .leading, spacing: AppSpacing.sm) {
                TextField("Nome da ação", text: $shortcutAction.title)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Nome da ação Option+\(shortcutAction.id.uppercased())")
                HStack {
                    Picker("API", selection: $shortcutAction.anthropic) {
                        Text("OpenAI").tag(false)
                        Text("Anthropic").tag(true)
                    }
                    Picker("Resultado", selection: $shortcutAction.outputMode) {
                        Text("Prévia").tag("preview")
                        Text("Substituir").tag("replace")
                        Text("Copiar").tag("copy")
                    }
                }
                HStack {
                    TextField("Modelo", text: $shortcutAction.model)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Modelo da ação")
                    Menu {
                        ForEach(AIActionClient.availableModels(anthropic: shortcutAction.anthropic), id: \.self) { modelID in
                            Button(modelID) { shortcutAction.model = modelID }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Escolher modelo")
                    if !availableEfforts.isEmpty {
                        Picker("Esforço", selection: $shortcutAction.effort) {
                            ForEach(availableEfforts, id: \.self) { effort in
                                Text(effort.isEmpty ? "Padrão do modelo" : effort).tag(effort)
                            }
                        }
                        .fixedSize()
                    }
                }
                Text("Prompt")
                    .font(AppTypography.caption)
                    .foregroundColor(AppColors.textSecondary)
                TextEditor(text: $shortcutAction.prompt)
                    .font(AppTypography.body)
                    .scrollContentBackground(.hidden)
                    .padding(AppSpacing.sm)
                    .frame(minHeight: 105)
                    .background(AppColors.backgroundSecondary)
                    .clipShape(RoundedRectangle(cornerRadius: AppRadius.md))
                    .accessibilityLabel("Prompt da ação Option+\(shortcutAction.id.uppercased())")
                    .help("Use {selection} para o texto selecionado e {clipboard} para a área de transferência.")
            }
        }
        .onChange(of: shortcutAction.anthropic) { _, anthropic in
            shortcutAction.model = AIActionClient.availableModels(anthropic: anthropic).first ?? ""
            normalizeEffort()
        }
        .onChange(of: shortcutAction.model) { _, _ in normalizeEffort() }
    }

    private func normalizeEffort() {
        if !availableEfforts.contains(shortcutAction.effort) {
            shortcutAction.effort = availableEfforts.first ?? ""
        }
    }
}
