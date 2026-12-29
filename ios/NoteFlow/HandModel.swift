import Foundation
import CoreGraphics
import CoreML
import ImageIO

/// Lecture de l'écriture d'Elias par son propre modèle, sur l'iPhone et hors ligne.
/// `Lignes` suit chaque ligne d'écriture, `Ecriture` lit la ligne redressée, `Francais.bin` et `Suites.bin` départagent les mots.
/// Le prétraitement est le même, au pixel près, que celui de l'entraînement : ne pas le changer sans réentraîner.
enum HandModel {
    struct Line {
        let text: String
        let confidence: Double                // 0…1, sûreté moyenne par lettre
        let base: [CGPoint]                   // ligne de base, en pixels, origine en haut à gauche
        let id: String                        // retrouve l'image de la ligne (`image(_:)`) pour apprendre d'une correction
        let doubt: Set<Int>                   // mots absents du dictionnaire, corrigés ou non : à vérifier
        let words: [CGRect]                   // cadre de chaque mot, pour la couleur de l'encre
        let box: CGRect                       // cadre normalisé, origine en bas à gauche (comme Vision)
    }

    // MARK: Chargement

    private static func model(_ name: String) -> MLModel? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") else { return nil }
        return try? MLModel(contentsOf: url, configuration: MLModelConfiguration())
    }
    private static let liner = model("Lignes")
    private static let reader = model("Ecriture")
    private static let second = model("Ecriture2")        // réseau plus fort ; ses erreurs ne sont pas les mêmes, les deux se complètent
    static let french = French()
    static var available: Bool { liner != nil && reader != nil && french != nil }

    /// Lignes lues en même temps sur plusieurs cœurs, rendues dans l'ordre de la page
    private static func parallel<S, T>(_ items: [S], _ work: (S) -> T?) -> [T] {
        var out = [T?](repeating: nil, count: items.count)
        let safe = NSLock()
        DispatchQueue.concurrentPerform(iterations: items.count) { i in
            let one = work(items[i])
            safe.lock(); out[i] = one; safe.unlock()
        }
        return out.compactMap { $0 }
    }

    /// Lecture déjà faite pour redresser la page : reprise telle quelle au lieu de tout relire (une seule fois par image)
    private static var ready = [(CGImage, [Line])]()
    static func keep(_ cg: CGImage, _ lines: [Line]) {
        lock.lock(); defer { lock.unlock() }
        ready.append((cg, lines))
        if ready.count > 6 { ready.removeFirst() }
    }
    private static func kept(_ cg: CGImage) -> [Line]? {
        lock.lock(); defer { lock.unlock() }
        return ready.firstIndex { $0.0 === cg }.map { ready.remove(at: $0).1 }
    }

    /// Sûreté du modèle sur les plus longues lignes : nettement plus haute quand la page est dans le bon sens
    static func sureness(_ lines: [Line]) -> Double {
        median(lines.sorted { $0.box.width > $1.box.width }.prefix(6).map(\.confidence))
    }
    static func sureness(_ cg: CGImage) -> Double {
        guard available, let px = Pixels(cg), let found = lines(px) else { return 0 }
        let f = Double(min(px.w, px.h)) / 1512
        let long = found.sorted { $0.last!.x - $0[0].x > $1.last!.x - $1[0].x }.prefix(6)
        return median(parallel(Array(long)) { base in
            probabilities(gray(strip(px, base, up: 42 * f, down: 22 * f))).map { confidence($0.0, $0.1) }
        })
    }
    private static func median(_ v: [Double]) -> Double { v.count < 2 ? 0 : v.sorted()[v.count / 2] }

    static func read(_ cg: CGImage) -> [Line] {
        if let done = kept(cg) { return done }
        guard available, let px = Pixels(cg), let found = lines(px) else { return [] }
        french!.load(); Relecture.warm()
        let f = Double(min(px.w, px.h)) / 1512
        struct Raw { let base: [CGPoint], strip: Strip, p: [[Float]], steps: Int, text: String, doubt: Set<Int> }
        let first: [Raw] = parallel(found) { base in
            let raw = strip(px, base, up: 42 * f, down: 22 * f)
            guard let (p, steps) = views(gray(raw)) else { return nil }
            let (text, doubt) = french!.decode(p, steps)
            return text.isEmpty ? nil : Raw(base: base, strip: raw, p: p, steps: steps, text: text, doubt: doubt)
        }
        // Puis toute la page est relue d'un coup : le sens des phrases départage les mots qui se ressemblent
        let choices = parallel(Array(first.indices)) { french!.choices($0, first[$0].text, first[$0].p, first[$0].steps) }.flatMap { $0 }
        let again = Relecture.fix(first.map(\.text), choices)
        return first.indices.map { i in
            let base = first[i].base, raw = first[i].strip, p = first[i].p[0], steps = first[i].steps
            let text = again[i].text, doubt = first[i].doubt.union(again[i].changed), sure = confidence(p, steps)
            let xs = base.map { Double($0.x) }, ys = base.map { Double($0.y) }
            let r = CGRect(x: xs.min()!, y: ys.min()! - 26 * f, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()! + 34 * f)
            let W = Double(px.w), H = Double(px.h)
            let box = CGRect(x: r.minX / W, y: 1 - r.maxY / H, width: r.width / W, height: r.height / H)
            // Mot → portion de la ligne : espaces vus par le modèle, sinon nombre de lettres
            let list = text.split(separator: " "), all = Double(max(1, text.count))
            var cuts = spaces(p, steps)
            if cuts.count != list.count - 1 {
                var n = 0; cuts = list.dropLast().map { n += $0.count + 1; return (Double(n) - 0.5) / all }
            }
            let edge = [0] + cuts + [1]
            let words = list.indices.map { i -> CGRect in
                let a = xs[0] + (xs.last! - xs[0]) * edge[i], b = xs[0] + (xs.last! - xs[0]) * edge[i + 1]
                let y = interp((a + b) / 2, xs, ys)
                return CGRect(x: a / W, y: 1 - (y + 6 * f) / H, width: max(1, b - a) / W, height: 28 * f / H)
            }
            let id = String(UUID().uuidString.prefix(12))
            remember(id, raw)
            return Line(text: text, confidence: sure, base: base, id: id, doubt: doubt, words: words, box: box)
        }
    }

    /// Annotations d'un schéma, déjà isolées par SchemaLabels : même lecture que les lignes de la page, plus la meilleure
    /// étiquette courte (A, B, L1…), que le français ne peut pas départager.
    static func labels(_ patches: [SchemaLabels.Patch], page: CGImage) -> [SchemaLabels.Reading?] {
        guard available, let french else { return patches.map { _ in nil } }
        let f = Double(min(page.width, page.height)) / 1512
        var out = [SchemaLabels.Reading?](repeating: nil, count: patches.count)
        let safe = NSLock()
        DispatchQueue.concurrentPerform(iterations: patches.count) { i in
            let q = patches[i]
            let s = gray(strip(Pixels(w: q.width, h: q.height, d: q.rgba), q.base, up: 42 * f, down: 22 * f))
            guard let (all, steps) = views(s), let p = all.first else { return }
            let sure = confidence(p, steps)
            let text = sure > 0.5 ? french.decode(all, steps).0 : ""
            var best = [(String, Double)]()
            if s.w < 330 {
                best = SchemaLabels.shorts.map { ($0, likelihood($0, p, steps)) }.sorted { $0.1 > $1.1 }
            }
            let one = best.count > 1 ? SchemaLabels.Reading(text: text, sure: sure, short: best[0].0, score: best[0].1, lead: best[0].1 - best[1].1)
                : SchemaLabels.Reading(text: text, sure: sure, short: "", score: -99, lead: 0)
            safe.lock(); out[i] = one; safe.unlock()
        }
        return out
    }

    /// Log-probabilité exacte d'un texte court (tous les alignements)
    static func likelihood(_ text: String, _ p: [Float], _ steps: Int) -> Double {
        let n = symbols.count
        var e = [0]
        for c in text { guard let k = symbols.firstIndex(of: c) else { return -99 }; e += [k, 0] }
        guard steps > 0, e.count > 1 else { return -99 }
        func add(_ a: Double, _ b: Double) -> Double { let m = max(a, b); return m < -1e8 ? m : m + log1p(exp(min(a, b) - m)) }
        var a = [Double](repeating: -1e9, count: e.count)
        a[0] = Double(p[0]); a[1] = Double(p[e[1]])
        for t in 1..<max(1, steps) {
            var b = a
            for j in e.indices {
                var v = a[j]
                if j > 0 { v = add(v, a[j - 1]) }
                if j > 1, e[j] != 0, e[j] != e[j - 2] { v = add(v, a[j - 2]) }
                b[j] = v + Double(p[t * n + e[j]])
            }
            a = b
        }
        return add(a[e.count - 1], a[e.count - 2])
    }

    // MARK: Images des lignes lues (en mémoire seulement, les 300 dernières)

    private static var strips = [String: Strip](), recent = [String](), lock = NSLock()
    private static func remember(_ id: String, _ s: Strip) {
        lock.lock(); defer { lock.unlock() }
        strips[id] = s; recent.append(id)
        while recent.count > 300 { strips[recent.removeFirst()] = nil }
    }
    /// Ligne redressée en gris, telle que le modèle la reçoit avant le nettoyage du quadrillage (JPEG)
    static func image(_ id: String) -> Data? {
        lock.lock(); let kept = strips[id]; lock.unlock()
        guard let s = kept else { return nil }
        var px = s.d
        let out = NSMutableData()
        guard let cg = px.withUnsafeMutableBytes({ CGContext(data: $0.baseAddress, width: s.w, height: 128, bitsPerComponent: 8, bytesPerRow: s.w,
                                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage() }),
              let to = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(to, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(to) ? out as Data : nil
    }

    // MARK: Pixels

    struct Pixels {
        let w: Int, h: Int
        var d: [UInt8]                        // RGBA
        init(w: Int, h: Int, d: [UInt8]) { self.w = w; self.h = h; self.d = d }
        init?(_ cg: CGImage, width: Int? = nil, height: Int? = nil, canvas: (Int, Int)? = nil) {
            let iw = width ?? cg.width, ih = height ?? cg.height
            w = canvas?.0 ?? iw; h = canvas?.1 ?? ih
            var buf = [UInt8](repeating: 255, count: w * h * 4)
            let (cw, ch) = (w, h)
            let ok = buf.withUnsafeMutableBytes { p -> Bool in
                guard let c = CGContext(data: p.baseAddress, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                c.interpolationQuality = .high
                c.draw(cg, in: CGRect(x: 0, y: ch - ih, width: iw, height: ih))
                return true
            }
            guard ok else { return nil }
            d = buf
        }
        init(rgba: [UInt8], w: Int, h: Int) { d = rgba; self.w = w; self.h = h }
        var image: CGImage? {
            var c = d
            return c.withUnsafeMutableBytes {
                CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
            }
        }
    }

    // MARK: Lignes d'écriture

    static func lines(_ px: Pixels) -> [[CGPoint]]? {
        let H = 1800, W = 1352, h = 450, w = 338
        let s = min(Double(H) / Double(px.h), Double(W) / Double(px.w))
        guard let cg = px.image,
              let small = Pixels(cg, width: Int((Double(px.w) * s).rounded()), height: Int((Double(px.h) * s).rounded()), canvas: (W, H)),
              let input = try? MLMultiArray(shape: [1, 3, 1800, 1352], dataType: .float32) else { return nil }
        let q = input.dataPointer.assumingMemoryBound(to: Float.self)
        small.d.withUnsafeBufferPointer { d in
            for c in 0..<3 { for i in 0..<(W * H) { q[c * W * H + i] = 1 - Float(d[i * 4 + c]) / 255 } }
        }
        guard let map = predict(liner, input, "carte", h * w) else { return nil }
        return merge(trace(map, w, h, s / 4), Double(min(px.w, px.h)) / 1512)
    }

    private static func predict(_ m: MLModel?, _ x: MLMultiArray, _ out: String, _ n: Int) -> [Float]? {
        guard let m, let r = try? m.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": x])),
              let a = r.featureValue(for: out)?.multiArrayValue, a.count == n else { return nil }
        return MLShapedArray<Float>(converting: a).scalars
    }

    /// Taches de la carte → une suite de points par morceau de ligne
    static func trace(_ o: [Float], _ w: Int, _ h: Int, _ s: Double, th: Float = 0.25) -> [[CGPoint]] {
        var seen = [Bool](repeating: false, count: w * h), out = [[CGPoint]]()
        for start in 0..<(w * h) where o[start] > th && !seen[start] {
            var stack = [start], blob = [Int](); seen[start] = true
            while let i = stack.popLast() {
                blob.append(i); let x = i % w, y = i / w
                for yy in max(0, y - 1)...min(h - 1, y + 1) { for xx in max(0, x - 1)...min(w - 1, x + 1) {
                    let j = yy * w + xx
                    if !seen[j] && o[j] > th { seen[j] = true; stack.append(j) }
                } }
            }
            let x0 = blob.map { $0 % w }.min()!, n = blob.map { $0 % w }.max()! - x0 + 1
            if n < 5 || blob.count < 8 { continue }
            var sum = [Double](repeating: 0, count: n), mass = sum
            for i in blob { let v = Double(o[i]); sum[i % w - x0] += v * Double(i / w); mass[i % w - x0] += v }
            let c = zip(sum, mass).map { $0 / max($1, 1e-6) }
            var ks = Array(stride(from: 0, to: n, by: 6)); if ks.last != n - 1 { ks.append(n - 1) }
            out.append(ks.map { k in
                let part = c[max(0, k - 2)..<min(n, k + 3)]
                return CGPoint(x: (Double(x0 + k) + 0.5) / s, y: (part.reduce(0, +) / Double(part.count) + 0.5) / s)
            })
        }
        return out
    }

    /// Recolle les morceaux d'une même ligne, puis range de haut en bas
    static func merge(_ parts: [[CGPoint]], _ f: Double) -> [[CGPoint]] {
        var L = parts.filter { $0.last!.x - $0[0].x > 18 * f }.sorted { $0[0].x < $1[0].x }
        func y(_ b: [CGPoint], _ x: Double, _ end: Bool) -> Double {
            let k = b.count > 1 ? min(b.count - 1, 3) : 0
            let q = end ? Array(b.suffix(k + 1)) : Array(b.prefix(k + 1)), dx = q.last!.x - q[0].x
            let s = min(0.15, max(-0.15, dx > 40 * f ? (q.last!.y - q[0].y) / dx : 0)), r = end ? b.last! : b[0]
            return r.y + s * (x - r.x)
        }
        while true {
            var best: (Double, Int, Int)?
            for i in L.indices { for j in L.indices where i != j {
                let a = L[i], b = L[j], gap = b[0].x - a.last!.x
                guard gap > -25 * f, gap < 230 * f, b.last!.x > a.last!.x else { continue }
                let dy = min(abs(y(a, b[0].x, true) - b[0].y), abs(y(b, a.last!.x, false) - a.last!.y), abs(a.last!.y - b[0].y))
                let c = dy + 0.03 * max(gap, 0)
                if dy < 15 * f, best == nil || c < best!.0 { best = (c, i, j) }
            } }
            guard let (_, i, j) = best else { break }
            let n = L[i] + L[j].filter { $0.x > L[i].last!.x }
            L = L.indices.filter { $0 != i && $0 != j }.map { L[$0] } + [n]
        }
        func mid(_ b: [CGPoint]) -> Double {
            let xs = b.map { Double($0.x) }, ys = b.map { Double($0.y) }
            return interp(xs.reduce(0, +) / Double(b.count), xs, ys)
        }
        return L.map { ($0, mid($0)) }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    private static func interp(_ x: Double, _ xs: [Double], _ ys: [Double]) -> Double {
        if x <= xs[0] { return ys[0] }
        if x >= xs.last! { return ys.last! }
        var i = 1; while xs[i] < x { i += 1 }
        return ys[i - 1] + (ys[i] - ys[i - 1]) * (x - xs[i - 1]) / max(xs[i] - xs[i - 1], 1e-9)
    }

    // MARK: Ligne redressée

    struct Strip { var w: Int; var d: [UInt8] }   // 128 de haut, 0 = noir
    struct Ink { var w: Int; var d: [Float] }     // 128 de haut, 1 = encre

    private static func gauss(_ n: Int) -> [Double] {
        let s = 0.3 * (Double(n - 1) * 0.5 - 1) + 0.8, c = Double(n - 1) / 2
        let k = (0..<n).map { exp(-pow(Double($0) - c, 2) / (2 * s * s)) }, t = k.reduce(0, +)
        return k.map { $0 / t }
    }

    static func strip(_ px: Pixels, _ line: [CGPoint], up: Double, down: Double) -> Strip {
        let H = 128, pad = 10.0
        var b = [line[0]], s = [0.0]
        for p in line.dropFirst() {
            let d = hypot(p.x - b.last!.x, p.y - b.last!.y)
            if d > 0 { b.append(p); s.append(s.last! + d) }
        }
        let sc = (up + down) / Double(H), W = max(8, Int((s.last! + 2 * pad) / sc)), bx = b.map { Double($0.x) }, by = b.map { Double($0.y) }
        var x = [Double](repeating: 0, count: W), y = x
        for i in 0..<W {
            let t = Double(i) * sc - pad
            if t < 0 { x[i] = bx[0] + t; y[i] = by[0] }
            else if t > s.last! { x[i] = bx.last! + t - s.last!; y[i] = by.last! }
            else { x[i] = interp(t, s, bx); y[i] = interp(t, s, by) }
        }
        let n = max(3, Int(60 / sc)) | 1, k = gauss(n), half = n / 2
        let ys = (0..<W).map { i in (0..<n).reduce(0.0) { $0 + k[$1] * y[min(W - 1, max(0, i + $1 - half))] } }
        func grad(_ v: [Double], _ i: Int) -> Double {
            i == 0 ? v[1] - v[0] : i == W - 1 ? v[W - 1] - v[W - 2] : (v[i + 1] - v[i - 1]) / 2
        }
        var out = Strip(w: W, d: [UInt8](repeating: 0, count: W * H))
        func cubic(_ t: Double) -> (Double, Double, Double, Double) {   // mêmes coefficients qu'OpenCV
            let A = -0.75, a = ((A * (t + 1) - 5 * A) * (t + 1) + 8 * A) * (t + 1) - 4 * A
            let c = ((A + 2) * t - (A + 3)) * t * t + 1, u = 1 - t, e = ((A + 2) * u - (A + 3)) * u * u + 1
            return (a, c, e, 1 - a - c - e)
        }
        px.d.withUnsafeBufferPointer { d in
            for i in 0..<W {
                let a = min(0.6, max(-0.6, atan(grad(ys, i) / max(grad(x, i), 1e-3)))), sn = sin(a), cs = cos(a)
                for j in 0..<H {
                    let o = Double(j) * sc - up, X = x[i] - o * sn, Y = ys[i] + o * cs
                    let x0 = Int(X.rounded(.down)), y0 = Int(Y.rounded(.down)), cx = cubic(X - Double(x0)), cy = cubic(Y - Double(y0))
                    var low = 255.0
                    for c in 0..<3 {
                        func row(_ r: Int) -> Double {
                            let q = min(px.h - 1, max(0, r)) * px.w
                            func at(_ v: Int) -> Double { Double(d[(q + min(px.w - 1, max(0, v))) * 4 + c]) }
                            return cx.0 * at(x0 - 1) + cx.1 * at(x0) + cx.2 * at(x0 + 1) + cx.3 * at(x0 + 2)
                        }
                        let v = cy.0 * row(y0 - 1) + cy.1 * row(y0) + cy.2 * row(y0 + 1) + cy.3 * row(y0 + 2)
                        low = min(low, min(255, max(0, v.rounded())))
                    }
                    out.d[j * W + i] = UInt8(low)
                }
            }
        }
        return out
    }

    /// 0 = papier, 1 = encre ; le quadrillage, plus pâle que l'encre, disparaît
    static func gray(_ s: Strip) -> Ink {
        let W = s.w, H = 128, src = s.d.map(Float.init)
        // Papier autour de chaque point : maximum sur 25 × 25, puis flou de 51
        func maxRow(_ v: [Float]) -> [Float] {
            v.indices.map { i in v[max(0, i - 12)...min(v.count - 1, i + 12)].max()! }
        }
        let k = gauss(51).map(Float.init)
        func blur(_ v: [Float]) -> [Float] {
            let n = v.count
            return v.indices.map { i in
                var t: Float = 0
                for j in 0..<51 {
                    var q = i + j - 25
                    while q < 0 || q >= n { q = n == 1 ? 0 : q < 0 ? -q : 2 * n - 2 - q }
                    t += k[j] * v[q]
                }
                return t
            }
        }
        func rows(_ a: [Float], _ g: ([Float]) -> [Float]) -> [Float] { (0..<H).flatMap { g(Array(a[$0 * W..<($0 + 1) * W])) } }
        func cols(_ a: [Float], _ g: ([Float]) -> [Float]) -> [Float] {
            var o = a
            for i in 0..<W { let c = g((0..<H).map { a[$0 * W + i] }); for j in 0..<H { o[j * W + i] = c[j] } }
            return o
        }
        let bg = cols(rows(cols(rows(src, maxRow), maxRow), blur), blur)
        var d = zip(src, bg).map { min(1, max(0, 1 - $0 / max($1, 1))) }
        let sorted = d.sorted(), at = 0.985 * Double(d.count - 1), i = Int(at)
        let p = Double(sorted[i]) + (at - Double(i)) * Double(sorted[min(i + 1, d.count - 1)] - sorted[i])
        let top = Float(max(p, 0.15))
        for j in d.indices { d[j] = min(1, max(0, (d[j] / top - 0.38) / 0.5)) }
        return Ink(w: W, d: d)
    }

    // MARK: Lecture

    static let symbols: [Character?] = [nil] + Array("!\"%'(),-./0123456789:;=?ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz{}¤°²ÀÉàâçèéêëîôùûœ€") + [nil] + Array(" +×«»…[]ÈÊÂÎÇ<>→√*")
    private static let width = 2304

    static func probabilities(_ s: Ink) -> ([Float], Int)? { views(s, both: false).map { ($0.0[0], $0.1) } }
    /// Ce que chaque réseau voit dans la ligne : log-probabilité de chaque signe à chaque pas
    static func views(_ s: Ink, both: Bool = true) -> ([[Float]], Int)? {
        guard let x = try? MLMultiArray(shape: [1, 1, 128, NSNumber(value: width)], dataType: .float32) else { return nil }
        let q = x.dataPointer.assumingMemoryBound(to: Float.self), W = min(s.w, width)
        for j in 0..<128 { for i in 0..<width {
            if i >= W { q[j * width + i] = 0; continue }
            guard s.w > width else { q[j * width + i] = s.d[j * s.w + i]; continue }
            let u = Double(i) * Double(s.w - 1) / Double(width - 1), a = Int(u), t = Float(u - Double(a))   // ligne très longue : resserrée
            q[j * width + i] = s.d[j * s.w + a] * (1 - t) + s.d[j * s.w + min(a + 1, s.w - 1)] * t
        } }
        guard let p = predict(reader, x, "logp", width / 8 * symbols.count) else { return nil }
        guard both, let q = predict(second, x, "logp", width / 8 * symbols.count) else { return ([p], max(1, W / 8)) }
        return ([p, q], max(1, W / 8))
    }

    /// Position (0…1) des espaces entre les mots
    static func spaces(_ p: [Float], _ steps: Int) -> [Double] {
        let n = symbols.count; var out = [Double](), was = false
        for i in 0..<steps {
            let r = p[i * n..<(i + 1) * n], now = r.max()! == r[r.startIndex + 99]
            if now && !was { out.append((Double(i) + 0.5) / Double(steps)) }
            was = now
        }
        return out
    }

    static func confidence(_ p: [Float], _ steps: Int) -> Double {
        let n = symbols.count; var t = 0.0, k = 0
        for i in 0..<steps {
            let r = p[i * n..<(i + 1) * n]; let m = r.max()!
            if r.first! < m { t += Double(m); k += 1 }
        }
        return k > 2 ? exp(t / Double(k)) : 0
    }
}

/// Probabilité d'une ligne et de ses variantes d'après l'image, tous alignements confondus ; moyenne de tous les réseaux
struct Paths {
    let ids: [Int], steps: Int, all: Float
    private struct View { let p: [Float], a: [Float], b: [Float], all: Float }
    private let views: [View], states: Int
    private static let none: Float = -1e9
    @inline(__always) private static func add(_ x: Float, _ y: Float) -> Float { let m = max(x, y), d = min(x, y) - m; return d < -12 || m < -1e8 ? m : m + soft[Int(d * -64)] }
    /// log(1 + exp(-x / 64)), au milieu de chaque pas
    private static let table = (0...769).map { log1p(exp(-(Float($0) + 0.5) / 64)) }
    private static let soft: UnsafePointer<Float> = { let p = UnsafeMutablePointer<Float>.allocate(capacity: table.count); p.initialize(from: table, count: table.count); return UnsafePointer(p) }()

    /// Chemins jusqu'à (a) et à partir de (b) chaque état : blanc, lettre, blanc, lettre… blanc
    init(_ ids: [Int], _ all: [[Float]], _ steps: Int) {
        let n = HandModel.symbols.count, S = 2 * ids.count + 1, y = (0..<S).map { $0 % 2 == 0 ? 0 : ids[$0 / 2] }, add = Paths.add
        views = all.map { p in
            let a = Paths.forward(y, p, steps)
            var b = [Float](repeating: Paths.none, count: steps * S)
            b[steps * S - 1] = p[(steps - 1) * n]; if S > 1 { b[steps * S - 2] = p[(steps - 1) * n + y[S - 2]] }
            for t in stride(from: steps - 2, through: 0, by: -1) { for s in 0..<S {
                var v = b[(t + 1) * S + s]
                if s + 1 < S { v = add(v, b[(t + 1) * S + s + 1]) }
                if s + 2 < S, s % 2 == 1, y[s] != y[s + 2] { v = add(v, b[(t + 1) * S + s + 2]) }
                b[t * S + s] = v + p[t * n + y[s]]
            } }
            return View(p: p, a: a, b: b, all: S > 1 ? add(a[steps * S - 1], a[steps * S - 2]) : a[steps * S - 1])
        }
        self.ids = ids; self.steps = steps; states = S
        self.all = views.reduce(0) { $0 + $1.all } / Float(max(1, views.count))
    }
    private static func forward(_ y: [Int], _ p: [Float], _ steps: Int) -> [Float] {
        let n = HandModel.symbols.count, S = y.count
        var a = [Float](repeating: none, count: steps * S)
        a[0] = p[0]; if S > 1 { a[1] = p[y[1]] }
        for t in 1..<steps { for s in 0..<S {
            var v = a[(t - 1) * S + s]
            if s > 0 { v = add(v, a[(t - 1) * S + s - 1]) }
            if s > 2, s % 2 == 1, y[s] != y[s - 2] { v = add(v, a[(t - 1) * S + s - 2]) }
            a[t * S + s] = v + p[t * n + y[s]]
        } }
        return a
    }
    /// Seulement la probabilité de la ligne
    static func whole(_ ids: [Int], _ all: [[Float]], _ steps: Int) -> Float {
        let S = 2 * ids.count + 1, y = (0..<S).map { $0 % 2 == 0 ? 0 : ids[$0 / 2] }
        return all.reduce(0) { sum, p in
            let a = forward(y, p, steps)
            return sum + (S > 1 ? add(a[steps * S - 1], a[steps * S - 2]) : a[steps * S - 1])
        } / Float(max(1, all.count))
    }
    /// Probabilité de la ligne si les lettres `from..<to` devenaient `w`
    func score(_ from: Int, _ to: Int, _ w: [Int]) -> Float {
        views.reduce(0) { $0 + score($1, from, to, w) } / Float(max(1, views.count))
    }
    private func score(_ q: View, _ from: Int, _ to: Int, _ w: [Int]) -> Float {
        let n = HandModel.symbols.count, none = Paths.none, add = Paths.add, S = states
        let m = 2 * w.count - 1, y = (0..<m).map { $0 % 2 == 0 ? w[$0 / 2] : 0 }
        let last = from > 0 ? ids[from - 1] : -1, next = to < ids.count ? ids[to] : -1
        // Le mot n'occupe qu'un bout de la ligne : on ne calcule que là
        var first = 1, end = steps
        if from > 0 { while first < steps, q.a[(first - 1) * S + 2 * from] + q.b[(first - 1) * S + 2 * from] < q.all - 18, q.a[(first - 1) * S + 2 * from - 1] + q.b[(first - 1) * S + 2 * from - 1] < q.all - 18 { first += 1 } }
        if to < ids.count { while end > first + 1, q.a[(end - 1) * S + 2 * to] + q.b[(end - 1) * S + 2 * to] < q.all - 18, q.a[(end - 1) * S + 2 * to + 1] + q.b[(end - 1) * S + 2 * to + 1] < q.all - 18 { end -= 1 } }
        first = max(1, first - 6); end = min(steps, end + 6)
        var v = [Float](repeating: none, count: m), u = v, sum = none
        v[0] = from == 0 ? q.p[y[0]] : none
        return q.p.withUnsafeBufferPointer { p in q.a.withUnsafeBufferPointer { a in q.b.withUnsafeBufferPointer { b in
            for t in first..<end {
                for s in 0..<m {
                    var x = v[s]
                    if s > 0 { x = add(x, v[s - 1]) }
                    if s > 1, s % 2 == 0, y[s] != y[s - 2] { x = add(x, v[s - 2]) }
                    if s == 0 {
                        x = add(x, a[(t - 1) * S + 2 * from])
                        if from > 0, last != y[0] { x = add(x, a[(t - 1) * S + 2 * from - 1]) }
                    }
                    u[s] = x + p[t * n + y[s]]
                }
                sum = add(sum, v[m - 1] + b[t * S + 2 * to])          // fin du mot, puis blanc
                if next >= 0, next != y[m - 1] { sum = add(sum, v[m - 1] + b[t * S + 2 * to + 1]) }
                swap(&u, &v)
            }
            return to == ids.count ? add(sum, v[m - 1]) : sum
        } } }
    }
}

/// Français : fréquence des suites de lettres, des mots et des paires de mots
final class French {
    private struct Table { let keys: [UInt32], vals: [UInt8] }
    private let table: Table                  // lettres et mots (Francais.bin)
    private lazy var chains = French.table(Bundle.main.url(forResource: "Suites", withExtension: "bin"))   // suites de 1 à 3 mots
    private let bytes = HandModel.symbols.map { $0.map { Array(String($0).utf8) } ?? [] }
    private let low = HandModel.symbols.map { $0.map { String($0).lowercased() } ?? "" }
    private let letter = HandModel.symbols.map { $0?.isLetter ?? false }
    private let space = UInt8(99), star = UInt8(116), blank: Float = -1e9
    private let ends = Set(HandModel.symbols.indices.filter { HandModel.symbols[$0].map { " ,.;:!?)'»-".contains($0) } ?? false }.map(UInt8.init))

    init?(url: URL? = Bundle.main.url(forResource: "Francais", withExtension: "bin")) {
        guard let t = French.table(url) else { return nil }
        table = t
    }
    /// Clés 32 bits triées, puis une valeur par clé (−log P × 16)
    private static func table(_ url: URL?) -> Table? {
        guard let url, let d = try? Data(contentsOf: url), d.count > 4 else { return nil }
        let n = Int(d[0]) | Int(d[1]) << 8 | Int(d[2]) << 16 | Int(d[3]) << 24
        guard d.count == 4 + n * 5 else { return nil }
        let keys = [UInt32](unsafeUninitializedCapacity: n) { b, c in
            _ = d.copyBytes(to: UnsafeMutableRawBufferPointer(b), from: 4..<(4 + 4 * n)); c = n
        }
        return Table(keys: keys, vals: [UInt8](d[(4 + 4 * n)...]))
    }

    private func find(_ h: UInt32) -> Float? { find(h, table) }
    private func find(_ h: UInt32, _ t: Table) -> Float? {
        var a = 0, b = t.keys.count - 1
        while a <= b {
            let m = (a + b) / 2
            if t.keys[m] == h { return -Float(t.vals[m]) / 16 }
            if t.keys[m] < h { a = m + 1 } else { b = m - 1 }
        }
        return nil
    }
    private func hash(_ parts: [[UInt8]]) -> UInt32 {
        var x: UInt32 = 2166136261
        for p in parts { for b in p { x = (x ^ UInt32(b)) &* 16777619 } }
        return x
    }
    func word(_ w: String, after p: String) -> Float {
        let w = w.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "«»\"'()-,.;:!?"))
        guard !w.isEmpty, w.allSatisfy(\.isLetter) else { return 0 }
        guard let a = find(hash([Array("w\(w)".utf8)])) else { return -9.5 }
        return max(a * 0.5, p.isEmpty ? -99 : find(hash([Array("b\(p) \(w)".utf8)])) ?? -99)
    }

    /// Log P de la lettre `c` après les lettres `ctx`
    private func char(_ context: [UInt8], _ c: UInt8, _ cache: inout [UInt64: Float]) -> Float {
        if c == star { return -4 }           // astérisque de définition : absent des textes, jugé sur l'image
        let ctx = context.filter { $0 != star }
        let key = (ctx + [c]).reduce(UInt64(1)) { $0 << 7 | UInt64($1) }
        if let v = cache[key] { return v }
        var pen: Float = 0, r: Float = 0, k = min(5, ctx.count)
        while true {
            if let v = find(hash([[99]] + ctx.suffix(k).map { bytes[Int($0)] } + [bytes[Int(c)]])) { r = pen + v; break }
            pen -= 0.9
            if k == 0 { r = pen - 14; break }
            k -= 1
        }
        cache[key] = r; return r
    }

    /// Recherche en faisceau : lettres vues par le modèle + vraisemblance en français
    /// Chaque réseau propose ses lectures ; toutes sont notées par tous les réseaux
    func decode(_ all: [[Float]], _ steps: Int) -> (String, Set<Int>) {
        var cache = [UInt64: Float](), texts = [String]()
        for p in all { for t in beams(p, steps, &cache).map(French.tidy) where !texts.contains(t) { texts.append(t) } }
        return choose(texts, all, steps, &cache)
    }
    /// Espaces des renvois : « (doc 1p.34) » → « (doc 1 p. 34) »
    static func tidy(_ t: String) -> String {
        rules.reduce(t) { $1.0.stringByReplacingMatches(in: $0, range: NSRange($0.startIndex..., in: $0), withTemplate: $1.1) }
    }
    private static let rules = [(#"(\d)p(\.?) ?(\d)"#, "$1 p$2 $3"), (#"\bp(\.?)(\d{1,3})\b"#, "p$1 $2"), (#"\b([Dd])oc(\d)"#, "$1oc $2"), ("ème ?siècle", "ème siècle"),
                                (#"(\d)et "#, "$1 et "), (#" et(\d)"#, " et $1")].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }
    private func beams(_ p: [Float], _ steps: Int, _ cache: inout [UInt64: Float], a: Float = 0.45, b: Float = 0.7, g: Float = 0.5, beam: Int = 10, cut: Float = -7) -> [String] {
        struct Node { let up: Int; let c: UInt8; let score: Float; let n: Int }
        struct Hyp { let node: Int; var pb: Float; var pn: Float }
        var nodes = [Node(up: -1, c: 0, score: 0, n: 0)], kids = [Int: Int]()
        func add(_ x: Float, _ y: Float) -> Float {
            let m = max(x, y), d = min(x, y) - m
            return d < -30 ? m : m + log1p(exp(d))
        }
        func last(_ n: Int, _ k: Int) -> [UInt8] {
            var o = [UInt8](), i = n
            while o.count < k, i > 0 { o.append(nodes[i].c); i = nodes[i].up }
            return o.reversed()
        }
        func child(_ n: Int, _ c: UInt8) -> Int {
            if let k = kids[n << 7 | Int(c)] { return k }
            let five = last(n, 5)
            var s = nodes[n].score + a * char(nodes[n].n < 5 ? [space] + five : five, c, &cache) + b
            if ends.contains(c), n > 0, letter[Int(nodes[n].c)] {
                let t = last(n, 60).map { HandModel.symbols[Int($0)].map(String.init) ?? "" }.joined()
                let w = t.split { " '-".contains($0) }.map(String.init)
                s += g * (word(w.last ?? "", after: w.count > 1 ? w[w.count - 2].lowercased() : "") + 3)
            }
            nodes.append(Node(up: n, c: c, score: s, n: nodes[n].n + 1)); kids[n << 7 | Int(c)] = nodes.count - 1
            return nodes.count - 1
        }
        var B = [Hyp(node: 0, pb: 0, pn: blank)]
        let n = HandModel.symbols.count
        for t in 0..<steps {
            let r = p[t * n..<(t + 1) * n], o = r.startIndex
            var idx = (0..<n).filter { r[o + $0] > cut }
            if idx.isEmpty { idx = [(0..<n).max { r[o + $0] < r[o + $1] }!] }
            if idx == [0] { B = B.map { Hyp(node: $0.node, pb: add($0.pb, $0.pn) + r[o], pn: blank) }; continue }
            var N = [Int: Hyp]()
            for h in B { for i in idx {
                let v = r[o + i]
                if i == 0 { var q = N[h.node] ?? Hyp(node: h.node, pb: blank, pn: blank); q.pb = add(q.pb, add(h.pb, h.pn) + v); N[h.node] = q; continue }
                guard HandModel.symbols[i] != nil else { continue }
                let e: Float
                if h.node > 0, Int(nodes[h.node].c) == i {
                    var q = N[h.node] ?? Hyp(node: h.node, pb: blank, pn: blank); q.pn = add(q.pn, h.pn + v); N[h.node] = q
                    e = h.pb + v
                } else { e = add(h.pb, h.pn) + v }
                if e < -1e8 { continue }
                let k = child(h.node, UInt8(i)); var q = N[k] ?? Hyp(node: k, pb: blank, pn: blank)
                q.pn = add(q.pn, e); N[k] = q
            } }
            B = Array(N.values.sorted { add($0.pb, $0.pn) + nodes[$0.node].score > add($1.pb, $1.pn) + nodes[$1.node].score }.prefix(beam))
        }
        var texts = [String]()
        for h in B.sorted(by: { add($0.pb, $0.pn) + nodes[$0.node].score > add($1.pb, $1.pn) + nodes[$1.node].score }) where texts.count < 5 {
            let t = String(last(h.node, 4000).compactMap { HandModel.symbols[Int($0)] }).trimmingCharacters(in: .whitespaces)
            if !texts.contains(t) { texts.append(t) }
        }
        return texts
    }

    // MARK: Dictionnaire

    /// Mots français et du collège, du plus fréquent au plus rare : (sans accent, mot), rangés par longueur
    private lazy var book: (known: Set<String>, sizes: [Int: [(key: [UInt8], word: String, rank: Int)]]) = {
        guard let url = Bundle.main.url(forResource: "Mots", withExtension: "txt"), let s = try? String(contentsOf: url, encoding: .utf8) else { return ([], [:]) }
        var known = Set<String>(), sizes = [Int: [(key: [UInt8], word: String, rank: Int)]]()
        for (rank, w) in s.split(separator: "\n").enumerated() {
            let word = String(w), key = French.plain(word)
            known.insert(word); sizes[key.count, default: []].append((key, word, rank))
        }
        return (known, sizes)
    }()
    func isWord(_ w: String) -> Bool { book.known.contains(w) || book.known.contains(w.replacingOccurrences(of: "oe", with: "œ")) }
    func load() { _ = book; _ = chains }                  // une fois, avant de lire les lignes en parallèle

    static func plain(_ w: String) -> [UInt8] {
        var o = [UInt8]()
        for u in w.unicodeScalars {
            switch u {
            case "à", "â": o.append(97)
            case "ç": o.append(99)
            case "è", "é", "ê", "ë": o.append(101)
            case "î", "ï": o.append(105)
            case "ô": o.append(111)
            case "ù", "û": o.append(117)
            case "œ": o += [111, 101]
            default: o.append(UInt8(truncatingIfNeeded: u.value))
            }
        }
        return o
    }

    /// Les `count` mots du dictionnaire les plus proches (`limit` lettres d'écart au plus, accents ignorés)
    private func near(_ w: String, _ limit: Int, _ count: Int) -> [String] {
        let a = French.plain(w)
        var out = [[(Int, String)]](repeating: [], count: limit + 1), row = [Int](), here = [Bool](repeating: false, count: 256)
        for c in a { here[Int(c)] = true }
        for n in max(1, a.count - limit)...(a.count + limit) {
            for (key, word, rank) in book.sizes[n] ?? [] {
                var missing = 0
                for c in key where !here[Int(c)] { missing += 1 }
                if missing > limit { continue }
                row = Array(0...n)
                for i in a.indices {
                    var corner = row[0], low = i + 1; row[0] = i + 1
                    for j in 0..<n {
                        let v = min(row[j] + 1, row[j + 1] + 1, corner + (a[i] == key[j] ? 0 : 1))
                        corner = row[j + 1]; row[j + 1] = v; low = min(low, v)
                    }
                    if low > limit { break }
                }
                if row[n] <= limit { out[row[n]].append((rank, word)) }
            }
        }
        return Array(out.flatMap { $0.sorted { $0.0 < $1.0 }.map(\.1) }.prefix(count))   // à égalité, le plus fréquent d'abord
    }

    private static let codes = Dictionary(uniqueKeysWithValues: HandModel.symbols.enumerated().compactMap { i, c in c.map { ($0, i) } })

    /// Log P d'un mot après les deux précédents (nil : début de ligne)
    private func chain(_ a: String?, _ b: String?, _ w: String, _ t: Table) -> Float {
        func at(_ s: String) -> Float? { find(hash([Array(s.utf8)]), t) }
        guard let one = at("u" + w) else { return book.known.contains(w) ? -15 : -21 }
        guard let b, at("u" + b) != nil else { return one }
        let two = max(one - 0.9, at("b\(b) \(w)") ?? -99)
        guard let a, at("b\(a) \(b)") != nil else { return two }
        return max(two - 0.9, at("t\(a) \(b) \(w)") ?? -99)
    }
    /// Mots, nombres (« 0 ») et fins de phrase (« . ») d'un bout de ligne
    private static func tokens(_ s: ArraySlice<Character>) -> [String] {
        var o = [String](), i = s.startIndex
        while i < s.endIndex {
            var j = i + 1
            if s[i].isLetter {
                while j < s.endIndex, s[j].isLetter { j += 1 }
                o.append(String(s[i..<j]).lowercased())
            } else if s[i].isASCII, s[i].isNumber {
                while j < s.endIndex, s[j].isASCII, s[j].isNumber { j += 1 }
                o.append("0")
            } else if ".!?;:".contains(s[i]) { o.append(".") }
            i = j
        }
        return o
    }

    /// Chaque lecture proposée est corrigée, puis la meilleure est gardée : image de l'écriture (probabilité exacte du
    /// modèle, qui connaît cette écriture) + français (suites de lettres et de mots).
    /// Un mot est remplacé par un mot proche si l'image et les mots voisins le confirment ; un mot connu ne l'est que nettement.
    /// Trop loin de l'image (nom propre, faute de l'élève) : le mot reste. Rend aussi le rang des mots à vérifier.
    func choose(_ texts: [String], _ p: [[Float]], _ steps: Int, _ cache: inout [UInt64: Float]) -> (String, Set<Int>) {
        guard let first = texts.first else { return ("", []) }
        guard !book.known.isEmpty, let chains, steps > 1 else { return (first, []) }
        let lam: Float = 0.5
        var close = [String: [String]](), odds = [[String?]: Float]()
        func odd(_ a: String?, _ b: String?, _ w: String) -> Float {
            if let v = odds[[a, b, w]] { return v }
            let v = chain(a, b, w, chains); odds[[a, b, w]] = v; return v
        }
        func known(_ w: String) -> Bool { book.known.contains(w) || book.known.contains(w.replacingOccurrences(of: "oe", with: "œ")) }
        func fix(_ text: String) -> (line: [Character], changed: Set<Int>) {
            var line = Array(text), changed = Set<Int>()
            for _ in 0..<2 {
                var at = 0, again = false, lattice: Paths?
                while at < line.count {
                    guard line[at].isLetter else { at += 1; continue }
                    var end = at; while end < line.count, line[end].isLetter { end += 1 }
                    let part = line[at..<end], word = String(part).lowercased(), sure = known(word), upper = part.first!.isUppercase
                    defer { at = end }
                    if part.count > 1 && part.allSatisfy(\.isUppercase) || part.count < 2 && !sure { continue }
                    let limit = min(part.count <= 4 ? 1 : part.count <= 8 ? 2 : 3, sure ? 2 : 3), name = "\(word)"
                    if close[name] == nil { close[name] = near(word, limit, sure ? 40 : 24) }
                    guard let list = close[name], !list.isEmpty else { continue }
                    let before = French.tokens(line[..<at]).suffix(2).map(Optional.init), after = French.tokens(line[end...]).prefix(2)
                    let head = [String?](repeating: nil, count: 2 - before.count) + before
                    func french(_ w: String) -> Float {
                        let q = head + [w] + after.map(Optional.init)
                        return (2..<q.count).reduce(0) { $0 + odd(q[$1 - 2], q[$1 - 1], q[$1]!) }
                    }
                    if lattice == nil {
                        let ids = line.compactMap { French.codes[$0] }
                        guard ids.count == line.count else { return (line, changed) }
                        lattice = Paths(ids, p, steps)
                    }
                    let L = lattice!, base = lam * french(word)
                    var top: Float = sure ? 3 : -4, best: [Character]?
                    for w in list where w != word {
                        var s = lam * french(w) - base
                        if s + 3 < top { continue }
                        let letters = upper ? Array(w.prefix(1).uppercased() + w.dropFirst()) : Array(w), ids = letters.compactMap { French.codes[$0] }
                        guard ids.count == letters.count else { continue }
                        s += L.score(at, end, ids) - L.all
                        if s > top { top = s; best = letters }
                    }
                    if let best {
                        changed.insert(line[..<at].filter { $0 == " " }.count)
                        line.replaceSubrange(at..<end, with: best); end = at + best.count; lattice = nil; again = true
                    }
                }
                if !again { break }
            }
            return (line, changed)
        }
        var best: (score: Float, line: [Character], changed: Set<Int>)?, seen = Set<String>()
        for t in texts {
            let (line, changed) = fix(t)
            guard !line.isEmpty, seen.insert(String(line)).inserted else { continue }
            let ids = line.compactMap { French.codes[$0] }
            guard ids.count == line.count else { continue }
            let q = [nil, nil] + French.tokens(line[...]).map(Optional.init)
            var s = Paths.whole(ids, p, steps) + 0.5 * Float(line.count) + 1.5 * lam * Float(q.count - 2)
            s += lam * (2..<max(2, q.count)).reduce(Float(0)) { $0 + odd(q[$1 - 2], q[$1 - 1], q[$1]!) }
            for j in ids.indices { s += 0.15 * char(([Int(space)] + ids[..<j]).suffix(5).map(UInt8.init), UInt8(ids[j]), &cache) }
            if s > best?.score ?? -.infinity { best = (s, line, changed) }
        }
        guard let best else { return (first, []) }
        // À vérifier : mots corrigés ou absents du dictionnaire
        var doubt = best.changed, rank = 0
        for w in best.line.split(separator: " ", omittingEmptySubsequences: false) {
            for part in w.split(whereSeparator: { !$0.isLetter }) where part.count > 2 && !part.allSatisfy(\.isUppercase) && !known(String(part).lowercased()) { doubt.insert(rank) }
            rank += 1
        }
        return (String(best.line), doubt)
    }

    /// Mots de la ligne qui peuvent être un autre mot proche, d'après l'image : la relecture de la page tranchera
    func choices(_ line: Int, _ text: String, _ p: [[Float]], _ steps: Int) -> [Relecture.Choice] {
        let c = Array(text), ids = c.compactMap { French.codes[$0] }
        guard let chains, !book.known.isEmpty, steps > 1, !c.isEmpty, ids.count == c.count else { return [] }
        var out = [Relecture.Choice](), paths: Paths?, at = 0
        while at < c.count {
            guard c[at].isLetter else { at += 1; continue }
            var end = at; while end < c.count, c[end].isLetter { end += 1 }
            defer { at = end }
            let part = c[at..<end], word = String(part).lowercased(), sure = isWord(word)
            if part.count < 2 || part.allSatisfy(\.isUppercase) { continue }
            let limit = min(part.count <= 4 ? 1 : part.count <= 8 ? 2 : 3, sure ? 2 : 3)
            let head = French.tokens(c[..<at]).suffix(2).map(Optional.init), after = French.tokens(c[end...]).prefix(2).map(Optional.init)
            func french(_ w: String) -> Float {
                let q = [String?](repeating: nil, count: 2 - head.count) + head + [w] + after
                return (2..<q.count).reduce(0) { $0 + (book.known.contains(q[$1]!) ? chain(q[$1 - 2], q[$1 - 1], q[$1]!, chains) : -17) }
            }
            let list = near(word, limit, sure ? 40 : 60).filter { $0 != word }
            if list.isEmpty { continue }
            let L = paths ?? Paths(ids, p, steps), base = french(word); paths = L
            var found = [(word: String, image: Float, french: Float)]()
            for w in list {
                let letters = part.first!.isUppercase ? Array(w.prefix(1).uppercased() + w.dropFirst()) : Array(w), to = letters.compactMap { French.codes[$0] }
                guard to.count == letters.count else { continue }
                let f = french(w) - base
                if 0.4 * f + 4 <= -9 { continue }
                let g = L.score(at, end, to) - L.all
                if g > (sure ? -9 : -12), g + 0.4 * f > -9 { found.append((String(letters), g, f)) }
            }
            if found.isEmpty { continue }
            let best = found.sorted { $0.image + 0.4 * $0.french > $1.image + 0.4 * $1.french }.prefix(6)
            out.append(Relecture.Choice(line: line, from: at, to: end, known: sure, words: [String(part)] + best.map(\.word), image: [0] + best.map(\.image), french: [0] + best.map(\.french)))
        }
        return out
    }
}
