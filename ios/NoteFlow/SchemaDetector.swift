import CoreGraphics
import Foundation

/// Schémas d'une page de cahier (circuits, volcans, figures, courbes, photos collées…), trouvés sans IA en ligne :
/// 1. l'encre seule : contraste de chaque pixel avec le papier autour de lui. Le contraste du quadrillage est mesuré sur la
///    page, et le seuil de l'encre se place au-dessus : une photo sombre ou ombrée se lit pareil ;
/// 2. un dessin = un tracé d'un seul tenant plus grand que l'écriture, qui n'est PAS sur une ligne de texte déjà lue, fin
///    (pas une main ni le bord de la table) et entouré de papier ; deux passes, la seconde détache le dessin du quadrillage ;
/// 3. une image imprimée = une zone sombre et dense, presque rectangulaire, entourée de papier ;
/// 4. les morceaux proches se regroupent, puis le cadre s'agrandit aux flèches et aux étiquettes, jamais aux lignes de leçon ;
/// 5. au moins trois longs traits droits dans chaque sens : c'est un tableau, pas un schéma.
/// Mis au point sur des pages réelles (scripts/schemas.py, même algorithme).
enum SchemaDetector {
    /// Taille de travail : au-delà, plus lent sans être plus juste ; en dessous, les traits fins se coupent
    static let side = 1000

    /// Une ligne de texte déjà lue : sa ligne de base (0…1, origine en haut à gauche), son nombre de lettres, sa sûreté
    struct Text { let base: [CGPoint]; let letters: Int; let sure: Double }
    struct Box: Equatable { var x0: Int; var y0: Int; var x1: Int; var y1: Int }  // x1, y1 exclus

    /// La page à la taille de travail (RGBA, ligne 0 en haut)
    struct Small { let rgba: [UInt8]; let width: Int; let height: Int }
    static func small(_ image: CGImage) -> Small? {
        let scale = min(1.0, Double(side) / Double(max(image.width, image.height)))
        let W = max(1, Int((Double(image.width) * scale).rounded())), H = max(1, Int((Double(image.height) * scale).rounded()))
        guard W >= 200, H >= 200 else { return nil }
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
        return drawn ? Small(rgba: rgba, width: W, height: H) : nil
    }

    /// Cadres des schémas, entre 0 et 1, origine en haut à gauche.
    static func detect(_ image: CGImage, text: [Text] = []) -> [CGRect] { small(image).map { detect($0, text: text) } ?? [] }
    static func detect(_ p: Small, text: [Text]) -> [CGRect] {
        let W = Double(p.width), H = Double(p.height)
        return detect(rgba: p.rgba, width: p.width, height: p.height, text: text).map {
            CGRect(x: Double($0.x0) / W, y: Double($0.y0) / H, width: Double($0.x1 - $0.x0) / W, height: Double($0.y1 - $0.y0) / H)
        }
    }

    /// Contraste de chaque pixel avec le papier autour, en part de sa luminosité, et seuil de l'encre (au-dessus du quadrillage)
    static func contrast(_ rgba: [UInt8], _ W: Int, _ H: Int) -> (c: [Float], ink: Float) {
        let n = W * H, S = min(W, H), rad = max(10, S / 50)
        var light = [Int32](repeating: 0, count: n), c = [Float](repeating: 0, count: n)
        for i in 0..<n { light[i] = Int32(max(rgba[i * 4], rgba[i * 4 + 1], rgba[i * 4 + 2])) }
        let sum = boxSum(light, W, H, rad), cnt = boxSum([Int32](repeating: 1, count: n), W, H, rad)
        for i in 0..<n {
            let paper = Float(sum[i]) / Float(cnt[i])
            c[i] = (paper - Float(min(rgba[i * 4], rgba[i * 4 + 1], rgba[i * 4 + 2]))) / max(paper, 60) * 200
        }
        return (c, Float(max(40, min(95, gridContrast(c, W, H, S) * 1.3))))
    }

