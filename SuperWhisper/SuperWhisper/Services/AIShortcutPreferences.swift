import Foundation
import Combine
import Security
import Carbon.HIToolbox

struct AIShortcutAction: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var prompt: String
    var model: String
    var effort: String
    var anthropic: Bool
    var outputMode: String
    var keyCode: UInt32
    var modifiers: UInt32

    var isCustom: Bool { !["d", "t", "p"].contains(id) }

    init(id: String, title: String, prompt: String, model: String, effort: String,
         anthropic: Bool, outputMode: String, keyCode: UInt32? = nil, modifiers: UInt32? = nil) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.model = model
        self.effort = effort
        self.anthropic = anthropic
        self.outputMode = outputMode
        self.keyCode = keyCode ?? Self.legacyKeyCodes[id] ?? 0
        self.modifiers = modifiers ?? (Self.legacyKeyCodes[id] == nil ? 0 : UInt32(optionKey))
    }

    private static let legacyKeyCodes: [String: UInt32] = ["d": 2, "t": 17, "p": 35]
    private enum CodingKeys: String, CodingKey {
        case id, title, prompt, model, effort, anthropic, outputMode, keyCode, modifiers
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(String.self, forKey: .id),
                  title: try values.decode(String.self, forKey: .title),
                  prompt: try values.decode(String.self, forKey: .prompt),
                  model: try values.decode(String.self, forKey: .model),
                  effort: try values.decode(String.self, forKey: .effort),
                  anthropic: try values.decode(Bool.self, forKey: .anthropic),
                  outputMode: try values.decode(String.self, forKey: .outputMode),
                  keyCode: try values.decodeIfPresent(UInt32.self, forKey: .keyCode),
                  modifiers: try values.decodeIfPresent(UInt32.self, forKey: .modifiers))
    }

    static func isValidGlobalShortcut(keyCode: UInt32, modifiers: UInt32) -> Bool {
        let requiredModifier = UInt32(cmdKey | controlKey | optionKey)
        let allowedModifiers = requiredModifier | UInt32(shiftKey)
        return keyCode <= UInt16.max && modifiers & requiredModifier != 0 && modifiers & ~allowedModifiers == 0
    }

    static let initialActions = ["d", "t", "p"].map { shortcutID in
        AIShortcutAction(id: shortcutID, title: "Ação \(shortcutID.uppercased())", prompt: "",
                         model: "gpt-6.2-sol", effort: "low", anthropic: false, outputMode: "preview")
    }
}

final class AIShortcutPreferences: ObservableObject {
    static let shared = AIShortcutPreferences()

