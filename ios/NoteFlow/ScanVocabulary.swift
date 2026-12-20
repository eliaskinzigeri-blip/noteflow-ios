import Foundation

// Vocabulaire des parcours NoteFlow. Ne dépend ni du compte, ni des images de test.
enum ScanVocabulary {
    static let frequencies: [String:Int] = {
        guard let url = Bundle.main.url(forResource: "LexiqueScan", withExtension: "txt"),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var counts = [String:Int]()
        for line in source.split(separator:"\n") {
            let pair = line.split(separator:" ")
            if pair.count == 2 { counts[String(pair[0])] = Int(pair[1]) }
        }
        return counts
    }()

    /// Vocabulaire du collège (VocabulaireCollege.txt, par matière) : donné à la lecture d'Apple (customWords) pour
    /// qu'elle reconnaisse les mots du cours (« ampèremètre », « dérivation », « urbanisation »…).
    static let course: [String] = load(Bundle.main.url(forResource: "VocabulaireCollege", withExtension: "txt"))

    static func load(_ url: URL?) -> [String] {
        guard let url, let source = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var seen = Set<String>(), out = [String]()
        for line in source.split(separator: "\n") {
            let entry = line.trimmingCharacters(in: .whitespaces)
            guard !entry.isEmpty, !entry.hasPrefix("#"), entry.count <= 48, seen.insert(entry.lowercased()).inserted else { continue }
            out.append(entry)
        }
        return Array(out.prefix(3000))
    }

    /// Pour la lecture d'Apple : les mots seuls du cours (pas les expressions), 1 200 au plus, pris dans toutes les
    /// matières (une longue liste ralentit beaucoup la lecture)
    static let customWords: [String] = {
        let single = course.filter { !$0.contains(" ") && $0.count >= 5 }
        guard single.count > 1200 else { return single }
        let step = Double(single.count) / 1200
        return (0..<1200).map { single[Int(Double($0) * step)] }
    }()

    /// Mots du cours connus, en minuscules (pour classer les lectures possibles d'une ligne)
    static let courseWords: Set<String> = Set(course.flatMap { $0.lowercased().split { !$0.isLetter }.map(String.init) }.filter { $0.count >= 4 })

    /// Note d'une lecture : lettres des mots connus (lexique ou cours), les mots du cours comptant double.
    static func score(_ text: String) -> Int {
        text.lowercased().split { !$0.isLetter }.reduce(0) { sum, w in
            let word = String(w)
            return sum + (courseWords.contains(word) ? 2 * word.count : frequencies[word] != nil ? word.count : 0)
        }
    }

    static func near(_ a: String, _ b: String, limit: Int) -> Bool {
        guard abs(a.count-b.count) <= limit else { return false }
        let target = Array(b)
        var row = Array(0...target.count)
        for (i,c) in a.enumerated() {
            var next = [i+1]
            for (j,d) in target.enumerated() {
                next.append(min(next[j]+1, row[j+1]+1, row[j]+(c == d ? 0 : 1)))
            }
            if next.min()! > limit { return false }
            row = next
        }
        return row.last! <= limit
    }

    static func options(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter }.map(String.init).filter { frequencies[$0] != nil }
    }

    // Si deux mots diffèrent de deux caractères au plus, au moins un des
    // trois morceaux du premier est intact dans le second.
    static let index: [String: [String]] = {
        var result = [String:[String]]()
        for word in frequencies.keys where word.count >= 4 {
            let chars = Array(word)
            for size in 2...3 {
                for i in 0...(chars.count-size) {
                    result[String(chars[i..<(i+size)]),default:[]].append(word)
                }
            }
        }
        return result
    }()

    static func choices(_ key: String, distance: Int) -> [String] {
        let chars = Array(key)
        let size = min(3, chars.count / (distance+1))
        var pool = Set<String>()
        for i in 0...distance {
            let start = i*size
            pool.formUnion(index[String(chars[start..<(start+size)])] ?? [])
        }
        return pool.filter { near(key,$0,limit:distance) }
    }

    static func suggest(_ word: String, from nearby: [String], seen: Set<String>, infer: Bool) -> (String,String?) {
        guard !frequencies.isEmpty, word.count >= 4, word.count <= 32,
              !word.contains(where: { $0.isNumber }), word != word.uppercased(),
              let range = word.ranges(of: #/[A-Za-zÀ-ÖØ-öø-ÿœŒ]{4,}/#).max(by: { word[$0].count < word[$1].count })
        else { return (word,nil) }
        let part = String(word[range])
        let key = part.lowercased()
        guard frequencies[key] == nil, part != part.uppercased(), !part.dropFirst().contains(where: { $0.isUppercase }),
              !(key.hasSuffix("s") && frequencies[String(key.dropLast())] != nil) else { return (word,nil) }
        func replace(_ value: String) -> String {
            word.replacingCharacters(in: range, with: part.first?.isUppercase == true ? value.capitalized : value)
        }
        let matches = Set(nearby.filter { near(key,$0,limit:key.count >= 6 ? 2 : 1) })
        if matches.count == 1, let match = matches.first, !match.hasSuffix("s") || key.hasSuffix("s") || match.count <= key.count {
            return (replace(match),nil)
        }
        guard infer, key.count >= 5 else { return (word,nil) }
        var candidates = choices(key,distance:1)
        if candidates.isEmpty && key.count >= 8 { candidates = choices(key,distance:2) }
        let repeated = candidates.filter { seen.contains($0) }
        if repeated.count == 1 { candidates = repeated }
        guard candidates.count == 1, let candidate = candidates.first else { return (word,nil) }
        let replacement = replace(candidate)
        let accent = key.folding(options:.diacriticInsensitive,locale:nil) == candidate.folding(options:.diacriticInsensitive,locale:nil)
        // Les mots courts, les terminaisons ambiguës et les changements
        // d’initiale restent des propositions, jamais des corrections forcées.
        if range.lowerBound != word.startIndex && candidate.first != key.first && !accent { return (word,nil) }
        if accent || (candidate.first == key.first && repeated.count == 1) ||
            (key.count >= 7 && candidate.count >= key.count && (candidate.first == key.first || candidate.last == key.last)) {

            return (replacement,nil)
        }
        return (word,replacement)
    }
}
