import Foundation
import WidgetKit

/// Batterie vue par le widget et le bouton du Centre de contrôle : écrite par l'app (Battery.swift) dans le stockage
/// partagé, avec l'état de la prise lu sur la fonction « noteflow-charge ».
struct BatterySnapshot: Codable {
    var level: Int
    var end: Date?          // extinction prévue (nil en charge)
    var charging: Bool
    var lowPower: Bool
    var plugOn: Bool?
    var plan: String?       // ce que fait la recharge intelligente (« Charge prévue à 5h10… »)
    var boost: Int?         // charge rapide en cours : objectif
    var hot: Bool?
    var at: Date
}

enum BatteryShared {
    static let endpoint = "https://ieagkscoaoutrvsgihat.supabase.co/functions/v1/noteflow-charge"
    static let widgetKind = "NoteFlowBattery"

    static var key: String { SharedStore.defaults.string(forKey: "chargeKey") ?? "" }

    static func load() -> BatterySnapshot? {
        guard let data = SharedStore.defaults.data(forKey: "battery") else { return nil }
        return try? JSONDecoder().decode(BatterySnapshot.self, from: data)
    }

    static func save(_ s: BatterySnapshot) {
        if let data = try? JSONEncoder().encode(s) { SharedStore.defaults.set(data, forKey: "battery") }
    }

    /// Charge rapide : allume la prise jusqu'à `target` % (sinon l'objectif choisi dans NoteFlow), tout de suite ou pour
    /// l'heure `by` (`on` faux : arrêt). Renvoie ce que fait la recharge (« Départ à 16h40 pour avoir 80 % à 18h »).
    @discardableResult
    static func boost(_ on: Bool, target: Int? = nil, by: Date? = nil) async throws -> String? {
        let k = key
        guard k.count >= 20 else { throw BoostError.noKey }
        var parts = URLComponents(string: endpoint)!
        parts.queryItems = [URLQueryItem(name: "q", value: "plug"), URLQueryItem(name: "k", value: k),
                            URLQueryItem(name: "on", value: on ? "boost" : "unboost")]
        if let target { parts.queryItems?.append(URLQueryItem(name: "t", value: String(target))) }
        if let by { parts.queryItems?.append(URLQueryItem(name: "by", value: String(Int(by.timeIntervalSince1970 * 1000)))) }
        var req = URLRequest(url: parts.url!)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        let (data, _) = try await URLSession.shared.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let err = obj?["error"] as? String { throw BoostError.server(err) }
        let goal = (obj?["boost"] as? [String: Any])?["target"] as? Int
        let reason = (obj?["plan"] as? [String: Any])?["reason"] as? String
        if var s = load() {
            s.boost = on ? (goal ?? target ?? (obj?["boostTarget"] as? Int) ?? 80) : nil
            if let p = obj?["plugOn"] as? Bool { s.plugOn = p }
            if let reason { s.plan = reason }
            save(s)
        }
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
        return reason
    }

    enum BoostError: LocalizedError {
        case noKey, server(String)
        var errorDescription: String? {
            switch self {
            case .noKey: return "Ouvre NoteFlow une fois avec la recharge intelligente activée."
            case .server(let m): return m
            }
        }
    }
}
