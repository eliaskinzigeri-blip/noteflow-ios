import Foundation
import Vision
import CoreImage
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

enum HandwritingReader {
    enum Failure: LocalizedError {
        case french, image
        var errorDescription: String? {
            switch self {
            case .french: return "Français indisponible dans Vision sur cet appareil."
            case .image: return "Image impossible à ouvrir."
            }
        }
    }

    // Liste générale, indépendante des cahiers. Les choix personnels ont priorité.
    static let school: [String:String] = {
        let words = "école élève élèves collège lycée français mathématiques géographie géométrie éducation activité activités évaluation énoncé énoncés réponse réponses résultat résultats méthode expérience expériences exemple définition définitions propriété propriétés théorème hypothèse hypothèses résumé leçon leçons chapitre unité unités équation équations énergie électricité température durée quantité fréquence période année années siècle siècles février août décembre première deuxième troisième quatrième cinquième sixième septième huitième neuvième dixième"
        var map = [String:String]()
        for word in words.split(separator: " ").map(String.init) {
            for form in [word, word.capitalized] {
                let key = form.folding(options: .diacriticInsensitive, locale: Locale(identifier: "fr_FR"))
                if key != form { map[key] = form }
            }
        }
        return map
    }()

    static var corrections: [String: String] {
        UserDefaults.standard.dictionary(forKey: "NoteFlow.localCorrections") as? [String: String] ?? [:]
    }

    static func save(_ json: String) throws {
        let map = try JSONDecoder().decode([String:String].self, from: Data(json.utf8))
        guard map.allSatisfy({ !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        UserDefaults.standard.set(map, forKey: "NoteFlow.localCorrections")
    }

    // Correspondances exactes, accents et casse compris. Une seule passe.
    static func correct(_ text: String, with map: [String:String]) -> String {
        let keys = map.keys.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        guard !keys.isEmpty else { return text }
        let edge = #"[\p{L}\p{M}\p{N}_]"#
        let choices = keys.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: "(?<!"+edge+")(?:"+choices+")(?!"+edge+")") else { return text }
        let source = text as NSString
        let result = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            if let value = map[source.substring(with: match.range)] {
                result.replaceCharacters(in: match.range, with: value)
            }
        }
        return result as String
    }

    struct Line {
        let text: String
        let box: CGRect
        let candidate: VNRecognizedText?
        var rects: [CGRect] = []              // cadre de chaque mot, lignes lues par HandModel
        var sure: Double? = nil               // confiance de HandModel ; nil = lu par Vision
        var id: String? = nil                 // image de la ligne chez HandModel
        var doubt: Set<Int> = []              // rang des mots à vérifier (absents du dictionnaire)
        var confidence: Double { sure ?? Double(candidate?.confidence ?? 0) }
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func contrasted(_ image: CGImage, orientation: CGImagePropertyOrientation) -> [Line] {
        let ci = CIImage(cgImage: image).applyingFilter("CIColorControls",
            parameters: ["inputContrast": 1.6, "inputSaturation": 0])
        guard let gray = context.createCGImage(ci, from: ci.extent),
              let other = try? detect(gray, orientation: orientation) else { return [] }
        return other
    }

    static func merge(_ original: [Line], _ other: [Line]) -> [Line] {
        if original.isEmpty { return other }
        // Conserver l’ordre de Vision, même sur une page retournée.
        var result = original
        for (index, line) in other.enumerated() {
            if line.text.filter({ $0.isLetter || $0.isNumber }).count < 3 { continue }
            let y = line.box.midY
            let covered = original.contains {
                abs($0.box.midY - y) < max($0.box.height, line.box.height) * 0.62
            }
            if covered || result.contains(where: { $0.text == line.text && $0.box.intersects(line.box) }) { continue }
            // Insérer après le dernier voisin commun aux deux lectures.
            let previous = other.prefix(index).reversed().compactMap { neighbor -> Int? in
                result.indices.filter { j in
                    abs(result[j].box.midY - neighbor.box.midY) < max(result[j].box.height, neighbor.box.height) * 0.62 &&
                    result[j].box.intersects(neighbor.box)
                }.last
            }.first
            result.insert(line, at: (previous ?? -1) + 1)
        }
        return result
    }

    static func smaller(_ image: CGImage, orientation: CGImagePropertyOrientation) -> [Line] {
        let ci = CIImage(cgImage: image).applyingFilter("CILanczosScaleTransform",
            parameters: ["inputScale": 0.9, "inputAspectRatio": 1])
        guard let small = context.createCGImage(ci, from: ci.extent) else { return [] }
        return (try? detect(small, orientation: orientation)) ?? []
    }