    /// Même calcul sur des pixels RGBA (ligne 0 en haut) : séparé pour les tests.
    static func detect(rgba: [UInt8], width W: Int, height H: Int, text: [Text] = []) -> [Box] {
        let n = W * H, S = min(W, H), s = Double(S)
        var dark = [Int32](repeating: 0, count: n), light = [Int32](repeating: 0, count: n)
        var bright = [Int](repeating: 0, count: 256)
        for i in 0..<n {
            let r = Int32(rgba[i * 4]), g = Int32(rgba[i * 4 + 1]), b = Int32(rgba[i * 4 + 2])
            dark[i] = min(r, g, b)
            light[i] = max(r, g, b)
            bright[Int(light[i])] += 1
        }
        let ones = [Int32](repeating: 1, count: n)

        // 1. Contraste avec le papier autour
        let (c, T) = contrast(rgba, W, H)

        // Papier : clair pour l'endroit, peu coloré (ni peau, ni table, ni couverture)
        var white = 200.0
        let clear = bright[111...].reduce(0, +)
        if clear > 0 {
            var k = Int(0.7 * Double(clear - 1)), v = 111
            while v < 255, k >= bright[v] { k -= bright[v]; v += 1 }
            white = Double(v)
        }
        let wide = boxSum(light, W, H, S / 4), wideCount = boxSum(ones, W, H, S / 4)
        var paper = [Bool](repeating: false, count: n), shade = [Int32](repeating: 0, count: n)
        for i in 0..<n {
            let v = Double(light[i]), local = Double(wide[i]) / Double(wideCount[i])
            paper[i] = v > 0.8 * local && v > 0.35 * white && v - Double(dark[i]) < 0.27 * v + 6
            shade[i] = v < 0.6 * local ? 1 : 0
        }

        // Bandes des lignes de texte déjà lues
        var written = [Bool](repeating: false, count: n)
        for t in text where t.letters >= 8 && t.sure >= 0.5 {
            for (p, q) in zip(t.base, t.base.dropFirst()) where q.x > p.x {
                let xa = Double(p.x) * Double(W), xb = Double(q.x) * Double(W)
                for x in max(0, Int(xa.rounded()))...max(0, Int(xb.rounded())) where x < W {
                    let k = max(0, min(1, (Double(x) - xa) / (xb - xa)))
                    let y = (Double(p.y) + k * Double(q.y - p.y)) * Double(H)
                    let ya = max(0, Int((y - 0.034 * s).rounded())), yb = min(H - 1, Int((y + 0.014 * s).rounded()))
                    if ya <= yb { for y in ya...yb { written[y * W + x] = true } }
                }
            }
        }

        // 2. Tracés : au seuil de l'encre, puis à fort contraste (dessin accroché au quadrillage)
        var seeds = [Box](), small = [Box](), hard = [Bool]()
        let need = 1.42 * T
        for level in [T, 1.5 * T] {
            let ink = c.map { $0 > level }
            if level > T { hard = ink }
            let (lab, parts) = components(ink, W, H, eight: true)
            var area = [Int](repeating: 0, count: parts.count + 1), rim = area, onText = area
            for y in 0..<H {
                for x in 0..<W where ink[y * W + x] {
                    let i = y * W + x, id = lab[i]
                    area[id] += 1
                    if written[i] { onText[id] += 1 }
                    var inside = true
                    for v in max(0, y - 1)...min(H - 1, y + 1) where inside {
                        for u in max(0, x - 1)...min(W - 1, x + 1) where !ink[v * W + u] { inside = false; break }
                    }
                    if !inside { rim[id] += 1 }
                }
            }
            for (index, b) in parts.enumerated() {
                let id = index + 1, ar = area[id]
                if ar < 6 || b.x0 <= 2 || b.y0 <= 2 || b.x1 >= W - 2 || b.y1 >= H - 2 { continue }
                let w = b.x1 - b.x0, h = b.y1 - b.y0, dw = Double(w), dh = Double(h), long = max(dw, dh)
                let thick = 2 * Double(ar) / Double(max(1, rim[id])), thin = thick < 0.012 * s
                let share = Double(onText[id]) / Double(ar)
                let tall = dh > 0.06 * s && dw > 0.03 * s
                let flat = dw > 0.25 * s && dh > 0.022 * s && share < 0.1        // frise, axe
                if (tall || flat) && thin && dw < 0.92 * Double(W) && dh < 0.75 * Double(H) {
                    var values = [Float](), col = [Int](repeating: 0, count: w), row = [Int](repeating: 0, count: h)
                    var colSum = [Float](repeating: 0, count: w), rowSum = [Float](repeating: 0, count: h)
                    for y in 0..<h {
                        for x in 0..<w where lab[(b.y0 + y) * W + b.x0 + x] == id {
                            let v = c[(b.y0 + y) * W + b.x0 + x]
                            values.append(v); col[x] += 1; row[y] += 1; colSum[x] += v; rowSum[y] += v
                        }
                    }
                    let mid = median(&values)
                    if share > 0.35 || mid < need || (!tall && mid < 2 * T) || (level > T && mid < 1.75 * T) { continue }
                    // presque toute l'encre sur une même verticale : la marge ou la pliure du cahier
                    if h > 3 * w {
                        let window = max(3, S / 60), half = window / 2
                        let most = (0..<w).map { x in col[max(0, x - half)..<min(w, x - half + window)].reduce(0, +) }.max() ?? 0
                        if Double(most) > 0.62 * Double(ar) { continue }
                    }
                    if surround(b, id, lab, ink, paper, W, H, S / 55) < 0.8 { continue }
                    // bouts de lignes du cahier accrochés au dessin : pâles, coupés
                    let xs = col.indices.filter { col[$0] > 0 && colSum[$0] / Float(col[$0]) >= need }
                    let ys = row.indices.filter { row[$0] > 0 && rowSum[$0] / Float(row[$0]) >= need }
                    if let l = xs.first, let r = xs.last, let t = ys.first, let d = ys.last {
                        seeds.append(Box(x0: b.x0 + l, y0: b.y0 + t, x1: b.x0 + r + 1, y1: b.y0 + d + 1))
                    }
                } else if level == T, (thick < 0.02 * s && long < 0.35 * s) || (thin && long < 0.7 * Double(max(W, H))) {
                    var values = [Float]()
                    for y in b.y0..<b.y1 { for x in b.x0..<b.x1 where lab[y * W + x] == id { values.append(c[y * W + x]) } }
                    if median(&values) > 1.25 * T { small.append(b) }
                }
            }
        }

        // 3. Images imprimées
        let kr = S / 40
        let dense = boxSum(shade, W, H, kr), denseCount = boxSum(ones, W, H, kr)
        var packed = [Bool](repeating: false, count: n)
        for i in 0..<n { packed[i] = Double(dense[i]) > 0.42 * Double(denseCount[i]) }
        let (packLab, packs) = components(packed, W, H)
        var packArea = [Int](repeating: 0, count: packs.count + 1)
        for id in packLab { packArea[id] += 1 }
        var out = [Box]()
        for (index, b) in packs.enumerated() {
            let w = b.x1 - b.x0, h = b.y1 - b.y0
            if Double(w) < 0.13 * s || Double(h) < 0.1 * s || Double(w * h) > 0.5 * Double(n) { continue }
            if Double(packArea[index + 1]) < 0.7 * Double(w * h) { continue }
            if b.x0 <= 2 || b.y0 <= 2 || b.x1 >= W - 2 || b.y1 >= H - 2 { continue }
            let q = S / 25, e = q / 3
            var on = 0, all = 0
            for y in max(0, b.y0 - q)..<min(H, b.y1 + q) {
                for x in max(0, b.x0 - q)..<min(W, b.x1 + q)
                where !(y >= b.y0 - e && y < b.y1 + e && x >= b.x0 - e && x < b.x1 + e) {
                    all += 1
                    if paper[y * W + x] { on += 1 }
                }
            }
            let m = (2 * kr + 1) / 4
            if Double(on) > 0.75 * Double(all) { out.append(Box(x0: b.x0 - m, y0: b.y0 - m, x1: b.x1 + m, y1: b.y1 + m)) }
        }
        seeds.removeAll { b in out.contains { b.x0 >= $0.x0 - 9 && b.y0 >= $0.y0 - 9 && b.x1 <= $0.x1 + 9 && b.y1 <= $0.y1 + 9 } }

        // 4. Morceaux proches regroupés, puis étiquettes
        let groups = joined(seeds, gap: 0.05 * s)
        let lines: [(x0: Double, y0: Double, x1: Double, y1: Double)] = text.compactMap { t in
            let xs = t.base.map { Double($0.x) * Double(W) }, ys = t.base.map { Double($0.y) * Double(H) }
            guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max(),
                  x1 - x0 > 0.3 * s, t.letters >= 18 else { return nil }
            return (x0, y0 - 0.018 * s, x1, y1 + 0.006 * s)
        }
        for b in groups {
            let w = Double(b.x1 - b.x0), h = Double(b.y1 - b.y0)
            if max(w, h) < 0.13 * s || (min(w, h) < 0.07 * s && max(w, h) < 0.25 * s) || h > 3 * w { continue }
            if isTable(hard, W, H, b) { continue }
            let covered = lines.reduce(0.0) { total, t in
                total + max(0, min(Double(b.x1), t.x1) - max(Double(b.x0), t.x0)) * max(0, min(Double(b.y1), t.y1) - max(Double(b.y0), t.y0))
            }
            if covered > 0.3 * w * h { continue }                                  // encadré de texte
            var o = b
            let marks = small.map { ($0, 0.035 * s, 0.15 * s) }                  // un axe gradué est un peu à l'écart
                + groups.filter { $0 != b && $0.y1 - $0.y0 > 3 * ($0.x1 - $0.x0) }.map { ($0, 0.1 * s, 0.3 * s) }
            for _ in 0..<3 {
                let before = o
                for (t, reach, most) in marks where near(before, t, reach) {
                    if Double(t.x0) < Double(b.x0) - most || Double(t.y0) < Double(b.y0) - most
                        || Double(t.x1) > Double(b.x1) + most || Double(t.y1) > Double(b.y1) + most { continue }
                    let mx = Double(t.x0 + t.x1) / 2, my = Double(t.y0 + t.y1) / 2
                    if lines.contains(where: { $0.x0 <= mx && mx <= $0.x1 && $0.y0 <= my && my <= $0.y1 }) { continue }
                    o = union(o, t)
                }
                if o == before { break }
            }
            // la ligne de leçon juste au-dessus ou au-dessous reste dans la leçon
            for t in lines where t.x0 < Double(o.x1) && Double(o.x0) < t.x1 {
                let m = (t.y0 + t.y1) / 2
                if m < Double(b.y0) { o.y0 = max(o.y0, min(b.y0, Int(t.y1))) }
                else if m > Double(b.y1) { o.y1 = min(o.y1, max(b.y1, Int(t.y0))) }
            }
            out.append(o)
        }
        return joined(out, gap: 0).map { Box(x0: max(0, $0.x0), y0: max(0, $0.y0), x1: min(W, $0.x1), y1: min(H, $0.y1)) }
    }

