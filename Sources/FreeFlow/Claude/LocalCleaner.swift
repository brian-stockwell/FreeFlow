import Foundation

/// Free, offline, rule-based cleanup: what gets pasted when a cleaned dictation can't wait for Claude (no key, no
/// network, error, or too slow). A small core of rules that cannot change what the speaker meant; everything clever
/// (numbers, lists, restatements, questions, most spoken punctuation) is Claude's job. Apple's recognizer already
/// punctuates. Dictionary replacements are applied before this runs (`TextProcessor.applyDictionary`).
enum LocalCleaner {

    static func clean(_ input: String) -> String {
        var t = tokenize(input.replacingOccurrences(of: "—", with: ", "))
        t = applySpokenCommands(t)
        t = applyCancelCues(t)
        t = removeFillers(t)
        t = applyValueCorrections(t)
        t = removeStutters(t)
        return render(finish(t))
    }

    /// The cue ("scratch that" / "never mind") when the dictation ends with one and nothing the user said survives
    /// cleanup: a deliberate whole-dictation cancel, so nothing should be pasted. Nil otherwise.
    static func wholeCancelCue(_ text: String) -> String? {
        let t = tokenize(text)
        guard let i = t.indices.last(where: { cancelCueLength(t, at: $0) != nil }),
              i + cancelCueLength(t, at: i)! == t.count, clean(text).isEmpty else { return nil }
        return t[i].key == "scratch" ? "scratch that" : "never mind"
    }

    // MARK: - Tokens

    struct Token {
        /// The word, with any leading quote or bracket.
        var word: String
        /// Trailing `, . ! ? : ;`
        var punct = ""
        /// > 0 marks a line break token: 1 = new line, 2 = new paragraph.
        var lineBreaks = 0

        var key: String {
            word.lowercased().replacingOccurrences(of: "’", with: "'")
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘([{)]}"))
        }
        var isBreak: Bool { lineBreaks > 0 }
        /// Ends a sentence (or a line).
        var isEnd: Bool { isBreak || punct.contains(where: { ".!?".contains($0) }) }
    }

    private static let trailingPunct = Set(",.!?:;")

