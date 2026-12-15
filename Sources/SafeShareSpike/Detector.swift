import Foundation

/// A piece of sensitive text found inside one OCR'd line.
struct Finding {
    let kind: String
    let range: Range<String.Index>
}

/// Rule-based detector for secrets / PII in a single line of text.
/// Rules are ordered by priority; a lower-priority match that overlaps a
/// higher-priority one is dropped.
enum Detector {
    struct Rule {
        let kind: String
        let regex: NSRegularExpression
        let group: Int
        let validate: ((String) -> Bool)?

        init(_ kind: String, _ pattern: String, group: Int = 0,
             options: NSRegularExpression.Options = [],
             validate: ((String) -> Bool)? = nil) {
            self.kind = kind
            self.regex = try! NSRegularExpression(pattern: pattern, options: options)
            self.group = group
            self.validate = validate
        }
    }

    /// When true, use rules that tolerate common OCR misreads
    /// (0↔O, 1↔I/l/|, 5↔S, 8↔B, 2↔Z, "_" read as space or dropped, split tokens).
    static var tolerant = true

    static var rules: [Rule] { tolerant ? tolerantRules + sharedRules : strictRules + sharedRules }

    /// Characters OCR commonly confuses with digits.
    static let digitLike = #"[0-9OoIl|SBZ]"#
    /// An alphanumeric token character, allowing an occasional OCR-inserted space.
    static let tokenChar = #"(?:[A-Za-z0-9|] ?)"#
    /// Same, but also allowing "-" / "_" inside the key body (OpenAI/Anthropic style).
    static let keyChar = #"(?:[A-Za-z0-9_\-–—|] ?)"#
    /// Body after a strong prefix: up to four chunks of any non-space characters, because
    /// OCR splits long tokens with spaces anywhere ("ghp_f aaHz…", "AKIAJ F6WR… IYB").
    /// Each rule's validator then checks the body looks random, not like words.
    static let prefixedBody = #"\S+(?: \S+){0,3}"#
    /// One character of a card-number group: digits plus what OCR turns them into.
    static let cardGroup = #"[0-9A-Za-z$*?\-]"#

