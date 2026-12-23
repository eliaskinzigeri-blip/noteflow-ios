import CoreGraphics
import Foundation

/// Annotations d'un schéma (« chambre magmatique », « nuée ardente », A, B, L₁…) : la lecture ligne par ligne de la page
/// réunit des annotations voisines ou les mélange au dessin. Ici :
/// 1. l'encre du cadre est séparée en traits de dessin (grands, longs, pleins) et en lettres ; les lettres proches font des
///    mots, les mots d'une même rangée des groupes ;
/// 2. chaque groupe est relu seul, le reste du dessin effacé ; une rangée mal lue est relue par morceaux ;
/// 3. la relecture ne remplace la première lecture que si elle est plus sûre ; une lecture douteuse n'est pas montrée ;
/// 4. A, B, L₁, A₂… : lus parmi les seules étiquettes possibles ;
/// 5. deux lignes l'une sous l'autre font une seule annotation (« cheminée / magmatique »).
enum SchemaLabels {
    typealias Box = SchemaDetector.Box

    /// Une annotation : son texte et son cadre (0…1, origine en haut à gauche)
    struct Label { var text: String; var box: CGRect }
    /// Une ligne déjà lue sur la page
    struct Known { let text: String; let sure: Double; let box: CGRect }
    /// Un groupe de lettres à relire, seul sur son papier
    struct Patch { let width: Int; let height: Int; let rgba: [UInt8]; let base: [CGPoint] }
    /// Relecture : texte, sûreté, et la meilleure étiquette courte (A, L1…) avec sa log-probabilité et son avance sur la suivante
    struct Reading { let text: String; let sure: Double; let short: String; let score: Double; let lead: Double }
    struct Pixels { let width: Int; let height: Int; let rgba: [UInt8] }

    static let shorts: [String] = "ABCDEFGHIJKLMNOPRSTUVXYZ".map(String.init) + "LAIVUR".flatMap { a in "123".map { "\(a)\($0)" } }

    struct Group {
        var box: Box, ids: [Int]
        static func + (a: Group, b: Group) -> Group { Group(box: SchemaDetector.union(a.box, b.box), ids: a.ids + b.ids) }
    }

