import Foundation
import CoreGraphics

@main
struct LectureTests {
    static func main() throws {
        typealias R = HandwritingReader
        typealias Ink = R.Ink
        for (r,g,b,name) in [(170,25,30,"rouge"),(10,110,60,"vert"),(20,40,130,"bleu"),
                              (112,45,177,"violet"),(210,105,30,"orange"),(230,85,155,"rose"),(30,30,30,"noir")] {
            precondition(Ink.name(r,g,b) == name)
        }
        precondition(Ink.name(248,246,244) == nil)
        let ctx = CGContext(data:nil,width:100,height:100,bitsPerComponent:8,bytesPerRow:400,
                            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        let top = CGRect(x:0,y:0.8,width:1,height:0.2)
        let bottom = CGRect(x:0,y:0,width:1,height:0.2)
        ctx.setFillColor(red:0.7,green:0.1,blue:0.1,alpha:1)
        ctx.fill(CGRect(x:0,y:80,width:100,height:20))
        ctx.setFillColor(red:0.1,green:0.2,blue:0.6,alpha:1)
        ctx.fill(CGRect(x:0,y:0,width:100,height:20))
        let ink = Ink(ctx.makeImage()!)!
        precondition(ink.sample(top).0 == "rouge" && ink.sample(bottom).0 == "bleu")
        let page = R.words([R.Line(text:"I1",box:top,candidate:nil),
                            R.Line(text:"ecole motx L 2 XVIIIeme",box:bottom,candidate:nil)],
                           ink:ink,corrections:["motx":"mot"])
        precondition(page.tokens.compactMap{$0["t"] as? String} == ["I₁","\n","école","mot","L₂","XVIIIᵉ"])
        precondition(page.tokens[0]["u"] as? Bool == true && page.tokens[0]["c"] as? String == "rouge")
        precondition(page.tokens.last?["c"] == nil)
        precondition(R.payload([]) == nil)
        precondition(ScanVocabulary.frequencies.count > 10000)
        precondition(ScanVocabulary.near("maisn", "maison", limit:1))
        precondition(!ScanVocabulary.near("maison", "arbre", limit:2))
        precondition(ScanVocabulary.suggest("A3", from:[], seen:[], infer:true).0 == "A3")
        precondition(ScanVocabulary.suggest("maisonn", from:["maison"], seen:[], infer:true).0 == "maison")
        let payload = R.payload([page,page])!
        precondition((payload["byPage"] as? [[String:Any]])?.count == 2)
        precondition(JSONSerialization.isValidJSONObject(payload))
        // Schémas : une page dessinée (quadrillage clair, lignes de texte, un soulignement, un circuit avec étiquettes)
        func drawnPage(circuit: Bool) -> CGImage {
            let w = 1000, h = 1300
            let c = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                              space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.setFillColor(red:0.98,green:0.98,blue:0.97,alpha:1); c.fill(CGRect(x:0,y:0,width:w,height:h))
            c.setStrokeColor(red:0.85,green:0.87,blue:0.95,alpha:1); c.setLineWidth(1)      // quadrillage clair
            for y in stride(from:0, to:h, by:16) { c.move(to:CGPoint(x:0,y:y)); c.addLine(to:CGPoint(x:w,y:y)) }
            for x in stride(from:0, to:w, by:64) { c.move(to:CGPoint(x:x,y:0)); c.addLine(to:CGPoint(x:x,y:h)) }
            c.strokePath()
            c.setStrokeColor(red:0.10,green:0.15,blue:0.45,alpha:1); c.setLineWidth(3)
            for row in 0..<6 {                                                                  // « lettres » de texte
                let y = CGFloat(1200 - row * 50)
                for k in 0..<60 { let x = CGFloat(120 + k * 13); c.move(to:CGPoint(x:x,y:y)); c.addLine(to:CGPoint(x:x+7,y:y+18)) }
            }
            c.move(to:CGPoint(x:120,y:880)); c.addLine(to:CGPoint(x:520,y:880))                 // soulignement seul
            c.strokePath()
            if circuit {
                c.stroke(CGRect(x:350,y:300,width:320,height:220))                               // fils
                c.strokeEllipse(in:CGRect(x:490,y:285,width:30,height:30))                       // lampe
                c.move(to:CGPoint(x:320,y:400)); c.addLine(to:CGPoint(x:332,y:430)); c.addLine(to:CGPoint(x:344,y:400))  // « A »
                c.strokePath()
            }
            return c.makeImage()!
        }
        let schemas = SchemaDetector.detect(drawnPage(circuit: true))
        precondition(schemas.count == 1, "schémas : \(schemas)")
        let s = schemas[0]   // origine en haut à gauche : le circuit est entre y = 780 et 1000 sur 1300
        precondition(s.minX < 0.35 && s.maxX > 0.66 && s.minY < 0.61 && s.maxY > 0.76 && s.minY > 0.5, "cadre : \(s)")
        precondition(s.minX < 0.33, "l'étiquette « A » doit être dans le cadre : \(s)")
        precondition(SchemaDetector.detect(drawnPage(circuit: false)).isEmpty, "texte et soulignement ne sont pas des schémas")
        // Étiquettes du schéma : les lignes lues dans son cadre (cadres Vision, origine en bas à gauche), pas celles du dehors
        let label = HandwritingReader.Line(text: "L1", box: CGRect(x: 0.4, y: 0.3, width: 0.05, height: 0.03), candidate: nil)
        let outside = HandwritingReader.Line(text: "Dans le circuit suivant", box: CGRect(x: 0.1, y: 0.8, width: 0.6, height: 0.03), candidate: nil)
        let sj = HandwritingReader.schemaJSON(CGRect(x: 0.3, y: 0.55, width: 0.4, height: 0.25), lines: [outside], inside: [label, outside])
        let labels = sj["labels"] as! [[String: Any]]
        precondition(labels.count == 1 && labels[0]["text"] as? String == "L1", "étiquettes : \(labels)")
        // Règles de repérage : les cas de test de ScanRules.json avec le vrai moteur d'iOS (ICU)
        let rulesURL = URL(fileURLWithPath: "ios/NoteFlow/ScanRules.json")
        guard let rules = ScanStructure.load(rulesURL),
              let raw = try? JSONSerialization.jsonObject(with: Data(contentsOf: rulesURL)) as? [String: Any],
              let cases = raw["tests"] as? [[String: Any]] else { fatalError("ScanRules.json illisible") }
        precondition(rules.definition.count == (raw["definition"] as! [String]).count, "une règle de définition ne compile pas")
        precondition(rules.exercice.count == (raw["exercice"] as! [String]).count && rules.titre.count == (raw["titre"] as! [String]).count
                     && rules.vocabulaire.count == (raw["vocabulaire"] as! [String]).count, "une règle ne compile pas")
        for c in cases {
            let kind = c["regle"] as! String, text = c["texte"] as! String, want = c["terme"] as? String
            let list = ["definition": rules.definition, "vocabulaire": rules.vocabulaire, "titre": rules.titre, "exercice": rules.exercice][kind]!
            let m = ScanStructure.first(list, in: text)
            if want == nil { precondition(m == nil, "faux positif \(kind) : \(text)"); continue }
            precondition(m != nil, "non reconnu \(kind) : \(text)")
            if kind == "definition" || kind == "vocabulaire", let got = ScanStructure.group(m!, "terme", in: text) {
                precondition(got.lowercased() == want!.lowercased(), "terme « \(got) » au lieu de « \(want!) » : \(text)")
            }
        }
        // Une page de leçon complète : titre, définitions, vocabulaire, exercice (élève en bleu, correction en rouge)
        func toks(_ s: String, _ c: String? = nil) -> [[String: Any]] {
            s.split(separator: " ").map { w -> [String: Any] in var t: [String: Any] = ["t": String(w)]; if let c { t["c"] = c }; return t }
        }
        let nl: [[String: Any]] = [["t": "\n"]]
        let lesson = toks("Chapitre H2 : L'Europe des Lumières") + nl
            + toks("Une partie d'un circuit en dérivation située entre deux nœuds est une branche.") + nl
            + toks("Au Moyen Âge, la féodalité* organise les liens entre seigneurs et vassaux.") + nl
            + toks("Exercice 3 p 45") + nl + toks("1) Que mesure un ampèremètre ? Il mesure la tension") + toks("l'intensité du courant", "rouge") + nl
            + toks("II. La diffusion des idées nouvelles")
        let found = ScanStructure.analyze(lesson, rules: rules)
        precondition(found.title?.hasPrefix("Chapitre H2") == true, "titre : \(String(describing: found.title))")
        let terms = found.definitions.compactMap { $0["term"] as? String }
        precondition(terms.contains("branche") && terms.contains("féodalité"), "définitions : \(terms)")
        precondition(found.exercises.count == 1, "exercices : \(found.exercises)")
        let ex = found.exercises[0]
        precondition(ex["numero"] as? String == "3" && ex["page"] as? String == "45", "numéro et page : \(ex)")
        let lines = ex["lines"] as! [[String: String]]
        precondition(lines.contains { $0["ink"] == "rouge" && $0["t"] == "l'intensité du courant" } && lines.contains { $0["ink"] == "bleu" }, "lignes : \(lines)")
        precondition(!terms.contains { $0.lowercased().contains("diffusion") }, "un titre n'est pas une définition")
        // Fiche d'exercices (« Q 1, doc 1 », « Q 2, doc 2 ») : page d'exercices entière, réponses bleues et correction rouge
        let sheet = toks("Partie 1 : Garantir et définir les libertés") + nl
            + toks("Q 1, doc 1 : Quel est le premier texte garantissant la liberté ? C'est la Déclaration des droits de l'homme") + nl
            + toks("Q 2, doc 2 : Complète le tableau suivant") + nl + toks("Q5, Propose une définition de ces deux libertés.") + toks("liberté d'opinion : penser ce que l'on veut", "rouge")
        let ws = ScanStructure.analyze(sheet, rules: rules)
        precondition(ws.kind == "exercice" && ws.exercises.count == 1, "fiche : \(ws)")
        let wl = ws.exercises[0]["lines"] as! [[String: String]]
        precondition(wl.contains { $0["ink"] == "rouge" } && wl.first?["t"]?.hasPrefix("Partie 1") == true, "lignes de la fiche : \(wl)")
        precondition(found.kind == nil, "une leçon n'est pas une page d'exercices")
        // Vocabulaire du collège (customWords)
        let course = ScanVocabulary.load(URL(fileURLWithPath: "ios/NoteFlow/VocabulaireCollege.txt"))
        precondition(course.count > 2000 && course.contains("circuit en dérivation") && !course.contains { $0.hasPrefix("#") }, "vocabulaire : \(course.count)")
        print("OK • couleurs, coordonnées, mots, corrections, confiance, pages, schémas, règles (\(cases.count) cas), structure et vocabulaire")
    }
}
