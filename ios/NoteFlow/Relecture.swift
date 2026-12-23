import Foundation
import CoreML

/// Relecture de la page entière : un petit modèle de français (DistilCamemBERT, licence MIT), sur l'iPhone et hors ligne,
/// dit quel mot va dans la phrase. Il ne propose rien lui-même : il départage le mot lu et des mots proches que l'image permet.
enum Relecture {
    /// Un mot de la page et ses remplaçants possibles
    struct Choice {
        let line: Int, from: Int, to: Int     // lettres `from..<to` de la ligne
        let known: Bool                       // le mot lu est dans le dictionnaire
        let words: [String]                   // le mot lu, puis les candidats
        let image: [Float]                    // écart de probabilité de l'image, face au mot lu
        let french: [Float]                   // pareil pour les suites de mots
    }
    /// Un passage du modèle : 128 morceaux de mots, 24 places cachées, 8 morceaux proposés à chacune
    struct Window {
        var ids: [Int32], mask: [Int32], place: [Int32], piece: [Int32]
        var asks: [(choice: Int, word: Int, at: [Int])]          // cases de la réponse à additionner
    }
    static let size = 128, places = 24, options = 8
    private static let cls: Int32 = 5, sep: Int32 = 6, hidden: Int32 = 32004, pad: Int32 = 1, unknown: Int32 = 3

    // MARK: Morceaux de mots (même découpage que le modèle)

    private static let start: UInt64 = 14695981039346656037, prime: UInt64 = 1099511628211
    private static let pieces: [UInt64: (id: Int32, score: Float)] = {
        guard let url = Bundle.main.url(forResource: "Morceaux", withExtension: "bin"), let d = try? Data(contentsOf: url), d.count > 4 else { return [:] }
        return d.withUnsafeBytes { b in
            let n = Int(b.loadUnaligned(as: UInt32.self))
            guard b.count == 4 + 16 * n else { return [:] }
            var o = [UInt64: (id: Int32, score: Float)](minimumCapacity: n)
            for i in 0..<n {
                o[b.loadUnaligned(fromByteOffset: 4 + 16 * i, as: UInt64.self)] =
                    (Int32(b.loadUnaligned(fromByteOffset: 12 + 16 * i, as: UInt32.self)), b.loadUnaligned(fromByteOffset: 16 + 16 * i, as: Float.self))
            }
            return o
        }
    }()

    /// `first` : début de mot (après un espace) ; sinon collé à ce qui précède
    static func cut(_ text: String, first: Bool) -> [Int32] {
        let s = (first ? [0x2581] : []) + text.precomposedStringWithCompatibilityMapping.unicodeScalars.map(\.value), n = s.count
        guard n > (first ? 1 : 0) else { return [] }
        var best = [Float](repeating: -.infinity, count: n + 1), from = [Int](repeating: 0, count: n + 1), id = [Int32](repeating: unknown, count: n + 1)
        best[0] = 0
        for i in 0..<n {
            var h = start, alone = false
            for j in i..<min(n, i + 16) {
                h = (h ^ UInt64(s[j])) &* prime
                guard let p = pieces[h] else { continue }
                if j == i { alone = true }
                if best[i] + p.score > best[j + 1] { best[j + 1] = best[i] + p.score; from[j + 1] = i; id[j + 1] = p.id }
            }
            if !alone, best[i] - 30 > best[i + 1] { best[i + 1] = best[i] - 30; from[i + 1] = i; id[i + 1] = unknown }
        }
        var o = [Int32](), j = n
        while j > 0 { o.append(id[j]); j = from[j] }
        return o.reversed()
    }

    // MARK: Passages