    /// Annotations de chaque schéma. `read` lit plusieurs groupes à la fois ; `word` dit si un mot est dans le dictionnaire.
    static func find(_ frames: [CGRect], small p: SchemaDetector.Small, page: Pixels, known lines: [Known],
                     word: (String) -> Bool, read: ([Patch]) -> [Reading?]) -> [[Label]] {
        guard !frames.isEmpty else { return [] }
        let W = p.width, H = p.height, S = Double(min(W, H))
        let (c, T) = SchemaDetector.contrast(p.rgba, W, H)
        let (lab, parts) = SchemaDetector.components(c.map { $0 > T }, W, H, eight: true)
        return frames.map { frame in
            var mine = lines.filter { HandwritingReader.isLabel($0.box, of: frame) }
            // Annotation à cheval sur le bord du cadre (« 100 km ») : courte et sans majuscule, sinon c'est la légende
            mine += lines.filter { l in
                !HandwritingReader.isLabel(l.box, of: frame) && l.box.minY < frame.maxY && l.box.maxY > frame.minY && l.box.width < 0.2
                    && l.box.midY > frame.minY && min(l.box.maxX, frame.maxX) - max(l.box.minX, frame.minX) >= 0.35 * l.box.width
                    && l.text.first?.isUppercase == false
            }
            var others = lines.filter { l in !mine.contains { $0.box == l.box } }.filter { $0.sure >= 0.5 && $0.text.count >= 3 }
            let tails = mine.filter { l in isTail(l.box, after: others.map(\.box)) }
            mine.removeAll { l in tails.contains { $0.box == l.box } }
            others += tails
            let rows = groups(frame, c, T, lab, parts, W, H, S, avoid: others.map(\.box))
            // Rangées entières, puis par morceaux celles qui ne sont pas nettes
            var cache = [[Int]: Reading]()
            func load(_ list: [[Int]], _ row: [Group]) -> [(key: [Int], patch: Patch)] {
                list.compactMap { r in
                    let g = row[r[0]...r[1]].dropFirst().reduce(row[r[0]], +)
                    guard cache[g.ids] == nil, let one = patch(g, lab, parts, W, H, S, page) else { return nil }
                    return (g.ids, one)
                }
            }
            func run(_ todo: [(key: [Int], patch: Patch)]) {
                for (t, r) in zip(todo, read(todo.map(\.patch))) where r != nil { cache[t.key] = r }
            }
            run(Array(rows.flatMap { load([[0, $0.count - 1]], $0) }.prefix(40)))
            func whole(_ row: [Group]) -> Reading? { cache[row.dropFirst().reduce(row[0], +).ids] }
            let unclear = rows.filter { row in row.count > 1 && !(whole(row).map { $0.sure >= 0.93 && trust($0.text, $0.sure, word) > 0 } ?? false) }
            run(Array(unclear.flatMap { row -> [(key: [Int], patch: Patch)] in
                var list = [[Int]]()
                for i in row.indices { for j in i..<min(row.count, i + 5) where j - i < row.count - 1 { list.append([i, j]) } }
                return load(list, row)
            }.prefix(60)))

            // Meilleur découpage de chaque rangée
            var found = [(label: Label, worth: Double, row: Int)](), tiny = [(Label, Reading)]()
            for (r, row) in rows.enumerated() {
                var best = [(worth: Double, list: [(Group, Reading, Double)])](repeating: (0, []), count: row.count + 1)
                for j in 1...row.count {
                    best[j] = best[j - 1]
                    for i in 0..<j {
                        let g = row[i..<j].dropFirst().reduce(row[i], +)
                        guard let one = cache[g.ids] else { continue }
                        let worth = trust(one.text, one.sure, word)
                        if worth > 0, best[i].worth + worth > best[j].worth { best[j] = (best[i].worth + worth, best[i].list + [(g, one, worth)]) }
                    }
                }
                for (g, one, worth) in best[row.count].list { found.append((Label(text: one.text, box: unit(g.box, W, H)), worth, r)) }
                if best[row.count].list.isEmpty, let one = whole(row), let g = row.dropFirst().reduce(row[0], +) as Group?,
                   Double(g.box.x1 - g.box.x0) < 0.055 * S, Double(g.box.y1 - g.box.y0) > 0.012 * S, Double(g.box.y1 - g.box.y0) < 0.05 * S {
                    tiny.append((Label(text: one.short, box: unit(g.box, W, H)), one))
                }
            }

            // Première lecture ou relecture : la plus sûre des deux
            for line in mine {
                let worth = trust(line.text, line.sure, word)
                let over = found.filter { covered($0.label.box, by: line.box) }
                guard worth > 0, worth >= 1.1 * over.reduce(0, { $0 + $1.worth }) else { continue }
                found.removeAll { covered($0.label.box, by: line.box) }
                found.append((Label(text: line.text, box: line.box), worth, -1))
            }
            let next = others.filter { trust($0.text, $0.sure, word) > 0 }.map { Label(text: $0.text, box: $0.box) }
            var out = stacked(found.map(\.label), next: next, frame: frame).map { Label(text: clean($0.text), box: $0.box) }
            out += letters(tiny.filter { t in !out.contains { $0.box.intersects(t.0.box) } })
            return out.filter { !$0.text.isEmpty }.sorted { ($0.box.minY, $0.box.minX) < ($1.box.minY, $1.box.minX) }
        }
    }

    // MARK: Lettres du cadre

