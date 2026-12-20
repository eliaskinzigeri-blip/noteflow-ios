import Foundation

/// Ce qu'on trouve dans le texte d'une leçon, sans IA, avec les règles de ScanRules.json :
/// - le titre (« Chapitre H2 : L'Europe des Lumières ») ;
/// - les définitions (« … est appelée un nœud », « Philosophe des Lumières : … », « On appelle … ») et le vocabulaire
///   marqué d'une « * » (« exode urbain* ») ;
/// - les exercices (« Exercice 3 », « Ex. 4 p. 112 », « Activité 2 »…) avec leurs lignes et la couleur de chaque morceau :
///   bleu ou noir = l'élève, rouge ou vert = la correction (Groq les corrige ensuite sur le serveur, sans les photos).
enum ScanStructure {
    struct Rules {
        let definition: [NSRegularExpression]
        let vocabulaire: [NSRegularExpression]
        let titre: [NSRegularExpression]
        let exercice: [NSRegularExpression]
    }

    static let rules: Rules? = load(Bundle.main.url(forResource: "ScanRules", withExtension: "json"))

    static func load(_ url: URL?) -> Rules? {
        guard let url, let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func list(_ key: String) -> [NSRegularExpression] {
            ((json[key] as? [String]) ?? []).compactMap { try? NSRegularExpression(pattern: $0) }
        }
        return Rules(definition: list("definition"), vocabulaire: list("vocabulaire"), titre: list("titre"), exercice: list("exercice"))
    }

    /// Un paragraphe : son texte et ses morceaux par couleur (nil = encre principale de la page)
    struct Paragraph {
        var text: String
        var chunks: [(ink: String?, text: String)]
    }

    static func paragraphs(_ tokens: [[String: Any]]) -> [Paragraph] {
        var out = [Paragraph](), words = [(String, String?)]()
        func flush() {
            guard !words.isEmpty else { return }
            var chunks = [(ink: String?, text: String)]()
            for (w, c) in words {
                if let last = chunks.last, last.ink == c { chunks[chunks.count - 1].text += " " + w } else { chunks.append((c, w)) }
            }
            out.append(Paragraph(text: words.map(\.0).joined(separator: " "), chunks: chunks))
            words = []
        }
        for t in tokens {
            guard let w = t["t"] as? String else { continue }
            if w == "\n" { flush(); continue }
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
        // Page d'exercices (fiche avec « Q 1, doc 1 », « Doc 2 », « Exercice 3 »… au moins deux fois) : toute la page part en
        // UN exercice (questions, réponses de l'élève et corrections, avec leurs couleurs) ; l'IA regroupe les questions.
        if paras.filter({ first(rules.exercice, in: $0.text) != nil }).count >= 2 {
            result.kind = "exercice"
            var lines = [[String: String]]()
            for p in paras { for c in p.chunks { lines.append(["t": String(c.text.prefix(600)), "ink": c.ink ?? "bleu"]) } }
            if lines.count >= 2 {
                result.title = paras.first.map { String($0.text.prefix(80)) }
                result.exercises = [["lines": Array(lines.prefix(80))]]
            }
            return result
        }
        var seenTerms = Set<String>()
        var exercise: (numero: String?, page: String?, lines: [[String: String]])?
        func closeExercise() {
            if let e = exercise, e.lines.count >= 2 {   // un titre d'exercice seul n'est pas un exercice
                var item: [String: Any] = ["lines": e.lines]
                if let n = e.numero { item["numero"] = n }
                if let p = e.page { item["page"] = p }
                result.exercises.append(item)
            }
            exercise = nil
        }
        for p in paras {
            let text = p.text
            if let m = first(rules.exercice, in: text) {
                closeExercise()
                exercise = (group(m, "numero", in: text), group(m, "page", in: text), [])
            } else if exercise != nil, first(rules.titre, in: text) != nil, !text.lowercased().hasPrefix("correction"),
                      text.range(of: #"^\s*[0-9a-z]\s*[.)]"#, options: .regularExpression) == nil {
                closeExercise()   // une nouvelle partie de la leçon (« II. », « Chapitre », « Loi de… ») termine l'exercice ;
                                  // pas une question numérotée (« 1) », « a) ») qui en fait partie
            }
            if exercise != nil {
                for c in p.chunks { exercise!.lines.append(["t": c.text, "ink": c.ink ?? "bleu"]) }
                continue
            }
            if result.title == nil, first(rules.titre, in: text) != nil,
               text.range(of: #"(?i)^\s*chap"#, options: .regularExpression) != nil {
                result.title = String(text.prefix(80))
            }
            for s in sentences(text) {
                var term: String?
                if let m = first(rules.definition, in: s) { term = group(m, "terme", in: s) }
                if term == nil, let m = first(rules.vocabulaire, in: s) { term = group(m, "terme", in: s) }
                guard let t = term, t.count >= 2, t.count <= 60, seenTerms.insert(t.lowercased()).inserted else { continue }
                result.definitions.append(["term": t, "text": String(s.prefix(1500))])
            }
        }
        closeExercise()
        result.definitions = Array(result.definitions.prefix(40))
        result.exercises = Array(result.exercises.prefix(10))
        return result
    }
}