    // Une ligne haute peut englober deux lignes. Ne la scinder que si la
    // seconde lecture sépare deux bandes et recouvre la largeur du bloc.
    static func splitTall(_ lines: [Line], using other: [Line]) -> [Line] {
        lines.flatMap { line -> [Line] in
            let b = line.box
            let parts = other.filter {
                let r = $0.box
                return r.height < b.height * 0.65 && b.contains(CGPoint(x:r.midX, y:r.midY))
                    && abs(r.midY-b.midY) < b.height * 0.4
            }
            guard parts.count == 2, abs(parts[0].box.midY-parts[1].box.midY) > b.height * 0.30,
                  parts[0].box.union(parts[1].box).width >= b.width * 0.85,
                  parts[0].text.count + parts[1].text.count >= line.text.count,
                  !parts.contains(where: { p in lines.contains { abs($0.box.midY-p.box.midY) < 0.006 && $0.box != b } })
            else { return [line] }
            return parts
        }
    }

    static func order(_ lines: [Line]) -> [Line] {
        guard lines.count >= 4 else { return lines }
        // Écarter les débris coupés au bord, isolés de la colonne principale.
        let body = lines.filter { $0.box.width > 0.15 }
        let left = body.map(\.box.minX).min() ?? 0
        let right = body.map(\.box.maxX).max() ?? 1
        var result = lines.filter {
            let b = $0.box
            return !(body.count >= 4 && b.width < 0.10 &&
                     ((b.minX < 0.002 && left-b.maxX > 0.08) || (b.maxX > 0.998 && b.minX-right > 0.08)))
        }
        // Sur une page retournée, Vision peut intervertir deux fragments
        // consécutifs lorsque l'introduction est divisée en plusieurs boîtes.
        guard result.count >= 4, let first = result.first, let last = result.last,
              last.box.midY > first.box.midY + 0.12 else { return result }
        for i in 1..<(result.count-1) {
            let a = result[i-1].box, b = result[i].box, c = result[i+1].box
            if b.midY > c.midY && c.midY > a.midY && b.midY-c.midY > 0.008 &&
                abs(a.minX-c.maxX) < 0.035 && abs(a.maxX-b.maxX) < 0.045 &&
                abs(a.midY-c.midY) < max(a.height,c.height) * 0.6 {
                result.swapAt(i,i+1)
            }
        }
        return result
    }

    static func choose(_ base: [Line], _ alternatives: [Line]) -> [Line] {
        base.map { line in
            let matches = alternatives.filter {
                let overlap = $0.box.intersection(line.box)
                return !overlap.isNull && overlap.width > max(line.box.width, $0.box.width) * 0.80 &&
                    abs(line.box.midY - $0.box.midY) < min(0.007, min(line.box.height, $0.box.height) * 0.32) &&
                    $0.text.count >= line.text.count * 8 / 10 && $0.text.count <= line.text.count * 12 / 10
            }
            guard let best = matches.max(by: { $0.confidence < $1.confidence }),
                  best.confidence > line.confidence + 0.05 else { return line }
            return best
        }
    }

    // La lecture supplémentaire est réservée aux pages denses.
    static func detail(_ image: CGImage) -> [Line] {
        let ci = CIImage(cgImage: image).applyingFilter("CIColorControls", parameters: ["inputContrast": 1.25])
        guard let cg = context.createCGImage(ci, from: ci.extent) else { return [] }
        return (try? detect(cg,orientation:.up)) ?? []
    }

    static func ranked(_ lines: [Line], alternatives: [Line]) -> [Line] {
        func rank(_ line: Line) -> Int {
            ScanVocabulary.options(line.text).reduce(0) { $0 + $1.count } + Int(line.confidence*6)
        }
        return lines.map { line in
            let options = alternatives.filter {
                abs($0.box.midY-line.box.midY) < 0.007 && abs($0.box.midX-line.box.midX) < 0.035 &&
                abs($0.box.width-line.box.width) < 0.065 && $0.text.count*10 >= line.text.count*9 &&
                $0.text.count*10 <= line.text.count*11 && $0.text.filter(\.isNumber) == line.text.filter(\.isNumber)
            }
            guard let best = options.max(by: { rank($0) < rank($1) }), rank(best) >= rank(line)+4 else { return line }
            return best
        }
    }

