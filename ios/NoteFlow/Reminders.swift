import Foundation
import UserNotifications

/// Rappels personnels programmés par l'iPhone lui-même (notifications locales, sans serveur).
/// Pas de notification pour les étapes de la routine : l'activité en direct les affiche en permanence.
/// iOS garde au plus 64 notifications en attente : on en programme 60 au maximum.
final class Reminders: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Reminders()
    private let center = UNUserNotificationCenter.current()
    private let prefix = "nf-"

    private override init() {
        super.init()
        center.delegate = self
    }

    /// Bannière même NoteFlow ouvert
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound, .list])
    }

    /// Notification touchée : la page concernée s'ouvre dans NoteFlow (notes, informations, devoirs)
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let url = response.notification.request.content.userInfo["url"] as? String, !url.isEmpty {
            DispatchQueue.main.async { WebView.open(url) }
        }
        done()
    }

    // MARK: Notifications de l'école (Inbox.swift) : identifiants « school-… », hors des rappels « nf-… »

    private let school = "school-"

    func authorize() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// Tout de suite (`at` absent) ou programmée ; le même identifiant remplace la notification en attente.
    func post(id: String, title: String, body: String, url: String, at: Date? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["url": url]
        var trigger: UNNotificationTrigger?
        if let at {
            let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: at)
            trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
        }
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }

    /// Retire les notifications de l'école programmées qui ne sont plus à envoyer (devoir fait, évaluation annulée).
    func keepSchool(_ ids: Set<String>) {
        center.getPendingNotificationRequests { [weak self] pending in
            guard let self else { return }
            let drop = pending.map(\.identifier).filter { $0.hasPrefix(self.school) && !ids.contains($0) }
            if !drop.isEmpty { self.center.removePendingNotificationRequests(withIdentifiers: drop) }
        }
    }

    func clearSchool() { keepSchool([]) }

    /// Retire une notification programmée (départ déjà pris, trajet commencé)
    func cancel(_ id: String) {
        center.removePendingNotificationRequests(withIdentifiers: [id])
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    /// Empreinte stable d'un texte (hashValue change à chaque lancement)
    static func stable(_ text: String) -> UInt32 {
        text.utf8.reduce(UInt32(5381)) { ($0 &<< 5) &+ $0 &+ UInt32($1) }
    }

    private struct Item { let id: String; let at: Date; let title: String; let body: String; let url: String }

    func schedule(_ plan: Plan) {
        guard Prefs.notify else { clear(); return }
        var items: [Item] = []
        let now = Date()
        for a in plan.alerts ?? [] {
            guard let at = Reminders.iso.date(from: a.at) ?? Reminders.isoPlain.date(from: a.at), at > now else { continue }
            items.append(Item(id: "\(prefix)\(Int(at.timeIntervalSince1970))-\(Reminders.stable(a.title))", at: at, title: a.title, body: a.body, url: a.url ?? ""))
        }
        items.sort { $0.at < $1.at }
        let chosen = Array(items.prefix(60))
        let sig = chosen.map { "\($0.id)\($0.title)\($0.body)\($0.url)" }.joined(separator: "|")
        guard sig != UserDefaults.standard.string(forKey: "remindersSig") else { return }

        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] ok, _ in
            guard let self, ok else { return }
            self.center.getPendingNotificationRequests { pending in
                self.center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter { $0.hasPrefix(self.prefix) })
                for item in chosen {
                    let content = UNMutableNotificationContent()
                    content.title = item.title
                    content.body = item.body
                    content.sound = .default
                    if !item.url.isEmpty { content.userInfo = ["url": item.url] }  // un toucher ouvre le chapitre à réviser
                    let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: item.at)
                    let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
                    self.center.add(UNNotificationRequest(identifier: item.id, content: content, trigger: trigger))
                }
                UserDefaults.standard.set(sig, forKey: "remindersSig")
            }
        }
    }

    func clear() {
        UserDefaults.standard.removeObject(forKey: "remindersSig")
        center.getPendingNotificationRequests { [weak self] pending in
            guard let self else { return }
            self.center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter { $0.hasPrefix(self.prefix) })
        }
    }

    /// Notification immédiate (arrivée détectée)
    func now(id: String, title: String, body: String) {
        guard Prefs.notify else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        center.add(UNNotificationRequest(identifier: "arrive-\(id)", content: content, trigger: nil))
    }
}
