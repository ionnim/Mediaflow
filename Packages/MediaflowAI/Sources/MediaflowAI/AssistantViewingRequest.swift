import Foundation

public enum AssistantMovieMood: String, Codable, Hashable, Sendable {
    case funny, cozy, uplifting, romantic, exciting, tense, sad, dark
    // Version 1 of the local import recorded emotional weight only.
    case light, mixed, heavy, unknown

    public static let choices: [Self] = [.funny, .cozy, .uplifting, .romantic, .exciting, .tense, .sad, .dark]

    public var isDetailed: Bool { Self.choices.contains(self) }

    var phrase: String {
        switch self {
        case .funny: "funny, playful"
        case .cozy: "warm, comforting"
        case .uplifting: "inspiring, uplifting"
        case .romantic: "romantic"
        case .exciting: "exciting, adventurous"
        case .tense: "tense, suspenseful"
        case .sad: "sad, emotionally moving"
        case .dark: "dark, bleak"
        default: rawValue
        }
    }
}

public struct AssistantViewingRequest: Equatable, Sendable {
    public static let textLimit = 512
    public static let queryWordLimit = 25
    public static let moodLimit = 2

    public let moods: [AssistantMovieMood]
    public let text: String

    public init(moods: Set<AssistantMovieMood> = [], text: String = "") {
        self.moods = Array(AssistantMovieMood.choices.filter { moods.contains($0) }.prefix(Self.moodLimit))
        self.text = AssistantMovie.clean(text, limit: Self.textLimit)
    }

    public var isEmpty: Bool { moods.isEmpty && text.isEmpty }

    var prompt: String {
        guard !isEmpty else { return "" }
        let selection = moods.map(\.phrase).joined(separator: "; ")
        guard !text.isEmpty else {
            return "Requested moods: \(selection). Use reactions to choose among suitable films.\n"
        }
        return "Explicit viewing request (highest priority): \(text)\nSelected moods: \(selection)\n"
            + "Match named actors, characters and concrete story details first. Honor exclusions. Use moods, reactions and history among films that fit.\n"
    }

    public struct SearchTerms: Sendable {
        public enum CreditMention: Equatable, Sendable { case wanted, unwanted, none }

        public let wantedMoods: Set<AssistantMovieMood>
        public let unwantedMoods: Set<AssistantMovieMood>
        public let retrievalText: String
        public let excludesOnly: Bool
        private let wanted: [String]
        private let unwanted: [String]
        private let wantedPhrases: [[String]]
        private let unwantedPhrases: [[String]]

