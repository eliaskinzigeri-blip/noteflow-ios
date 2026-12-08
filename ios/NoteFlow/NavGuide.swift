import CoreLocation
import Foundation

/// Guidage pas à pas pendant un trajet lancé depuis la navigation du site (frontend/routine.js : navStart).
/// À pied : à moins de 100 m d'un virage, l'activité en direct montre la flèche, les mètres qui baissent et la rue
/// où tourner ; à 0 m elle s'affiche en grand et le téléphone vibre. En bus : dès que le bus a passé l'arrêt juste
/// avant le tien, « Appuie sur stop ». Pendant la navigation, cette activité remplace celle de la routine
/// (temps libre compris). Les virages viennent d'OSRM (marche), recalculés depuis ta position toutes les 45 s.
final class NavGuide {
    static let shared = NavGuide()

    struct Pt: Codable {
        let lat: Double
        let lon: Double
        var label: String? = nil
        var loc: CLLocation { CLLocation(latitude: lat, longitude: lon) }
    }
    struct Leg: Codable {
        let type: String          // walk | ride
        let start: Double         // minutes depuis minuit
        let end: Double
        let from: Pt
        let to: Pt
        var meters: Double? = nil
        var line: String? = nil   // « Bus 876S »
        var towards: String? = nil
        var stops: [Pt]? = nil
    }
    struct Route: Codable {
        let type: String
        let day: String
        let dest: String
        let arrive: Double
        let legs: [Leg]
    }
    struct Maneuver {
        let key: String           // left, slight right, uturn, roundabout…
        let street: String
        let loc: CLLocation
    }

    private let defaults = UserDefaults.standard
    private var route: Route?
    private var legIdx = 0
    private var maneuvers: [Maneuver] = []
    private var fetchedAt = Date.distantPast
    private var fetching = false
    private var closest = Double.infinity   // distance minimale au prochain virage
    private var firedNow = false            // « tourne maintenant » déjà annoncé pour ce virage
    private var stopLatch: Int?             // étape en bus où « appuie sur stop » est déclenché

    private init() {
        if let data = defaults.data(forKey: "nav") { route = try? JSONDecoder().decode(Route.self, from: data) }
    }

    var active: Bool { route != nil }

    // MARK: Départ et arrêt (messages du site)

    func start(_ data: Data) {
        guard let r = try? JSONDecoder().decode(Route.self, from: data), r.type == "nav", !r.legs.isEmpty else { return }
        route = r
        defaults.set(data, forKey: "nav")
        reset()
        legIdx = 0
        DispatchQueue.main.async { Routine.shared.refresh() }
    }

    func stop() {
        finish()
        DispatchQueue.main.async { Routine.shared.refresh() }
    }

    private func finish() {
        route = nil
        defaults.removeObject(forKey: "nav")
        reset()
    }

    private func reset() {
        maneuvers = []
        fetchedAt = .distantPast
        closest = .infinity
        firedNow = false
        stopLatch = nil
    }

    // MARK: État de l'activité en direct

    /// Activité de navigation à afficher, ou nil quand aucune navigation n'est en cours (ou qu'elle est finie).
    func state(here: CLLocation?, now: Date) -> RoutineAttributes.ContentState? {
        guard let r = route, let midnight = PlanClock.midnight(r.day) else { return nil }
        let minute = now.timeIntervalSince(midnight) / 60
        let arriveAt = midnight.addingTimeInterval(r.arrive * 60)
        let last = r.legs.count - 1
        let me = here.flatMap { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy < 80 ? $0 : nil }

        // Arrivé : à moins de 30 m de la destination (dernière étape), ou longtemps après l'heure prévue
        let end = r.legs[last]
        if let me, legIdx == last, end.type == "walk" || minute >= end.end - 1, me.distance(from: end.to.loc) < 30 {
            finish()
            return nil
        }
        if now > arriveAt.addingTimeInterval(900) { finish(); return nil }

        // Étape en cours : à pied on passe à la suivante en arrivant (< 40 m), en bus à l'heure de la descente
        var i = legIdx
        while i < last {
            let l = r.legs[i]
            if l.type == "walk", let me, me.distance(from: l.to.loc) < 40 { i += 1; continue }
            if l.type == "ride", minute >= l.end + 0.5 || (minute >= l.end - 2 && (me?.distance(from: l.to.loc) ?? .infinity) < 60) { i += 1; continue }
            break
        }
        if i != legIdx { legIdx = i; reset() }
        let l = r.legs[i]
        let start0 = midnight.addingTimeInterval(r.legs[0].start * 60)
        let span = max(1, arriveAt.timeIntervalSince(start0))
        let place = (l.to.label ?? "").isEmpty ? (i == last ? r.dest : "") : l.to.label!
        var nextText = ""
        if i < last {
            let n = r.legs[i + 1]
            let what = n.type == "ride" ? (n.line ?? "bus") : "marche jusqu’à " + (n.to.label ?? r.dest)
            nextText = "Puis " + what
        }

        var s = RoutineAttributes.ContentState(
            title: l.type == "walk" ? "À pied" : (l.line ?? "Bus"), detail: "", kind: "walk",
            start: start0, end: max(arriveAt, now.addingTimeInterval(30)), next: nextText, travel: true)
        s.eta = arriveAt
        s.dest = place
        s.progress = min(max(now.timeIntervalSince(start0) / span, 0), 1)

        if l.type == "walk" {
            s.kind = "walk"
            if let me {
                s.meters = me.distance(from: l.to.loc) * 1.25
                guide(&s, me: me, leg: l, index: i, now: now)
            } else {
                s.meters = l.meters
            }
        } else if minute < l.start {
            // Attente du bus : « Bus 876S vers … à 8h20 »
            s.kind = "wait"
            let at = midnight.addingTimeInterval(l.start * 60)
            s.detail = "\(l.line ?? "Bus")\(l.towards.map { " vers \($0)" } ?? "") à \(PlanClock.clock(l.start))"
            s.dest = l.from.label ?? ""
            s.end = max(at, now.addingTimeInterval(30))
            s.eta = at
        } else {
            s.kind = "bus"
            let stops = l.stops ?? []
            if stopLatch != i, minute >= l.start,
               (stops.count >= 3 && (me?.distance(from: stops[stops.count - 2].loc) ?? .infinity) < 70 || minute >= l.end - 1) {
                stopLatch = i
            }
            if stopLatch == i {
                s.stop = true
                s.street = place
                s.alertId = "\(i)|stop"
            } else {
                s.detail = "Descends à \(place)"
            }
        }
        return s
    }

