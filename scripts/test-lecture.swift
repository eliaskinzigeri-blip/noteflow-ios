import Foundation
import CoreGraphics
import CoreML
import CoreText
import ImageIO

/// Page de manuel inventée, en caractères d'imprimerie
func printedPage() -> CGImage {
    let c = CGContext(data: nil, width: 1000, height: 1400, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.setFillColor(red: 1, green: 1, blue: 1, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: 1000, height: 1400))
    let font = CTFontCreateWithName("Times New Roman" as CFString, 34, nil)
    for (i, t) in ["La révolution industrielle en Europe", "Au début du siècle, les machines à vapeur changent", "le travail dans les usines et dans les villes.",
                   "Les ouvriers travaillent plus de douze heures par jour", "et leurs enfants aussi. Le chemin de fer permet de", "transporter les marchandises et les voyageurs.",
                   "Les villes grandissent très vite autour des usines."].enumerated() {
        c.textPosition = CGPoint(x: 90, y: 1250 - 70 * i)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: t, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])), c)
    }
    return c.makeImage()!
}


/// Compilé en -O, « precondition » s'arrête sans rien dire : celle-ci écrit la ligne et le message dans le journal.
func precondition(_ ok: @autoclosure () -> Bool, _ message: @autoclosure () -> String = "", line: Int = #line) {
    if ok() { return }
    print("error: test-lecture.swift:\(line) : \(message())")
    exit(1)
}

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
        func drawnPage(circuit: Bool, curve: Bool = false, table: Bool = false) -> CGImage {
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
            if curve {                                                                          // une cellule : que des courbes
                c.strokeEllipse(in:CGRect(x:300,y:300,width:360,height:240))
                c.strokeEllipse(in:CGRect(x:430,y:380,width:90,height:70))
                c.move(to:CGPoint(x:500,y:430)); c.addLine(to:CGPoint(x:720,y:500)); c.strokePath()
            }
            if table {                                                                          // 3 colonnes, 3 rangées
                for k in 0...3 {
                    c.move(to:CGPoint(x:250,y:300+k*80)); c.addLine(to:CGPoint(x:730,y:300+k*80))
                    c.move(to:CGPoint(x:250+k*160,y:300)); c.addLine(to:CGPoint(x:250+k*160,y:540))
                }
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
        let cells = SchemaDetector.detect(drawnPage(circuit: false, curve: true))   // la cellule est entre y = 760 et 1000 sur 1300
        precondition(cells.count == 1 && cells[0].minX < 0.31 && cells[0].maxX > 0.71 && cells[0].minY < 0.6 && cells[0].maxY > 0.76, "courbes : \(cells)")
        precondition(SchemaDetector.detect(drawnPage(circuit: false, table: true)).isEmpty, "un tableau n'est pas un schéma")
        // Une ligne déjà lue n'est pas un dessin, même écrite d'un seul trait
        let same = SchemaDetector.Text(base: [CGPoint(x: 0.29, y: 0.77), CGPoint(x: 0.73, y: 0.77)], letters: 30, sure: 0.9)
        precondition(SchemaDetector.detect(drawnPage(circuit: false, curve: true), text: [same]).count == 1, "une ligne sous le dessin ne l'efface pas")
        // Étiquettes du schéma : les lignes lues dans son cadre (cadres Vision, origine en bas à gauche), pas celles du dehors
        let label = HandwritingReader.Line(text: "L1", box: CGRect(x: 0.4, y: 0.3, width: 0.05, height: 0.03), candidate: nil)
        let outside = HandwritingReader.Line(text: "Dans le circuit suivant", box: CGRect(x: 0.1, y: 0.8, width: 0.6, height: 0.03), candidate: nil)
        let sj = HandwritingReader.schemaJSON(CGRect(x: 0.3, y: 0.55, width: 0.4, height: 0.25), lines: [outside],
                                                 labels: [.init(text: label.text, box: HandwritingReader.topDown(label.box))])
        let labels = sj["labels"] as! [[String: Any]]
        precondition(labels.count == 1 && labels[0]["text"] as? String == "L₁", "étiquettes : \(labels)")
        // Annotations : deux lignes n'en font qu'une, une flèche n'est pas un tiret, A et B restent séparés
        let zone = CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.5)
        let two = SchemaLabels.stacked([.init(text: "cheminée", box: CGRect(x: 0.6, y: 0.3, width: 0.08, height: 0.02)),
                                        .init(text: "magmatique", box: CGRect(x: 0.61, y: 0.322, width: 0.09, height: 0.02)),
                                        .init(text: "volcan", box: CGRect(x: 0.3, y: 0.3, width: 0.05, height: 0.02))], next: [], frame: zone).map(\.text)
        precondition(Set(two) == ["cheminée magmatique", "volcan"], "annotation sur deux lignes : \(two)")
        precondition(SchemaLabels.clean("-- chambre magmatique (= réservoir)") == "chambre magmatique (= réservoir)" && SchemaLabels.clean("(coulée de lave") == "coulée de lave", "flèches")
        let short = { (t: String, score: Double, lead: Double) in (SchemaLabels.Label(text: t, box: .zero), SchemaLabels.Reading(text: "", sure: 0, short: t, score: score, lead: lead)) }
        precondition(SchemaLabels.letters([short("A", -0.1, 6), short("B", -0.9, 7), short("L1", -3.6, 5), short("L3", -0.8, 3.3)]).map(\.text) == ["A", "B", "L₁", "L₂"], "lettres")
        precondition(SchemaLabels.letters([short("V", -0.1, 3.1)]).isEmpty, "une pointe de flèche n'est pas un V")
        precondition(SchemaLabels.trust("Alourocheno", 0.81) { _ in false } <= 0 && SchemaLabels.trust("nuée ardente", 0.95) { _ in true } > 0, "lecture douteuse")
        let caption = HandwritingReader.Line(text: "Edifice volcanique de type explosif", box: CGRect(x: 0.38, y: 0.17, width: 0.24, height: 0.02), candidate: nil)
        precondition(HandwritingReader.schemaJSON(CGRect(x: 0.3, y: 0.55, width: 0.4, height: 0.25), lines: [outside, caption])["title"] as? String == "Edifice volcanique de type explosif", "légende")
        // Documents d'une fiche d'exercices (mise en page de la fiche d'EMC : trois docs en haut, Doc 4 en bas à gauche, Q4 à côté)
        let L = { (t: String, x: CGFloat, y: CGFloat, w: CGFloat) in ScanDocuments.Line(text: t, box: CGRect(x: x, y: y, width: w, height: 0.012)) }
        let fiche = [
            L("Partie 1 : Garantir et définir les libertés", 0.35, 0.04, 0.3),
            L("Doc 1 : La conquête des libertés", 0.12, 0.08, 0.2), L("1789 Déclaration des droits de l'Homme", 0.14, 0.11, 0.2),
            L("2013 Loi sur le mariage pour tous", 0.14, 0.26, 0.2),
            L("Doc 2 : Extrait de la déclaration", 0.4, 0.075, 0.2), L("Art. 1er. Tous les êtres humains naissent libres", 0.38, 0.12, 0.22),
            L("bienfaits qui en résultent.", 0.38, 0.3, 0.15),
            L("Doc 3 : Les principes fondamentaux", 0.63, 0.075, 0.2), L("Préambule : le peuple français proclame", 0.68, 0.1, 0.2),
            L("Vocabulaire", 0.7, 0.2, 0.1), L("Liberté collective : une liberté exercée", 0.62, 0.27, 0.25),
            L("Q 1, doc 1 : Quel est le premier texte garantissant la liberté", 0.12, 0.34, 0.7),
            L("C'est la déclaration des droits de l'homme", 0.12, 0.36, 0.6),
            L("Q 2, doc 2 : Complète le tableau suivant", 0.1, 0.4, 0.5),
            L("Doc 4 : Les français et les libertés", 0.1, 0.55, 0.25), L("Importance accordée à chaque liberté", 0.1, 0.57, 0.2),
            L("Q4, Relèves quelles sont les 2 libertés les plus importantes", 0.38, 0.555, 0.5),
            L("Pour les français les 2 libertés les plus importantes", 0.38, 0.575, 0.5),
            L("Q5, Propose une définition de ces deux libertés", 0.38, 0.62, 0.5),
            L("La liberté religieuse", 0.1, 0.73, 0.15), L("Source : Sondage Ipsos, 2019.", 0.1, 0.77, 0.2),
        ]
        let docs = ScanDocuments.find(fiche)
        precondition(docs.map { $0["n"] as! Int } == [1, 2, 3, 4], "documents : \(docs)")
        let frame = { (i: Int) -> CGRect in let b = docs[i]["box"] as! [Double]; return CGRect(x: b[0], y: b[1], width: b[2], height: b[3]) }
        precondition(frame(0).maxX < 0.4 && frame(0).maxY < 0.34 && frame(0).maxY > 0.27, "doc 1 : \(frame(0))")
        precondition(frame(1).minX > 0.36 && frame(1).maxX < 0.63 && frame(1).maxY < 0.34, "doc 2 : \(frame(1))")
        precondition(frame(2).maxX > 0.86 && frame(2).maxY > 0.28 && frame(2).maxY < 0.34, "doc 3 : \(frame(2))")
        precondition(frame(3).maxX < 0.38 && frame(3).maxY > 0.78 && frame(3).maxY < 0.82, "doc 4 : \(frame(3))")
        precondition((docs[1]["text"] as! String).contains("Tous les êtres humains") && !(docs[1]["text"] as! String).contains("Q 1"), "texte du doc 2")
        precondition(ScanDocuments.find([L("What can you find in a locker?", 0.1, 0.1, 0.5)]).isEmpty, "pas de « Doc » : pas de document")
        // Deux colonnes collées par Vision, et « Doc l » lu à la place de « Doc 1 »
        let merged = ScanDocuments.find([L("Doc l : La conquête des libertés Doc 2 : Extrait de la déclaration", 0.1, 0.08, 0.5),
                                         L("Texte du document", 0.1, 0.12, 0.2), L("Q 1, doc 1 : Quel est le premier texte ?", 0.1, 0.3, 0.6)])
        precondition(merged.map { $0["n"] as! Int } == [1, 2], "colonnes collées : \(merged)")
        precondition(ScanDocuments.split([L("Q 1, doc 1 : Quel est le premier texte ?", 0.1, 0.3, 0.6)]).count == 1, "une question n'est pas coupée")
        // « Doc » mal lu (« Dos 1 : », « Dec 3 : ») reconnu ; « Des 3 libertés » n'est pas un document
        precondition(ScanDocuments.number("Dos 1 : La conquête des libertés") == 1 && ScanDocuments.number("Dec 3 : Les principes") == 3, "Doc mal lu")
        precondition(ScanDocuments.number("Des 3 libertés individuelles") == nil, "« Des 3 » n'est pas un document")
        // Vrai scan : « los 2 : » collé au titre de la partie sur la même ligne
        let real = ScanDocuments.split([L("Partie 1 : Garantir et définir les libertés. los 2 : Extrait de la déclaration", 0.3, 0.05, 0.6)])
        precondition(real.count == 2 && ScanDocuments.number(real[1].text) == 2, "los 2 : \(real.map(\.text))")
        precondition(ScanDocuments.split([L("Dos 1 : La conquête Dec 3 : Les principes", 0.1, 0.08, 0.6)]).count == 2, "colonnes collées avec Doc mal lu")
        // Règles de repérage : les cas de test de ScanRules.json avec le vrai moteur d'iOS (ICU)
        let rulesURL = URL(fileURLWithPath: "ios/NoteFlow/ScanRules.json")
        guard let rules = ScanStructure.load(rulesURL),
              let raw = try? JSONSerialization.jsonObject(with: Data(contentsOf: rulesURL)) as? [String: Any],
              let cases = raw["tests"] as? [[String: Any]] else { fatalError("ScanRules.json illisible") }
        precondition(rules.definition.count == (raw["definition"] as! [String]).count, "une règle de définition ne compile pas")
        precondition(rules.structure.count == (raw["structure"] as! [String: String]).count && rules.fiche.count == (raw["fiche"] as! [String]).count, "une règle de structure ne compile pas")
        precondition(rules.exercice.count == (raw["exercice"] as! [String]).count && rules.titre.count == (raw["titre"] as! [String]).count
                     && rules.vocabulaire.count == (raw["vocabulaire"] as! [String]).count, "une règle ne compile pas")
        for c in cases {
            let kind = c["regle"] as! String, text = c["texte"] as! String, want = c["terme"] as? String
            let list = ["definition": rules.definition, "vocabulaire": rules.vocabulaire, "titre": rules.titre, "exercice": rules.exercice, "fiche": rules.fiche][kind]!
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
        // Paragraphes : selon l'interligne de la page ; une définition ou une question commence toujours un paragraphe
        let rows: [(String, Double, Double)] = [("2. Vocabulaire", 0.3, 0.22), ("- Une corporation : elle regroupe toutes les personnes qui", 0.87, 0.26),
            ("exercent le même métier. Elle fixe les conditions de travail", 0.87, 0.284), ("et la qualité des objets.", 0.6, 0.308),
            ("Une corvée : travail gratuit effectué par les paysans pour", 0.9, 0.332), ("le seigneur.", 0.25, 0.356),
            ("Quel magma est à l'origine d'une éruption effusive ?", 0.6, 0.404), ("le magma peu visqueux", 0.45, 0.428),
            ("De quoi dépend le type d'éruption ?", 0.48, 0.452), ("il dépend de la viscosité", 0.59, 0.476)]
        let cut = ScanStructure.breaks(rows.map { .init(text: $0.0, left: 0.12, right: $0.1, y: $0.2) }, rules: rules)
        precondition(cut == [.hard, .hard, .none, .none, .soft, .none, .hard, .soft, .soft, .soft], "paragraphes : \(cut)")
        var cutTokens = [[String: Any]]()
        for (r, b) in zip(rows, cut) {
            if !cutTokens.isEmpty, b != .none { cutTokens.append(["t": "\n", "g": b == .hard]) }
            cutTokens += toks(r.0)
        }
        let mixed = ScanStructure.analyze(cutTokens, rules: rules)
        precondition(mixed.definitions.compactMap { $0["term"] as? String } == ["corporation", "corvée"], "vocabulaire : \(mixed.definitions)")
        precondition((mixed.definitions[0]["text"] as! String).hasSuffix("la qualité des objets."), "définition entière : \(mixed.definitions[0])")
        precondition(mixed.exercises.count == 1 && (mixed.exercises[0]["lines"] as! [[String: String]]).count == 4 && mixed.kind == nil, "questions sans numéro : \(mixed.exercises)")
        // Réponses numérotées puis correction : page d'exercices ; étapes d'une méthode et parties de la leçon : non
        let answers = ScanStructure.analyze(toks("2) Le seigneur peut envoyer des paysans au pilori.") + nl + toks("3) Les paysans doivent effectuer la corvée.") + nl
            + toks("Correction :") + nl + toks("Consigne 2 :") + nl + toks("Le seigneur impose des banalités.", "rouge"), rules: rules)
        precondition(answers.kind == "exercice" && answers.exercises.count == 1, "réponses et correction : \(answers)")
        let method = ScanStructure.analyze(toks("Méthode") + nl + toks("1. Trouver le plus petit dénominateur commun.") + nl + toks("2. Réécrire les deux fractions.") + nl
            + toks("II. L'origine d'une éruption") + nl + toks("1. Le magma et son origine") + nl + toks("Le magma est un liquide contenant des gaz."), rules: rules)
        precondition(method.exercises.isEmpty && method.kind == nil && method.definitions.count == 1, "méthode : \(method)")
        let stars = ScanStructure.analyze(toks("Les pauvres s'installent dans des bidonvilles* et c'est l'exode rural* qui explique le quartier des affaires ou CBD*."), rules: rules)
        precondition(stars.definitions.compactMap { $0["term"] as? String } == ["bidonvilles", "exode rural", "CBD"], "étoiles : \(stars.definitions)")
        let maths = ScanStructure.analyze(toks("Ex 12 p 45") + nl + toks("a) A = 3x + 5x = 8x") + nl + toks("b) B = 7a - 2a = 5a") + nl
            + toks("Ex 15 p 46") + nl + toks("1) Le périmètre est 16 cm."), rules: rules)
        precondition(maths.kind == "exercice" && maths.exercises.compactMap { $0["numero"] as? String } == ["12", "15"], "deux exercices : \(maths)")
        // Vocabulaire du collège (customWords)
        let course = ScanVocabulary.load(URL(fileURLWithPath: "ios/NoteFlow/VocabulaireCollege.txt"))
        precondition(course.count > 2000 && course.contains("circuit en dérivation") && !course.contains { $0.hasPrefix("#") }, "vocabulaire : \(course.count)")
        // Petite écriture sur une fiche entière (comme une fiche d'EMC photographiée en entier) : lecture par bandes agrandies
        let phrases = ["Les libertés individuelles sont celles que l'on exerce seul",
                       "La liberté de la presse permet de publier des journaux",
                       "La Déclaration des droits de l'homme date de 1789",
                       "La liberté d'opinion consiste à penser ce que l'on veut",
                       "Le droit de grève a été reconnu en 1864 en France",
                       "La liberté syndicale permet de défendre ses intérêts"]
        let sheetW = 1240, sheetH = 1754
        let sc = CGContext(data:nil,width:sheetW,height:sheetH,bitsPerComponent:8,bytesPerRow:sheetW*4,
                           space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        sc.setFillColor(red:1,green:1,blue:1,alpha:1); sc.fill(CGRect(x:0,y:0,width:sheetW,height:sheetH))
        let font = CTFontCreateWithName("Noteworthy-Light" as CFString, 15, nil)
        var truth = [String]()
        for row in 0..<48 {
            let text = phrases[row % phrases.count]
            truth.append(text)
            let attr = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red:0.1,green:0.15,blue:0.5,alpha:1)])
            sc.textPosition = CGPoint(x: 80 + (row % 2) * 420, y: sheetH - 60 - (row / 2) * 34 * 2 - (row % 2) * 34)
            CTLineDraw(CTLineCreateWithAttributedString(attr), sc)
        }
        let sheetImage = sc.makeImage()!
        let words = Set(truth.joined(separator: " ").lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        func recall(_ lines: [R.Line]) -> Double {
            let got = lines.map(\.text).joined(separator: " ").lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            return Double(Set(got).intersection(words).count) / Double(words.count)
        }
        let fullRead = try R.detect(sheetImage, orientation: .up)
        let bandRead = R.banded(sheetImage)
        print("Fiche en petite écriture : page entière \(Int(recall(fullRead) * 100)) %, bandes \(Int(recall(bandRead) * 100)) %, petite écriture repérée : \(R.smallText(fullRead)), \(fullRead.count) / \(bandRead.count) lignes")
        precondition(!bandRead.isEmpty, "lecture par bandes vide")
        precondition(recall(bandRead) >= recall(fullRead) - 0.05, "les bandes lisent moins bien que la page entière")
        // Modèle de son écriture : la page inventée doit être lue comme à l'entraînement (mêmes lignes, même texte)
        precondition(HandModel.available, "modèle d'écriture absent")
        precondition(HandModel.views(HandModel.Ink(w: 400, d: [Float](repeating: 0, count: 400 * 128)))?.0.count == 2, "second réseau absent")
        precondition(French.tidy("(doc 1p.34 et doc4 p63) au XIIèmesiècle") == "(doc 1 p. 34 et doc 4 p 63) au XIIème siècle", French.tidy("(doc 1p.34 et doc4 p63) au XIIèmesiècle"))
        let folder = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "scripts")
        let source = CGImageSourceCreateWithURL(folder.appendingPathComponent("page-test.png") as CFURL, nil)!
        let drawn = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        let expected = (try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("page-test.json"))) as! [[String: Any]])
            .filter { ($0["c"] as! Double) >= 0.85 }   // seules les lignes sûres comptent, comme dans l'app
        // Relecture de la page : le sens de la phrase départage des mots que l'image confond
        print("  espacement d'un tableau [1, 24, 8] :", (try? MLMultiArray(shape: [1, 24, 8], dataType: .int32))?.strides ?? [])
        for (name, units) in [("toutes les puces", MLComputeUnits.all), ("processeur et carte graphique", .cpuAndGPU), ("processeur seul", .cpuOnly)] {
            print("  relecture, \(name) : \(Relecture.load(units).map(Relecture.witness) ?? []) au lieu de \(Relecture.probe.scores)")
        }
        let t1 = ProcessInfo.processInfo.systemUptime
        precondition(Relecture.waits(120), "modèle de relecture absent")
        print("Modèle de relecture prêt en \(Int((ProcessInfo.processInfo.systemUptime - t1) * 1000)) ms")
        let doubtful = [("Une tenure est une terre que le seigneur love aux paysans.", "love", "loue"),
                       ("Les artisans rendent leurs marchandises à la foire.", "rendent", "vendent"),
                       ("En 630, avec une année, il s'empare de la Mecque.", "année", "armée"),
                       ("Les élèves mangent à la cantine du collège.", "cantine", "cantique"),
                       ("Le volcan est entré en éruption pendant une année entière.", "année", "armée")]
        let doubts = doubtful.enumerated().map { (i, p) -> Relecture.Choice in
            let from = p.0.distance(from: p.0.startIndex, to: p.0.range(of: p.1)!.lowerBound)
            return Relecture.Choice(line: i, from: from, to: from + p.1.count, known: true, words: [p.1, p.2], image: [0, -1], french: [0, 0])
        }
        let t2 = ProcessInfo.processInfo.systemUptime
        let again = Relecture.fix(doubtful.map(\.0), doubts, budget: 60).map(\.text)
        print("Relecture : \(Relecture.windows(doubtful.map(\.0), doubts).count) passages en \(Int((ProcessInfo.processInfo.systemUptime - t2) * 1000)) ms : \(again)")
        for (i, p) in doubtful.enumerated() { precondition(again[i].contains(i < 3 ? p.2 : p.1), "« \(again[i]) »") }
        _ = HandModel.read(drawn)
        let t0 = ProcessInfo.processInfo.systemUptime
        let got = HandModel.read(drawn)
        print("Modèle d'écriture : \(got.count) lignes en \(Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)) ms")
        for l in got { print("  \(String(format: "%.2f", l.confidence)) \(l.text)") }
        func distance(_ a: String, _ b: String) -> Int {
            let b = Array(b); var p = Array(0...b.count)
            for (i, x) in a.enumerated() {
                var c = [i + 1]
                for j in b.indices { c.append(min(p[j] + (x == b[j] ? 0 : 1), p[j + 1] + 1, c[j] + 1)) }
                p = c
            }
            return p[b.count]
        }
        let safe = got.filter { $0.confidence >= 0.85 }
        precondition(safe.count == expected.count && expected.count >= 4, "\(safe.count) lignes sûres au lieu de \(expected.count)")
        for (g, e) in zip(safe, expected) {
            let want = e["t"] as! String
            precondition(distance(g.text, want) <= 3, "« \(g.text) » au lieu de « \(want) »")
            precondition((HandModel.image(g.id)?.count ?? 0) > 1000, "image de la ligne absente")
            precondition(g.words.count == g.text.split(separator: " ").count)
        }
        // Sens de la page : manuscrite (modèle) et imprimée (Vision), photographiées dans les quatre sens
        for (name, page) in [("manuscrite", drawn), ("imprimée", printedPage())] {
            for d in [0, 90, 180, 270] {
                let t = ProcessInfo.processInfo.systemUptime
                let found = R.straight(R.rotated(page, d)!)
                print("Page \(name) tournée de \(d)° : à tourner de \(found.turn)° (\(Int((ProcessInfo.processInfo.systemUptime - t) * 1000)) ms)")
                precondition(found.turn == (360 - d) % 360, "mauvais sens")
                precondition(found.image.width == page.width && found.image.height == page.height)
            }
        }
        let whole = try R.page(drawn)
        let read = whole.tokens.compactMap { $0["t"] as? String }.joined(separator: " ")
        print("Page complète en \(whole.ms) ms : \(read)")
        precondition(read.contains("les familles restent près du feu"))
        precondition(whole.tokens.first { ($0["t"] as? String) == "Chapitre" }?["c"] as? String == "rouge", "couleur du titre")
        print("OK • couleurs, coordonnées, mots, corrections, confiance, pages, schémas, règles (\(cases.count) cas), structure et vocabulaire")
    }
}
