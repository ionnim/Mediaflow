import Darwin
import Foundation
import MediaflowAI

struct BenchmarkCase {
    let name: String
    let expected: Int
    let input: AssistantRankingInput

    init(_ name: String, _ expected: Int, _ evidence: [AssistantEvidence], _ candidates: [AssistantMovie]) {
        self.name = name
        self.expected = expected
        input = .init(evidence: evidence, candidates: candidates)
    }

    static let cases: [Self] = [
        .init("ru_space", 3, [
            liked("Последний сигнал", "Sci-Fi", "Одинокий космонавт чинит станцию и разговаривает с дочерью по радио."),
            liked("Перелёт", "Sci-Fi", "Камерная драма об экипаже и поиске пути домой."),
            disliked("Пожиратели орбит", "Sci-Fi", "Кровавый хоррор о чудовище на орбитальной станции."),
        ], [
            movie("Звёздный натиск", "Sci-Fi", "Космическая война, дуэли и погоня за пиратами."),
            movie("Станция ужаса", "Sci-Fi", "Монстр убивает экипаж научной станции."),
            movie("Тихая орбита", "Sci-Fi", "Инженер на повреждённой станции пытается вернуться домой к сыну."),
            movie("Соседи", "Comedy", "Соседи устраивают конкурс во дворе."),
        ]),
        .init("mixed_detective", 2, [
            liked("Снег над фьордом", "Crime", "Медленное расследование исчезновения ребёнка в маленьком норвежском городе."),
            liked("The Empty Pier", "Mystery", "Quiet character-driven whodunit in a coastal village."),
            disliked("Take the Money", "Crime", "Car chases, fights and the planning of a high-stakes heist."),
        ], [
            movie("Ограбление на севере", "Crime", "Динамичный боевик о похищении золота."),
            movie("Harbour of Silence", "Crime", "A detective interviews a remote island community after a disappearance."),
            movie("Темнота в порту", "Horror", "Проклятие оживляет утонувших рыбаков."),
            movie("Зимний рейс", "Drama", "Летчик борется со снежной бурей."),
        ]),
        .init("ru_family", 4, [
            liked("Котята поют", "Animation", "Семейный мультфильм с песнями, дружбой и смешными котятами."),
            liked("Музыкальная ферма", "Family", "Доброе приключение поющих зверей для детей."),
            disliked("Волк в тумане", "Animation", "Мрачная и жестокая анимационная история для взрослых."),
        ], [
            movie("Blade Wolf", "Animation", "Adult revenge story with graphic battles."),
            movie("Космонавты", "Animation", "Познавательная лекция про планеты без сюжета."),
            movie("В джунглях", "Family", "Документальный фильм о реальных опасных хищниках."),
            movie("Хор на крыше", "Animation", "Котята и утята собирают хор и учатся дружить."),
        ]),
        .init("mixed_western", 1, [
            liked("The Long Road", "Western", "A retired sheriff faces a moral dilemma. Quiet drama, sparse gunfire."),
            liked("Дальний перегон", "Western", "Камерный вестерн о долге и дружбе в пограничном городе."),
            disliked("Девять револьверов", "Western", "Бесконечные перестрелки и комическая погоня."),
        ], [
            movie("Пыль на пороге", "Western", "Бывший шериф выбирает между дружбой и справедливостью."),
            movie("Порох", "Western", "Отряд грабителей за один день устраивает десять перестрелок."),
            movie("The Draw", "Western", "A loud comedy about competing gunslingers."),
            movie("Ночной дозор", "Thriller", "Городской полицейский преследует наёмника."),
        ]),
        .init("ru_documentary", 3, [
            liked("Подводный лес", "Documentary", "Научный фильм о морских животных и защите их среды."),
            liked("Whales at Dawn", "Documentary", "Marine biology and conservation around whale migration."),
            disliked("Морские легенды", "Documentary", "Псевдонаучный рассказ о чудовищах и заговорах."),
        ], [
            movie("Океанские тайны", "Documentary", "Сенсации о НЛО и морских чудовищах."),
            movie("Катера", "Documentary", "Экскурсия по заводу лодок и история судостроения."),
            movie("Blue Nursery", "Documentary", "Biologists study dolphins and rebuild a protected marine habitat."),
            movie("Шторм", "Action", "Фантастическая история о затонувшем корабле."),
        ]),
        .init("mixed_comedy", 2, [
            liked("Квартирный вопрос", "Comedy", "Тёплая романтическая комедия о двух взрослых соседях, без грубого юмора."),
            liked("Garden Letters", "Romance", "Gentle romantic comedy about a florist and a shy widower."),
            disliked("Шумная свадьба", "Comedy", "Грубые шутки и шумные пьяные розыгрыши."),
        ], [
            movie("Последний банкет", "Comedy", "Пьяные гости устраивают жестокие розыгрыши."),
            movie("Чай с соседом", "Comedy", "Два тихих соседа влюбляются за разговорами о своём саде."),
            movie("Love Under Fire", "Romance", "A bleak tragedy set during a war."),
            movie("Дача", "Comedy", "Семейный фарс о споре из-за наследства."),
        ]),
    ]

    private static func movie(_ title: String, _ genre: String, _ overview: String, favorite: Bool = false) -> AssistantMovie {
        .init(title: title, overview: overview, genres: [genre], favorite: favorite)
    }

    private static func liked(_ title: String, _ genre: String, _ overview: String) -> AssistantEvidence {
        .init(movie: movie(title, genre, overview, favorite: true), watched: true, rating: 9, weight: 9.5)
    }

    private static func disliked(_ title: String, _ genre: String, _ overview: String) -> AssistantEvidence {
        .init(movie: movie(title, genre, overview), watched: true, rating: 2, weight: -4)
    }
}

@main
struct AssistantModelBenchmark {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 3, let model = AssistantModel(rawValue: args[1]) else {
            print("Usage: AssistantModelBenchmark MODEL_ID WEIGHTS_DIRECTORY")
            return
        }
        let path = URL(fileURLWithPath: args[2], isDirectory: true).appendingPathComponent(model.asset.filename)
        let tests = BenchmarkCase.cases + [
            .init("no_history", 0, [], BenchmarkCase.cases[0].input.candidates)
        ]
        for scenario in tests {
            let start = ContinuousClock.now
            do {
                let choice = try await AssistantInference.shared.rank(scenario.input, model: model, file: path)
                printResult(model, scenario: scenario, choice: choice, since: start)
            } catch {
                printResult(model, scenario: scenario, choice: nil, since: start, error: String(describing: error))
            }
        }
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 { print("rss\t\(model.rawValue)\t\(usage.ru_maxrss)") }
    }

    private static func printResult(_ model: AssistantModel, scenario: BenchmarkCase, choice: Int?,
                                    since start: ContinuousClock.Instant, error: String? = nil) {
        let time = (ContinuousClock.now - start).components
        let milliseconds = time.seconds * 1_000 + time.attoseconds / 1_000_000_000_000_000
        print([model.rawValue, scenario.name, String(scenario.expected), String(choice ?? 0),
               String(milliseconds), error ?? ""].joined(separator: "\t"))
    }
}
