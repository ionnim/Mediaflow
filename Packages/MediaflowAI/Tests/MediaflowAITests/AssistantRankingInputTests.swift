import Testing
@testable import MediaflowAI

struct AssistantRankingInputTests {
    @Test func bonsaiRowsPreserveShortlistNumbersPrimaryGenreAndPlotClues() {
        let movie = AssistantMovie(title: "Signal | Echo", overview: "Герой ищет убежище. Затем исследует старую станцию.",
                                   genres: ["Science Fiction", "Drama"], actors: ["First Actor", "Ирина Петрова"])
        let next = AssistantMovie(title: "River", overview: "A detective searches the flooded valley.", genres: ["Crime"])
        let input = AssistantRankingInput(evidence: [], candidates: [movie, next], preferredActors: ["ирина петрова"])

        let compact = input.compactCandidateRows(limit: 2, titleLimit: 42, plotLimit: 19, includeSecondaryGenre: false)
        #expect(compact.first == "1. Signal ¦ Echo | Science Fiction | Герой ищет убежище. | Ирина Петрова")
        #expect(compact.last?.hasPrefix("2. River | Crime | A detective") == true)
        let detailed = input.compactCandidateRows(limit: 1, titleLimit: 64, plotLimit: 100, includeSecondaryGenre: true)
        #expect(detailed == ["1. Signal ¦ Echo | Science Fiction, Drama | Герой ищет убежище. Затем исследует старую станцию. | Ирина Петрова"])
    }

    @Test func cachedProfileIsIndependentOfTheViewingRequest() {
        let text = "Весёлый боевик с ограблением, без тяжёлой драмы"
        let viewingRequest = AssistantViewingRequest(moods: [.funny, .exciting], text: text)
        let candidate = AssistantMovie(title: "Выбор", moods: [.funny, .exciting])
        let base = AssistantRankingInput(evidence: [], candidates: [candidate])
        let request = AssistantRankingInput(evidence: [], candidates: [candidate], viewingRequest: viewingRequest)

        #expect(request.profilePromptVariants == base.profilePromptVariants)
        #expect(request.prompt().contains(text))
        #expect(request.requestPrompt(overviewLimit: 80).contains(text))
    }

    @Test func compactPromptKeepsNamedCreditsAndRelevantPlotDetails() {
        let story = "Много лет никто не покидал посёлок на окраине большой долины. Курьер попадает в снежную бурю."
        let matching = AssistantMovie(title: "Письма", overview: story,
                                      requestedCredits: .init(actors: ["Иван Петров"], characters: ["Нео"]))
        let plain = AssistantMovie(title: "Письма", overview: story)
        let request = AssistantViewingRequest(text: "Нео, Иван Петров, курьер в снежной буре")
        let input = AssistantRankingInput(evidence: [], candidates: [matching], direction: .similar, viewingRequest: request)
        let rows = input.compactCandidateRows(limit: 1, titleLimit: 60, plotLimit: 40, includeSecondaryGenre: true)

        #expect(matching.indexText == plain.indexText)
        #expect(rows.first?.contains("Курьер попадает в снежную бурю") == true)
        #expect(rows.first?.contains("requested actors: Иван Петров | requested characters: Нео") == true)
        #expect(input.requestPrompt(overviewLimit: 80).contains("Explicit viewing request (highest priority)"))
        #expect(input.prompt().contains("requested characters: Нео"))
    }
}
