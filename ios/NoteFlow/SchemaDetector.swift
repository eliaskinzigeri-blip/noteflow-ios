import CoreGraphics
import Foundation

/// Schémas d'une page de cahier (circuits, dessins à la règle…), trouvés sans IA, en quelques dizaines de millisecondes :
/// 1. l'encre seule : chaque pixel est comparé au papier autour de lui (moyenne locale du canal le plus clair), ce qui
///    efface le quadrillage du cahier, plus clair que le stylo ;
/// 2. les traits droits : segments d'encre horizontaux ou verticaux d'au moins 1/28 de la largeur ;
/// 3. un schéma = un groupe de traits dans les DEUX sens (un soulignement n'a que des traits horizontaux, la marge
///    qu'un trait vertical), assez grand, qui ne touche pas le bord de la photo ;
/// 4. le cadre s'agrandit aux petites marques d'encre proches (étiquettes A, B, L₁, + / −), sauf les lignes de texte.
/// Mis au point sur des pages réelles (scripts/schemas.py, même algorithme).
enum SchemaDetector {
    /// Taille de travail : au-delà, plus lent sans être plus juste ; en dessous, les traits fins se coupent
    static let side = 1000

    /// Cadres des schémas, entre 0 et 1, origine en haut à gauche.
    static func detect(_ image: CGImage) -> [CGRect] {
        let scale = min(1.0, Double(side) / Double(max(image.width, image.height)))
        let W = max(1, Int((Double(image.width) * scale).rounded())), H = max(1, Int((Double(image.height) * scale).rounded()))
        guard W >= 200, H >= 200 else { return [] }
        var rgba = [UInt8](repeating: 0, count: W * H * 4)
        let drawn: Bool = rgba.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: W, height: H))
            return true
        }
        guard drawn else { return [] }
        return detect(rgba: rgba, width: W, height: H).map {
            CGRect(x: Double($0.x0) / Double(W), y: Double($0.y0) / Double(H),
                   width: Double($0.x1 - $0.x0) / Double(W), height: Double($0.y1 - $0.y0) / Double(H))
        }
    }

    struct Box { var x0: Int; var y0: Int; var x1: Int; var y1: Int }  // x1, y1 exclus

    /// Même calcul sur des pixels RGBA (ligne 0 en haut) : séparé pour les tests.
    static func detect(rgba: [UInt8], width W: Int, height H: Int) -> [Box] {
        let n = W * H
        var dark = [Int32](repeating: 0, count: n), light = [Int32](repeating: 0, count: n)
        for i in 0..<n {
            let r = Int32(rgba[i * 4]), g = Int32(rgba[i * 4 + 1]), b = Int32(rgba[i * 4 + 2])
            dark[i] = min(r, g, b)
            light[i] = max(r, g, b)
        }
        // 1. Encre : plus sombre que le papier autour (moyenne du canal le plus clair sur une fenêtre)
        let rad = max(10, W / 50)
        let sum = boxSum(light, W, H, rad), cnt = boxSum([Int32](repeating: 1, count: n), W, H, rad)
        var ink = [Bool](repeating: false, count: n)
        for i in 0..<n where cnt[i] > 0 { ink[i] = Int(sum[i]) - Int(dark[i]) * Int(cnt[i]) > 50 * Int(cnt[i]) }

        // 2. Traits droits
        let L = max(18, W / 28)
        let hor = runs(ink, W, H, L, horizontal: true), ver = runs(ink, W, H, L, horizontal: false)
        var lines = [Bool](repeating: false, count: n)
        for i in 0..<n { lines[i] = hor[i] || ver[i] }

        // 3. Groupes de traits proches
        let grow = boxSum(lines.map { $0 ? 1 : 0 }, W, H, W / 40).map { $0 > 0 }
        let (lab, groups) = components(grow, W, H)

        // Étiquettes possibles : encre à l'écart des traits, hors des bandes de texte (lettres voisines → bande large)
        let near = boxSum(lines.map { $0 ? 1 : 0 }, W, H, 2).map { $0 > 0 }
        var rest = [Bool](repeating: false, count: n)
        for i in 0..<n { rest[i] = ink[i] && !near[i] }
        let k = W / 60
        var band = [Bool](repeating: false, count: n)
        for y in 0..<H {
            var pre = [Int32](repeating: 0, count: W + 1)
            for x in 0..<W { pre[x + 1] = pre[x] + (rest[y * W + x] ? 1 : 0) }
            for x in 0..<W { band[y * W + x] = pre[min(W, x + k + 1)] - pre[max(0, x - k)] > 0 }
        }
        band = boxSum(band.map { $0 ? 1 : 0 }, W, H, 1).map { $0 > 0 }
        let (bandLab, bands) = components(band, W, H)
        let wideBands = Set(bands.indices.filter { Double(bands[$0].x1 - bands[$0].x0) > Double(W) * 0.22 }.map { $0 + 1 })
        var marks = rest
        for i in 0..<n where marks[i] && wideBands.contains(bandLab[i]) { marks[i] = false }
        let labels = components(marks, W, H).1

        var out = [Box]()
        for (index, g) in groups.enumerated() {
            let id = index + 1
            let w = g.x1 - g.x0, h = g.y1 - g.y0
            if Double(h) > 0.6 * Double(H) || Double(w) > 0.9 * Double(W) { continue }   // marge, bord de page
            if g.x0 <= 2 || g.y0 <= 2 || g.x1 >= W - 2 || g.y1 >= H - 2 { continue }    // touche le bord : main, autre page
            if Double(w) < Double(W) * 0.12 || Double(h) < Double(W) * 0.08 { continue }
            var hs = 0, vs = 0
            var tight = Box(x0: Int.max, y0: Int.max, x1: Int.min, y1: Int.min)
            for y in g.y0..<g.y1 {
                for x in g.x0..<g.x1 {
                    let i = y * W + x
                    guard lab[i] == id else { continue }
                    if hor[i] { hs += 1 }
                    if ver[i] { vs += 1 }
                    if lines[i] {
                        tight.x0 = min(tight.x0, x); tight.y0 = min(tight.y0, y)
                        tight.x1 = max(tight.x1, x + 1); tight.y1 = max(tight.y1, y + 1)
                    }
                }
            }
            if hs < 2 * L || vs < 2 * L || tight.x0 == Int.max { continue }  // des traits dans les deux sens
            var box = tight
            let pad = W / 30
            for m in labels {
                if m.x1 - m.x0 > W * 8 / 100 || m.y1 - m.y0 > W * 8 / 100 { continue }
                // près des traits (sans enchaîner d'une marque à l'autre)
                if m.x1 < tight.x0 - pad || m.x0 > tight.x1 + pad || m.y1 < tight.y0 - pad || m.y0 > tight.y1 + pad { continue }
                box.x0 = min(box.x0, m.x0); box.y0 = min(box.y0, m.y0)
                box.x1 = max(box.x1, m.x1); box.y1 = max(box.y1, m.y1)
            }
            let mg = max(4, W / 130)
            out.append(Box(x0: max(0, box.x0 - mg), y0: max(0, box.y0 - mg), x1: min(W, box.x1 + mg), y1: min(H, box.y1 + mg)))
        }
        return out
    }

    /// Somme sur une fenêtre carrée de rayon r (bords tronqués), par image intégrale.
    static func boxSum(_ a: [Int32], _ W: Int, _ H: Int, _ r: Int) -> [Int32] {
        var ii = [Int64](repeating: 0, count: (W + 1) * (H + 1))
        for y in 0..<H {
            var row: Int64 = 0
            for x in 0..<W {
                row += Int64(a[y * W + x])
                ii[(y + 1) * (W + 1) + x + 1] = ii[y * (W + 1) + x + 1] + row
            }
        }
        var out = [Int32](repeating: 0, count: W * H)
        for y in 0..<H {
            let ya = max(0, y - r), yb = min(H, y + r + 1)
            for x in 0..<W {
                let xa = max(0, x - r), xb = min(W, x + r + 1)
                out[y * W + x] = Int32(ii[yb * (W + 1) + xb] - ii[ya * (W + 1) + xb] - ii[yb * (W + 1) + xa] + ii[ya * (W + 1) + xa])
            }
        }
        return out
    }

    /// Pixels des segments d'encre d'au moins L pixels, horizontaux ou verticaux.
    static func runs(_ m: [Bool], _ W: Int, _ H: Int, _ L: Int, horizontal: Bool) -> [Bool] {
        var out = [Bool](repeating: false, count: W * H)
        let (outer, inner) = horizontal ? (H, W) : (W, H)
        let at = { (o: Int, i: Int) -> Int in horizontal ? o * W + i : i * W + o }
        for o in 0..<outer {
            var j = 0
            while j < inner {
                guard m[at(o, j)] else { j += 1; continue }
                var k = j
                while k < inner && m[at(o, k)] { k += 1 }
                if k - j >= L { for t in j..<k { out[at(o, t)] = true } }
                j = k
            }
        }
        return out
    }

    /// Composantes connexes (4 voisins) : étiquette de chaque pixel (0 = fond) et cadre de chaque composante.
    static func components(_ m: [Bool], _ W: Int, _ H: Int) -> ([Int], [Box]) {
        var lab = [Int](repeating: 0, count: W * H)
        var boxes = [Box]()
        var stack = [Int]()
        for start in 0..<(W * H) where m[start] && lab[start] == 0 {
            let id = boxes.count + 1
            var b = Box(x0: Int.max, y0: Int.max, x1: Int.min, y1: Int.min)
            lab[start] = id
            stack.append(start)
            while let p = stack.popLast() {
                let x = p % W, y = p / W
                b.x0 = min(b.x0, x); b.y0 = min(b.y0, y); b.x1 = max(b.x1, x + 1); b.y1 = max(b.y1, y + 1)
                if x > 0, m[p - 1], lab[p - 1] == 0 { lab[p - 1] = id; stack.append(p - 1) }
                if x < W - 1, m[p + 1], lab[p + 1] == 0 { lab[p + 1] = id; stack.append(p + 1) }
                if y > 0, m[p - W], lab[p - W] == 0 { lab[p - W] = id; stack.append(p - W) }
                if y < H - 1, m[p + W], lab[p + W] == 0 { lab[p + W] = id; stack.append(p + W) }
            }
            boxes.append(b)
        }
        return (lab, boxes)
    }
}
