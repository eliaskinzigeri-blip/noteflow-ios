import Foundation

/// Conseils batterie, en notification (au plus une fois par jour chacun) :
/// 1. « Tu ne tiendras pas jusqu'au coucher » : extinction prévue avant l'heure du coucher de la routine, avec le temps
///    de recharge qu'il faut (d'après la puissance du chargeur) ;
/// 2. « Active l'économie d'énergie » : quand elle suffit pour tenir jusqu'au coucher (proposée seulement dans ce cas) ;
/// 3. avant de partir (premier trajet de la journée) : « OK pour la journée » ou « Prends ton chargeur ».
final class BatteryAdvice {
    static let shared = BatteryAdvice()

    private let d = UserDefaults.standard
    private var checkedAt = Date.distantPast

    private init() {}

    /// Planning enregistré (sans passer par Routine.shared : la routine appelle la batterie pendant son démarrage,
    /// la redemander ici bloquerait l'app au lancement)
    private static var planCache: (data: Data, plan: Plan)?
    static func storedPlan() -> Plan? {
        guard let data = UserDefaults.standard.data(forKey: "plan") else { return nil }
        if let c = planCache, c.data == data { return c.plan }
        guard let p = try? JSONDecoder().decode(Plan.self, from: data) else { return nil }
        planCache = (data, p)
        return p
    }

    private static let dayKey: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private func clock(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%dh%02d", c.hour ?? 0, c.minute ?? 0)
    }

    /// Déjà envoyée aujourd'hui ?
    private func once(_ id: String) -> Bool {
        let today = BatteryAdvice.dayKey.string(from: Date())
        if d.string(forKey: "advice-\(id)") == today { return false }
        d.set(today, forKey: "advice-\(id)")
        return true
    }

    /// Coucher à venir (routine), sinon 22h ; et premier trajet du jour s'il n'est pas encore parti
    private func moments(now: Date) -> (bed: Date, leave: Date?) {
        var bed: Date?
        var leave: Date?
        if let plan = BatteryAdvice.storedPlan() {
            for day in plan.days {
                guard let midnight = PlanClock.midnight(day.day) else { continue }
                if bed == nil, let b = day.bed {
                    let t = midnight.addingTimeInterval(b * 60)
                    if t > now { bed = t }
                }
                if Calendar.current.isDate(midnight, inSameDayAs: now),
                   let first = day.steps.filter({ $0.travel }).min(by: { $0.start < $1.start }) {
                    let t = midnight.addingTimeInterval(first.start * 60)
                    if t > now { leave = t }
                }
            }
        }
        if bed == nil {
            var c = Calendar.current.dateComponents([.year, .month, .day], from: now)
            c.hour = 22
            let t = Calendar.current.date(from: c) ?? now
            bed = t > now ? t : t.addingTimeInterval(86400)
        }
        return (bed!, leave)
    }

    /// Nuit de la routine (du coucher au réveil), sinon de 22h à 7h : aucune notification batterie
    static func asleep(_ now: Date = Date()) -> Bool {
        if let plan = BatteryAdvice.storedPlan() {
            for (i, day) in plan.days.enumerated() {
                guard let midnight = PlanClock.midnight(day.day), let b = day.bed else { continue }
                let bed = midnight.addingTimeInterval(b * 60)
                // Réveil : celui du lendemain dans la routine, sinon 7h le lendemain
                var wake = midnight.addingTimeInterval(86400 + 7 * 3600)
                if i + 1 < plan.days.count, let next = PlanClock.midnight(plan.days[i + 1].day), let w = plan.days[i + 1].wake {
                    wake = next.addingTimeInterval(w * 60)
                }
                if now >= bed.addingTimeInterval(-15 * 60) && now < wake { return true }
            }
        }
        let h = Calendar.current.component(.hour, from: now)
        return h >= 22 || h < 7
    }

