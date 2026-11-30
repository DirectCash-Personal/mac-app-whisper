import AppKit
import UserNotifications

enum DictationCompletionService {
    static func completed(message: String, notificationEnabled: Bool, soundEnabled: Bool) {
        if soundEnabled { NSSound(named: "Pop")?.play() }
        guard notificationEnabled else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "SuperWhisper"
            content.body = message
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