    /// Mots, par rangées : tout ce qui, dans le cadre, a la taille d'une lettre et n'est pas sur une ligne de la leçon
    static func groups(_ frame: CGRect, _ c: [Float], _ T: Float, _ lab: [Int], _ parts: [Box], _ W: Int, _ H: Int, _ S: Double, avoid: [CGRect]) -> [[Group]] {
        let area = frame.insetBy(dx: -0.012 * S / Double(W), dy: -0.012 * S / Double(H))
        var list = [Group]()
        for (index, b) in parts.enumerated() {
            let w = Double(b.x1 - b.x0), h = Double(b.y1 - b.y0)
            let mid = CGPoint(x: Double(b.x0 + b.x1) / 2 / Double(W), y: Double(b.y0 + b.y1) / 2 / Double(H))
            guard area.contains(mid), h <= 0.055 * S, w <= 0.2 * S else { continue }
            if (w > 5 * h && w > 0.05 * S) || (h > 5 * w && h > 0.035 * S) { continue }       // flèche, axe
            if avoid.contains(where: { $0.insetBy(dx: -0.01, dy: -0.004).contains(mid) }) { continue }
            var values = [Float]()
            for y in b.y0..<b.y1 { for x in b.x0..<b.x1 where lab[y * W + x] == index + 1 { values.append(c[y * W + x]) } }
            if values.count < 4 || (Double(values.count) > 0.75 * w * h && min(w, h) > 0.006 * S) { continue }   // pavé plein : pierre, pointe
            if SchemaDetector.median(&values) < 1.25 * T { continue }                                                  // quadrillage
            list.append(Group(box: b, ids: [index + 1]))
        }
        guard list.count <= 700 else { return [] }                       // hachures partout
        // Lettres → mots
        var moved = true
        while moved {
            moved = false
            var i = 0
            while i < list.count {
                var j = i + 1
                while j < list.count {
                    let a = list[i].box, b = list[j].box
                    let over = min(a.y1, b.y1) - max(a.y0, b.y0), low = min(a.y1 - a.y0, b.y1 - b.y0)
                    if Double(max(a.x0, b.x0) - min(a.x1, b.x1)) < 0.0085 * S, Double(over) > 0.3 * Double(low),
                       Double(max(a.y1, b.y1) - min(a.y0, b.y0)) < 0.05 * S {
                        list[i] = list[i] + list[j]; list.remove(at: j); moved = true
                    } else { j += 1 }
                }
                i += 1
            }
        }
        list = list.filter { Double($0.box.y1 - $0.box.y0) > 0.007 * S }.sorted { ($0.box.x0, $0.box.y0) < ($1.box.x0, $1.box.y0) }
        // Mots → rangées
        var rows = [[Group]]()
        for g in list {
            var best: (gap: Int, at: Int)?
            for (r, row) in rows.enumerated() where row.count < 9 {
                let q = row[row.count - 1].box, gap = g.box.x0 - q.x1
                let over = min(g.box.y1, q.y1) - max(g.box.y0, q.y0), low = min(g.box.y1 - g.box.y0, q.y1 - q.y0)
                if Double(gap) < 0.04 * S, Double(over) > 0.25 * Double(low), best.map({ gap < $0.gap }) ?? true { best = (gap, r) }
            }
            if let b = best { rows[b.at].append(g) } else { rows.append([g]) }
        }
        return rows.filter { row in
            let b = row.dropFirst().reduce(row[0], +).box
            return Double(b.x1 - b.x0) > 0.008 * S && Double(b.y1 - b.y0) > 0.012 * S
        }
    }