    static func typography(_ text: String) -> String {
        var output = text
        func replace(_ pattern: String, _ change: (String,String) -> String) {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
            let source = output as NSString
            let buffer = NSMutableString(string: output)
            for m in regex.matches(in: output, range: NSRange(location: 0, length: source.length)).reversed() {
                buffer.replaceCharacters(in: m.range, with: change(source.substring(with: m.range(at: 1)), source.substring(with: m.range(at: 2))))
            }
            output = buffer as String
        }
        let left = #"(?<![\p{L}\p{M}\p{N}_])"#
        let right = #"(?![\p{L}\p{M}\p{N}_])"#
        replace(left + #"([IVXLCDM]{2,}|X|V|I)[ \t]*(ème|eme|ᵉᵐᵉ|e)"# + right) { roman, suffix in
            guard roman.range(of: #"^M{0,3}(CM|CD|D?C{0,3})(XC|XL|L?X{0,3})(IX|IV|V?I{0,3})$"#, options: .regularExpression) != nil else { return roman + suffix }
            return roman + "ᵉ"
        }
        let digits = Array("₀₁₂₃₄₅₆₇₈₉")
        // A4 et L2 peuvent aussi désigner un format ou une classe.
        let circuit = text.range(of: #"(?i)\b(circuit|lampes?|intensités?|ampèremètres?|mA)\b|[ILA]\s*\d\s*="#, options: .regularExpression) != nil
        let symbols = circuit ? "ILA" : "IL"
        replace(left + "([" + symbols + #"])[ \t]*([0-9]{1,2})"# + right + #"(?![.,][0-9])"#) { symbol, number in
            symbol + String(number.compactMap { $0.wholeNumberValue.map { digits[$0] } })
        }
        return output
    }

    /// `vocabulary` : donner le vocabulaire du cours à Apple (plus lent : seulement pour la première lecture de la page)
    static func detect(_ image: CGImage, orientation: CGImagePropertyOrientation, vocabulary: Bool = false) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        guard try request.supportedRecognitionLanguages().contains("fr-FR") else { throw Failure.french }
        request.recognitionLanguages = ["fr-FR"]
        if vocabulary && !ScanVocabulary.customWords.isEmpty { request.customWords = ScanVocabulary.customWords }  // mots du cours
        try VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            best(observation.topCandidates(5)).map { Line(text: $0.string, box: observation.boundingBox, candidate: $0) }
        }
    }

    /// Meilleure lecture d'une ligne parmi les 5 proposées : la première, sauf si une autre, presque aussi sûre, forme
    /// nettement plus de vrais mots (lexique, vocabulaire du cours) : « circuit en dérivation » plutôt que « dérisation ».
    static func best(_ candidates: [VNRecognizedText]) -> VNRecognizedText? {
        guard let first = candidates.first else { return nil }
        let base = ScanVocabulary.score(first.string)
        let better = candidates.dropFirst().filter {
            $0.confidence >= first.confidence - 0.15 && abs($0.string.count - first.string.count) <= 3 &&
            ScanVocabulary.score($0.string) >= base + 4
        }
        return better.max { ScanVocabulary.score($0.string) < ScanVocabulary.score($1.string) } ?? first
    }