    static let tolerantRules: [Rule] = [
        Rule("Private key", #"-{3,}\s?BEGIN [A-Z ]*PRIVATE KEY\s?-{3,}"#),
        Rule("Anthropic key", #"sk[-–—_ ]?ant[-–—_ ]?\#(keyChar){16,}"#),
        Rule("OpenAI key", #"\bsk[-–—_ ](?:proj[-–—_ ]?)?\#(keyChar){20,}"#),
        // A strong prefix (ghp_ …) is enough evidence: allow any characters in the body.
        Rule("GitHub token", #"\b(?:gh[pousr][_ \-]?|github[_ ]?pat[_ ]?)\#(prefixedBody)"#,
             validate: { s in
                 // GitHub tokens are random base62: a body of plain words has no digits/capitals.
                 bodyNonSpace(s, prefixLength: 3) >= 28
                     && s.dropFirst(3).contains(where: \.isNumber)
                     && s.dropFirst(3).contains(where: \.isUppercase)
             }),
        // Prefix lookalikes seen in real misreads: AKJA, KIKIA (extra letters before "KIA").
        // The body may contain stray OCR symbols (•, >, $, ]); require it to be mostly A–Z/0–9.
        Rule("AWS key", #"(?:A?K|AS)[I1lJ|!][A4] ?\#(prefixedBody)"#,
             validate: { s in
                 // Exact AKIA/ASIA prefix, or a lookalike prefix plus at least one digit in the
                 // body (so all-caps prose like "KIA MOTORS CORPORATION…" is left alone).
                 let upperOrDigit = s.filter { $0.isUppercase || $0.isNumber }.count
                 let exactPrefix = s.hasPrefix("AKIA") || s.hasPrefix("ASIA")
                 return upperOrDigit >= 18 && (exactPrefix || s.dropFirst(3).contains(where: \.isNumber))
             }),
        Rule("Slack token", #"\bxox[abposr][-–— ]\#(tokenChar){10,}"#),
        Rule("Stripe key", #"\b[sr]k[_ ](?:live|test)[_ ]\#(tokenChar){16,}"#),
        Rule("Google API key", #"\bAI[zZ2]a\#(tokenChar){30,}"#),
        // 4×4 card layout ("dddd dddd dddd dddd"): the layout is the evidence, so no Luhn
        // check — OCR often turns a digit into a *different* digit (8→6, 0→e), which breaks it.
        Rule("Card number", #"(?<!\S)\#(cardGroup){3,6} \#(cardGroup){4} \#(cardGroup){4} \#(cardGroup){3,4}(?!\S)"#,
             validate: cardLayout),
        Rule("Card number", #"(?<![A-Za-z0-9])(?:\#(digitLike)[ \-]?){12,18}\#(digitLike)(?![A-Za-z0-9])"#,
             validate: { s in
                 // Must be mostly real digits, then pass Luhn after mapping lookalikes.
                 s.filter(\.isNumber).count >= 10 && luhnValid(ocrDigits(s))
             }),
    ]

    static let strictRules: [Rule] = [
        Rule("Private key", #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#),
        Rule("Anthropic key", #"sk-ant-[A-Za-z0-9_\-]{16,}"#),
        Rule("OpenAI key", #"\bsk-(?:proj-)?[A-Za-z0-9_\-]{20,}"#),
        Rule("AWS key", #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#),
        Rule("GitHub token", #"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})"#),
        Rule("Slack token", #"\bxox[abposr]-[A-Za-z0-9\-]{10,}"#),
        Rule("Stripe key", #"\b[sr]k_(?:live|test)_[A-Za-z0-9]{16,}"#),
        Rule("Google API key", #"\bAIza[0-9A-Za-z_\-]{30,}"#),
        Rule("Card number", #"\b(?:\d[ \-]?){12,18}\d\b"#, validate: luhnValid),
    ]

    /// Rules used in both modes.
    static let sharedRules: [Rule] = [
        Rule("JWT", #"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{4,}"#),
        Rule("Password", #"(?:password|passwd|pwd|secret|api[_ ]?key|token)\s*[:=]\s*(\S{4,})"#,
             group: 1, options: [.caseInsensitive]),
        Rule("Email", #"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b"#),
        Rule("High-entropy token", #"[A-Za-z0-9+/_\-]{32,}={0,2}"#, validate: looksRandom),
    ]

    static func scan(_ text: String) -> [Finding] {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var taken: [NSRange] = []
        var out: [Finding] = []
        for rule in rules {
            for m in rule.regex.matches(in: text, range: full) {
                let r = m.range(at: rule.group)
                guard r.location != NSNotFound, r.length > 0 else { continue }
                if taken.contains(where: { NSIntersectionRange($0, r).length > 0 }) { continue }
                let s = ns.substring(with: r)
                if let v = rule.validate, !v(s) { continue }
                guard let range = Range(r, in: text) else { continue }
                taken.append(r)
                out.append(Finding(kind: rule.kind, range: range))
            }
        }
        return out
    }

    /// Map OCR lookalikes to digits: O/o→0, I/l/|→1, S→5, B→8, Z→2.
    static func ocrDigits(_ s: String) -> String {
        String(s.compactMap { c -> Character? in
            switch c {
            case "O", "o": return "0"
            case "I", "l", "|": return "1"
            case "S": return "5"
            case "B": return "8"
            case "Z": return "2"
            default: return c.isNumber ? c : nil
            }
        })
    }

    /// Non-space characters after the first `prefixLength` characters.
    static func bodyNonSpace(_ s: String, prefixLength: Int) -> Int {
        s.dropFirst(prefixLength).filter { !$0.isWhitespace }.count
    }

    /// Four space-separated groups, each with at least 2 real digits, 11+ digits in total.
    static func cardLayout(_ s: String) -> Bool {
        let groups = s.split(separator: " ")
        guard groups.count == 4 else { return false }
        let digits = groups.map { $0.filter(\.isNumber).count }
        return digits.allSatisfy { $0 >= 2 } && digits.reduce(0, +) >= 11
    }

    static func normalizedAlnum(_ s: String) -> String {
        String(s.filter { $0.isLetter || $0.isNumber || $0 == "|" })
    }

    static func luhnValid(_ s: String) -> Bool {
        let digits = s.compactMap { $0.wholeNumberValue }
        guard (13...19).contains(digits.count) else { return false }
        var sum = 0
        for (i, d) in digits.reversed().enumerated() {
            if i % 2 == 1 { let x = d * 2; sum += x > 9 ? x - 9 : x } else { sum += d }
        }
        return sum % 10 == 0
    }

    /// Mixed upper/lower/digits and high Shannon entropy. Excludes hex hashes
    /// (no mixed case) and plain words.
    static func looksRandom(_ s: String) -> Bool {
        guard s.contains(where: \.isUppercase), s.contains(where: \.isLowercase),
              s.contains(where: \.isNumber) else { return false }
        var counts: [Character: Int] = [:]
        for c in s { counts[c, default: 0] += 1 }
        let n = Double(s.count)
        let entropy = counts.values.reduce(0.0) { acc, c in
            let p = Double(c) / n
            return acc - p * log2(p)
        }
        return entropy >= 3.8
    }

    /// `SafeShareSpike --selftest` runs these without needing any permissions.
    static func selfTest(casesPath: String = "selftest-cases.tsv") -> Bool {
        // Key-like cases live in selftest-cases.tsv, kept out of git because
        // they look like real secrets. Without the file those cases are skipped.
        var positives: [(String, String)] = []
        var misreads: [(String, String)] = []
        let casesURL = URL(fileURLWithPath: casesPath)
        if let text = try? String(contentsOf: casesURL, encoding: .utf8) {
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) where !line.hasPrefix("#") {
                let parts = line.split(separator: "\t", maxSplits: 2).map(String.init)
                guard parts.count == 3 else { continue }
                if parts[0] == "positive" { positives.append((parts[2], parts[1])) }
                else if parts[0] == "misread" { misreads.append((parts[2], parts[1])) }
            }
            print("Loaded \(positives.count) clean + \(misreads.count) misread cases from \(casesURL.lastPathComponent)")
        } else {
            print("SKIP  \(casesURL.path) not found: key-like cases skipped (they are kept out of git)")
        }
        let negatives = [
            "The quick brown fox jumps over the lazy dog",
            "Order #1234 5678 9012 3456",                  // fails Luhn
            "commit 9fceb02d0ae598e95dc970b74767f19372d61af8", // hex hash
            "Meeting at 10:30 in room 4B",
        ]
        var ok = true
        for (text, kind) in positives {
            let f = scan(text)
            let pass = f.contains { $0.kind == kind }
            print("\(pass ? "PASS" : "FAIL")  [\(kind)] \(text)  -> \(f.map { "\($0.kind): \(text[$0.range])" })")
            ok = ok && pass
        }
        for text in negatives {
            let f = scan(text)
            let pass = f.isEmpty
            print("\(pass ? "PASS" : "FAIL")  [none] \(text)  -> \(f.map { "\($0.kind): \(text[$0.range])" })")
            ok = ok && pass
        }
        // Ordinary text the loosened rules must still leave alone.
        let tolerantNegatives = [
            "ghost town is a very nice place to visit",
            "KIA Motors Corporation announced new models",
            "Call 415 555 0100 today",
            "Meeting at 10:30 11:45 12:00 13:15",
            "Iwaiting_I",
            "Version 1.2.3 build 4567 released",
            "Page 12 of 340 · 18 min read",
            "github.com/apple/swift is a repository",
            "Total: 1200 users, 3400 sessions",
            "ghostwriters professionally rewrite manuscripts for clients",
            "KIA MOTORS CORPORATION ANNOUNCED TODAY",
            "github pages hosting documentation tutorial",
            "ghosting is when someone stops replying to messages entirely",
        ]
        for strict in [true, false] {
            tolerant = !strict
            for (text, kind) in positives where !scan(text).contains(where: { $0.kind == kind }) {
                print("FAIL  \(strict ? "strict" : "tolerant") misses clean [\(kind)] \(text)")
                ok = false
            }
            for (text, kind) in misreads {
                let caught = scan(text).contains { $0.kind == kind }
                if strict {
                    print("info  strict \(caught ? "catches" : "misses ") [\(kind)] \(text)")
                } else {
                    print("\(caught ? "PASS" : "FAIL")  tolerant [\(kind)] \(text)")
                    ok = ok && caught
                }
            }
        }
        // Tolerant mode must still ignore the negatives.
        for text in negatives + tolerantNegatives where !scan(text).isEmpty {
            print("FAIL  tolerant flags negative: \(text) -> \(scan(text).map(\.kind))")
            ok = false
        }

        // The latency test's generated fakes must all be detectable.
        let fakes = (0..<300).map { _ in FakeSecrets.random() }
        let undetected = fakes.filter { scan($0).isEmpty }
        print("\(undetected.isEmpty ? "PASS" : "FAIL")  300 generated test secrets detected; misses: \(undetected)")
        ok = ok && undetected.isEmpty
        print(ok ? "All detector tests passed." : "Some detector tests FAILED.")
        return ok
    }
}
