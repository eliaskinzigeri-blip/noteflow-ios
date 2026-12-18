import ActivityKit
import Foundation

/// Activité en direct de la routine : l'étape en cours, et la navigation pendant les déplacements.
/// Trajet : `kind` vaut « walk » (à pied), « bus », « wait » (attente du bus) ou « pause » (arrêté ailleurs),
/// deviné par l'app avec ta vitesse et ta position. Tout tient dans l'état (moins de 4 Ko).
struct RoutineAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var detail: String
        var kind: String
        var start: Date
        var end: Date
        var next: String
        var travel: Bool
        // Navigation (trajets) : arrivée recalculée, destination, distance restante, avancement
        var eta: Date? = nil
        var dest: String? = nil
        var meters: Double? = nil
        var progress: Double? = nil
        // Lignes en plus sous l'étape (sac du lendemain : cours, devoirs, évaluations) et météo du trajet
        var lines: [String]? = nil
        var weather: String? = nil
        // Guidage pas à pied : virage dans moins de 100 m (direction OSRM : left, slight right, uturn…), rue où tourner,
        // mètres restants (0 : tourne maintenant). `stop` : en bus, appuie sur stop. `alertId` : une nouvelle valeur fait
        // apparaître l'activité en grand et vibrer le téléphone (comme une notification)
        var turn: String? = nil
        var street: String? = nil
        var turnMeters: Double? = nil
        var stop: Bool? = nil
        var alertId: String? = nil
        // Batterie : pourcentage, extinction prévue (heure à laquelle l'iPhone s'éteint), en charge
        var battery: Int? = nil
        var batteryEnd: Date? = nil
        var charging: Bool? = nil
        // Étapes suivantes (4 au plus) : si NoteFlow dort quand l'étape finit, l'écran verrouillé passe tout seul à la
        // suivante (iOS redessine l'activité à sa date de péremption, la fin de l'étape) au lieu de rester à 0 min
        var upcoming: [RoutineUpcoming]? = nil
    }

    var day: String
}

/// Une étape à venir de la routine (titre, détail, type, début, fin).
struct RoutineUpcoming: Codable, Hashable {
    var title: String
    var detail: String
    var kind: String
    var start: Date
    var end: Date
}

extension RoutineAttributes.ContentState {
    /// L'état à afficher maintenant : l'étape finie (l'app n'a pas pu mettre l'activité à jour) laisse la place à
    /// l'étape à venir qui contient l'heure actuelle, ou à la prochaine. Trajets et guidage : inchangés.
    func resolved(at now: Date = Date()) -> RoutineAttributes.ContentState {
        guard !travel, turn == nil, stop != true, now >= end, let list = upcoming, !list.isEmpty else { return self }
        guard let k = list.firstIndex(where: { $0.end > now }) else { return self }
        let u = list[k]
        var s = self
        s.title = u.title
        s.detail = now < u.start ? "Début à \(RoutineUpcoming.clock(u.start))" : u.detail
        s.kind = u.kind
        // Avant son début : compte à rebours jusqu'au début (comme le temps libre), sinon jusqu'à sa fin
        s.start = now < u.start ? end : u.start
        s.end = now < u.start ? u.start : u.end
        let after = list[(k + 1)...].first
        s.next = after.map { "Puis \($0.title) à \(RoutineUpcoming.clock($0.start))" } ?? ""
        s.lines = nil
        s.weather = nil
        s.upcoming = Array(list[(k + 1)...])
        return s
    }
}

extension RoutineUpcoming {
    static func clock(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%dh%02d", c.hour ?? 0, c.minute ?? 0)
    }
}
