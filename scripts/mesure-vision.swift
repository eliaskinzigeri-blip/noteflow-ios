// Mesure de la reconnaissance d'écriture d'Apple (Vision) sur des pages de cahier. Rien n'est envoyé en ligne.
// Dossier : p01.jpg, p02.jpg… et transcriptions.json { "p01": [ { "texte", "type": "manuscrit|imprime" } ] }
// Lancer dans ce dossier : xcrun swift mesure-vision.swift        (essai sans photo : ajouter --demo)
// Écrit resultats-vision.json et resultats-vision.md dans le dossier.
import Foundation
import Vision
import ImageIO
import CoreText
import UniformTypeIdentifiers

struct Variant { let name: String; let scale: Double; let correction: Bool }
let variants = [Variant(name: "normale", scale: 1, correction: true),
                Variant(name: "agrandie x2", scale: 2, correction: true),
                Variant(name: "sans correction de langue", scale: 1, correction: false)]

func normal(_ s: String) -> [Character] {
    Array(s.lowercased().replacingOccurrences(of: "’", with: "'")
        .split(whereSeparator: { $0.isWhitespace }).joined(separator: " "))
}

func distance(_ a: [Character], _ b: [Character]) -> Int {
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var row = Array(0...b.count)
    for i in 1...a.count {
        var diagonal = row[0]
        row[0] = i
        for j in 1...b.count {
            let above = row[j]
            row[j] = min(above + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
            diagonal = above
        }
    }
    return row[b.count]
}

/// Image redressée (orientation EXIF appliquée), agrandie si demandé
func load(_ url: URL, scale: Double) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int else { return nil }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                    kCGImageSourceThumbnailMaxPixelSize: max(w, h)]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    if scale == 1 { return image }
    let W = Int(Double(image.width) * scale), H = Int(Double(image.height) * scale)
    guard let c = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    c.interpolationQuality = .high
    c.draw(image, in: CGRect(x: 0, y: 0, width: W, height: H))
    return c.makeImage()
}

func read(_ image: CGImage, correction: Bool) throws -> [String] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["fr-FR"]
    request.usesLanguageCorrection = correction
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
}

/// Page dessinée par ordinateur, pour essayer le programme sans photo
func demo() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mesure-vision-demo")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let lines = ["Le magma est un liquide contenant des roches", "La lave fluide coule sur le volcan", "Le basalte est une roche volcanique"]
    let c = CGContext(data: nil, width: 1200, height: 500, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    c.fill(CGRect(x: 0, y: 0, width: 1200, height: 500))
    let font = CTFontCreateWithName("Helvetica" as CFString, 40, nil)
    for (i, line) in lines.enumerated() {
        c.textPosition = CGPoint(x: 60, y: 400 - i * 130)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])), c)
    }
    let out = CGImageDestinationCreateWithURL(folder.appendingPathComponent("p00.jpg") as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(out, c.makeImage()!, nil)
    CGImageDestinationFinalize(out)
    try JSONSerialization.data(withJSONObject: ["p00": lines.map { ["texte": $0, "type": "manuscrit"] }])
        .write(to: folder.appendingPathComponent("transcriptions.json"))
    return folder
}

let isDemo = CommandLine.arguments.contains("--demo")
let folder = isDemo ? try demo() : URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
guard let data = try? Data(contentsOf: folder.appendingPathComponent("transcriptions.json")),
      let pages = try JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]] else {
    print("transcriptions.json introuvable : lance ce programme dans le dossier NoteFlow-écriture."); exit(1)
}
let percent = { (x: Double) in String(format: "%.1f %%", x * 100) }
var report = "# Lecture d'Apple (Vision) sur l'écriture\n"
var json = [String: Any]()
for v in variants {
    var errors = 0, total = 0
    var perPage = [String: Any](), rows = "", worst = [(Double, String, String, String)]()
    for page in pages.keys.sorted() {
        guard let image = load(folder.appendingPathComponent(page + ".jpg"), scale: v.scale) else { print("\(page).jpg introuvable, page sautée"); continue }
        let start = Date()
        let found = try read(image, correction: v.correction)
        let seconds = Date().timeIntervalSince(start)
        var e = 0, n = 0
        for line in pages[page]! where line["type"] as? String == "manuscrit" {
            let text = line["texte"] as? String ?? ""
            // Passages barrés, illisibles ou coupés : pas de texte sûr à comparer
            if text.contains("[") { continue }
            let ref = normal(text)
            guard !ref.isEmpty else { continue }
            let best = found.map { (distance(ref, normal($0)), $0) }.min { $0.0 < $1.0 }
            let d = min(best?.0 ?? ref.count, ref.count)   // ligne non trouvée : tout est faux
            e += d; n += ref.count
            worst.append((Double(d) / Double(ref.count), page, text, best?.1 ?? ""))
        }
        guard n > 0 else { continue }
        errors += e; total += n
        perPage[page] = ["cer": Double(e) / Double(n), "secondes": seconds, "lu": found] as [String: Any]
        rows += "| \(page) | \(percent(Double(e) / Double(n))) | \(String(format: "%.1f", seconds)) s |\n"
    }
    guard total > 0 else { print("aucune page mesurée"); exit(1) }
    let cer = Double(errors) / Double(total)
    let bad = worst.sorted { $0.0 > $1.0 }.prefix(15)
    json[v.name] = ["cer": cer, "pages": perPage, "pires": bad.map { ["page": $0.1, "reference": $0.2, "lu": $0.3, "cer": $0.0] as [String: Any] }] as [String: Any]
    report += "\n## \(v.name) : \(percent(cer)) d'erreurs\n\n| Page | Erreurs | Temps |\n|---|---|---|\n" + rows
    report += "\nLignes les plus mal lues :\n" + bad.map { "- \($0.1) : « \($0.2) » → « \($0.3) »" }.joined(separator: "\n") + "\n"
    print("\(v.name) : \(percent(cer)) d'erreurs")
    if isDemo && cer > 0.1 { print("essai raté"); exit(1) }
}
try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent("resultats-vision.json"))
try report.write(to: folder.appendingPathComponent("resultats-vision.md"), atomically: true, encoding: .utf8)
print("Résultats écrits dans \(folder.path)")
