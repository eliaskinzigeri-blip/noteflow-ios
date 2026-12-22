import Foundation
import CoreGraphics
import CoreML
import ImageIO

/// Lecture de l'écriture d'Elias par son propre modèle, sur l'iPhone et hors ligne.
/// `Lignes` suit chaque ligne d'écriture, `Ecriture` lit la ligne redressée, `Francais.bin` départage les mots.
/// Le prétraitement est le même, au pixel près, que celui de l'entraînement : ne pas le changer sans réentraîner.
enum HandModel {
    struct Line {
        let text: String
        let confidence: Double                // 0…1, sûreté moyenne par lettre
        let base: [CGPoint]                   // ligne de base, en pixels, origine en haut à gauche
        let id: String                        // retrouve l'image de la ligne (`image(_:)`) pour apprendre d'une correction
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
    static let french = French()
    static var available: Bool { liner != nil && reader != nil && french != nil }

    /// Lignes lues en même temps sur plusieurs cœurs, rendues dans l'ordre de la page
    private static func parallel<T>(_ items: [[CGPoint]], _ work: ([CGPoint]) -> T?) -> [T] {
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
        let f = Double(min(px.w, px.h)) / 1512
        return parallel(found) { base in
            let raw = strip(px, base, up: 42 * f, down: 22 * f), s = gray(raw)
            guard let (p, steps) = probabilities(s) else { return nil }
            let sure = confidence(p, steps)
            let text = french!.decode(p, steps)
            guard !text.isEmpty else { return nil }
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
            return Line(text: text, confidence: sure, base: base, id: id, words: words, box: box)
        }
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

    static let symbols: [Character?] = [nil] + Array("!\"%'(),-./0123456789:;=?ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz{}¤°²ÀÉàâçèéêëîôùûœ€") + [nil] + Array(" +×«»…[]ÈÊÂÎÇ<>→√")
    private static let width = 2304

    static func probabilities(_ s: Ink) -> ([Float], Int)? {
        guard let x = try? MLMultiArray(shape: [1, 1, 128, NSNumber(value: width)], dataType: .float32) else { return nil }
        let q = x.dataPointer.assumingMemoryBound(to: Float.self), W = min(s.w, width)
        for j in 0..<128 { for i in 0..<width {
            if i >= W { q[j * width + i] = 0; continue }
            guard s.w > width else { q[j * width + i] = s.d[j * s.w + i]; continue }
            let u = Double(i) * Double(s.w - 1) / Double(width - 1), a = Int(u), t = Float(u - Double(a))   // ligne très longue : resserrée
            q[j * width + i] = s.d[j * s.w + a] * (1 - t) + s.d[j * s.w + min(a + 1, s.w - 1)] * t
        } }
        guard let p = predict(reader, x, "logp", width / 8 * symbols.count) else { return nil }
        return (p, max(1, W / 8))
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

/// Français : fréquence des suites de lettres, des mots et des paires de mots
final class French {
    private let keys: [UInt32], vals: [UInt8]
    private let bytes = HandModel.symbols.map { $0.map { Array(String($0).utf8) } ?? [] }
    private let low = HandModel.symbols.map { $0.map { String($0).lowercased() } ?? "" }
    private let letter = HandModel.symbols.map { $0?.isLetter ?? false }
    private let space = UInt8(99), blank: Float = -1e9
    private let ends = Set(HandModel.symbols.indices.filter { HandModel.symbols[$0].map { " ,.;:!?)'»-".contains($0) } ?? false }.map(UInt8.init))

    init?(url: URL? = Bundle.main.url(forResource: "Francais", withExtension: "bin")) {
        guard let url, let d = try? Data(contentsOf: url), d.count > 4 else { return nil }
        let n = Int(d[0]) | Int(d[1]) << 8 | Int(d[2]) << 16 | Int(d[3]) << 24
        guard d.count == 4 + n * 5 else { return nil }
        keys = [UInt32](unsafeUninitializedCapacity: n) { b, c in
            _ = d.copyBytes(to: UnsafeMutableRawBufferPointer(b), from: 4..<(4 + 4 * n)); c = n
        }
        vals = [UInt8](d[(4 + 4 * n)...])
    }

    private func find(_ h: UInt32) -> Float? {
        var a = 0, b = keys.count - 1
        while a <= b {
            let m = (a + b) / 2
            if keys[m] == h { return -Float(vals[m]) / 16 }
            if keys[m] < h { a = m + 1 } else { b = m - 1 }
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

    /// Recherche en faisceau : lettres vues par le modèle + vraisemblance en français
    func decode(_ p: [Float], _ steps: Int, a: Float = 0.3, b: Float = 0.5, g: Float = 0.5, beam: Int = 10, cut: Float = -7) -> String {
        struct Node { let up: Int; let c: UInt8; let score: Float; let n: Int }
        struct Hyp { let node: Int; var pb: Float; var pn: Float }
        var nodes = [Node(up: -1, c: 0, score: 0, n: 0)], kids = [Int: Int](), cache = [UInt64: Float]()
        func add(_ x: Float, _ y: Float) -> Float {
            let m = max(x, y), d = min(x, y) - m
            return d < -30 ? m : m + log1p(exp(d))
        }
        func last(_ n: Int, _ k: Int) -> [UInt8] {
            var o = [UInt8](), i = n
            while o.count < k, i > 0 { o.append(nodes[i].c); i = nodes[i].up }
            return o.reversed()
        }
        func char(_ ctx: [UInt8], _ c: UInt8) -> Float {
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
        func child(_ n: Int, _ c: UInt8) -> Int {
            if let k = kids[n << 7 | Int(c)] { return k }
            let five = last(n, 5)
            var s = nodes[n].score + a * char(nodes[n].n < 5 ? [space] + five : five, c) + b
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
        guard let best = B.max(by: { add($0.pb, $0.pn) + nodes[$0.node].score < add($1.pb, $1.pn) + nodes[$1.node].score }) else { return "" }
        return String(last(best.node, 4000).compactMap { HandModel.symbols[Int($0)] }).trimmingCharacters(in: .whitespaces)
    }
}
