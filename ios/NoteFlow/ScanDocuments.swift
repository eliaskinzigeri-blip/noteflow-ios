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

    private static let anchor = try! NSRegularExpression(pattern: #"^\s*doc(?:ument)?s?\s*\.?\s*n?°?\s*(\d{1,2})\b"#, options: [.caseInsensitive])
    private static let question = try! NSRegularExpression(
        pattern: #"^\s*(?:q\s*\.?\s*\d{1,2}|question\s*\d|\d{1,2}\s*[).]\s+\p{L}|[a-h]\s*\)\s+\p{L}|consigne|exercice\s*\d|activit[ée]\s*\d)"#,
        options: [.caseInsensitive])

    static func number(_ text: String) -> Int? {
        let range = NSRange(text.startIndex..., in: text)
        guard let m = anchor.firstMatch(in: text, range: range), let r = Range(m.range(at: 1), in: text) else { return nil }
        return Int(text[r])
    }

    static func isQuestion(_ text: String) -> Bool {
        question.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func find(_ lines: [Line]) -> [[String: Any]] {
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
