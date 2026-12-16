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
    }

    var day: String
}
