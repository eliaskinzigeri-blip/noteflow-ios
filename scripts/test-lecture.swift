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
        print("OK • couleurs, coordonnées, mots, corrections, confiance, pages et schémas")
    }
}
