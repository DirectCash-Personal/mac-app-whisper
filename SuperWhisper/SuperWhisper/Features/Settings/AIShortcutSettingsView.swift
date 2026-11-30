import SwiftUI
import Carbon.HIToolbox

struct AIShortcutSettingsView: View {
    @EnvironmentObject private var settingsService: SettingsService
    @ObservedObject private var shortcutPreferences = AIShortcutPreferences.shared
    @State private var openAIKeyInput = ""
    @State private var anthropicKeyInput = ""
    @State private var credentialStatus = ""
    @State private var credentialError = false
    @State private var credentialsExpanded = false
    @State private var expandedActionIDs: Set<String> = []
    @State private var pendingDeletion: AIShortcutAction?
    @State private var activationError = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.lg) {
                HStack {
                    Toggle("Atalhos de IA", isOn: Binding(get: { shortcutPreferences.enabled }, set: setShortcutsEnabled))
                        .toggleStyle(.switch)
                    Spacer()
                    Button("Novo atalho", systemImage: "plus") {
                        let createdID = shortcutPreferences.createAction()
                        expandedActionIDs.insert(createdID)
                    }
                }

                if !activationError.isEmpty {
                    Text(activationError).font(AppTypography.caption).foregroundStyle(AppColors.error)
                }

                if !shortcutPreferences.shortcutStatus.isEmpty {
                    Text(shortcutPreferences.shortcutStatus)
                        .font(AppTypography.caption)
                        .foregroundColor(AppColors.textSecondary)
                        .textSelection(.enabled)
                }

                DisclosureGroup("Chaves de API", isExpanded: $credentialsExpanded) {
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

                ForEach(shortcutPreferences.actions) { shortcutAction in
                    DisclosureGroup(isExpanded: expansionBinding(for: shortcutAction.id)) {
                        AIShortcutActionEditor(shortcutAction: actionBinding(for: shortcutAction), preferences: shortcutPreferences) {
                            pendingDeletion = shortcutAction
                        }
                        .padding(.top, AppSpacing.md)
                    } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(shortcutAction.title.isEmpty ? "Sem nome" : shortcutAction.title)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: AppSpacing.sm)
                            Text(ShortcutRecorderView.displayString(keyCode: shortcutAction.keyCode, modifiers: shortcutAction.modifiers))
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                    }
                    .padding(AppSpacing.md)
                    .background(AppColors.surface, in: RoundedRectangle(cornerRadius: AppRadius.md))
                }
            }
            .padding(AppSpacing.lg)
        }
        .onAppear {
            credentialsExpanded = false
            expandedActionIDs.removeAll()
        }
        .onChange(of: credentialsExpanded) { _, expanded in
            if expanded {
                openAIKeyInput = settingsService.apiKey ?? ""
                anthropicKeyInput = shortcutPreferences.anthropicAPIKey ?? ""
            }
        }
        .alert("Excluir atalho?", isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })) {
            Button("Cancelar", role: .cancel) { pendingDeletion = nil }
            Button("Excluir", role: .destructive) {
                if let deletedAction = pendingDeletion {
                    shortcutPreferences.removeAction(id: deletedAction.id)
                    expandedActionIDs.remove(deletedAction.id)
                }
                pendingDeletion = nil
            }
        } message: {
            Text(pendingDeletion?.title ?? "")
        }
    }

    private func expansionBinding(for shortcutID: String) -> Binding<Bool> {
        Binding(get: { expandedActionIDs.contains(shortcutID) }, set: { expanded in
            if expanded { expandedActionIDs.insert(shortcutID) } else { expandedActionIDs.remove(shortcutID) }
        })
    }

    private func setShortcutsEnabled(_ enabled: Bool) {
        do {
            try shortcutPreferences.setEnabled(enabled, dictationKeyCode: settingsService.hotkeyKeyCode,
                                               dictationModifiers: settingsService.hotkeyModifiers,
                                               customEnabled: settingsService.customShortcutEnabled,
                                               forceF5: settingsService.forceF5DictationKey)
            activationError = ""
        } catch {
            activationError = error.localizedDescription
        }
    }

    private func actionBinding(for shortcutAction: AIShortcutAction) -> Binding<AIShortcutAction> {
        Binding(get: { shortcutPreferences.action(for: shortcutAction.id) ?? shortcutAction }, set: { changedAction in
            guard let actionIndex = shortcutPreferences.actions.firstIndex(where: { $0.id == changedAction.id }) else { return }
            shortcutPreferences.actions[actionIndex] = changedAction
        })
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
    @ObservedObject var preferences: AIShortcutPreferences
    var onDelete: () -> Void
    @EnvironmentObject private var settingsService: SettingsService
    @State private var recordedKeyCode: UInt32 = 0
    @State private var recordedModifiers: UInt32 = 0
    @State private var shortcutError = ""

    private var availableEfforts: [String] {
        AIActionClient.availableEfforts(model: shortcutAction.model, anthropic: shortcutAction.anthropic)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            HStack(alignment: .center, spacing: AppSpacing.md) {
                ShortcutRecorderView(keyCode: $recordedKeyCode, modifiers: $recordedModifiers)
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    Button("Aplicar atalho") { applyShortcut() }
                    if !shortcutError.isEmpty {
                        Text(shortcutError).font(AppTypography.caption).foregroundStyle(AppColors.error)
                    }
                }
            }
            TextField("Nome da ação", text: $shortcutAction.title)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Nome da ação")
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
                .accessibilityLabel("Prompt da ação")
                .help("Use {selection} para o texto selecionado e {clipboard} para a área de transferência.")
            if shortcutAction.isCustom {
                HStack {
                    Spacer()
                    Button("Excluir", role: .destructive, action: onDelete)
                }
            }
        }
        .onAppear {
            recordedKeyCode = shortcutAction.keyCode
            recordedModifiers = shortcutAction.modifiers
        }
        .onChange(of: shortcutAction.anthropic) { _, anthropic in
            shortcutAction.model = AIActionClient.availableModels(anthropic: anthropic).first ?? ""
            normalizeEffort()
        }
        .onChange(of: shortcutAction.model) { _, _ in normalizeEffort() }
    }

    private func applyShortcut() {
        if settingsService.customShortcutEnabled && recordedKeyCode == settingsService.hotkeyKeyCode && recordedModifiers == settingsService.hotkeyModifiers {
            shortcutError = "Combinação já usada pela transcrição."
            return
        }
        if settingsService.forceF5DictationKey && recordedKeyCode == 96 && recordedModifiers == 0 {
            shortcutError = "F5 está reservado para a transcrição."
            return
        }
        do {
            try preferences.updateShortcut(id: shortcutAction.id, keyCode: recordedKeyCode, modifiers: recordedModifiers)
            shortcutError = ""
        } catch {
            shortcutError = error.localizedDescription
        }
    }

    private func normalizeEffort() {
        if !availableEfforts.contains(shortcutAction.effort) {
            shortcutAction.effort = availableEfforts.first ?? ""
        }
    }
}
