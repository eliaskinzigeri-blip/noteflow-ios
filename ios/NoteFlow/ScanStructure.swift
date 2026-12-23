import Foundation

/// Ce qu'on trouve dans le texte d'une leçon, sans IA, avec les règles de ScanRules.json :
/// - les paragraphes : l'écart entre deux lignes est comparé à l'interligne de la page, et une question, un tiret, un numéro
///   ou « Terme : » commence toujours un paragraphe ;
/// - le titre (« Chapitre H2 : L'Europe des Lumières ») ;
/// - les définitions (« Une tenure : … », « … est appelée un nœud », « On appelle … ») et le vocabulaire marqué d'une « * » ;
/// - les exercices, avec ou sans titre : « Exercice 3 », « Act p 42 », « Consigne », suite de questions numérotées ou non,
///   réponses numérotées qui continuent la page d'avant, correction. Chaque morceau garde sa couleur : bleu ou noir = l'élève,
///   rouge ou vert = la correction (Groq les corrige ensuite sur le serveur, sans les photos).
/// Mis au point sur les pages de l'élève ; cas de test dans ScanRules.json et scripts/test-lecture.swift.
enum ScanStructure {
    struct Rules {
        let definition: [NSRegularExpression]
        let vocabulaire: [NSRegularExpression]
        let titre: [NSRegularExpression]
        let exercice: [NSRegularExpression]
        let fiche: [NSRegularExpression]
        let structure: [String: NSRegularExpression]

        func matches(_ key: String, _ text: String) -> Bool { find(key, text) != nil }
        func find(_ key: String, _ text: String) -> NSTextCheckingResult? {
            structure[key]?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        }
        /// Une question ou une consigne (« Où se situe… ? », « Explique… »)
        func asks(_ text: String) -> Bool { text.contains("?") || matches("question", text) }
        func withoutBullet(_ text: String) -> String {
            guard let m = find("puce", text), let r = Range(m.range, in: text) else { return text }
            return String(text[r.upperBound...])
        }
    }

    static let rules: Rules? = load(Bundle.main.url(forResource: "ScanRules", withExtension: "json"))

    static func load(_ url: URL?) -> Rules? {
        guard let url, let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func list(_ key: String) -> [NSRegularExpression] {
            ((json[key] as? [String]) ?? []).compactMap { try? NSRegularExpression(pattern: $0) }
        }
        let structure = ((json["structure"] as? [String: String]) ?? [:]).compactMapValues { try? NSRegularExpression(pattern: $0) }
        return Rules(definition: list("definition"), vocabulaire: list("vocabulaire"), titre: list("titre"), exercice: list("exercice"),
                     fiche: list("fiche"), structure: structure)
    }

    // MARK: Paragraphes

    /// Une ligne lue : son texte, ses bords gauche et droit, sa hauteur dans la page (0 en haut, 1 en bas)
    struct Row { let text: String; let left: Double; let right: Double; let y: Double }
    enum Break { case none, soft, hard }   // soft : nouveau paragraphe sans espace au-dessus ; hard : avec un espace

    /// Avant chaque ligne : continue-t-elle le paragraphe ?
    static func breaks(_ rows: [Row], rules: Rules? = ScanStructure.rules) -> [Break] {
        guard let first = rows.first else { return [] }
        let gaps = zip(rows, rows.dropFirst()).map { $1.y - $0.y }.filter { $0 > 0.008 }.sorted()
        var pitch = 0.025                                         // interligne habituel de ses pages
        if gaps.count >= 4 { pitch = quantile(gaps, 0.5) }
        if gaps.count >= 6 { pitch = min(pitch, quantile(gaps, 0.4)) }
        let edge = quantile(rows.map(\.right).sorted(), 0.85)
        var out = [Break.hard], prev = first
        for r in rows.dropFirst() {
            let t = r.text.trimmingCharacters(in: .whitespaces), p = prev.text.trimmingCharacters(in: .whitespaces)
            let gap = r.y - prev.y
            let capital = t.first?.isUppercase == true
            if gap > 1.5 * pitch || gap < -0.05 {
                out.append(.hard)
            } else if p.hasSuffix("?") || rules?.matches("debut", t) == true
                || (prev.right < edge - 0.12 && p.last.map { ".!:…".contains($0) } == true)
                || (prev.right < edge - 0.3 && capital)
                || (rules?.matches("terme", t) == true && (p.last.map { ".:!)…".contains($0) } == true
                    || rules?.matches("terme", p) == true && prev.right < edge - 0.05 || rules?.matches("lexique", p) == true))
                || (capital && t.hasSuffix("?") && rules?.matches("question", t) == true) {
                out.append(.soft)
            } else {
                out.append(.none)
            }
            prev = r
        }
        return out
    }

