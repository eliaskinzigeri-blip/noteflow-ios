import Foundation
import UIKit

/// Recharge intelligente : l'app envoie elle-même le pourcentage de l'iPhone, son état (en charge, pleine,
/// débranché) et, si iOS la donne, la puissance du chargeur à la fonction « noteflow-charge » (avec la clé secrète de
/// la recharge, envoyée par la vue web). iOS ne laisse aucune app tourner à heure fixe : l'envoi se fait quand le
/// pourcentage ou l'état change pendant que l'app tourne (premier plan, ou arrière-plan gardé éveillé par la
/// localisation), à chaque entrée et sortie de l'app, et aux réveils d'iOS. La nuit, app fermée, le raccourci
/// « NoteFlow Batterie » prend le relais.
final class Battery {
    static let shared = Battery()

    private let endpoint = "https://ieagkscoaoutrvsgihat.supabase.co/functions/v1/noteflow-charge"
    private let d = UserDefaults.standard
    private var last: (level: Int, state: String, at: Date)?
    private var observers: [NSObjectProtocol] = []

    private init() {}

    var key: String { d.string(forKey: "chargeKey") ?? "" }

    /// Clé de la recharge intelligente du compte, lue dans la page (WebView.swift).
    func link(_ key: String) {
        guard key.count >= 20 else { return }
        if key != self.key { d.set(key, forKey: "chargeKey"); last = nil }
        start()
        report()
    }

    /// Suivi des changements de pourcentage et d'état (branché, débranché, pleine).
    func start() {
        guard observers.isEmpty else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let names = [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.report() }
        }
    }

    /// Envoi du pourcentage. Sans changement, au plus une fois toutes les 10 minutes (l'estimation du serveur suit
    /// la puissance mesurée par la prise entre deux envois).
    func report(force: Bool = false, done: (() -> Void)? = nil) {
        let k = key
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        guard k.count >= 20, device.batteryLevel >= 0 else { done?(); return }
        let level = Int((device.batteryLevel * 100).rounded())
        let state: String
        switch device.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "unplugged"
        default: state = "unknown"
        }
        if !force, let l = last, l.level == level, l.state == state, Date().timeIntervalSince(l.at) < 600 { done?(); return }
        last = (level, state, Date())
        var parts = URLComponents(string: endpoint)!
        parts.queryItems = [
            URLQueryItem(name: "q", value: "battery"), URLQueryItem(name: "k", value: k),
            URLQueryItem(name: "l", value: String(level)), URLQueryItem(name: "s", value: state),
        ]
        if state == "charging" || state == "full", let w = Battery.adapterWatts() {
            parts.queryItems?.append(URLQueryItem(name: "w", value: String(w)))
        }
        guard let url = parts.url else { done?(); return }
        // Tâche d'arrière-plan : l'envoi va au bout même si l'app part en arrière-plan juste après
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(task) }
        URLSession.shared.dataTask(with: url) { _, _, _ in
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(task)
                done?()
            }
        }.resume()
    }

    /// Puissance annoncée par le chargeur branché (W), lue dans IOKit comme le fait Réglages › Batterie. iOS ne la
    /// donne pas aux apps de l'App Store ; une app installée par SideStore peut la lire. Absente : nil.
    static func adapterWatts() -> Int? {
        typealias Details = @convention(c) () -> Unmanaged<CFDictionary>?
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return nil }
        defer { dlclose(lib) }
        guard let sym = dlsym(lib, "IOPSCopyExternalPowerAdapterDetails") else { return nil }
        let fn = unsafeBitCast(sym, to: Details.self)
        guard let cf = fn()?.takeRetainedValue(), let dict = (cf as NSDictionary) as? [String: Any] else { return nil }
        if let w = dict["Watts"] as? Int, w > 0, w < 300 { return w }
        if let w = dict["Watts"] as? Double, w > 0, w < 300 { return Int(w.rounded()) }
        return nil
    }
}
