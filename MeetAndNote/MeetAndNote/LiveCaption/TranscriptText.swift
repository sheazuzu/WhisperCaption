import Foundation

/// Script-aware text helpers shared by the transcription engines and the
/// bubble splitter. Chinese / Japanese text has no inter-word spaces, so
/// naive `a + " " + b` concatenation and ASCII-only punctuation checks
/// produce "你好 世界" and miss "。" sentence ends.
nonisolated enum TranscriptText {

    /// Sentence-final punctuation (ASCII + CJK full-width).
    static let sentenceTerminators: Set<Character> = [
        ".", "?", "!", "…",
        "。", "？", "！", "｡",
    ]

    /// Clause-level punctuation: acceptable fallback cut points when no
    /// sentence terminator is in range.
    static let clauseSeparators: Set<Character> = [
        ",", ";", ":",
        "，", "、", "；", "：",
    ]

    /// Closing quotes / brackets that may trail a sentence terminator
    /// (`他说："好。”`, `He said "hi."`) and should be looked through.
    static let closingMarks: Set<Character> = [
        "\"", "'", ")", "]", "}",
        "”", "’", "）", "】", "」", "』", "》", "〉",
    ]

    /// English abbreviations that carry a trailing '.' without ending a
    /// sentence ("Mr. Smith", "e.g. this"). Matched case-insensitively
    /// against the word immediately before the dot. A false NEGATIVE
    /// merely delays a cut to the next boundary; a false POSITIVE breaks
    /// a name across bubbles — so the list can afford to be generous.
    /// Ambiguous sentence-final words ("no", "so", "us") are excluded.
    static let abbreviationDots: Set<String> = [
        // Titles / names
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "rev", "hon",
        // Ranks
        "gen", "capt", "lt", "sgt", "col", "maj",
        // Latin / scholarly
        "etc", "eg", "ie", "al", "cf", "vs", "approx", "est", "min", "max",
        // Organisations
        "inc", "ltd", "co", "corp", "dept", "univ", "assn",
        // Bibliographic
        "vol", "pg", "pp", "fig", "ch",
        // Months (days are too often sentence-final in speech: "See you
        // Monday." is common; "on Monday. Then…" is rarer, but months
        // like "Jan. 15" are the classic false positive, so they stay)
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sept", "sep",
        "oct", "nov", "dec",
        // Months only — weekdays deliberately NOT listed: "I'll do it
        // Monday. Friday works too." would miss a real boundary.
    ]

    /// True when the ASCII '.' at index `i` in `chars` belongs to an
    /// abbreviation or dotted initialism ("Mr.", "U.S.", "J. Smith")
    /// rather than ending a sentence. Only '.' needs this — '?', '!' and
    /// the CJK terminators are unambiguous.
    static func isAbbreviationDot(_ chars: [Character], at i: Int) -> Bool {
        guard i > 0 else { return false }
        guard chars[i - 1].isLetter else { return false }
        // Walk back to the start of the word ending at the dot.
        var start = i - 1
        while start > 0, chars[start - 1].isLetter {
            start -= 1
        }
        // Continuation of a dotted initialism — the dot after "S" in
        // "U.S." — regardless of what the word itself is.
        if start > 0, chars[start - 1] == "." { return true }
        let word = String(chars[start..<i]).lowercased()
        // A single letter is an initial ("J. Smith"). "I" is the pronoun,
        // so its dot stays a sentence end.
        if word.count == 1, word != "i" { return true }
        return abbreviationDots.contains(word)
    }

    /// Han ideographs, kana and the CJK symbol / full-width blocks.
    /// Hangul is deliberately excluded — Korean uses spaces between words.
    static func isCJK(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x303F,   // CJK symbols & punctuation
             0x3040...0x309F,   // Hiragana
             0x30A0...0x30FF,   // Katakana
             0x3400...0x4DBF,   // CJK ext A
             0x4E00...0x9FFF,   // CJK unified
             0xF900...0xFAFF,   // CJK compatibility
             0xFF00...0xFFEF,   // Half/full-width forms
             0x20000...0x2FA1F: // CJK ext B+ / compat supplement
            return true
        default:
            return false
        }
    }

    /// Full-width punctuation never wants a separating space on either side.
    static func isCJKPunctuation(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x303F, 0xFF00...0xFF0F, 0xFF1A...0xFF20,
             0xFF3B...0xFF40, 0xFF5B...0xFF65:
            return true
        default:
            return false
        }
    }

    /// Joins two transcript fragments with a space only where the script
    /// calls for one: "hello" + "world" → "hello world",
    /// "你好" + "世界" → "你好世界", "你好。" + "OK" → "你好。OK".
    static func join(_ lhs: String, _ rhs: String) -> String {
        let a = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + (needsSpace(between: a.last!, and: b.first!) ? " " : "") + b
    }

    static func join<S: Sequence>(_ parts: S) -> String where S.Element == String {
        parts.reduce("") { join($0, $1) }
    }

    static func needsSpace(between last: Character, and first: Character) -> Bool {
        if isCJKPunctuation(last) || isCJKPunctuation(first) { return false }
        if isCJK(last) && isCJK(first) { return false }
        return true
    }

    /// True when `text` ends in a sentence terminator, looking through any
    /// trailing closing quotes / brackets. An ASCII '.' that belongs to an
    /// abbreviation ("…with Mr. Smith") does not count.
    static func endsWithSentenceTerminator(_ text: String) -> Bool {
        var trimmed = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while let last = trimmed.last, closingMarks.contains(last) {
            trimmed = trimmed.dropLast()
        }
        guard let last = trimmed.last else { return false }
        guard sentenceTerminators.contains(last) else { return false }
        if last == "." {
            let chars = Array(trimmed)
            if isAbbreviationDot(chars, at: chars.count - 1) { return false }
        }
        return true
    }

    /// True when the text has at least one letter or digit (any script).
    static func hasContent(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }
}