    static func quantile(_ sorted: [Double], _ q: Double) -> Double {
        guard let last = sorted.last else { return 0 }
        let at = q * Double(sorted.count - 1), low = Int(at)
        return low + 1 < sorted.count ? sorted[low] + (at - Double(low)) * (sorted[low + 1] - sorted[low]) : last
    }

    /// Un paragraphe : son texte et ses morceaux par couleur (nil = encre principale de la page)
    struct Paragraph {
        var text: String
        var chunks: [(ink: String?, text: String)]
        var spaced = true      // un espace au-dessus
    }

    static func paragraphs(_ tokens: [[String: Any]]) -> [Paragraph] {
        var out = [Paragraph](), words = [(String, String?)](), spaced = true
        func flush() {
            guard !words.isEmpty else { return }
            var chunks = [(ink: String?, text: String)]()
            for (w, c) in words {
                if let last = chunks.last, last.ink == c { chunks[chunks.count - 1].text += " " + w } else { chunks.append((c, w)) }
            }
            out.append(Paragraph(text: words.map(\.0).joined(separator: " "), chunks: chunks, spaced: spaced))
            words = []
        }
        for t in tokens {
            guard let w = t["t"] as? String else { continue }
            if w == "\n" { flush(); spaced = t["g"] as? Bool ?? true; continue }
            words.append((w, t["c"] as? String))
        }
        flush()
        return out
    }

    static func first(_ regexes: [NSRegularExpression], in text: String) -> NSTextCheckingResult? {
        let range = NSRange(text.startIndex..., in: text)
        for r in regexes { if let m = r.firstMatch(in: text, range: range) { return m } }
        return nil
    }