    static func windows(_ lines: [String], _ choices: [Choice]) -> [Window] {
        var page = [Int32](), spot = [(at: Int, count: Int, first: Bool)](repeating: (0, 0, true), count: choices.count)
        let byLine = Dictionary(grouping: choices.indices) { choices[$0].line }
        for (i, line) in lines.enumerated() {
            let c = Array(line); var at = 0
            func add(_ to: Int) {
                var k = at
                while k < to {
                    if c[k] == " " { k += 1; continue }
                    var e = k; while e < to, c[e] != " " { e += 1 }
                    page += cut(String(c[k..<e]), first: k == 0 || c[k - 1] == " "); k = e
                }
                at = to
            }
            for q in byLine[i] ?? [] {
                add(choices[q].from)
                let first = at == 0 || c[at - 1] == " ", x = cut(String(c[at..<choices[q].to]), first: first)
                spot[q] = (page.count, x.count, first); page += x; at = choices[q].to
            }
            add(c.count)
        }
        // Une question par mot et par longueur de candidat ; plusieurs mots éloignés partagent le même passage
        struct Ask { let choice: Int, length: Int, words: [(Int, [Int32])] }
        var todo = [Ask]()
        for q in choices.indices {
            let cuts = choices[q].words.enumerated().map { ($0.offset, cut($0.element, first: spot[q].first)) }
            for k in 1...5 {
                let w = cuts.filter { $0.1.count == k }
                if !w.isEmpty { todo.append(Ask(choice: q, length: k, words: Array(w.prefix(options)))) }
            }
        }
        var out = [Window]()
        while let head = todo.first {
            let begin = max(0, min(spot[head.choice].at - 24, page.count - (size - 14)))
            var x = Window(ids: [cls], mask: [], place: [], piece: [], asks: []), later = [Ask](), at = begin, last = -99
            for a in todo {
                let s = spot[a.choice], fits = s.at - last >= 7 && s.at + 16 <= begin + size - 14 && x.place.count + a.length <= places
                guard x.asks.isEmpty || fits else { later.append(a); continue }
                if s.at > at { x.ids += page[at..<s.at] }
                guard x.ids.count + a.length < size else { x.ids = Array(x.ids.prefix(size - 1)); later.append(a); at = page.count; last = page.count; continue }
                let row = x.place.count
                for j in 0..<a.length {
                    x.place.append(Int32(x.ids.count + j))
                    x.piece += (0..<options).map { $0 < a.words.count ? a.words[$0].1[j] : 0 }
                }
                for (k, w) in a.words.enumerated() { x.asks.append((a.choice, w.0, (0..<a.length).map { (row + $0) * options + k })) }
                x.ids += [Int32](repeating: hidden, count: a.length)
                at = s.at + s.count; last = at
            }
            if at < page.count { x.ids += page[at..<min(page.count, at + size)] }
            x.ids = x.ids.prefix(size - 1) + [sep]
            x.mask = x.ids.map { _ in 1 }
            while x.ids.count < size { x.ids.append(pad); x.mask.append(0) }
            while x.place.count < places { x.place.append(0); x.piece += [Int32](repeating: 0, count: options) }
            out.append(x)
            if later.count == todo.count { break }
            todo = later
        }
        return out
    }

    // MARK: Décision

    /// `answers` : réponse du modèle à chaque passage (nil : pas eu le temps). Rend les lignes et le rang des mots changés.
    static func decide(_ lines: [String], _ choices: [Choice], _ windows: [Window], _ answers: [[Float]?]) -> [(text: String, changed: Set<Int>)] {
        var score = choices.map { [Float](repeating: -25, count: $0.words.count) }, missing = Set<Int>()
        for (w, a) in zip(windows, answers) {
            guard let a, a.count == places * options else { w.asks.forEach { missing.insert($0.choice) }; continue }
            for q in w.asks { score[q.choice][q.word] = max(-25, q.at.reduce(0) { $0 + a[$1] }) }
        }
        var out = lines.map { (text: $0, changed: Set<Int>()) }
        for q in choices.indices.reversed() where !missing.contains(q) {
            let c = choices[q], root = stem(c.words[0])
            var top: Float = c.known ? 1 : -3, best: String?
            for k in 1..<max(1, c.words.count) {
                var s = c.image[k] + 0.7 * (score[q][k] - score[q][0]) + 0.15 * c.french[k]
                if c.known, stem(c.words[k]) == root { s -= 3 }           // même mot, autre accord : peut être la faute de l'élève
                if s > top { top = s; best = c.words[k] }
            }
            guard let best else { continue }
            var t = Array(out[c.line].text)
            out[c.line].changed.insert(t[..<c.from].filter { $0 == " " }.count)
            t.replaceSubrange(c.from..<c.to, with: Array(best)); out[c.line].text = String(t)
        }
        return out
    }
    private static func stem(_ w: String) -> [UInt8] {
        let f = French.plain(w.lowercased())
        for e in ["ements", "ement", "ees", "ee", "es", "ent", "e", "s", "x"] where f.count - e.count >= 3 && f.suffix(e.count).elementsEqual(e.utf8) { return Array(f.dropLast(e.count)) }
        return f
    }

