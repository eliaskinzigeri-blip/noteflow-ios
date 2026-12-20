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
        print("OK • couleurs, coordonnées, mots, corrections, confiance et pages")
    }
}