    static func group(_ m: NSTextCheckingResult, _ name: String, in text: String) -> String? {
        let names = m.regularExpression?.pattern.contains("(?<\(name)>") ?? false
        guard names else { return nil }       // nom absent de cette règle
        let r = m.range(withName: name)
        guard r.location != NSNotFound, let range = Range(r, in: text) else { return nil }
        let v = text[range].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "«»\"“”:*")))
        return v.isEmpty ? nil : v
    }

    /// Phrases d'un paragraphe (point, point d'exclamation ou d'interrogation suivi d'une espace)
    static func sentences(_ text: String) -> [String] {
        var out = [String](), cur = ""
        let chars = Array(text)
        for (i, c) in chars.enumerated() {
            cur.append(c)
            if ".!?".contains(c) && (i + 1 == chars.count || chars[i + 1] == " ") && !cur.hasSuffix("p.") && !cur.hasSuffix("Ex.") {
                out.append(cur.trimmingCharacters(in: .whitespaces)); cur = ""
            }
        }
        if !cur.trimmingCharacters(in: .whitespaces).isEmpty { out.append(cur.trimmingCharacters(in: .whitespaces)) }
        return out
    }

    struct Result {
        /// "exercice" : page d'exercices (fiche, questions) ; elle n'entre pas dans le texte de la leçon
        var kind: String?
        var title: String?
        var definitions: [[String: Any]] = []
        var exercises: [[String: Any]] = []
        var json: [String: Any] {
            var out = [String: Any]()
            if let kind { out["kind"] = kind }
            if let title { out["title"] = title }
            if !definitions.isEmpty { out["definitions"] = definitions }
            if !exercises.isEmpty { out["exercises"] = exercises }
            return out
        }
    }

    static func analyze(_ tokens: [[String: Any]], rules: Rules? = ScanStructure.rules) -> Result {
        guard let rules else { return Result() }
        var result = Result()
        let paras = paragraphs(tokens)
        // Fiche photocopiée (« Q 1, doc 1 », « Doc 2 »… au moins deux fois) : toute la page part en UN exercice (questions,
        // réponses de l'élève et corrections, avec leurs couleurs) ; l'IA regroupe les questions.
        if paras.filter({ first(rules.fiche, in: $0.text) != nil }).count >= 2 {
            result.kind = "exercice"
            let lines = pieces(paras)
            if lines.count >= 2 {
                result.title = paras.first.map { String($0.text.prefix(80)) }
                result.exercises = [["lines": Array(lines.prefix(80))]]
            }
            return result
        }
        let (found, lesson) = exercises(paras, rules)
        for e in found.prefix(10) {
            var item: [String: Any] = ["lines": Array(pieces(e.paras.map { paras[$0] }).prefix(80))]
            if let n = e.number { item["numero"] = n }
            if let p = e.page { item["page"] = p }
            result.exercises.append(item)
        }
        // Presque rien d'autre que des exercices sur la page : elle n'entre pas dans la leçon
        let size = { (list: [Int]) -> Int in list.reduce(0) { $0 + paras[$1].text.count } }
        let whole = size(Array(paras.indices))
        if !found.isEmpty, Double(size(lesson)) < 0.15 * Double(whole) {
            result.kind = "exercice"
            if let t = paras.first?.text, !rules.matches("numero", t) { result.title = String(t.prefix(80)) }
            return result
        }
        for i in lesson where result.title == nil {
            let text = paras[i].text
            if first(rules.titre, in: text) != nil, text.range(of: #"(?i)^\s*chap"#, options: .regularExpression) != nil {
                result.title = String(text.prefix(80))
            }
        }
        result.definitions = Array(definitions(paras, lesson, rules).prefix(40)).map { ["term": $0.term, "text": String($0.text.prefix(1500))] }
        return result
    }

    static func pieces(_ paras: [Paragraph]) -> [[String: String]] {
        paras.flatMap { p in p.chunks.map { ["t": String($0.text.prefix(600)), "ink": $0.ink ?? "bleu"] } }
    }

    // MARK: Exercices

    struct Exercise {
        var number: String?
        var page: String?
        var paras: [Int]
        var last = 0            // dernier numéro de question
        var free = false        // correction : tout ce qui suit en fait partie
        var waits = false       // une question attend sa réponse
    }

    /// Exercices de la page (paragraphes de chacun) et paragraphes qui restent dans la leçon.
    static func exercises(_ paras: [Paragraph], _ rules: Rules) -> ([Exercise], [Int]) {
        var out = [Exercise](), lesson = [Int](), now: Exercise?, numbered = false
        func close() {
            if let e = now { if e.paras.count >= 2 { out.append(e) } else { lesson += e.paras } }
            now = nil
        }
        let items = paras.map { p -> (n: Int, rest: String)? in
            guard let m = rules.find("numero", p.text), let n = group(m, "numero", in: p.text).flatMap({ Int($0) }) else { return nil }
            return (n, group(m, "reste", in: p.text) ?? "")
        }
        let titles = paras.map { first(rules.exercice, in: $0.text) }
        let headings = paras.map { rules.matches("lecon", $0.text) }
        // Question sans numéro : finit par « ? », ou consigne après un tiret
        func bare(_ k: Int) -> Bool {
            guard paras.indices.contains(k), !headings[k], items[k] == nil else { return false }
            let t = paras[k].text
            return t.hasSuffix("?") || dash(k)
        }
        func dash(_ k: Int) -> Bool {
            guard paras.indices.contains(k), !headings[k], items[k] == nil, rules.matches("puce", paras[k].text) else { return false }
            return rules.asks(rules.withoutBullet(paras[k].text))
        }
        for (i, p) in paras.enumerated() {
            let t = p.text, isFirst = !numbered
            if items[i] != nil { numbered = true }
            if let m = titles[i] {
                let correction = rules.matches("correction", t)
                if now != nil, rules.matches("suite", t) {          // « Consigne 2 », « Correction » : même exercice
                    now!.paras.append(i); now!.free = now!.free || correction; now!.last = 0; now!.waits = true
                } else {
                    close()
                    now = Exercise(number: group(m, "numero", in: t), page: group(m, "page", in: t) ?? group(m, "page2", in: t),
                                   paras: [i], free: correction, waits: true)
                }
                continue
            }
            if let (n, rest) = items[i] {
                let q = rules.asks(rest)
                if let e = now, (1...3).contains(n - e.last) || q || e.free || (e.waits && n <= 2) {
                    now!.paras.append(i); now!.last = n; now!.waits = q
                    continue
                }
                let next = items[min(i + 1, items.count)..<min(i + 7, items.count)].contains { $0?.n == n + 1 }
                let method = i > 0 && rules.matches("methode", paras[i - 1].text)
                let corrected = n == 1 && paras.indices.contains { $0 > i && titles[$0] != nil && rules.matches("correction", paras[$0].text) }
                let long = rest.count > 60 || t.last.map { ".?!:".contains($0) } == true
                // réponses qui continuent la page d'avant (« 2) … 3) … »)
                let follows = isFirst && n >= 2 && long && i <= 6
                if now == nil, !method, (q && (next || rest.contains("?"))) || corrected || follows {
                    now = Exercise(paras: [i], last: n, waits: q)
                } else {
                    close()
                    lesson.append(i)
                }
                continue
            }
            if now != nil {
                let q = rules.asks(rules.withoutBullet(t))
                if headings[i] { close(); lesson.append(i) }
                // « b) … » continue l'exercice, même après un espace
                else if t.range(of: #"^\s*[a-h]\s?\)"#, options: .regularExpression) != nil { now!.paras.append(i); now!.waits = false }
                else if now!.free || !p.spaced { now!.paras.append(i); now!.waits = false }
                else if q || now!.waits { now!.paras.append(i); now!.waits = q }
                else { close(); lesson.append(i) }
                continue
            }
            let answered = bare(i) && i + 1 < paras.count && !bare(i + 1) && !headings[i + 1] && (bare(i + 2) || bare(i + 3))
            if answered || (dash(i) && (1...3).contains { dash(i + $0) }) {
                now = Exercise(paras: [i], waits: true)
            } else {
                lesson.append(i)
            }
        }
        close()
        return (out, lesson.sorted())
    }

    // MARK: Définitions et vocabulaire

    static func definitions(_ paras: [Paragraph], _ lesson: [Int], _ rules: Rules) -> [(term: String, text: String)] {
        var out = [(term: String, text: String)](), seen = Set<String>(), vocabulary = false
        func add(_ term: String?, _ text: String) {
            guard let t = term?.trimmingCharacters(in: CharacterSet(charactersIn: " «»\"“”:*.,")), (2...60).contains(t.count),
                  t.range(of: #"\p{L}{2}"#, options: .regularExpression) != nil, seen.insert(t.lowercased()).inserted else { return }
            out.append((t, text.trimmingCharacters(in: .whitespaces)))
        }
        for i in lesson {
            let text = paras[i].text
            if rules.matches("lexique", text) {
                vocabulary = true
                if let m = first(Array(rules.vocabulaire.dropFirst()), in: text) { add(group(m, "terme", in: text), text) }
                continue
            }
            let numbered = rules.matches("numero", text)
            if numbered || rules.matches("lecon", text) { vocabulary = false }
            // « - Social : liberté et égalité » dans une liste annoncée par « … domaines : » n'est pas une définition
            var listed = false
            if !vocabulary, rules.matches("puce", text) {
                var k = i - 1
                while k >= 0, rules.matches("puce", paras[k].text), !paras[k].text.hasSuffix(":") { k -= 1 }
                listed = k >= 0 && paras[k].text.hasSuffix(":")
            }
            if !listed, !numbered, !rules.asks(text), let r = rules.definition.first,
               let m = r.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) {
                add(group(m, "terme", in: text), text)
            } else if vocabulary, let m = rules.find("motdef", text) {     // liste : « to wake up : se réveiller »
                add(group(m, "terme", in: text), text)
            }
            for var s in sentences(text) {
                if let m = rules.find("annonce", s), let r = Range(m.range, in: s) { s = String(s[r.upperBound...]) }   // « Bilan : … »
                if !s.contains("?"), let m = first(Array(rules.definition.dropFirst()), in: s) { add(group(m, "terme", in: s), s) }
                guard let star = rules.structure["etoile"] else { continue }
                for m in star.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                    if let r = Range(m.range(at: 1), in: s) { add(starred(String(s[r])), s) }
                }
            }
        }
        return out
    }

    private static let linkWords = Set(("un une le la les des du ce cet cette ces son sa ses leur leurs au aux dans pour avec ou et en par est "
        + "sont sur sous à que qui dont comme entre").split(separator: " ").map(String.init))

    /// Les mots devant l'étoile → le terme seul : « dans des bidonvilles » → « bidonvilles », « c'est l'exode rural » → « exode rural »
    static func starred(_ text: String) -> String {
        var words = text.split(separator: " ").map { $0.replacingOccurrences(of: "’", with: "'") }, from = 0
        for (i, w) in words.dropLast().enumerated() {
            let low = w.lowercased()
            if linkWords.contains(low) || ["c'", "qu'", "s'", "n'"].contains(where: low.hasPrefix) { from = i + 1 }
            else if low.hasPrefix("l'"), i > 0 { from = max(from, i) }
        }
        words = Array(words[from...])
        while words.count > 1, words[0].lowercased() == "de" { words.removeFirst() }
        let term = words.joined(separator: " ")
        return term.lowercased().hasPrefix("l'") || term.lowercased().hasPrefix("d'") ? String(term.dropFirst(2)) : term
    }
}
