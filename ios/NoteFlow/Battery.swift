import Foundation
import UIKit

/// Recharge intelligente : l'app envoie elle-même le pourcentage de l'iPhone, son état (en charge, pleine,
/// débranché) et, si iOS la donne, la puissance du chargeur à la fonction « noteflow-charge » (avec la clé secrète de
/// la recharge, envoyée par la vue web). L'app reste éveillée en arrière-plan grâce à la localisation de la routine
/// (Routine.swift), écran éteint compris : l'envoi se fait à chaque changement de pourcentage ou d'état, toutes les
/// 5 minutes pendant une charge (toutes les 15 sinon), à chaque entrée et sortie de l'app, et aux réveils d'iOS.
/// Si iOS a fermé l'app (ou si elle a été fermée à la main), le raccourci « NoteFlow Batterie » prend le relais.
final class Battery {
    static let shared = Battery()

    private let endpoint = "https://ieagkscoaoutrvsgihat.supabase.co/functions/v1/noteflow-charge"
    private let d = UserDefaults.standard
    private var last: (level: Int, state: String, at: Date)?
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?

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
        // Envoi régulier, même sans changement : en charge toutes les 5 minutes, sinon toutes les 15
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self, let l = self.last else { self?.report(); return }
            let every: TimeInterval = l.state == "charging" ? 300 : 900
            if Date().timeIntervalSince(l.at) >= every { self.report(force: true) }
        }
    }

    /// Envoi du pourcentage. Sans changement, au plus une fois toutes les 10 minutes (l'estimation du serveur suit
    /// la puissance mesurée par la prise entre deux envois).
    func report(force: Bool = false, done: (() -> Void)? = nil) {
        let k = key
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        guard k.count >= 20, device.batteryLevel >= 0 else { done?(); return }
        // iOS arrondit batteryLevel par tranches de 5 % : la valeur exacte vient d'IOKit quand elle est lisible
        let exact = Battery.exactLevel()
        let level = exact ?? Int((device.batteryLevel * 100).rounded())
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
        // Valeur arrondie à 5 % : le serveur garde un pourcentage exact récent (raccourci) s'il est proche
        if exact == nil { parts.queryItems?.append(URLQueryItem(name: "r", value: "5")) }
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

    /// Pourcentage exact de la batterie (« Current Capacity » d'IOKit, comme l'affiche la barre d'état). Absent : nil.
    static func exactLevel() -> Int? {
        typealias Info = @convention(c) () -> Unmanaged<CFTypeRef>?
        typealias List = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
        typealias Desc = @convention(c) (CFTypeRef, CFTypeRef) -> Unmanaged<CFDictionary>?
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return nil }
        defer { dlclose(lib) }
        guard let i = dlsym(lib, "IOPSCopyPowerSourcesInfo"), let l = dlsym(lib, "IOPSCopyPowerSourcesList"),
              let g = dlsym(lib, "IOPSGetPowerSourceDescription") else { return nil }
        guard let blob = unsafeBitCast(i, to: Info.self)()?.takeRetainedValue(),
              let listCF = unsafeBitCast(l, to: List.self)(blob)?.takeRetainedValue() else { return nil }
        for src in (listCF as NSArray) as [AnyObject] {
            guard let d = unsafeBitCast(g, to: Desc.self)(blob, src)?.takeUnretainedValue(),
                  let desc = (d as NSDictionary) as? [String: Any],
                  let cur = desc["Current Capacity"] as? Int, let max = desc["Max Capacity"] as? Int, max > 0 else { continue }
            let pct = max == 100 ? cur : Int((Double(cur) / Double(max) * 100).rounded())
            if (0...100).contains(pct) { return pct }
        }
        return nil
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
