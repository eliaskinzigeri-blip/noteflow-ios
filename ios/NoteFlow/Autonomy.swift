import Foundation
import UIKit

/// Autonomie : temps restant avant que l'iPhone s'éteigne, affiché dans l'activité en direct.
///
/// iOS ne donne pas aux apps le temps restant ni la consommation des autres apps. On mesure donc la vraie décharge
/// du téléphone : chaque fois que le pourcentage baisse (débranché), la vitesse de décharge (%/h) est apprise pour
/// chaque heure de la journée, séparément en mode normal et en économie d'énergie. Elle comprend tout ce qui tourne
/// réellement (écran, apps en arrière-plan, activités en direct, localisation, réseau). Le temps restant intègre
/// ces vitesses heure par heure (la nuit consomme bien moins que l'après-midi), corrigées par le rythme du moment
/// (ou par la mesure de la puce de la batterie quand iOS la laisse lire).
final class Autonomy {
    static let shared = Autonomy()

    private let d = UserDefaults.standard
    /// Vitesses apprises (%/h) : 24 heures × (normal, économie). 0 = pas encore de mesure.
    private var rates: [[Double]]
    /// Dernier changement de pourcentage débranché : point de départ de la mesure suivante
    private var anchor: (level: Double, at: Date, low: Bool)? {
        didSet {
            // Gardé si iOS relance l'app entre deux relevés
            if let a = anchor { d.set([a.level, a.at.timeIntervalSince1970, a.low ? 1 : 0], forKey: "autonomyAnchor") }
            else { d.removeObject(forKey: "autonomyAnchor") }
        }
    }
    /// Rythme récent (%/h) mesuré sur la décharge en cours
    private var recent: (rate: Double, at: Date)?
    /// Dernier passage d'un palier d'iOS vu au moment où il arrive (35 → 30 %) : à cet instant, le vrai pourcentage est
    /// en haut de la tranche (32 %). Sert au pourcentage précis envoyé à la recharge intelligente.
    private var crossing: (level: Int, at: Date)? {
        didSet {
            if let c = crossing { d.set([Double(c.level), c.at.timeIntervalSince1970], forKey: "autonomyCross") }
            else { d.removeObject(forKey: "autonomyCross") }
        }
    }
    private var lastSampleAt: Date?
    private var observer: NSObjectProtocol?

    // ---- Écran allumé (téléphone déverrouillé) ou verrouillé : la décharge n'a rien à voir (≈ 10 %/h contre 1-2 %/h) ----
    /// Changements d'état de l'écran (instant, allumé ?), du plus ancien au plus récent ; le premier donne l'état de départ
    private var screen: [(at: Date, on: Bool)] = []
    private var screenObservers: [NSObjectProtocol] = []
    /// Moindres carrés pour les deux vitesses (allumé, verrouillé), avec oubli progressif : [A, B, C, D, E]
    private var fit: [Double] {
        get { (d.array(forKey: "autonomyScreenFit") as? [Double]).flatMap { $0.count == 5 ? $0 : nil } ?? [0, 0, 0, 0, 0] }
        set { d.set(newValue, forKey: "autonomyScreenFit") }
    }