    /// Minutes de charge pour gagner `pct` % : puissance mesurée par la prise (W) et énergie apprise pour 1 %, comme le
    /// calcule la recharge intelligente ; sinon le chargeur annoncé par l'iPhone ; au-dessus de 80 %, 2,5 fois moins vite
    private func chargeMinutes(_ pct: Double, from level: Double) -> Int {
        let measured = d.double(forKey: "chargeWatts")
        let saved = Double(d.integer(forKey: "adapterW"))
        let w = measured > 1 ? measured : max(5, min(27, saved == 0 ? 20 : saved)) * 0.9
        let e = d.double(forKey: "whPerPct") > 0.05 ? d.double(forKey: "whPerPct") : 0.25 * Battery.health()
        let perMin = w / 60 / e
        let low = max(0, min(level + pct, 80) - level)
        let high = max(0, pct - low)
        let minutes = low / perMin + high / (perMin * 0.4)
        return max(5, Int((minutes / 5).rounded(.up)) * 5)
    }

    func check(level: Int, state: String, step: Int, appleMinutes: Int?) {
        let now = Date()
        guard now.timeIntervalSince(checkedAt) > 120 else { return }
        checkedAt = now
        let hour = Calendar.current.component(.hour, from: now)
        guard hour >= 6, !BatteryAdvice.asleep(now) else { return }  // pas de notification la nuit
        let (bed, leave) = moments(now: now)
        let f = Autonomy.shared.forecast(level: level, step: step, appleMinutes: appleMinutes)
        let pct = Int(f.pct.rounded())

        // 3. Avant de partir : 20 minutes avant le premier trajet de la journée
        if let leave, leave.timeIntervalSince(now) <= 20 * 60, once("leave") {
            if f.end >= bed {
                Reminders.shared.post(id: "battery-leave", title: "🔋 OK pour la journée",
                                      body: "\(pct) % : tu tiens jusqu’au coucher (\(clock(bed))), extinction prévue vers \(clock(f.end)).", url: "#/charge")
            } else if !f.low && f.endLow >= bed {
                Reminders.shared.post(id: "battery-leave", title: "🔋 Juste pour la journée",
                                      body: "\(pct) % : extinction vers \(clock(f.end)), avant ton coucher. Avec l’économie d’énergie, tu tiens jusqu’au soir.", url: "#/charge")
            } else {
                let need = Autonomy.shared.used(until: bed, ratio: f.ratio) - f.pct + 5
                Reminders.shared.post(id: "battery-leave", title: "⚠️ Prends ton chargeur",
                                      body: "\(pct) % : à ce rythme, ton iPhone s’éteint vers \(clock(f.end)), avant ton coucher (\(clock(bed))). Il manque environ \(chargeMinutes(need, from: f.pct)) min de charge.",
                                      url: "#/charge")
            }
            return
        }

        // 1 et 2 : seulement débranché, et si l'extinction tombe avant le coucher (marge de 10 minutes)
        guard state == "unplugged", f.end < bed.addingTimeInterval(-600), bed.timeIntervalSince(now) > 30 * 60 else { return }
        if !f.low && f.endLow >= bed {
            if once("eco") {
                Reminders.shared.post(id: "battery-eco", title: "🔋 Active l’économie d’énergie",
                                      body: "Sinon ton iPhone s’éteint vers \(clock(f.end)), avant ton coucher (\(clock(bed))). Avec, tu tiens jusqu’au soir.",
                                      url: "#/charge")
            }
            return
        }
        // Deuxième alerte sous 20 % si ça ne suffit toujours pas
        guard once("short") || (level <= 20 && once("short20")) else { return }
        let need = Autonomy.shared.used(until: bed, ratio: f.ratio) - f.pct + 5
        let eco = f.low ? "" : " L’économie d’énergie ne suffira pas."
        Reminders.shared.post(id: "battery-short", title: "🔋 Tu ne tiendras pas jusqu’au coucher",
                              body: "\(pct) % : extinction prévue vers \(clock(f.end)), coucher à \(clock(bed)). Recharge environ \(chargeMinutes(need, from: f.pct)) min.\(eco)",
                              url: "#/charge")
    }
}