    /// Contraste du quadrillage : longs traits droits et pâles, nombreux (0 si la page n'en a pas).
    static func gridContrast(_ c: [Float], _ W: Int, _ H: Int, _ S: Int) -> Double {
        let faint = c.map { $0 > 22 }
        let L = S / 12
        var found = 0, values = [Float]()
        for horizontal in [true, false] {
            // une ligne un peu penchée passe d'une rangée à l'autre : tolérance d'un pixel
            let step = horizontal ? W : 1
            var loose = faint
            for y in 0..<H {
                for x in 0..<W where !faint[y * W + x] {
                    let i = y * W + x
                    let (at, last) = horizontal ? (y, H - 1) : (x, W - 1)
                    loose[i] = (at > 0 && faint[i - step]) || (at < last && faint[i + step])
                }
            }
            var line = runs(loose, W, H, L, horizontal: horizontal)
            for i in line.indices where !faint[i] { line[i] = false }
            let (lab, parts) = components(line, W, H, eight: true)
            var kept = 0
            for (index, b) in parts.enumerated() {
                let (long, across) = horizontal ? (b.x1 - b.x0, b.y1 - b.y0) : (b.y1 - b.y0, b.x1 - b.x0)
                guard long >= L, Double(across) < Double(S) / 40 else { continue }
                kept += 1
                if kept > 400 { continue }
                var v = [Float]()
                for y in b.y0..<b.y1 { for x in b.x0..<b.x1 where lab[y * W + x] == index + 1 { v.append(c[y * W + x]) } }
                values.append(median(&v))
            }
            found += kept
        }
        guard found >= 25 else { return 0 }
        values.sort()
        let at = 0.75 * Double(values.count - 1), low = Int(at), high = min(values.count - 1, low + 1)
        return Double(values[low]) + (at - Double(low)) * Double(values[high] - values[low])
    }