    private init() {
        let saved = d.array(forKey: "autonomyRates") as? [[Double]]
        if let a = d.array(forKey: "autonomyAnchor") as? [Double], a.count == 3 {
            anchor = (a[0], Date(timeIntervalSince1970: a[1]), a[2] == 1)
        }
        if let c = d.array(forKey: "autonomyCross") as? [Double], c.count == 2 {
            crossing = (Int(c[0]), Date(timeIntervalSince1970: c[1]))
        }
        rates = (saved?.count == 2 && saved?.allSatisfy { $0.count == 24 } == true) ? saved! : [Array(repeating: 0, count: 24), Array(repeating: 0, count: 24)]
        // Écran : déverrouillé (données protégées disponibles) ou verrouillé ; l'app au premier plan compte comme allumé
        screen = [(Date(), UIApplication.shared.isProtectedDataAvailable)]
        let names: [(Notification.Name, Bool)] = [(UIApplication.protectedDataDidBecomeAvailableNotification, true),
                                                  (UIApplication.protectedDataWillBecomeUnavailableNotification, false),
                                                  (UIApplication.didBecomeActiveNotification, true)]
        screenObservers = names.map { pair in
            NotificationCenter.default.addObserver(forName: pair.0, object: nil, queue: .main) { [weak self] _ in self?.markScreen(pair.1) }
        }
        // Économie d'énergie activée ou coupée : la mesure en cours repart de zéro (elle ne mélange pas les deux modes)
        observer = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.anchor = nil
            Routine.shared.refresh()
        }
    }

    private var low: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

    private func markScreen(_ on: Bool) {
        guard screen.last?.on != on else { return }
        screen.append((Date(), on))
        // On garde 24 h d'historique au plus (l'état de départ reste le premier élément)
        let limit = Date().addingTimeInterval(-24 * 3600)
        while screen.count > 2, screen[1].at < limit { screen.removeFirst() }
    }

    /// Heures écran allumé et verrouillé entre deux instants (avant le premier changement connu : état de départ).
    func screenHours(from: Date, to: Date) -> (on: Double, off: Double) {
        var on = 0.0, off = 0.0
        for (i, s) in screen.enumerated() {
            let start = i == 0 ? Date.distantPast : s.at
            let end = i + 1 < screen.count ? screen[i + 1].at : Date.distantFuture
            let a = max(start, from), b = min(end, to)
            guard b > a else { continue }
            let h = b.timeIntervalSince(a) / 3600
            if s.on { on += h } else { off += h }
        }
        return (on, off)
    }

    /// Vitesses de décharge écran allumé et verrouillé (%/h), apprises sur les vraies baisses ; au départ, des valeurs
    /// d'iPhone (allumé 10 %/h, verrouillé 1,5 %/h), plus rapides si la batterie est usée ou moins en économie d'énergie.
    func screenRates() -> (on: Double, off: Double) {
        let k = (low ? 0.7 : 1) / Battery.health()
        let priorOn = 10 * k, priorOff = 1.5 * k
        // A priori : l'équivalent d'une heure tout allumé et d'une heure tout verrouillé aux valeurs de départ
        let f = fit
        let A = f[0] + 1, B = f[1], C = f[2] + 1, D = f[3] + priorOn, E = f[4] + priorOff
        let det = A * C - B * B
        guard abs(det) > 1e-6 else { return (priorOn, priorOff) }
        let on = min(40, max(2, (D * C - B * E) / det)), off = min(10, max(0.2, (A * E - B * D) / det))
        return (max(on, off), off)
    }

    /// Une baisse mesurée entre deux paliers (rythme `rate` en %/h) : la part de temps écran allumé dit à qui l'attribuer.
    private func learnScreen(rate: Double, from: Date, to: Date) {
        let h = screenHours(from: from, to: to)
        let total = h.on + h.off
        guard total > 0.05 else { return }
        let x1 = h.on / total, x2 = h.off / total, w = min(3, total)
        var f = fit.map { $0 * 0.9 }  // les mesures anciennes comptent de moins en moins
        f[0] += w * x1 * x1; f[1] += w * x1 * x2; f[2] += w * x2 * x2; f[3] += w * x1 * rate; f[4] += w * x2 * rate
        fit = f
    }

    /// Nouveau relevé de la batterie (Battery.report) : apprend la vitesse de décharge.
    /// `step` : précision du pourcentage (1 si exact, 5 si arrondi par iOS).
    func sample(level: Int, state: String, step: Int) {
        let now = Date()
        let previous = lastSampleAt
        lastSampleAt = now
        guard state == "unplugged" else { anchor = nil; recent = nil; crossing = nil; return }
        let lvl = Double(level)
        guard let a = anchor, a.low == low else { anchor = (lvl, now, low); return }
        if lvl > a.level { anchor = (lvl, now, low); crossing = nil; return }  // rebranché entre-temps
        guard lvl < a.level else { return }                             // même pourcentage : on attend qu'il baisse
        // Palier passé : l'heure n'est sûre que si l'app suivait la batterie juste avant (notification d'iOS)
        if step > 1 {
            if let p = previous, now.timeIntervalSince(p) < 20 * 60 { crossing = (level, now) } else { crossing = nil }
        }
        let hours = now.timeIntervalSince(a.at) / 3600
        anchor = (lvl, now, low)
        // Mesure entre deux changements (chacun pile au franchissement d'un palier) : précise même avec des paliers de 5 %
        guard hours > 1.0 / 60, hours < 14 else { return }
        let rate = (a.level - lvl) / hours
        guard rate > 0.05, rate < 60 else { return }
        recent = (rate, now)
        learn(rate, from: a.at, to: now)
        learnScreen(rate: rate, from: a.at, to: now)
    }

    /// Répartit la mesure sur les heures traversées (moyenne glissante, pondérée par le temps passé dans chaque heure)
    private func learn(_ rate: Double, from: Date, to: Date) {
        let m = low ? 1 : 0
        let cal = Calendar.current
        var t = from
        while t < to {
            let h = cal.component(.hour, from: t)
            let next = min(to, cal.nextDate(after: t, matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime) ?? to)
            let w = min(1, next.timeIntervalSince(t) / 3600)            // part d'heure mesurée
            let alpha = 0.35 * w
            let old = rates[m][h]
            rates[m][h] = old == 0 ? rate : old * (1 - alpha) + rate * alpha
            t = next
        }
        d.set(rates, forKey: "autonomyRates")
    }

    /// Vitesse attendue à une heure donnée (%/h) : apprise, sinon déduite de l'autre mode ou des heures voisines
    private func rate(hour: Int, low: Bool) -> Double {
        let m = low ? 1 : 0, o = 1 - m
        if rates[m][hour] > 0 { return rates[m][hour] }
        // Économie d'énergie : environ 30 % de consommation en moins que le mode normal
        if rates[o][hour] > 0 { return rates[o][hour] * (low ? 0.7 : 1 / 0.7) }
        for dist in 1...12 {
            for hh in [(hour + dist) % 24, (hour - dist + 24) % 24] where rates[m][hh] > 0 {
                return rates[m][hh]
            }
        }
        // Aucune mesure encore : valeurs moyennes d'un iPhone neuf (nuit très économe), accélérées par l'usure de
        // la batterie (à 80 % d'état, chaque pourcentage contient 20 % d'énergie en moins et part plus vite)
        let night = hour < 7 || hour >= 23
        return (night ? 1.2 : 7) * (low ? 0.7 : 1) / Battery.health()
    }

    /// Pourcentage précis estimé quand iOS ne donne qu'un arrondi à 5 % : depuis le passage du palier (haut de la tranche,
    /// 32 % pour 30 %), moins ce qui a été consommé depuis au rythme mesuré. nil si le passage n'a pas été vu.
    func exactEstimate(level: Int) -> Int? {
        guard let c = crossing, c.level == level else { return nil }
        let hours = Date().timeIntervalSince(c.at) / 3600
        guard hours >= 0, hours < 6 else { return nil }
        // Consommation depuis le passage : temps écran allumé et verrouillé, chacun à sa vitesse
        let h = screenHours(from: c.at, to: Date())
        let r = screenRates()
        let v = Double(level) + 2 - (r.on * h.on + r.off * h.off)
        return Int(max(Double(level) - 2, min(Double(level) + 2, v)).rounded())
    }

    /// Prévision : pourcentage réel, extinction prévue (mode actuel, et avec l'économie d'énergie), rythme du moment.
    struct Forecast {
        let pct: Double
        let end: Date
        let endLow: Date       // si l'économie d'énergie était activée
        let ratio: Double
        let low: Bool
    }

    /// Prévision comme si l'iPhone était débranché maintenant (`level` : pourcentage reçu, `step` : 1 exact, 5 arrondi).
    func forecast(level: Int, step: Int, appleMinutes: Int?) -> Forecast {
        let now = Date()
        // Pourcentage réel : avec des paliers de 5 %, il vient de franchir le palier (haut de la tranche) puis a baissé
        var pct = Double(level)
        if step > 1, let a = anchor, Int(a.level) == level {
            let r = recent?.rate ?? rate(hour: Calendar.current.component(.hour, from: now), low: low)
            pct = max(Double(level) - Double(step) / 2, Double(level) + Double(step) / 2 - r * now.timeIntervalSince(a.at) / 3600)
        }
        // Rythme du moment : mesure d'Apple (puce de la batterie) si lisible, sinon la dernière baisse mesurée
        var ratio = 1.0
        let learned = rate(hour: Calendar.current.component(.hour, from: now), low: low)
        if let m = appleMinutes, m > 0, m < 6000 {
            ratio = (pct / (Double(m) / 60)) / learned
        } else if let r = recent, now.timeIntervalSince(r.at) < 3 * 3600 {
            ratio = r.rate / learned
        }
        ratio = min(3, max(0.33, ratio))
        return Forecast(pct: pct, end: project(pct, low: low, ratio: ratio), endLow: project(pct, low: true, ratio: ratio), ratio: ratio, low: low)
    }

    /// Pourcentage consommé d'ici `until` (mode actuel), pour savoir combien recharger
    func used(until: Date, ratio: Double) -> Double {
        var used = 0.0, t = Date()
        let start = t
        while t < until {
            let next = min(until, t.addingTimeInterval(300))
            used += rateAt(t, start: start, low: low, ratio: ratio) * next.timeIntervalSince(t) / 3600
            t = next
        }
        return used
    }

    /// Vitesse à l'instant `t` : habitudes de cette heure, rythme du moment qui s'efface en 2 heures
    private func rateAt(_ t: Date, start: Date, low: Bool, ratio: Double) -> Double {
        let elapsed = t.timeIntervalSince(start) / 3600
        let k = 1 + (ratio - 1) * max(0, 1 - elapsed / 2)
        return rate(hour: Calendar.current.component(.hour, from: t), low: low) * k
    }

    /// Heure d'extinction en partant de `pct` maintenant
    private func project(_ pct: Double, low: Bool, ratio: Double) -> Date {
        let now = Date()
        // Batterie usée : sous quelques %, la tension s'écroule et l'iPhone s'éteint avant 0 % ; plus l'état est bas, plus tôt
        let cutoff = max(0, min(4, (1 - Battery.health()) * 15))
        var left = pct - cutoff, t = now
        let stepSec: TimeInterval = 300
        while left > 0 && t.timeIntervalSince(now) < 4 * 86400 {
            let used = rateAt(t, start: now, low: low, ratio: ratio) * stepSec / 3600
            if used >= left { t = t.addingTimeInterval(stepSec * left / used); break }
            left -= used
            t = t.addingTimeInterval(stepSec)
        }
        // Arrondi à 5 minutes : l'activité en direct n'est mise à jour que si la prévision bouge vraiment
        return Date(timeIntervalSince1970: (t.timeIntervalSince1970 / 300).rounded() * 300)
    }

    /// Pourcentage, date d'extinction prévue, et si le téléphone charge. nil : batterie inconnue.
    func estimate(level: Int, state: String, step: Int, appleMinutes: Int?) -> (level: Int, end: Date?, charging: Bool)? {
        guard level >= 0 else { return nil }
        if state != "unplugged" { return (level, nil, true) }
        let f = forecast(level: level, step: step, appleMinutes: appleMinutes)
        return (Int(f.pct.rounded()), f.end, false)
    }
}