    /// Le groupe découpé dans la grande image, le reste de l'encre effacé, avec sa ligne de base
    static func patch(_ g: Group, _ lab: [Int], _ parts: [Box], _ W: Int, _ H: Int, _ S: Double, _ page: Pixels) -> Patch? {
        let b = g.box, high = Double(b.y1 - b.y0), scale = Double(page.width) / Double(W)
        var tall = g.ids.map { parts[$0 - 1] }.filter { Double($0.y1 - $0.y0) > 0.35 * high }
        if tall.isEmpty { tall = g.ids.map { parts[$0 - 1] } }
        let xs = tall.map { Double($0.x0 + $0.x1) / 2 }, ys = tall.map { Double($0.y1) }
        var slope = 0.0
        if Double(b.x1 - b.x0) > 0.08 * S, tall.count >= 3 {
            let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
            let up = zip(xs, ys).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) }, down = xs.reduce(0) { $0 + ($1 - mx) * ($1 - mx) }
            slope = max(-0.25, min(0.25, up / max(down, 1)))
        }
        var rest = zip(xs, ys).map { Float($1 - slope * $0) }
        let foot = Double(SchemaDetector.median(&rest))
        let pad = Int(0.05 * S), xa = max(0, b.x0 - pad), ya = max(0, b.y0 - pad), xb = min(W, b.x1 + pad), yb = min(H, b.y1 + pad)
        let w = xb - xa, h = yb - ya, mine = Set(g.ids)
        var keep = [Bool](repeating: false, count: w * h), other = keep
        for y in 0..<h {
            for x in 0..<w {
                let id = lab[(ya + y) * W + xa + x]
                guard id > 0 else { continue }
                let ours = mine.contains(id)
                for v in max(0, y - 1)...min(h - 1, y + 1) { for u in max(0, x - 1)...min(w - 1, x + 1) {
                    if ours { keep[v * w + u] = true } else { other[v * w + u] = true }
                } }
            }
        }
        let X = Int(Double(xa) * scale), Y = Int(Double(ya) * scale)
        let PW = min(page.width, Int(Double(xb) * scale)) - X, PH = min(page.height, Int(Double(yb) * scale)) - Y
        guard PW > 8, PH > 8 else { return nil }
        var out = [UInt8](repeating: 255, count: PW * PH * 4), gone = [Int](), tone = [[Int]](repeating: [Int](repeating: 0, count: 256), count: 3), seen = 0
        for y in 0..<PH {
            let v = min(h - 1, y * h / PH)
            for x in 0..<PW {
                let i = (y * PW + x) * 4, k = ((Y + y) * page.width + X + x) * 4, m = v * w + min(w - 1, x * w / PW)
                if other[m] && !keep[m] { gone.append(i); continue }
                seen += 1
                for q in 0..<3 { let t = page.rgba[k + q]; out[i + q] = t; tone[q][Int(t)] += 1 }
            }
        }
        let paper = tone.map { list -> UInt8 in
            var n = 0
            for (t, k) in list.enumerated() { n += k; if n * 2 > seen { return UInt8(t) } }
            return 255
        }
        for i in gone { for q in 0..<3 { out[i + q] = paper[q] } }
        let f = Double(min(page.width, page.height)) / 1512, edge = 0.004 * S
        let base = [Double(b.x0) - edge, Double(b.x0 + b.x1) / 2, Double(b.x1) + edge].map { x -> CGPoint in
            CGPoint(x: (x - Double(xa)) * scale, y: (slope * x + foot - Double(ya)) * scale - 2 * f)
        }
        return Patch(width: PW, height: PH, rgba: out, base: base)
    }

    // MARK: Choix

    /// Ce que vaut une lecture : lettres × sûreté au-delà du seuil. Zéro ou moins : on ne la montre pas.
    static func trust(_ text: String, _ sure: Double, _ word: (String) -> Bool) -> Double {
        let size = text.filter { $0.isLetter || $0.isNumber }.count, letters = text.filter(\.isLetter).count
        guard size >= 3 else { return 0 }
        let words = text.lowercased().replacingOccurrences(of: "’", with: "'").split { !$0.isLetter && $0 != "'" && $0 != "-" }.map(String.init)
        let long = words.filter { $0.count >= 3 }
        let fine = long.filter { w in word(w) || w.split(whereSeparator: { "'-".contains($0) }).allSatisfy { word(String($0)) } }.count
        var need = long.isEmpty ? 0.86 : 0.77 + 0.16 * Double(long.count - fine) / Double(long.count)
        if letters == 0 { need = 0.93 }
        return Double(size) * (sure - need)
    }

    /// Fin d'un paragraphe de la leçon juste au-dessus du dessin (« … des émissions de / lave et de gaz. ») : pas une annotation
    static func isTail(_ r: CGRect, after lines: [CGRect]) -> Bool {
        lines.contains { $0.width > 0.35 && abs($0.minX - r.minX) < 0.03 && r.midY > $0.midY && r.midY - $0.midY < 0.045 }
    }

    static func covered(_ r: CGRect, by line: CGRect) -> Bool {
        let w = min(r.maxX, line.maxX) - max(r.minX, line.minX), h = min(r.maxY, line.maxY) - max(r.minY, line.minY)
        return w > 0.4 * min(r.width, line.width) && h > 0.4 * min(r.height, line.height)
    }

    /// Sans les bouts de flèche lus comme des signes (« -- chambre », « (coulée de lave »)
    static func clean(_ text: String) -> String {
        var t = text.trimmingCharacters(in: CharacterSet(charactersIn: " -–_.,;:=<>→*"))
        let open = t.filter { $0 == "(" }.count, close = t.filter { $0 == ")" }.count
        if open > close, t.hasPrefix("(") { t.removeFirst() }
        if close > open { t = t.rangeOfCharacter(from: .decimalDigits) == t.startIndex..<t.index(after: t.startIndex) ? "(" + t : t.replacingOccurrences(of: ")", with: "") }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Deux lignes de la même annotation : la seconde juste dessous, sans majuscule, alignée avec la première
    static func stacked(_ labels: [Label], next: [Label], frame: CGRect) -> [Label] {
        var out = labels.sorted { $0.box.minY < $1.box.minY }, i = 0
        func follows(_ a: Label, _ b: Label) -> Bool {
            let high = max(0.012, min(a.box.height, b.box.height))
            let over = min(a.box.maxX, b.box.maxX) - max(a.box.minX, b.box.minX)
            return b.box.midY > a.box.midY + 0.4 * high && b.box.minY - a.box.maxY < 0.7 * high && over > 0.35 * min(a.box.width, b.box.width)
                && b.text.first?.isLowercase == true && b.text.count >= 2 && a.text.count + b.text.count < 58
        }
        while i < out.count {
            if let j = out.indices.first(where: { $0 != i && follows(out[i], out[$0]) }) {
                out[i] = Label(text: out[i].text + " " + out[j].text, box: out[i].box.union(out[j].box))
                out.remove(at: j)
                if j < i { i -= 1 }
            } else if let n = next.first(where: { follows(out[i], $0) && $0.box.width < 0.5 * frame.width && $0.box.minY < frame.maxY + 0.02 }),
                      !out.contains(where: { $0.box.intersects(n.box.insetBy(dx: 0, dy: 0.3 * n.box.height)) }) {
                out[i] = Label(text: out[i].text + " " + n.text, box: out[i].box.union(n.box))   // dernière ligne sous le cadre
            } else { i += 1 }
        }
        return out
    }

    /// A, B, L₁… : gardées seulement s'il y en a au moins deux nettes (une pointe de flèche ressemble à un V)
    static func letters(_ list: [(Label, Reading)]) -> [Label] {
        var kept = list.filter { ($0.1.score > -4.5 && $0.1.lead > 3) || ($0.1.score > -2.5 && $0.1.lead > 2) }.map(\.0)
        guard kept.count >= 2 else { return [] }
        // L1 et L3 sans L2 : c'est L2
        for i in kept.indices {
            let t = kept[i].text
            if t.hasSuffix("3"), !kept.contains(where: { $0.text == t.dropLast() + "2" }) { kept[i].text = t.dropLast() + "2" }
        }
        // « A » à côté de A1 : son numéro n'a pas été vu, mieux vaut ne rien dire
        let all = kept.map(\.text)
        kept.removeAll { k in k.text.count == 1 && all.contains { $0.count == 2 && $0.hasPrefix(k.text) } }
        let sub: [Character: String] = ["1": "₁", "2": "₂", "3": "₃"]
        for i in kept.indices { kept[i].text = kept[i].text.map { sub[$0] ?? String($0) }.joined() }
        return kept
    }

    static func unit(_ b: Box, _ W: Int, _ H: Int) -> CGRect {
        CGRect(x: Double(b.x0) / Double(W), y: Double(b.y0) / Double(H), width: Double(b.x1 - b.x0) / Double(W), height: Double(b.y1 - b.y0) / Double(H))
    }
}