    /// Part de papier juste autour d'un tracé (une main ou un bord de table n'en a que d'un côté).
    static func surround(_ b: Box, _ id: Int, _ lab: [Int], _ ink: [Bool], _ paper: [Bool], _ W: Int, _ H: Int, _ q: Int) -> Double {
        let x0 = max(0, b.x0 - q), y0 = max(0, b.y0 - q), x1 = min(W, b.x1 + q), y1 = min(H, b.y1 + q)
        let w = x1 - x0, h = y1 - y0
        var mine = [Int32](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w where lab[(y0 + y) * W + x0 + x] == id { mine[y * w + x] = 1 } }
        let far = boxSum(mine, w, h, q), close = boxSum(mine, w, h, 2)
        var on = 0, all = 0
        for y in 0..<h {
            for x in 0..<w where far[y * w + x] > 0 && close[y * w + x] == 0 && !ink[(y0 + y) * W + x0 + x] {
                all += 1
                if paper[(y0 + y) * W + x0 + x] { on += 1 }
            }
        }
        return all == 0 ? 0 : Double(on) / Double(all)
    }

    /// Au moins trois longs traits droits dans chaque sens.
    static func isTable(_ ink: [Bool], _ W: Int, _ H: Int, _ b: Box) -> Bool {
        let w = b.x1 - b.x0, h = b.y1 - b.y0
        func count(_ horizontal: Bool) -> Int {
            let (outer, inner) = horizontal ? (h, w) : (w, h)
            let at = { (o: Int, i: Int) -> Bool in
                horizontal ? ink[(b.y0 + o) * W + b.x0 + i] : ink[(b.y0 + i) * W + b.x0 + o]
            }
            let L = max(8, Int(0.45 * Double(inner)))
            var lines = 0, last = -99
            for o in 0..<outer {
                var run = 0, best = 0
                for i in 0..<inner {
                    run = at(o, i) || (o > 0 && at(o - 1, i)) || (o < outer - 1 && at(o + 1, i)) ? run + 1 : 0
                    best = max(best, run)
                }
                guard best >= L else { continue }
                if o - last > max(6, outer / 40) { lines += 1 }
                last = o
            }
            return lines
        }
        return count(true) >= 3 && count(false) >= 3
    }