    /// La page sans le quadrillage du cahier : l'encre seule (plus sombre que le papier autour), sur fond blanc, couleurs
    /// gardées. Les lignes bleues et violettes du papier traversent les lettres et gênent la lecture.
    static func inkOnly(_ image: CGImage) -> CGImage? {
        let scale = min(1.0, 2200.0 / Double(max(image.width, image.height)))
        let W = Int(Double(image.width) * scale), H = Int(Double(image.height) * scale)
        guard W >= 200, H >= 200 else { return nil }
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: space, bitmapInfo: info),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: W, height: H))
        let px = data.bindMemory(to: UInt8.self, capacity: W * H * 4)
        var light = [Int32](repeating: 0, count: W * H)
        for i in 0..<(W * H) { light[i] = Int32(max(px[i * 4], px[i * 4 + 1], px[i * 4 + 2])) }
        let rad = max(10, W / 50)
        let sum = SchemaDetector.boxSum(light, W, H, rad), cnt = SchemaDetector.boxSum([Int32](repeating: 1, count: W * H), W, H, rad)
        for i in 0..<(W * H) where cnt[i] > 0 {
            let dark = Int(min(px[i * 4], px[i * 4 + 1], px[i * 4 + 2]))
            if Int(sum[i]) - dark * Int(cnt[i]) <= 45 * Int(cnt[i]) {   // papier ou quadrillage : blanc
                px[i * 4] = 255; px[i * 4 + 1] = 255; px[i * 4 + 2] = 255
            }
        }
        return ctx.makeImage()
    }

    static func cleaned(_ image: CGImage, orientation: CGImagePropertyOrientation) -> [Line] {
        guard let clean = inkOnly(image) else { return [] }
        return (try? detect(clean, orientation: orientation)) ?? []
    }

    #if canImport(UIKit)
    // À appeler sur une file de travail, comme celle du scanner.
    static func readPage(_ image: UIImage, corrections: [String:String]) throws -> String {
        try page(image, overrides: corrections).tokens.compactMap { $0["t"] as? String }
            .joined(separator: " ").replacingOccurrences(of: " \n ", with: "\n")
    }

    static func read(images: [UIImage], corrections: [String:String] = HandwritingReader.corrections) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let pages = try images.map { image in
                        try autoreleasepool { try readPage(image, corrections: corrections) }
                    }
                    continuation.resume(returning: pages.joined(separator: "\n\n"))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    #endif
}

// MARK: Sens de la page

extension HandwritingReader {
    /// De combien tourner la photo (0, 90, 180 ou 270°, sens des aiguilles d'une montre) pour que le texte soit droit,
    /// et l'image droite. Page manuscrite déjà droite : une seule lecture, reprise ensuite par `page`.
    static func straight(_ cg: CGImage) -> (image: CGImage, turn: Int) {
        let lines = HandModel.read(cg), here = HandModel.sureness(lines)
        func stay() -> (CGImage, Int) { HandModel.keep(cg, lines); return (cg, 0) }
        if here >= 0.88 { return stay() }     // à l'envers, le modèle monte jusqu'à 0,82 (mesuré sur ses pages)
        // Page imprimée déjà droite (fiche, manuel) : assez de vrais mots lus à l'endroit, inutile d'essayer les autres sens
        let base = here < 0.8 ? words(cg) : 0
        if base >= 80 { return stay() }
        let others = [90, 180, 270].compactMap { d in rotated(cg, d).map { (image: $0, turn: d) } }
        let hand = others.map { HandModel.sureness($0.image) }
        if let i = hand.indices.max(by: { hand[$0] < hand[$1] }), hand[i] >= 0.8, hand[i] > here + 0.06 { return others[i] }
        if here >= 0.8 { return stay() }
        // Page imprimée, ou presque sans écriture : Vision compte les vrais mots lus à l'endroit dans chaque sens
        let printed = others.map { words($0.image) }
        if let i = printed.indices.max(by: { printed[$0] < printed[$1] }), printed[i] >= 20, Double(printed[i]) > 1.5 * Double(base) { return others[i] }
        return stay()
    }

    /// Lettres des mots connus, dans les lignes que Vision voit à l'endroit (il lit aussi un texte tourné : ses coins le disent)
    static func words(_ cg: CGImage) -> Int {
        let s = min(1, 1400 / Double(max(cg.width, cg.height)))
        let small = s < 1 ? rotated(cg, 0, scale: s) ?? cg : cg
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["fr-FR"]
        try? VNImageRequestHandler(cgImage: small, orientation: .up, options: [:]).perform([request])
        return (request.results ?? []).reduce(0) { sum, o in
            let dx = Double(o.topRight.x - o.topLeft.x) * Double(small.width), dy = Double(o.topRight.y - o.topLeft.y) * Double(small.height)
            guard dx > 2 * abs(dy), o.topLeft.y > o.bottomLeft.y, let t = o.topCandidates(1).first else { return sum }
            return sum + ScanVocabulary.score(t.string)
        }
    }

    static func rotated(_ cg: CGImage, _ degrees: Int, scale: Double = 1) -> CGImage? {
        let w = (Double(cg.width) * scale).rounded(), h = (Double(cg.height) * scale).rounded(), side = degrees % 180 != 0
        guard let c = CGContext(data: nil, width: Int(side ? h : w), height: Int(side ? w : h), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.interpolationQuality = .high
        c.translateBy(x: Double(c.width) / 2, y: Double(c.height) / 2)
        c.rotate(by: -Double(degrees) * .pi / 180)
        c.draw(cg, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        return c.makeImage()
    }
}