    // MARK: Modèle

    private static let ready = DispatchSemaphore(value: 0)
    private static var model: MLModel?, began = false
    private static let lock = NSLock()
    /// À appeler dès l'ouverture du scan : le premier chargement après une mise à jour peut prendre plusieurs secondes
    static func warm() {
        lock.lock(); defer { lock.unlock() }
        if began { return }
        began = true
        DispatchQueue.global(qos: .userInitiated).async {
            _ = pieces
            // La puce la plus rapide qui calcule juste (le 16 bits de certaines déforme les probabilités)
            for units in [MLComputeUnits.all, .cpuAndGPU, .cpuOnly] {
                guard let m = load(units), let off = error(m) else { continue }
                if off < 0.8 { model = m; break }
            }
            ready.signal()
        }
    }
    static func load(_ units: MLComputeUnits) -> MLModel? {
        guard let url = Bundle.main.url(forResource: "Relecture", withExtension: "mlmodelc") else { return nil }
        let c = MLModelConfiguration(); c.computeUnits = units
        return try? MLModel(contentsOf: url, configuration: c)
    }
    /// Phrases témoins : plus grand écart avec les probabilités du modèle d'origine
    static func error(_ m: MLModel) -> Float? { zip(witness(m), probe.scores).map { abs($0 - $1) }.max() }
    static func witness(_ m: MLModel) -> [Float] {
        guard let w = windows(probe.lines, probe.choices).first, let a = ask(m, w) else { return [] }
        return w.asks.map { $0.at.reduce(0) { $0 + a[$1] } }
    }
    static let probe: (lines: [String], choices: [Choice], scores: [Float]) = {
        let t = [("Une tenure est une terre que le seigneur love aux paysans.", "seigneur ", "love", "loue"),
                 ("En 630, avec une année, il s'empare de la Mecque.", "avec une ", "année", "armée")]
        return (t.map(\.0), t.enumerated().map { i, p in
            let from = p.0.distance(from: p.0.startIndex, to: p.0.range(of: p.1)!.upperBound)
            return Choice(line: i, from: from, to: from + p.2.count, known: true, words: [p.2, p.3], image: [0, -1], french: [0, 0])
        }, [-15.88, -1.42, -7.79, -2.98])
    }()
    /// Modèle prêt ? Attend au plus `seconds`
    static func waits(_ seconds: Double) -> Bool {
        warm()
        guard ready.wait(timeout: .now() + seconds) == .success else { return false }
        ready.signal()
        return model != nil && !pieces.isEmpty
    }
    private static func ask(_ m: MLModel, _ w: Window) -> [Float]? {
        // Une seule rangée par tableau : Core ML peut espacer les rangées en mémoire
        func array(_ v: [Int32], _ shape: [NSNumber]) -> MLMultiArray? {
            guard let a = try? MLMultiArray(shape: shape, dataType: .int32) else { return nil }
            for i in v.indices { a[i] = NSNumber(value: v[i]) }
            return a
        }
        guard let ids = array(w.ids, [1, 128]), let mask = array(w.mask, [1, 128]), let place = array(w.place, [1, 24]), let piece = array(w.piece, [1, 192]),
              let x = try? MLDictionaryFeatureProvider(dictionary: ["ids": ids, "mask": mask, "place": place, "piece": piece]),
              let r = try? m.prediction(from: x), let a = r.featureValue(for: "logp")?.multiArrayValue, a.count == places * options else { return nil }
        return (0..<a.count).map { a[$0].floatValue }
    }

    /// Page relue, en `budget` secondes au plus : les mots restés sans réponse gardent leur première lecture
    static func fix(_ lines: [String], _ choices: [Choice], budget: Double = 0.9) -> [(text: String, changed: Set<Int>)] {
        let same = lines.map { (text: $0, changed: Set<Int>()) }
        guard !choices.isEmpty, waits(1), let model else { return same }
        let end = ProcessInfo.processInfo.systemUptime + budget, w = windows(lines, choices)
        return decide(lines, choices, w, w.map { ProcessInfo.processInfo.systemUptime < end ? ask(model, $0) : nil })
    }
}