    static func tokenize(_ s: String) -> [Token] {
        var out: [Token] = []
        guard let re = try? NSRegularExpression(pattern: "\\n+|[^\\s]+") else { return out }
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let r = Range(m.range, in: s) else { continue }
            let chunk = String(s[r])
            if chunk.hasPrefix("\n") {
                out.append(Token(word: "", lineBreaks: min(chunk.count, 2)))
                continue
            }
            var word = chunk, punct = ""
            while let last = word.last, trailingPunct.contains(last) { punct = String(last) + punct; word.removeLast() }
            if word.isEmpty {
                if let i = out.indices.last, !out[i].isBreak { out[i].punct = mergePunct(out[i].punct, punct) }
                continue
            }
            out.append(Token(word: word, punct: punct))
        }
        return out
    }

    private static func mergePunct(_ a: String, _ b: String) -> String {
        if a.isEmpty { return b }
        if b.isEmpty || b == "," { return a }
        return a.replacingOccurrences(of: ",", with: "") + b
    }

    private static func keys(_ t: [Token], _ i: Int, _ n: Int) -> [String]? {
        guard i >= 0, i + n <= t.count else { return nil }
        return t[i..<i + n].map(\.key)
    }

    // MARK: - Spoken commands: "new paragraph", "new line", "question mark", "exclamation point"

    private static let commands: [([String], mark: String, lineBreaks: Int)] = [
        (["new", "paragraph"], "", 2), (["new", "line"], "", 1),
        (["question", "mark"], "?", 0), (["exclamation", "point"], "!", 0), (["exclamation", "mark"], "!", 0),
    ]
    /// "our new line", "a question mark": the words are being talked about.
    private static let determiners: Set<String> = [
        "a", "an", "the", "this", "that", "our", "my", "your", "their", "his", "her", "its",
    ]

    /// A command only right before a sentence the recognizer started with a capital letter ("…for coming exclamation
    /// point See you…") or, for "?" and "!", at the very end ("…home question mark"); never after a determiner. A line
    /// break at the end would be trimmed anyway, so "…then new line" stays as words.
    private static func isCommand(_ t: [Token], at i: Int, length n: Int, isBreak: Bool) -> Bool {
        guard i > 0, !t[i - 1].isBreak, !t[i - 1].isEnd,
              !t[max(0, i - 2)..<i].contains(where: { determiners.contains($0.key) }),
              !t[i..<i + n - 1].contains(where: { !$0.punct.isEmpty }) else { return false }
        let j = i + n
        if j == t.count || t[j].isBreak { return !isBreak }
        guard t[i + n - 1].punct.isEmpty, let first = t[j].word.first(where: \.isLetter), first.isUppercase else { return false }
        return !(t[j].key == "i" || t[j].key.hasPrefix("i'"))
    }

    static func applySpokenCommands(_ input: [Token]) -> [Token] {
        var t = input
        var i = 0
        scan: while i < t.count {
            for (phrase, mark, lines) in commands where keys(t, i, phrase.count) == phrase && isCommand(t, at: i, length: phrase.count, isBreak: lines > 0) {
                if lines > 0 {
                    t.replaceSubrange(i..<i + phrase.count, with: [Token(word: "", lineBreaks: lines)])
                } else {
                    t[i - 1].punct = mark
                    t.removeSubrange(i..<i + phrase.count)
                }
                continue scan
            }
            i += 1
        }
        return t
    }

    // MARK: - Cancel: "…, scratch that" / "Wait, never mind." drops the sentence before it

    /// Pause words that go with a following cue ("Wait, never mind", "oh scratch that").
    private static let pauseWords: Set<String> = fillerWords.union(["wait", "oh", "no", "sorry"])

    /// Token length of a cancel cue at `i`, or nil. The cue must stand as its own clause: opened by the start, sentence
    /// punctuation, a comma or a pause word, closed by the end, punctuation or a line break, and not quoted. So "I told
    /// him never mind", "a song called Never Mind" and "don't scratch that surface" stay.
    private static func cancelCueLength(_ t: [Token], at i: Int) -> Int? {
        let n: Int
        if (keys(t, i, 2) == ["scratch", "that"] || keys(t, i, 2) == ["never", "mind"]) && t[i].punct.isEmpty {
            n = 2
        } else if t[i].key == "nevermind" {
            n = 1
        } else {
            return nil
        }
        let last = t[i + n - 1]
        if let f = t[i].word.first, "\"'“‘(".contains(f) { return nil }
        if let l = last.word.last, "\"'”’)".contains(l) { return nil }
        let opened = i == 0 || t[i - 1].isEnd || t[i - 1].punct.contains(",") || pauseWords.contains(t[i - 1].key)
        let closed = i + n == t.count || !last.punct.isEmpty || t[i + n].isBreak
        return opened && closed ? n : nil
    }

    static func applyCancelCues(_ input: [Token]) -> [Token] {
        var t = input
        var i = 0
        while i < t.count {
            guard let n = cancelCueLength(t, at: i) else { i += 1; continue }
            var cueStart = i
            while cueStart > 0, !t[cueStart - 1].isBreak, pauseWords.contains(t[cueStart - 1].key) { cueStart -= 1 }
            if cueStart == 0 {
                // Nothing before it to cancel. Only a bare "scratch that" cancels itself; "Never mind." is a reply.
                if t.count == 2, t[0].key == "scratch" { return [] }
                i += n; continue
            }
            // Back to the start of the sentence before the cue (the token right before the cue may end it).
            var start = 0
            if cueStart >= 2, let k = (0...(cueStart - 2)).last(where: { t[$0].isEnd }) { start = k + 1 }
            t.removeSubrange(start..<i + n)
            i = start
        }
        return t
    }

    // MARK: - Fillers: um, uh, er, erm, ah, hmm, mm

    private static let fillerWords: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "er", "erm", "ah", "hmm", "hm", "mm"]

    static func removeFillers(_ input: [Token]) -> [Token] {
        var t = input
        var i = 0
        while i < t.count {
            guard !t[i].isBreak, fillerWords.contains(t[i].key) else { i += 1; continue }
            let punct = t.remove(at: i).punct
            guard i > 0, !t[i - 1].isBreak else { continue }
            let terminal = punct.filter { ".!?".contains($0) }
            if !terminal.isEmpty, !t[i - 1].isEnd {
                t[i - 1].punct = terminal
            } else if punct.contains(","), t[i - 1].punct == "," {
                // ", um," set off on both sides: its commas go with it.
                t[i - 1].punct = ""
            }
        }
        return t
    }

    // MARK: - Value swap: "at two actually three." keeps the correction

    private static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty",
        "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand",
    ]
    private static let weekdays: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    private static let swapCues: [[String]] = [["no", "wait"], ["actually"], ["no"]]

    private enum ValueKind { case number, weekday }

    private static func kind(_ tok: Token) -> ValueKind? {
        let k = tok.key
        if numberWords.contains(k) || (!k.isEmpty && k.allSatisfy(\.isNumber)) { return .number }
        return weekdays.contains(k) ? .weekday : nil
    }

    /// One token X, a cue, one token Y of the same kind that ends the dictation or its sentence. X's sentence must not
    /// be a question ("Is it two? No, three."), the cue must not be a sentence of its own, X must not be the tail of a
    /// longer number ("twenty two actually three"), and "no one" is not a correction.
    static func applyValueCorrections(_ input: [Token]) -> [Token] {
        var t = input
        var c = 1
        scan: while c < t.count {
            for cue in swapCues {
                let y = c + cue.count
                guard keys(t, c, cue.count) == cue, y < t.count, !t[c - 1].isBreak, !t[y].isBreak,
                      let kx = kind(t[c - 1]), kx == kind(t[y]), !(cue == ["no"] && t[y].key == "one"),
                      c < 2 || t[c - 2].isEnd || kind(t[c - 2]) != .number,
                      !t[c..<y].contains(where: \.isEnd),
                      y + 1 == t.count || t[y].isEnd || t[y + 1].isBreak else { continue }
                if let end = t[(c - 1)...].firstIndex(where: \.isEnd), t[end].punct.contains("?") { continue }
                t.removeSubrange((c - 1)..<y)
                // Start over: an earlier correction may now end its sentence ("nine no ten no eleven").
                c = 1
                continue scan
            }
            c += 1
        }
        return t
    }

    // MARK: - Stutters: "I I think", "the the report"

    /// Words that are never correctly said twice in a row. "is is", "her her", "you you", "on on", "in in" can be.
    private static let stutterWords: Set<String> = ["i", "the", "a", "an", "and", "to", "of", "are", "we", "my"]

    static func removeStutters(_ input: [Token]) -> [Token] {
        var t = input
        var i = 0
        while i + 1 < t.count {
            if !t[i].isBreak, stutterWords.contains(t[i].key), t[i + 1].key == t[i].key, t[i].punct.isEmpty || t[i].punct == "," {
                t.remove(at: i)
            } else {
                i += 1
            }
        }
        return t
    }

    // MARK: - Casing, final period, output

    private static func capitalizeFirstLetter(_ w: String) -> String {
        guard let idx = w.firstIndex(where: { $0.isLetter }) else { return w }
        return w.replacingCharacters(in: idx...idx, with: w[idx].uppercased())
    }

    static func finish(_ input: [Token]) -> [Token] {
        var t = Array(input.drop(while: \.isBreak))
        while t.last?.isBreak == true { t.removeLast() }
        guard !t.isEmpty else { return [] }
        var sentenceStart = true
        for i in t.indices where !t[i].isBreak {
            if sentenceStart || ["i", "i'm", "i'll", "i've", "i'd"].contains(t[i].key) { t[i].word = capitalizeFirstLetter(t[i].word) }
            sentenceStart = t[i].isEnd || (i + 1 < t.count && t[i + 1].isBreak)
        }
        let last = t.count - 1
        if t[last].punct.isEmpty || t[last].punct.hasSuffix(",") { t[last].punct = "." }
        return t
    }

    static func render(_ t: [Token]) -> String {
        var s = ""
        var afterBreak = true
        for tok in t {
            if tok.isBreak {
                s += String(repeating: "\n", count: tok.lineBreaks)
                afterBreak = true
            } else {
                if !afterBreak { s += " " }
                s += tok.word + tok.punct
                afterBreak = false
            }
        }
        return s
    }
}
