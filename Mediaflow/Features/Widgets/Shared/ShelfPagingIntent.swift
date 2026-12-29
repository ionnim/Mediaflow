#if !os(tvOS)
import AppIntents
import Foundation

struct ShelfPagingIntent: AppIntent {
    static let title: LocalizedStringResource = "Перелистнуть виджет"
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Снимок") var owner: String
    @Parameter(title: "Виджет") var kind: String
    @Parameter(title: "Размер") var family: Int
    @Parameter(title: "Экземпляр") var copy: Int
    @Parameter(title: "Страница") var target: Int

    init() {}
    init(_ page: ShelfPage, target: Int) {
        owner = page.owner.uuidString
        kind = page.kind.rawValue
        family = page.family
        copy = page.copy
        self.target = target
    }

    func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: owner), let shelf = ShelfKind(rawValue: kind),
           shelf == .resume || shelf == .premieres, (1...8).contains(copy) {
            let page = ShelfPage(owner: id, kind: shelf, family: family, copy: copy)
            try ShelfStore.shared?.move(page, to: target)
        }
        // WidgetKit asks the invoking configuration for a new timeline after this returns.
        return .result()
    }
}
#endif