    /// Virage suivant à pied : flèche, rue et mètres dans les 100 derniers mètres
    private func guide(_ s: inout RoutineAttributes.ContentState, me: CLLocation, leg: Leg, index: Int, now: Date) {
        // Virage dépassé : à moins de 6 m, ou 12 m après l'avoir annoncé (la distance remonte)
        while let m = maneuvers.first {
            let d = me.distance(from: m.loc)
            closest = min(closest, d)
            if d <= 6 || (firedNow && d > closest + 12) {
                maneuvers.removeFirst()
                closest = .infinity
                firedNow = false
            } else { break }
        }
        if (maneuvers.isEmpty || now.timeIntervalSince(fetchedAt) > 45) && !fetching {
            fetch(from: me, to: leg.to.loc, leg: index)
        }
        guard let m = maneuvers.first else { return }
        let d = me.distance(from: m.loc)
        guard d <= 100 else { return }
        let now0 = d <= 15
        s.turn = m.key
        s.street = m.street
        s.turnMeters = now0 ? 0 : (d / 5).rounded() * 5
        if now0 {
            firedNow = true
            s.alertId = "\(index)|turn|\(Int(m.loc.coordinate.latitude * 1e5))|\(Int(m.loc.coordinate.longitude * 1e5))"
        }
    }

    // MARK: Virages (OSRM piéton)

    private static let turnTypes: Set<String> = ["turn", "end of road", "fork", "roundabout", "rotary", "roundabout turn", "on ramp", "off ramp", "merge"]

    private func fetch(from me: CLLocation, to dest: CLLocation, leg: Int) {
        fetching = true
        fetchedAt = Date()
        let c = me.coordinate, d = dest.coordinate
        guard let url = URL(string: "https://routing.openstreetmap.de/routed-foot/route/v1/foot/\(c.longitude),\(c.latitude);\(d.longitude),\(d.latitude)?steps=true&overview=false") else {
            fetching = false
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            let list = data.flatMap { NavGuide.parse($0) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.fetching = false
                guard leg == self.legIdx, let list else { return }
                self.maneuvers = list
                self.closest = .infinity
                self.firedNow = false
                Routine.shared.refresh()
            }
        }.resume()
    }

    /// Virages d'une réponse OSRM : chaque étape (sauf le départ) commence par un virage, vers la rue de l'étape
    private static func parse(_ data: Data) -> [Maneuver]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let routes = json["routes"] as? [[String: Any]], let legs = routes.first?["legs"] as? [[String: Any]],
              let steps = legs.first?["steps"] as? [[String: Any]] else { return nil }
        var out: [Maneuver] = []
        for step in steps.dropFirst() {
            guard let man = step["maneuver"] as? [String: Any], let type = man["type"] as? String, turnTypes.contains(type),
                  let at = man["location"] as? [Double], at.count == 2 else { continue }
            let modifier = (man["modifier"] as? String) ?? "straight"
            let round = type == "roundabout" || type == "rotary"
            if modifier == "straight" && !round { continue }
            out.append(Maneuver(key: round ? "roundabout" : modifier, street: (step["name"] as? String) ?? "",
                                loc: CLLocation(latitude: at[1], longitude: at[0])))
        }
        return out
    }
}