    static func median(_ v: inout [Float]) -> Float {
        guard !v.isEmpty else { return 0 }
        v.sort()
        return v.count % 2 == 1 ? v[v.count / 2] : (v[v.count / 2 - 1] + v[v.count / 2]) / 2
    }

    static func near(_ p: Box, _ q: Box, _ d: Double) -> Bool {
        Double(p.x0) - d < Double(q.x1) && Double(q.x0) - d < Double(p.x1) && Double(p.y0) - d < Double(q.y1) && Double(q.y0) - d < Double(p.y1)
    }

    static func union(_ p: Box, _ q: Box) -> Box {
        Box(x0: min(p.x0, q.x0), y0: min(p.y0, q.y0), x1: max(p.x1, q.x1), y1: max(p.y1, q.y1))
    }

    /// Réunit les cadres à moins de `gap` l'un de l'autre, jusqu'à ce que plus rien ne bouge.
    static func joined(_ boxes: [Box], gap: Double) -> [Box] {
        var out = boxes, moved = true
        while moved {
            moved = false
            search: for i in out.indices {
                for j in out.indices where j > i && near(out[i], out[j], gap) {
                    out[i] = union(out[i], out[j])
                    out.remove(at: j)
                    moved = true
                    break search
                }
            }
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

    /// Composantes connexes (4 ou 8 voisins) : étiquette de chaque pixel (0 = fond) et cadre de chaque composante.
    static func components(_ m: [Bool], _ W: Int, _ H: Int, eight: Bool = false) -> ([Int], [Box]) {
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
                for v in max(0, y - 1)...min(H - 1, y + 1) {
                    for u in max(0, x - 1)...min(W - 1, x + 1) where eight || u == x || v == y {
                        let q = v * W + u
                        if m[q], lab[q] == 0 { lab[q] = id; stack.append(q) }
                    }
                }
            }
            boxes.append(b)
        }
        return (lab, boxes)
    }
}