        private static let cues: [(AssistantMovieMood, [String])] = [
            (.funny, ["весел", "смешн", "забав", "юмор", "комеди", "легк", "funny", "humor", "comedy", "playful", "light"]),
            (.cozy, ["уют", "добр", "тепл", "спокой", "душевн", "расслаб", "cozy", "cosy", "gentle", "relax", "comfort", "warm"]),
            (.uplifting, ["вдохнов", "воодушев", "жизнеутверж", "ободря", "uplift", "inspir", "hopeful", "feelgood"]),
            (.romantic, ["романт", "мелодрам", "любов", "romanc", "romant"]),
            (.exciting, ["захватыва", "драйв", "приключ", "динамич", "экшен", "боевик", "excit", "adventur", "action", "fastpaced"]),
            (.tense, ["напряж", "тревож", "триллер", "саспенс", "tense", "suspense", "thrill"]),
            (.sad, ["груст", "печал", "тоск", "слез", "меланхол", "тяжел", "sad", "sorrow", "melanchol", "tragic", "heavy"]),
            (.dark, ["мрач", "жутк", "страшн", "ужас", "безысход", "тяжел", "dark", "bleak", "scary", "horror", "grim", "heavy"])
        ]
        private static let negatives: Set<String> = ["без", "не", "никаких", "никакой", "without", "no", "not", "avoid"]
        private static let boundaries: Set<String> = ["но", "а", "зато", "хочу", "but", "however", "instead", "with"]
        private static let separators = CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "'-‐‑’"))
        private static let genreTerms = [
            "боевик", "приключ", "комеди", "триллер", "ужас", "драм", "мелодрам",
            "action", "adventur", "comed", "thrill", "horror", "drama", "romance"
        ]
        private static let stopWords: Set<String> = [
            "что", "чтонибудь", "хочу", "хочется", "кино", "фильм", "фильма", "побольше", "поменьше", "очень", "прям",
            "совсем", "слишком", "смотреть", "посмотреть", "подбери", "пожалуйста", "сегодня", "нужно", "нибудь",
            "фильмы", "где", "который", "которая", "которые", "играет", "главный", "главная", "сюжет", "герой", "героя",
            "актер", "актером", "актриса", "актрисой", "персонаж", "персонажем", "зовут", "роли", "ролях", "роль",
            "movie", "movies", "film", "watch", "something", "please", "very", "really", "about", "like", "want",
            "story", "plot", "actor", "actress", "character", "starring", "featuring", "where", "plays", "named", "called"
        ]
        private static let creditCues: Set<String> = ["с", "со", "with", "актер", "актером", "актриса", "актрисой", "starring", "featuring"]
        private static let genericRoles: Set<String> = [
            "герой", "персонаж", "мужчина", "женщина", "отец", "мать", "сын", "дочь", "мама", "папа", "друг", "ребенок",
            "врач", "доктор", "детектив", "офицер", "полицейский", "полицейская", "продавец", "сосед", "студент", "первый", "второй",
            "агент", "пилот", "солдат", "охранник", "учитель", "курьер", "водитель", "адвокат",
            "man", "woman", "child", "mother", "father", "mom", "dad", "son", "daughter", "friend", "doctor", "detective",
            "officer", "police", "guard", "student", "teacher", "voice", "narrator", "himself", "herself", "uncredited",
            "agent", "pilot", "soldier", "courier", "driver", "lawyer", "nurse"
        ]

        init(_ request: AssistantViewingRequest) {
            var wantedMoods = Set(request.moods)
            var unwantedMoods = Set<AssistantMovieMood>()
            var positive: [String] = []
            var negativeTerms: [String] = []
            var wanted: [String] = []
            var unwanted: [String] = []
            var wantedPhrases: [[String]] = []
            var unwantedPhrases: [[String]] = []
            for clause in request.text.components(separatedBy: Self.separators) {
                var negative = false
                var phrase: [String] = []
                func finishPhrase() {
                    guard !phrase.isEmpty else { return }
                    if negative { unwantedPhrases.append(phrase) }
                    else { wantedPhrases.append(phrase) }
                    phrase.removeAll(keepingCapacity: true)
                }
                for word in Self.words(clause) {
                    // In “не хочу ужасы” the verb belongs to the negation, unlike “без ужасов, хочу комедию”.
                    if negative && phrase.isEmpty && word == "хочу" { continue }
                    if Self.negatives.contains(word) || Self.boundaries.contains(word) {
                        finishPhrase()
                        negative = Self.negatives.contains(word)
                        continue
                    }
                    phrase.append(word)
                    let recognized = Self.cues.compactMap { mood, prefixes in
                        prefixes.contains { word.hasPrefix($0) } ? mood : nil
                    }
                    if negative {
                        unwantedMoods.formUnion(recognized)
                    } else {
                        wantedMoods.formUnion(recognized)
                    }
                    // Typed moods and short names are useful to Harrier even when the lexical scorer skips them.
                    if word.count >= 2 && !Self.stopWords.contains(word) {
                        if negative { negativeTerms.append(word) }
                        else { positive.append(word) }
                    }
                    let isGenre = Self.genreTerms.contains { word.hasPrefix($0) }
                    guard (recognized.isEmpty || isGenre), word.count >= 3, !Self.stopWords.contains(word) else { continue }
                    if negative {
                        if !unwanted.contains(word) { unwanted.append(word) }
                    } else if !wanted.contains(word) {
                        wanted.append(word)
                    }
                }
                finishPhrase()
            }
            self.wantedMoods = wantedMoods.subtracting(unwantedMoods)
            self.unwantedMoods = unwantedMoods
            self.wanted = Array(wanted.prefix(AssistantViewingRequest.queryWordLimit))
            // For an exclusion alone we demote semantic matches. Never send mood buttons or profile data.
            excludesOnly = positive.isEmpty && !negativeTerms.isEmpty
            let terms = excludesOnly ? negativeTerms : (positive.isEmpty ? Self.words(request.text) : positive)
            let query = terms.prefix(AssistantViewingRequest.queryWordLimit).joined(separator: " ")
            retrievalText = String(decoding: query.utf16.prefix(AssistantViewingRequest.textLimit), as: UTF16.self)
            self.unwanted = Array(unwanted.prefix(8))
            self.wantedPhrases = Self.creditSpellings(wantedPhrases)
            self.unwantedPhrases = Self.creditSpellings(unwantedPhrases)
        }

        public var hasTextTerms: Bool { !wanted.isEmpty || !unwanted.isEmpty }

        public func creditMention(_ credit: String, character: Bool = false) -> CreditMention {
            let name = Self.words(credit).filter { $0.count > 1 }.map(Self.creditWord)
            guard !name.isEmpty, !character || name.contains(where: { !Self.genericRoles.contains($0) }) else { return .none }
            if Self.mentions(name, in: unwantedPhrases, character: character) { return .unwanted }
            return Self.mentions(name, in: wantedPhrases, character: character) ? .wanted : .none
        }

        private static func creditSpellings(_ phrases: [[String]]) -> [[String]] {
            phrases.flatMap { words -> [[String]] in
                let original = words.map(Self.creditWord)
                let phrase = original.joined(separator: " ")
                let alternatives = [phrase.applyingTransform(.toLatin, reverse: false), phrase.applyingTransform(.latinToCyrillic, reverse: false)]
                    .compactMap { $0 }.map { Self.words($0).map(Self.creditWord) }
                    .filter { $0 != original && !$0.isEmpty }
                return [original] + alternatives
            }
        }

        private static func creditWord(_ word: String) -> String {
            guard !word.unicodeScalars.contains(where: { (0x0400...0x04ff).contains($0.value) }) else { return word }
            return word.folding(options: .diacriticInsensitive, locale: nil)
        }

        private static func mentions(_ name: [String], in phrases: [[String]], character: Bool) -> Bool {
            for phrase in phrases {
                if name.count > 1, phrase.count >= name.count {
                    for start in 0...(phrase.count - name.count) where zip(phrase[start...], name).allSatisfy({ nameWord($0, matches: $1) }) {
                        return true
                    }
                }
                guard let last = name.last, last.count >= 3, !character || name.count == 1 else { continue }
                for index in phrase.indices where nameWord(phrase[index], matches: last) {
                    if character || phrase.count == 1 || (index > 0 && creditCues.contains(phrase[index - 1])) { return true }
                }
            }
            return false
        }

        private static func nameWord(_ word: String, matches name: String) -> Bool {
            if word == name { return true }
            guard name.count >= 3, let last = name.unicodeScalars.last, (0x430...0x44f).contains(last.value) else { return false }
            let endings: Set<String> = ["а", "я", "у", "ю", "е", "и", "ы", "ом", "ем", "ым", "им", "ой", "ей", "ою", "ею"]
            if word.hasPrefix(name), endings.contains(String(word.dropFirst(name.count))) { return true }
            guard name.count >= 4, let last = name.last, "аяйь".contains(last) else { return false }
            let root = name.dropLast()
            return word.hasPrefix(root) && endings.contains(String(word.dropFirst(root.count)))
        }

        public func textScore(titleAndGenres: String, plot: String) -> Double {
            guard !wanted.isEmpty || !unwanted.isEmpty else { return 0 }
            let heading = Set(Self.words(titleAndGenres).map(Self.stem))
            let story = Set(Self.words(plot).map(Self.stem))
            let present = heading.union(story)
            let matches = wanted.map(Self.stem).reduce(0.0) { score, term in
                score + (heading.contains(term) ? 1 : (story.contains(term) ? 0.6 : 0))
            }
            let misses = unwanted.map(Self.stem).filter { present.contains($0) }.count
            return 1.8 * matches / Double(max(1, wanted.count)) - 1.9 * Double(misses) / Double(max(1, unwanted.count))
        }

        func plotExcerpt(_ plot: String, limit: Int) -> String {
            let opening = AssistantMovie.excerpt(plot, limit: limit)
            guard plot.count > limit, !wanted.isEmpty else { return opening }
            let terms = Set(wanted.map(Self.stem))
            func matchCount(_ value: String) -> Int { terms.intersection(Self.words(value).map(Self.stem)).count }
            var best = opening
            var count = matchCount(opening)
            for sentence in plot.prefix(1_500).components(separatedBy: CharacterSet(charactersIn: ".!?…\n")) {
                let excerpt = AssistantMovie.excerpt(sentence, limit: limit)
                let found = matchCount(excerpt)
                if found > count { best = excerpt; count = found }
            }
            return best
        }

        var embeddingText: String {
            if !wanted.isEmpty { return wanted.joined(separator: " ") }
            return AssistantMovieMood.choices.filter { wantedMoods.contains($0) }.map(\.phrase).joined(separator: ", ")
        }

        private static func words(_ text: String) -> [String] {
            text.lowercased().replacingOccurrences(of: "ё", with: "е")
                .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }

        private static func stem(_ word: String) -> String { String(word.prefix(5)) }
    }

    public var searchTerms: SearchTerms { SearchTerms(self) }
}