    @Published var shortcutStatus = ""
    @Published private(set) var isRecordingShortcut = false
    @Published private(set) var recordingOwnerID: UUID?

    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: "SW_AIShortcutsEnabled") }
    }
    @Published var actions: [AIShortcutAction] {
        didSet {
            guard let encodedActions = try? JSONEncoder().encode(actions),
                  let encodedString = String(data: encodedActions, encoding: .utf8) else { return }
            defaults.set(encodedString, forKey: "SW_AIShortcutActions")
        }
    }

    private let defaults: UserDefaults
    private static let keychainService = "com.superwhisper.app.ai-shortcuts"
    private static let keychainAccount = "anthropic-api-key"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: "SW_AIShortcutsEnabled")
        let savedActions = defaults.string(forKey: "SW_AIShortcutActions")?.data(using: .utf8)
            .flatMap { try? JSONDecoder().decode([AIShortcutAction].self, from: $0) } ?? []
        actions = AIShortcutAction.initialActions.map { initialAction in
            savedActions.first { $0.id == initialAction.id } ?? initialAction
        }
        var knownIDs = Set(actions.map(\.id))
        actions.append(contentsOf: savedActions.filter { knownIDs.insert($0.id).inserted })
        if enabled {
            let dictationKeyCode = UInt32(clamping: defaults.object(forKey: "SW_HotkeyKeyCode") as? Int ?? 2)
            let dictationModifiers = UInt32(clamping: defaults.object(forKey: "SW_HotkeyModifiers") as? Int ?? Int(controlKey))
            let customEnabled = defaults.object(forKey: "SW_CustomShortcutEnabled") as? Bool ?? true
            let forceF5 = defaults.object(forKey: "SW_ForceF5DictationKey") as? Bool ?? true
            let conflicts = conflictingDictationActions(keyCode: dictationKeyCode, modifiers: dictationModifiers,
                                                       customEnabled: customEnabled, forceF5: forceF5)
            if !conflicts.isEmpty {
                shortcutStatus = ShortcutValidationError.dictationConflicts(conflicts.map(\.title)).localizedDescription
            }
        }
    }

    func beginRecording(ownerID: UUID) {
        if !isRecordingShortcut { isRecordingShortcut = true }
        recordingOwnerID = ownerID
    }

    func endRecording(ownerID: UUID) {
        guard recordingOwnerID == ownerID else { return }
        recordingOwnerID = nil
        isRecordingShortcut = false
    }

    static func actionConflictsWithDictation(action: AIShortcutAction, keyCode: UInt32, modifiers: UInt32,
                                            customEnabled: Bool, forceF5: Bool) -> Bool {
        guard action.keyCode != 0 || action.modifiers != 0 else { return false }
        return (customEnabled && action.keyCode == keyCode && action.modifiers == modifiers) ||
            (forceF5 && action.keyCode == 96 && action.modifiers == 0)
    }

    func conflictingDictationActions(keyCode: UInt32, modifiers: UInt32, customEnabled: Bool, forceF5: Bool) -> [AIShortcutAction] {
        actions.filter {
            Self.actionConflictsWithDictation(action: $0, keyCode: keyCode, modifiers: modifiers,
                                             customEnabled: customEnabled, forceF5: forceF5)
        }
    }

    func setEnabled(_ enabled: Bool, dictationKeyCode: UInt32, dictationModifiers: UInt32,
                    customEnabled: Bool, forceF5: Bool) throws {
        if enabled {
            let conflicts = conflictingDictationActions(keyCode: dictationKeyCode, modifiers: dictationModifiers,
                                                       customEnabled: customEnabled, forceF5: forceF5)
            guard conflicts.isEmpty else { throw ShortcutValidationError.dictationConflicts(conflicts.map(\.title)) }
        }
        self.enabled = enabled
    }

    func action(for shortcutID: String) -> AIShortcutAction? {
        actions.first { $0.id == shortcutID }
    }

    @discardableResult
    func createAction() -> String {
        let customID = UUID().uuidString.lowercased()
        actions.append(AIShortcutAction(id: customID, title: "Novo atalho", prompt: "", model: "gpt-6.2-sol",
                                        effort: "low", anthropic: false, outputMode: "preview",
                                        keyCode: 0, modifiers: 0))
        return customID
    }

    func removeAction(id: String) {
        guard action(for: id)?.isCustom == true else { return }
        actions.removeAll { $0.id == id }
    }

    func updateShortcut(id: String, keyCode: UInt32, modifiers: UInt32) throws {
        guard AIShortcutAction.isValidGlobalShortcut(keyCode: keyCode, modifiers: modifiers) else {
            throw ShortcutValidationError.invalidCombination
        }
        if let conflictingAction = actions.first(where: { $0.id != id && $0.keyCode == keyCode && $0.modifiers == modifiers }) {
            throw ShortcutValidationError.alreadyUsed(conflictingAction.title)
        }
        guard let actionIndex = actions.firstIndex(where: { $0.id == id }) else { return }
        var changedAction = actions[actionIndex]
        changedAction.keyCode = keyCode
        changedAction.modifiers = modifiers
        actions[actionIndex] = changedAction
    }

    func validateDictationBindings(keyCode: UInt32, modifiers: UInt32, customEnabled: Bool, forceF5: Bool) throws {
        if let conflict = actions.first(where: {
            (customEnabled && $0.keyCode == keyCode && $0.modifiers == modifiers) ||
            (forceF5 && $0.keyCode == 96 && $0.modifiers == 0)
        }) {
            throw ShortcutValidationError.alreadyUsed(conflict.title)
        }
    }

    enum ShortcutValidationError: LocalizedError {
        case invalidCombination
        case alreadyUsed(String)
        case dictationConflicts([String])

        var errorDescription: String? {
            switch self {
            case .invalidCombination: return "Use uma combinação com Command, Control ou Option."
            case .alreadyUsed(let title): return "Combinação já usada por \(title)."
            case .dictationConflicts(let titles):
                return "Altere a combinação de \(titles.joined(separator: ", ")). O ditado já usa esse atalho."
            }
        }
    }

    func apiKey(for action: AIShortcutAction, settings: SettingsService) -> String? {
        action.anthropic ? anthropicAPIKey : settings.apiKey
    }

    var anthropicAPIKey: String? {
        get {
            var keychainQuery = Self.keychainQuery
            keychainQuery[kSecReturnData as String] = true
            keychainQuery[kSecMatchLimit as String] = kSecMatchLimitOne
            var keychainResult: CFTypeRef?
            guard SecItemCopyMatching(keychainQuery as CFDictionary, &keychainResult) == errSecSuccess,
                  let keyData = keychainResult as? Data else { return nil }
            return String(data: keyData, encoding: .utf8)
        }
        set { try? saveAnthropicAPIKey(newValue ?? "") }
    }

    func saveAnthropicAPIKey(_ apiKey: String) throws {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = Self.keychainQuery as CFDictionary
        let status: OSStatus
        if trimmedKey.isEmpty {
            status = SecItemDelete(query)
        } else {
            let attributes = [kSecValueData as String: Data(trimmedKey.utf8)]
            let updateStatus = SecItemUpdate(query, attributes as CFDictionary)
            if updateStatus == errSecItemNotFound {
                var newEntry = Self.keychainQuery
                newEntry[kSecValueData as String] = Data(trimmedKey.utf8)
                newEntry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(newEntry as CFDictionary, nil)
            } else {
                status = updateStatus
            }
        }
        guard status == errSecSuccess || (trimmedKey.isEmpty && status == errSecItemNotFound) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Falha ao salvar a chave no Chaves do macOS (\(status))."
            ])
        }
        objectWillChange.send()
    }

    private static var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keychainService,
         kSecAttrAccount as String: keychainAccount]
    }
}
