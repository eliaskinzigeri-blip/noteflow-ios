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
        var confidence: Double { Double(candidate?.confidence ?? 0) }
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func recover(_ image: CGImage, orientation: CGImagePropertyOrientation, original: [Line]) -> [Line] {
        let ci = CIImage(cgImage: image).applyingFilter("CIColorControls",
            parameters: ["inputContrast": 1.6, "inputSaturation": 0])
        guard let gray = context.createCGImage(ci, from: ci.extent),
              let other = try? detect(gray, orientation: orientation) else { return original }
        return merge(original, other)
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

    static func detect(_ image: CGImage, orientation: CGImagePropertyOrientation) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        guard try request.supportedRecognitionLanguages().contains("fr-FR") else { throw Failure.french }
        request.recognitionLanguages = ["fr-FR"]
        try VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { Line(text: $0.string, box: observation.boundingBox, candidate: $0) }
        }
    }

    #if canImport(UIKit)
    // À appeler sur une file de travail, comme celle du scanner.
    static func readPage(_ image: UIImage, corrections: [String:String]) throws -> String {
        guard let cg = image.cgImage else { throw Failure.image }
        let direction: CGImagePropertyOrientation
        switch image.imageOrientation {
        case .up: direction = .up
        case .down: direction = .down
        case .left: direction = .left
        case .right: direction = .right
        case .upMirrored: direction = .upMirrored
        case .downMirrored: direction = .downMirrored
        case .leftMirrored: direction = .leftMirrored
        case .rightMirrored: direction = .rightMirrored
        @unknown default: direction = .up
        }
        let original = try detect(cg, orientation: direction)
        let lines = recover(cg, orientation: direction, original: original)
        return correct(typography(lines.map(\.text).joined(separator: "\n")), with: school.merging(corrections) { _, custom in custom })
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
