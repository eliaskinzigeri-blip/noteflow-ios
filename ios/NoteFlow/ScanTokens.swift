import Foundation
import CoreGraphics
import CoreImage
import Vision
#if canImport(UIKit)
import UIKit
#endif

extension HandwritingReader {
    struct Page {
        let tokens: [[String: Any]]
        let confidence: Double
        let ms: Int
        /// Schémas de la page (SchemaDetector) : { "title", "box": [x, y, largeur, hauteur] entre 0 et 1 }
        var schemas: [[String: Any]] = []
        /// Titre, définitions et exercices repérés dans le texte (ScanStructure)
        var structure = ScanStructure.Result()
        /// Documents d'une fiche d'exercices (ScanDocuments) : { "n", "title", "text", "kind", "box" }
        var documents: [[String: Any]] = []
        var json: [String: Any] {
            var out: [String: Any] = ["tokens": tokens, "confidence": confidence, "ms": ms]
            if !schemas.isEmpty { out["schemas"] = schemas }
            if !documents.isEmpty { out["documents"] = documents }
            return out.merging(structure.json) { a, _ in a }
        }
    }

    static func payload(_ pages: [Page]) -> [String: Any]? {
        guard !pages.isEmpty, pages.allSatisfy({ !$0.tokens.isEmpty }) else { return nil }
        var tokens = [[String: Any]]()
        for page in pages {
            if !tokens.isEmpty { tokens.append(["t": "\n"]) }
            tokens += page.tokens
        }
        var json = Page(tokens: tokens, confidence: pages.map(\.confidence).min() ?? 0,
                        ms: pages.reduce(0) { $0 + $1.ms }).json
        if pages.count > 1 { json["byPage"] = pages.map(\.json) }
        // Schémas de toutes les pages, avec leur numéro de page (comme ceux de Gemini)
        let schemas = pages.enumerated().flatMap { n, page in page.schemas.map { $0.merging(["page": n + 1]) { a, _ in a } } }
        if !schemas.isEmpty { json["schemas"] = schemas }
        let documents = pages.enumerated().flatMap { n, page in page.documents.map { $0.merging(["page": n + 1]) { a, _ in a } } }
        if !documents.isEmpty { json["documents"] = Array(documents.prefix(8)) }
        // Titre de la première page qui en a un ; définitions et exercices de toutes les pages (avec leur numéro de page)
        if pages.count == 1, let kind = pages[0].structure.kind { json["kind"] = kind }   // plusieurs pages : dans byPage
        if let title = pages.filter({ $0.structure.kind == nil }).compactMap(\.structure.title).first { json["title"] = title }
        let definitions = pages.flatMap(\.structure.definitions)
        if !definitions.isEmpty { json["definitions"] = Array(definitions.prefix(40)) }
        let exercises = pages.enumerated().flatMap { n, page in page.structure.exercises.map { $0.merging(["sheet": n + 1]) { a, _ in a } } }
        if !exercises.isEmpty { json["exercises"] = Array(exercises.prefix(10)) }
        return json
    }

    struct Ink {
        let width: Int
        let height: Int
        let pixels: [UInt8]

