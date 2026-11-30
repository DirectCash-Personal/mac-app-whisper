import Foundation
import Combine
import Security

struct AIShortcutAction: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var prompt: String
    var model: String
    var effort: String
    var anthropic: Bool
    var outputMode: String

    static let initialActions = ["d", "t", "p"].map { shortcutID in
        AIShortcutAction(id: shortcutID, title: "Ação \(shortcutID.uppercased())", prompt: "",
                         model: "gpt-6.2-sol", effort: "low", anthropic: false, outputMode: "preview")
    }
}

final class AIShortcutPreferences: ObservableObject {
    static let shared = AIShortcutPreferences()

    @Published var shortcutStatus = ""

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
    }

    func action(for shortcutID: String) -> AIShortcutAction? {
        actions.first { $0.id == shortcutID }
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
