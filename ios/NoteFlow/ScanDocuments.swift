import Foundation
import CoreGraphics

/// Documents d'une fiche d'exercices (« Doc 1 : … », « Document 2 »…), découpés sans IA à partir des lignes lues par Vision.
///
/// Chaque titre « Doc n » ouvre un cadre :
/// - à droite, il s'arrête au titre « Doc » suivant sur la même rangée, ou aux questions écrites à côté (Q4 à droite du Doc 4) ;
/// - en bas, il s'arrête à la première question (« Q 1 », « 2) », « Question »…) ou au titre « Doc » suivant en dessous ;
///   sans rien en dessous, il va jusqu'à la dernière ligne de sa colonne (et au plus 60 % de la page).
/// Le texte du document est celui des lignes du cadre (pour les questions sur le document plus tard).
enum ScanDocuments {
    struct Line {
        let text: String
        let box: CGRect   // fractions de la page, origine en haut à gauche
    }

    // « Doc 1 », « Document 2 », et les lectures fréquentes du chiffre 1 (« Doc l », « Doc I »)
    private static let anchor = try! NSRegularExpression(pattern: #"^\s*doc(?:ument)?s?\s*\.?\s*n?°?\s*([0-9lI|]{1,2})(?=\s|:|$|[.,)\-–])"#, options: [.caseInsensitive])
    // Lectures abîmées du mot « Doc » (« Dos 1 : », « Dec 3 : », « los 2 : ») : acceptées seulement suivies de « : »,
    // pour ne pas prendre « Des 3 libertés » pour un document
    private static let loose = try! NSRegularExpression(pattern: #"^\s*[dl][o0ea][cseé]\s*\.?\s*([0-9lI|]{1,2})\s*:"#, options: [.caseInsensitive])
    // Un titre « Doc n : » au milieu d'une ligne : Vision a collé deux colonnes (« Doc 1 : La conquête… Doc 2 : Extrait… »)
    private static let inner = try! NSRegularExpression(pattern: #"\s((?:doc(?:ument)?|[dl][o0ea][cseé])\s*\.?\s*n?°?\s*[0-9lI|]{1,2}\s*:)"#, options: [.caseInsensitive])
    private static let question = try! NSRegularExpression(
        pattern: #"^\s*(?:q\s*\.?\s*\d{1,2}|question\s*\d|\d{1,2}\s*[).]\s+\p{L}|[a-h]\s*\)\s+\p{L}|consigne|exercice\s*\d|activit[ée]\s*\d)"#,
        options: [.caseInsensitive])

    static func number(_ text: String) -> Int? {
        let range = NSRange(text.startIndex..., in: text)
        guard let m = anchor.firstMatch(in: text, range: range) ?? loose.firstMatch(in: text, range: range),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return Int(String(text[r]).replacingOccurrences(of: "l", with: "1").replacingOccurrences(of: "I", with: "1")
            .replacingOccurrences(of: "|", with: "1"))
    }

    /// Lignes où Vision a collé plusieurs colonnes : coupées avant chaque titre « Doc n : » (cadre au prorata du texte)
    static func split(_ lines: [Line]) -> [Line] {
        lines.flatMap { l -> [Line] in
            let ns = l.text as NSString
            let found = isQuestion(l.text) ? [] : inner.matches(in: l.text, range: NSRange(location: 0, length: ns.length))
            guard !found.isEmpty, ns.length > 0 else { return [l] }
            let cuts = [0] + found.map { $0.range(at: 1).location }
            return cuts.enumerated().compactMap { i, c in
                let end = i + 1 < cuts.count ? cuts[i + 1] : ns.length
                let t = ns.substring(with: NSRange(location: c, length: end - c)).trimmingCharacters(in: .whitespaces)
                guard !t.isEmpty else { return nil }
                let x0 = l.box.minX + l.box.width * CGFloat(c) / CGFloat(ns.length)
                let x1 = l.box.minX + l.box.width * CGFloat(end) / CGFloat(ns.length)
                return Line(text: t, box: CGRect(x: x0, y: l.box.minY, width: x1 - x0, height: l.box.height))
            }
        }
    }

    static func isQuestion(_ text: String) -> Bool {
        question.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func find(_ raw: [Line]) -> [[String: Any]] {
        let lines = split(raw)
        let anchors = lines.compactMap { l in number(l.text).map { (n: $0, line: l) } }
        guard !anchors.isEmpty else { return [] }
        let questions = lines.filter { number($0.text) == nil && isQuestion($0.text) }
        var out = [[String: Any]]()
        var seen = Set<Int>()
        for (n, a) in anchors where !seen.contains(n) {
            seen.insert(n)
            let top = a.box.minY - 0.005
            let left = max(0, a.box.minX - 0.01)
            var right: CGFloat = 0.99
            // Titre « Doc » suivant sur la même rangée : la colonne s'arrête avant
            for (_, b) in anchors where abs(b.box.minY - a.box.minY) < 0.04 && b.box.minX > a.box.minX + 0.05 {
                right = min(right, b.box.minX - 0.01)
            }
            // Questions écrites à côté du document (pas en dessous) : elles bornent la droite
            for q in questions where q.box.minX > a.box.minX + 0.15 && q.box.minY > a.box.minY - 0.02 && q.box.minY < a.box.minY + 0.12 {
                right = min(right, q.box.minX - 0.01)
            }
            let overlaps = { (r: CGRect) in r.minX < right - 0.02 && r.maxX > left + 0.02 }
            // En bas : première question ou premier titre « Doc » de la même colonne
            let stops = (questions.map(\.box) + anchors.filter { $0.n != n }.map { $0.line.box })
                .filter { $0.minY > a.box.maxY - 0.002 && overlaps($0) }
            var bottom: CGFloat
            if let stop = stops.map(\.minY).min() {
                bottom = stop - 0.005
            } else {
                // Rien en dessous : dernière ligne de la colonne (un graphique ou une image n'a pas de texte, d'où pas de
                // limite d'écart), jusqu'à une ligne plus large que la colonne (réponse écrite en travers de la page)
                bottom = a.box.maxY
                for l in lines.sorted(by: { $0.box.minY < $1.box.minY }) where l.box.minY > a.box.maxY - 0.002 && overlaps(l.box) {
                    if l.box.minX < left - 0.05 || l.box.maxX > right + 0.05 { break }
                    bottom = max(bottom, l.box.maxY)
                }
                bottom += 0.01
            }
            bottom = min(bottom, top + 0.6, 1)
            let w = right - left, h = bottom - top
            guard w >= 0.08, h >= 0.04 else { continue }
            let frame = CGRect(x: left, y: top, width: w, height: h)
            let inside = lines.filter { $0.text != a.text && frame.contains(CGPoint(x: $0.box.midX, y: $0.box.midY)) }
            let text = inside.map(\.text).joined(separator: "\n")
            let title = a.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let r3 = { (v: CGFloat) -> Double in (Double(v) * 1000).rounded() / 1000 }
            out.append(["n": n, "title": String(title.prefix(120)), "text": String(text.prefix(2500)),
                        "kind": text.count > 150 ? "texte" : "image",
                        "box": [r3(frame.minX), r3(frame.minY), r3(frame.width), r3(frame.height)]])
            if out.count == 8 { break }
        }
        return out
    }
}