        init?(_ image: CGImage) {
            let w = image.width, h = image.height
            guard w > 0, h > 0, w <= 4096, h <= 4096,
                  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  let data = ctx.data else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            width = w
            height = h
            pixels = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: w*h*4))
        }

        static func name(_ r: Int, _ g: Int, _ b: Int) -> String? {
            let lo = min(r,g,b), hi = max(r,g,b)
            if hi-lo < 14 { return hi < 105 ? "noir" : nil }
            guard lo < 155, (hi-lo)*6 > hi else { return nil }
            if r == hi {
                if g-b > 25 && g*5 > 2*r { return "orange" }
                if b-g > 24 && b*2 > r { return "rose" }
                return "rouge"
            }
            if g == hi || (g-r > 23 && b-g < 12) { return "vert" }
            return r-g > 15 ? "violet" : "bleu"
        }

        // Les coordonnées de Vision partent du bas, les pixels de la première ligne du haut.
        func sample(_ box: CGRect) -> (String?, Bool) {
            let rect = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !rect.isNull, !rect.isEmpty else { return (nil,false) }
            let x0 = Int(rect.minX * CGFloat(width)), x1 = Int(rect.maxX * CGFloat(width))
            let y0 = Int((1-rect.maxY) * CGFloat(height)), y1 = Int((1-rect.minY) * CGFloat(height))
            var scores = [String:Int](), highlights = 0
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let i = (y*width+x)*4
                    let r = Int(pixels[i]), g = Int(pixels[i+1]), b = Int(pixels[i+2])
                    if r > 190 && g > 185 && min(r,g)-b > 70 { highlights += 1; continue }
                    if let ink = Self.name(r,g,b) {
                        scores[ink,default:0] += ink == "noir" ? 1 : 3
                    }
                }
            }
            return (scores.max(by: { $0.value < $1.value })?.key, highlights*5 > (x1-x0)*(y1-y0))
        }
    }

    static func words(_ lines: [Line], ink: Ink?, corrections: [String:String], alternatives: [Line] = [], infer: Bool = false) -> Page {
        let fixes = school.merging(corrections) { _, custom in custom }
        let circuit = lines.contains { $0.text.range(of: #"(?i)\b(circuit|lampes?|intensités?|ampèremètres?|mA)\b"#, options: .regularExpression) != nil }
        let seen = Set(lines.flatMap { ScanVocabulary.options($0.text) })
        var tokens = [[String:Any]](), counts = [String:Int]()
        var weight = 0, total = 0.0
        let written = lines.filter { $0.text.contains { !$0.isWhitespace } }
        let breaks = ScanStructure.breaks(written.map { (l: Line) -> ScanStructure.Row in
            ScanStructure.Row(text: l.text, left: Double(l.box.minX), right: Double(l.box.maxX), y: Double(1 - l.box.midY))
        })
        for (line, gap) in zip(written, breaks) {
            let nearby = alternatives.filter {
                abs($0.box.midY-line.box.midY) < 0.008 && $0.box.intersects(line.box) && $0.text != line.text
            }.flatMap { ScanVocabulary.options($0.text) }
            let raw = line.text
            let ranges = raw.ranges(of: #/\S+/#)
            guard !ranges.isEmpty else { continue }
            if !tokens.isEmpty, gap != .none { tokens.append(gap == .hard ? ["t":"\n"] : ["t":"\n", "g":false]) }
            var i = 0
            while i < ranges.count {
                let start = ranges[i].lowerBound
                var end = ranges[i].upperBound
                let prefix = circuit ? "circuit " : ""
                func convert(_ s: String) -> String {
                    guard s.contains(where: { "ILAVXCDM".contains($0) }) else { return s }
                    return String(typography(prefix + s).dropFirst(prefix.count))
                }
                let first = i
                var word = convert(String(raw[start..<end]))
                if i+1 < ranges.count && word.count <= 12 {
                    let next = ranges[i+1].upperBound
                    let pair = convert(String(raw[start..<next]))
                    if !pair.contains(where: { $0.isWhitespace }) {
                        word = pair
                        i += 1
                        end = next
                    }
                }
                let rect = line.rects.count == ranges.count ? line.rects[first].union(line.rects[i])
                    : (try? line.candidate?.boundingBox(for: start..<end))?.boundingBox ?? line.box
                let (color, highlighted) = ink?.sample(rect) ?? (nil,false)
                let (fixed, suggestion) = fixes[word].map { ($0, nil as String?) }
                    ?? (line.id != nil ? (word, nil) : ScanVocabulary.suggest(word, from: nearby, seen: seen, infer: infer))  // son écriture : dictionnaire déjà appliqué, image à l'appui
                var token: [String: Any] = ["t":fixed]
                if line.confidence < 0.6 || !line.doubt.isDisjoint(with: first...i) || suggestion != nil || (word != fixed && fixes[word] == nil) { token["u"] = true }
                if let suggestion { token["s"] = suggestion }
                if fixed != word { token["raw"] = word }
                if let color { token["c"] = color; counts[color,default:0] += word.count }
                if highlighted { token["h"] = true }
                if let id = line.id { token["l"] = id }
                tokens.append(token)
                weight += word.count
                total += Double(word.count) * line.confidence
                i += 1
            }
        }
        if let main = counts.max(by: { $0.value < $1.value })?.key {
            for j in tokens.indices where tokens[j]["c"] as? String == main { tokens[j]["c"] = nil }
        }
        return Page(tokens: tokens, confidence: total / Double(max(1,weight)), ms: 0)
    }

    /// Sans les bouts de lignes de la page d'en face (colonne d'au moins trois débuts ou fins de ligne contre le bord)
    static func thisPage(_ lines: [Line]) -> [Line] {
        let right = lines.filter { $0.box.minX > 0.85 }, left = lines.filter { $0.box.maxX < 0.1 }
        return lines.filter { !(right.count >= 3 && $0.box.minX > 0.85) && !(left.count >= 3 && $0.box.maxX < 0.1) }
    }

    /// Lignes manuscrites sûres. Sous 0,8 le modèle est devant de l'imprimé ou un dessin (mesuré sur ses pages).
    static func handwriting(_ cg: CGImage) -> [Line] { handwriting(HandModel.read(cg)) }
    static func handwriting(_ read: [HandModel.Line]) -> [Line] {
        read.filter { $0.confidence >= 0.8 && $0.text.filter { $0.isLetter || $0.isNumber }.count >= 2 }
            .map { Line(text: $0.text, box: $0.box, candidate: nil, rects: $0.words, sure: $0.confidence, id: $0.id, doubt: $0.doubt) }
    }
    /// La ligne du modèle `h` couvre-t-elle la ligne `v` de Vision ?
    static func covers(_ h: Line, _ v: Line) -> Bool {
        let shared = min(h.box.maxX, v.box.maxX) - max(h.box.minX, v.box.minX)
        return shared >= 0.6 * v.box.width && v.box.midY > h.box.minY && v.box.midY < h.box.maxY
            && abs(v.box.midY - h.box.midY) < 0.6 * max(h.box.height, v.box.height)
    }
    /// Remplace les lignes de Vision par celles du modèle, à la même place dans l'ordre de lecture
    static func combine(_ vision: [Line], _ hand: [Line]) -> [Line] {
        guard !hand.isEmpty else { return vision }
        var out = vision
        for h in hand {
            let hit = out.indices.filter { out[$0].sure == nil && covers(h, out[$0]) }
            // Vision a lu une ligne nettement plus longue (imprimé, ligne coupée) : la sienne est gardée
            if hit.isEmpty, out.contains(where: { $0.sure == nil && $0.box.intersects(h.box) && abs($0.box.midY - h.box.midY) < 0.3 * h.box.height
                && $0.box.width > 1.5 * h.box.width }) { continue }
            let at = hit.first ?? out.firstIndex { $0.box.midY < h.box.midY } ?? out.count
            for i in hit.reversed() { out.remove(at: i) }
            out.insert(h, at: min(at, out.count))
        }
        return out
    }

    /// `budget` : secondes pour cette page. La première lecture est toujours faite ; les relectures (sans quadrillage,
    /// contrastée, réduite, détaillée) seulement s'il reste du temps, de la plus utile à la moins utile.
    static func page(_ cg: CGImage, corrections: [String:String] = [:], budget: TimeInterval = 2.5) throws -> Page {
        let start = ProcessInfo.processInfo.systemUptime
        let left = { ProcessInfo.processInfo.systemUptime - start < budget }
        let full = try detect(cg, orientation: .up, vocabulary: true)
        // Petite écriture (fiche imprimée remplie à la main, page entière dans la photo) : relue par bandes agrandies,
        // qui passent avant la lecture de la page entière
        // Lecture par bandes désactivée : sur une page quadrillée elle inventait des lignes répétées dans la leçon
        let bands: [Line] = []
        let original = bands.isEmpty ? full : merge(bands, full)
        // Son écriture : lue par le modèle entraîné sur ses cahiers. L'imprimé reste à Vision.
        let read = HandModel.read(cg)
        let hand = handwriting(read)
        let known = full.isEmpty ? false : Double(full.filter { v in hand.contains { covers($0, v) } }.count) >= 0.6 * Double(full.count)
        let more = { !known && left() }       // page déjà lue par le modèle : relectures de Vision inutiles
        let clean = more() ? cleaned(cg, orientation: .up) : []   // sans le quadrillage du cahier
        let contrast = more() ? contrasted(cg, orientation: .up) : []
        let base = merge(merge(original, clean), contrast)
        let small = more() ? smaller(cg, orientation: .up) : []
        let all = thisPage(combine(order(splitTall(choose(merge(base, small), small), using: small)), hand))
        // Schémas : les étiquettes du dessin (A, B, L₁…) ne font pas partie du texte de la leçon
        let mini = SchemaDetector.small(cg)
        var found = mini.map { SchemaDetector.detect($0, text: written(read, all, width: cg.width, height: cg.height)) } ?? []
        var notes = [[SchemaLabels.Label]](repeating: [], count: found.count)
        if !found.isEmpty, let mini, let px = HandModel.Pixels(cg), let french = HandModel.french {
            french.load()
            notes = SchemaLabels.find(found, small: mini, page: .init(width: px.w, height: px.h, rgba: px.d),
                                      known: all.map { SchemaLabels.Known(text: $0.text, sure: $0.sure ?? 0.85, box: topDown($0.box)) },
                                      word: { french.isWord($0) }, read: { HandModel.labels($0, page: cg) })
            // Le cadre s'agrandit jusqu'à la fin de ses annotations
            for i in found.indices { for n in notes[i] { found[i] = found[i].union(n.box) } }
        }
        let outside = all.map { topDown($0.box) }.filter { r in !found.contains { isLabel(r, of: $0) } }
        let lines = all.filter { line in
            let r = topDown(line.box)
            return !found.contains { isLabel(r, of: $0) } || SchemaLabels.isTail(r, after: outside)
        }
        let dense = lines.reduce(0) { $0 + $1.text.count } > 800
        let extra = dense && more() ? detail(cg) : []
        let alternatives = original + full + clean + small + contrast + extra
        let result = words(ranked(lines, alternatives: alternatives), ink: Ink(cg), corrections: corrections,
                           alternatives: alternatives, infer: true)
        var page = Page(tokens: result.tokens, confidence: result.confidence,
                        ms: Int((ProcessInfo.processInfo.systemUptime-start)*1000))
        // Documents « Doc 1, Doc 2… » d'une fiche d'exercices ; un graphique d'un document n'est pas un schéma de cours
        page.documents = ScanDocuments.find(all.map {
            ScanDocuments.Line(text: typography($0.text).trimmingCharacters(in: .whitespacesAndNewlines), box: topDown($0.box))
        })
        let frames = page.documents.compactMap { d -> CGRect? in
            guard let b = d["box"] as? [Double], b.count == 4 else { return nil }
            return CGRect(x: b[0], y: b[1], width: b[2], height: b[3])
        }
        page.schemas = zip(found, notes).filter { pair in !frames.contains { $0.contains(CGPoint(x: pair.0.midX, y: pair.0.midY)) } }
            .map { schemaJSON($0.0, lines: lines, labels: $0.1) }
        page.structure = ScanStructure.analyze(result.tokens)
        // Fiche à documents : l'exercice, ce sont les lignes HORS des documents (questions, réponses, corrections), dans
        // l'ordre de lecture, avec leur couleur d'encre. Le texte des documents part à part (documents[].text).
        if !frames.isEmpty {
            let ink = Ink(cg)
            let outside = all.filter { line in
                let r = topDown(line.box)
                return !frames.contains { $0.contains(CGPoint(x: r.midX, y: r.midY)) }
            }
            let exo: [[String: Any]] = outside.compactMap { line in
                let t = typography(line.text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { return nil }
                return ["t": String(t.prefix(600)), "ink": ink?.sample(line.box).0 ?? "bleu"]
            }
            if exo.count >= 2 {
                page.structure.kind = "exercice"
                page.structure.exercises = [["lines": Array(exo.prefix(80)), "sheet": true]]
            }
        }
        return page
    }

    /// Les lignes déjà lues, pour que le détecteur de schémas ne prenne pas l'écriture pour un dessin : celles du modèle
    /// (ligne de base exacte, même peu sûres), puis celles que seul Vision a lues (imprimé).
    static func written(_ read: [HandModel.Line], _ all: [Line], width: Int, height: Int) -> [SchemaDetector.Text] {
        let hand: [SchemaDetector.Text] = read.map { (l: HandModel.Line) -> SchemaDetector.Text in
            SchemaDetector.Text(base: l.base.map { CGPoint(x: $0.x / CGFloat(width), y: $0.y / CGFloat(height)) },
                                letters: l.text.filter(\.isLetter).count, sure: l.confidence)
        }
        let printed: [SchemaDetector.Text] = all.filter { $0.sure == nil }.map { (l: Line) -> SchemaDetector.Text in
            let r = topDown(l.box), y = r.maxY - 0.2 * r.height
            return SchemaDetector.Text(base: [CGPoint(x: r.minX, y: y), CGPoint(x: r.maxX, y: y)],
                                       letters: l.text.filter(\.isLetter).count, sure: 1)
        }
        return hand + printed
    }

    /// Étiquette d'un schéma : au centre du cadre et presque entièrement dedans (une ligne de leçon dépasse largement)
    static func isLabel(_ r: CGRect, of s: CGRect) -> Bool {
        s.contains(CGPoint(x: r.midX, y: r.midY)) && min(r.maxX, s.maxX) - max(r.minX, s.minX) >= 0.6 * r.width
    }

    /// Écriture petite pour la page : la moitié des lignes font moins de 2 % de la hauteur de la page
    static func smallText(_ lines: [Line]) -> Bool {
        let heights = lines.filter { $0.text.count >= 6 }.map(\.box.height).sorted()
        return heights.count >= 12 && heights[heights.count / 2] < 0.02
    }

    /// La page relue en bandes horizontales (toute la largeur, qui se chevauchent), chacune agrandie : Vision voit alors
    /// l'écriture en plus gros. Une ligne est gardée dans la bande où tombe son centre (sans doublon aux bords).
    static func banded(_ cg: CGImage, count: Int = 4) -> [Line] {
        let W = cg.width, H = cg.height
        guard W > 0, H > 0 else { return [] }
        let step = H / count, overlap = H / 25
        let zoom = min(2.0, 4000.0 / Double(W))
        var out = [Line]()
        for b in 0..<count {
            let coreTop = b * step, coreBottom = b == count - 1 ? H : (b + 1) * step
            let y0 = max(0, coreTop - overlap), y1 = min(H, coreBottom + overlap)
            guard let crop = cg.cropping(to: CGRect(x: 0, y: y0, width: W, height: y1 - y0)),
                  let big = scaled(crop, zoom) else { continue }
            let bh = CGFloat(y1 - y0) / CGFloat(H), bottom = CGFloat(H - y1) / CGFloat(H)
            for l in (try? detect(big, orientation: .up)) ?? [] {
                // Cadre de la bande → cadre de la page (Vision : origine en bas à gauche)
                let r = CGRect(x: l.box.minX, y: bottom + l.box.minY * bh, width: l.box.width, height: l.box.height * bh)
                let center = (1 - r.midY) * CGFloat(H)
                guard center >= CGFloat(coreTop), center < CGFloat(coreBottom) else { continue }
                out.append(Line(text: l.text, box: r, candidate: l.candidate))
            }
        }
        return out
    }

    static func scaled(_ cg: CGImage, _ zoom: Double) -> CGImage? {
        let w = Int(Double(cg.width) * zoom), h = Int(Double(cg.height) * zoom)
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Cadre Vision (origine en bas à gauche) → origine en haut à gauche, comme les schémas
    static func topDown(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height) }

    /// Un schéma pour le site : son titre est la légende juste en dessous, sinon la ligne juste au-dessus (« Dans le circuit suivant, … »), sinon « Schéma » ;
    /// ses étiquettes (A, B, L₁, « lampe »…) viennent de SchemaLabels, avec leur cadre sur la page (origine en haut
    /// à gauche) : le site les place sur le schéma découpé, sans demander à une IA de les retrouver.
    static func schemaJSON(_ s: CGRect, lines: [Line], labels found: [SchemaLabels.Label] = []) -> [String: Any] {
        let above = lines.filter {
            let r = topDown($0.box)
            return r.maxY <= s.minY + 0.01 && s.minY - r.maxY < 0.12 && r.maxX > s.minX - 0.15 && r.minX < s.maxX + 0.15
        }.max { topDown($0.box).maxY < topDown($1.box).maxY }
        // Légende juste sous le schéma (« Édifice volcanique de type explosif ») : courte, centrée, sans point final
        let below = lines.filter {
            let r = topDown($0.box), t = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return r.midY > s.maxY - 0.01 && r.minY - s.maxY < 0.05 && abs(r.midX - s.midX) < 0.2 * s.width && r.width < s.width
                && t.filter(\.isLetter).count >= 8 && t.count <= 60 && !t.hasSuffix(".") && t.first?.isUppercase == true
        }.min { topDown($0.box).minY < topDown($1.box).minY }
        let title = (below ?? above).map { typography($0.text).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let round3 = { (v: CGFloat) -> Double in (Double(v) * 1000).rounded() / 1000 }
        let labels: [[String: Any]] = found.compactMap { l in
            let text = typography(l.text).trimmingCharacters(in: .whitespacesAndNewlines), r = l.box
            guard !text.isEmpty else { return nil }
            return ["text": String(text.prefix(60)), "box": [round3(r.minX), round3(r.minY), round3(r.width), round3(r.height)]]
        }
        return ["title": String((title.isEmpty ? "Schéma" : title).prefix(120)),
                "box": [round3(s.minX), round3(s.minY), round3(s.width), round3(s.height)],
                "labels": Array(labels.prefix(16))]
    }

    #if canImport(UIKit)
    static func page(_ image: UIImage, overrides: [String:String] = HandwritingReader.corrections, budget: TimeInterval = 2.5) throws -> Page {
        guard let cg = image.cgImage else { throw Failure.image }
        if image.imageOrientation == .up { return try page(cg, corrections: overrides, budget: budget) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let upright = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        guard let pixels = upright.cgImage else { throw Failure.image }
        return try page(pixels, corrections: overrides, budget: budget)
    }
    #endif
}
