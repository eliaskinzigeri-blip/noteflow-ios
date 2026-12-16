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
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.report()
                Routine.shared.refresh()  // autonomie à jour dans l'activité en direct
            }
        }
        // Envoi régulier, même sans changement : en charge toutes les 5 minutes, sinon toutes les 15
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self, let l = self.last else { self?.report(); return }
            // En charge : toutes les 2 minutes, pour que la prise se coupe pile à l'objectif
            let every: TimeInterval = l.state == "charging" ? 120 : 900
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
        // iOS arrondit batteryLevel (et IOPowerSources) par tranches de 5 % : la puce de la batterie (AppleSmartBattery)
        // donne le pourcentage exact quand iOS laisse l'app la lire
        let smart = Battery.smartLevel()
        let level = smart ?? Battery.exactLevel() ?? Int((device.batteryLevel * 100).rounded())
        let state = Battery.stateName(device.batteryState)
        Autonomy.shared.sample(level: level, state: state, step: smart != nil ? 1 : 5)
        if !force, let l = last, l.level == level, l.state == state, Date().timeIntervalSince(l.at) < 600 { done?(); return }
        last = (level, state, Date())
        var parts = URLComponents(string: endpoint)!
        parts.queryItems = [
            URLQueryItem(name: "q", value: "battery"), URLQueryItem(name: "k", value: k),
            URLQueryItem(name: "l", value: String(level)), URLQueryItem(name: "s", value: state),
        ]
        // Source : « smart » = puce de la batterie (exact) ; sinon valeur arrondie à 5 %, que le serveur lit comme une fourchette
        parts.queryItems?.append(URLQueryItem(name: smart != nil ? "src" : "r", value: smart != nil ? "smart" : "5"))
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

    static func stateName(_ s: UIDevice.BatteryState) -> String {
        switch s {
        case .charging: return "charging"
        case .full: return "full"
        case .unplugged: return "unplugged"
        default: return "unknown"
        }
    }

    /// Batterie pour l'activité en direct : pourcentage, extinction prévue (nil en charge), en charge ou non.
    func autonomy() -> (level: Int, end: Date?, charging: Bool)? {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        guard device.batteryLevel >= 0 else { return nil }
        let smart = Battery.smartLevel()
        let level = smart ?? Battery.exactLevel() ?? Int((device.batteryLevel * 100).rounded())
        let state = Battery.stateName(device.batteryState)
        if state == "unknown" { return nil }
        return Autonomy.shared.estimate(level: level, state: state, step: smart != nil ? 1 : 5, appleMinutes: Battery.appleMinutes())
    }

    /// État de la batterie (Réglages › Batterie › État), de 0,5 à 1 : lu sur la puce si iOS le permet (capacité
    /// maximale réelle / capacité d'origine), sinon 80 % (état de ton iPhone).
    static func health() -> Double {
        if let d = smartProps() {
            if let p = d["MaximumCapacityPercent"] as? Int, (50...100).contains(p) { return Double(p) / 100 }
            if let m = (d["NominalChargeCapacity"] as? Int) ?? (d["AppleRawMaxCapacity"] as? Int),
               let design = d["DesignCapacity"] as? Int, design > 0 {
                let h = Double(m) / Double(design)
                if h >= 0.5 && h <= 1.05 { return min(1, h) }
            }
        }
        return 0.8
    }

    /// Temps restant calculé par Apple (minutes), s'il est lisible : « Time to Empty » d'IOPowerSources, ou moyenne
    /// de la puce de la batterie (AvgTimeToEmpty). iOS le cache souvent aux apps : nil.
    static func appleMinutes() -> Int? {
        if let d = smartProps() {
            for k in ["AvgTimeToEmpty", "TimeRemaining"] {
                if let m = d[k] as? Int, m > 0, m < 6000 { return m }
            }
        }
        if let d = psDescription(), let m = d["Time to Empty"] as? Int, m > 0, m < 6000 { return m }
        return nil
    }

    /// Description de la batterie interne dans IOPowerSources
    private static func psDescription() -> [String: Any]? {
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
            if let d = unsafeBitCast(g, to: Desc.self)(blob, src)?.takeUnretainedValue(),
               let desc = (d as NSDictionary) as? [String: Any], desc["Current Capacity"] != nil { return desc }
        }
        return nil
    }

    /// Pourcentage exact lu sur la puce de la batterie (service IOKit « AppleSmartBattery », comme les applis de
    /// diagnostic). iOS peut refuser cette lecture à une app normale : on renvoie alors nil, sans erreur.
    static func smartProps() -> [String: Any]? {
        typealias Matching = @convention(c) (UnsafePointer<CChar>) -> Unmanaged<CFMutableDictionary>?
        typealias GetService = @convention(c) (UInt32, Unmanaged<CFDictionary>?) -> UInt32
        typealias Props = @convention(c) (UInt32, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, CFAllocator?, UInt32) -> Int32
        typealias Release = @convention(c) (UInt32) -> Int32
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return nil }
        defer { dlclose(lib) }
        guard let m = dlsym(lib, "IOServiceMatching"), let g = dlsym(lib, "IOServiceGetMatchingService"),
              let p = dlsym(lib, "IORegistryEntryCreateCFProperties"), let r = dlsym(lib, "IOObjectRelease") else { return nil }
        let matching = unsafeBitCast(m, to: Matching.self)
        let getService = unsafeBitCast(g, to: GetService.self)
        let props = unsafeBitCast(p, to: Props.self)
        let release = unsafeBitCast(r, to: Release.self)
        // Le dictionnaire de recherche est « consommé » par IOServiceGetMatchingService : on ne le libère pas
        guard let match = "AppleSmartBattery".withCString({ matching($0) }) else { return nil }
        let service = getService(0, Unmanaged<CFDictionary>.fromOpaque(match.toOpaque()))
        guard service != 0 else { return nil }
        defer { _ = release(service) }
        var out: Unmanaged<CFMutableDictionary>?
        guard props(service, &out, nil, 0) == 0, let cf = out?.takeRetainedValue(),
              let dict = (cf as NSDictionary) as? [String: Any] else { return nil }
        return dict
    }

    static func smartLevel() -> Int? {
        guard let dict = smartProps() else { return nil }
        // Sur iPhone, CurrentCapacity est déjà en pourcentage (MaxCapacity = 100) ; sinon rapport des capacités brutes
        if let cur = dict["CurrentCapacity"] as? Int, let max = dict["MaxCapacity"] as? Int, max == 100, (0...100).contains(cur) { return cur }
        if let cur = dict["AppleRawCurrentCapacity"] as? Int, let max = dict["AppleRawMaxCapacity"] as? Int, max > 0 {
            let pct = Int((Double(cur) / Double(max) * 100).rounded())
            if (0...100).contains(pct) { return pct }
        }
        return nil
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
