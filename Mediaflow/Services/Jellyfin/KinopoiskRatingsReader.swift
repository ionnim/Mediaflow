#if os(iOS) || os(macOS)
import Foundation
import WebKit

/// Reads the public ratings page as a guest. Only validated CSV rows leave the disposable web view.
@MainActor
final class KinopoiskRatingsReader: NSObject, WKNavigationDelegate {
    private static let origin = "https://www.kinopoisk.ru"
    private static let maxBytes = 2 * 1024 * 1024
    private static var nextStart: ContinuousClock.Instant?
    private static var isReading = false

    private enum NavigationError: LocalizedError {
        case temporary

        var errorDescription: String? { KinopoiskImportError.unavailable.errorDescription }
    }
    private var expected: URL?
    private var committed = false
    private var navigationError: (any Error)?
    private var activeNavigation: WKNavigation?

    static func read(profileID: String, isCurrent: () -> Bool, onPage: (KinopoiskReadingProgress) -> Void) async throws -> Data {
        guard KinopoiskImportRequest.validID(profileID),
              let first = URL(string: "\(origin)/user/\(profileID)/votes/list/") else { throw KinopoiskImportError.unavailable }
        guard !isReading, nextStart.map({ $0 <= .now }) ?? true else { throw KinopoiskImportError.busy }
        guard isCurrent() else { throw CancellationError() }
        isReading = true
        nextStart = .now.advanced(by: .seconds(120))
        defer { isReading = false }
        let reader = KinopoiskRatingsReader()
        return try await reader.collect(first: first, isCurrent: isCurrent, onPage: onPage)
    }

    static func makeGuestWebView() async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        await store.httpCookieStore.setCookiePolicy(.disallow)
        guard await store.httpCookieStore.cookiePolicy == .disallow else { throw KinopoiskImportError.unavailable }
        config.websiteDataStore = store
        #if os(iOS)
        // The exporter reads the desktop ratings table, including on iPhone.
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        #endif
        // The guest handoff can schedule its return after the intermediate document has finished loading.
        // Keep this windowless web view running until the foreground import releases it.
        config.preferences.inactiveSchedulingPolicy = .none
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        // This compiled rule list contains only constant domains and is shared by all profiles.
        guard let ruleStore = WKContentRuleListStore.default() else { throw KinopoiskImportError.unavailable }
        let rules: WKContentRuleList
        if let existing = try? await ruleStore.contentRuleList(forIdentifier: "MediaflowKinopoiskGuest1") {
            rules = existing
        } else {
            guard let compiled = try await ruleStore.compileContentRuleList(forIdentifier: "MediaflowKinopoiskGuest1",
                                                                             encodedContentRuleList: Self.contentRules) else {
                throw KinopoiskImportError.unavailable
            }
            rules = compiled
        }
        config.userContentController.add(rules)
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: config)
    }

    private func collect(first: URL, isCurrent: () -> Bool, onPage: (KinopoiskReadingProgress) -> Void) async throws -> Data {
        let web = try await Self.makeGuestWebView()
        web.navigationDelegate = self
        defer { web.navigationDelegate = nil; web.stopLoading() }

        let deadline = ContinuousClock.now.advanced(by: .seconds(300))
        var csv = Data("title_ru,title_orig,year,rating,date,film_url,film_id\r\n".utf8)
        var page: URL? = first
        var visited = Set<URL>()
        var rowCount = 0
        var documentBytes = 0
        var advertisedTotal: Int?
        var firstPageRows: Int?
        var lastPage: Int?
        var totalPages: Int?
        var retriesRemaining = 6
        while let url = page {
            try check(isCurrent, deadline)
            guard visited.count < 60 else { throw KinopoiskImportError.limit }
            guard visited.insert(url).inserted else { throw KinopoiskImportError.unavailable }
            if visited.count > 1 { try await Task.sleep(for: .seconds(1)) }
            let current = visited.count
            onPage(.init(page: current, totalPages: totalPages))
            let snapshot: [String: Any]
            var pageRetries = 0
            while true {
                do {
                    snapshot = try await readPage(url, in: web, deadline: deadline, isCurrent: isCurrent)
                    break
                } catch NavigationError.temporary where pageRetries < 2 && retriesRemaining > 0 {
                    pageRetries += 1
                    retriesRemaining -= 1
                    try await Task.sleep(for: .seconds(pageRetries * 2))
                }
            }
            guard let rows = snapshot["rows"] as? Int, let body = snapshot["csv"] as? String,
                  let bytes = snapshot["bytes"] as? Int, let next = snapshot["next"] as? String else {
                throw KinopoiskImportError.unavailable
            }
            if rows == 0 && (visited.count > 1 || !next.isEmpty) { throw KinopoiskImportError.unavailable }
            rowCount += rows
            documentBytes += bytes
            guard rowCount <= 10_000, documentBytes <= 16 * 1024 * 1024,
                  csv.count + body.utf8.count <= Self.maxBytes else { throw KinopoiskImportError.limit }
            if let total = snapshot["total"] as? Int {
                guard advertisedTotal == nil || advertisedTotal == total else { throw KinopoiskImportError.unavailable }
                advertisedTotal = total
            }
            if current == 1 { firstPageRows = rows }
            if let declaredLastPage = snapshot["lastPage"] as? Int { lastPage = declaredLastPage }
            let updatedTotal = Self.pageTotal(current: current, hasNext: !next.isEmpty, lastPage: lastPage,
                                              ratingCount: advertisedTotal, firstPageRows: firstPageRows)
            if updatedTotal != totalPages {
                totalPages = updatedTotal
                onPage(.init(page: current, totalPages: updatedTotal))
            }
            csv.append(contentsOf: body.utf8)
            page = next.isEmpty ? nil : try Self.nextPage(next, relativeTo: url, first: first)
        }
        try check(isCurrent, deadline)
        guard advertisedTotal == nil || advertisedTotal == rowCount else { throw KinopoiskImportError.unavailable }
        return csv
    }

    static func pageTotal(current: Int, hasNext: Bool, lastPage: Int?, ratingCount: Int?, firstPageRows: Int?) -> Int? {
        guard hasNext else { return current }
        if let lastPage, lastPage > current { return lastPage }
        guard let ratingCount, ratingCount > 0, let firstPageRows, firstPageRows > 0 else { return nil }
        let total = (ratingCount - 1) / firstPageRows + 1
        return total > current ? total : nil
    }

    static func nextPage(_ href: String, relativeTo current: URL, first: URL) throws -> URL {
        guard href.utf8.count <= 1024, let link = URL(string: href, relativeTo: current)?.absoluteURL,
              var parts = URLComponents(url: link, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "www.kinopoisk.ru", parts.port == nil || parts.port == 443,
              parts.user == nil, parts.password == nil, parts.fragment == nil || parts.fragment == "list",
              let root = URLComponents(url: first, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              parts.percentEncodedPath.hasPrefix(root),
              parts.percentEncodedPath.dropFirst(root.count).wholeMatch(of: /(?:[a-z0-9_-]+\/)*/) != nil,
              parts.percentEncodedQuery.map({ $0.wholeMatch(of: /page=[1-9][0-9]{0,3}/) != nil }) ?? true else {
            throw KinopoiskImportError.unavailable
        }
        parts.fragment = nil
        guard let url = parts.url else { throw KinopoiskImportError.unavailable }
        return url
    }

    private func check(_ isCurrent: () -> Bool, _ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        guard ContinuousClock.now < deadline else { throw KinopoiskImportError.unavailable }
    }

    private func readPage(_ url: URL, in web: WKWebView, deadline: ContinuousClock.Instant,
                          isCurrent: () -> Bool) async throws -> [String: Any] {
        try check(isCurrent, deadline)
        expected = url
        navigationError = nil
        committed = false
        activeNavigation = web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 22))
        let pageDeadline = min(deadline, .now.advanced(by: .seconds(25)))
        while ContinuousClock.now < pageDeadline {
            try check(isCurrent, deadline)
            if let navigationError { throw navigationError }
            if committed, let location = web.url, matchesExpected(location) {
                let arguments: [String: Any] = ["path": URLComponents(url: url, resolvingAgainstBaseURL: false)!.percentEncodedPath,
                                                "pageNumber": pageNumber(url) ?? ""]
                let raw: Any?
                do {
                    raw = try await web.callAsyncJavaScript(Self.inspectPage, arguments: arguments, in: nil, contentWorld: .defaultClient)
                } catch {
                    try check(isCurrent, deadline)
                    throw NavigationError.temporary
                }
                try check(isCurrent, deadline)
                if let navigationError { throw navigationError }
                if let state = raw as? [String: Any] {
                    switch state["state"] as? String {
                    case "ready": return state
                    case "pending": break
                    case "limit": throw KinopoiskImportError.limit
                    default: throw KinopoiskImportError.unavailable
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        web.stopLoading()
        throw NavigationError.temporary
    }

    private func pageNumber(_ url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value
    }

    private func matchesExpected(_ url: URL) -> Bool {
        guard let expected else { return false }
        return url.host == "www.kinopoisk.ru" && url.path == expected.path && pageNumber(url) == pageNumber(expected)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let frame = action.targetFrame else { return .cancel }
        guard frame.isMainFrame else { return .allow }
        guard Self.allowsNavigation(url, method: action.request.httpMethod, isRatingsPage: matchesExpected(url)) else {
            navigationError = KinopoiskImportError.unavailable
            return .cancel
        }
        return .allow
    }

    static func allowsNavigation(_ url: URL, method: String?, isRatingsPage: Bool) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            return false
        }
        if isRatingsPage { return url.host == "www.kinopoisk.ru" && method == "GET" }
        // The site's guest page submits its own form to /install before returning to the ratings list.
        switch (url.host, url.path, method) {
        case ("sso.passport.yandex.ru", "/push", "GET"), ("sso.kinopoisk.ru", "/install", "POST"): return true
        default: return false
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse {
            if http.expectedContentLength > Int64(Self.maxBytes) { navigationError = KinopoiskImportError.limit }
            else if (500...599).contains(http.statusCode) { navigationError = NavigationError.temporary }
            else if !(200...399).contains(http.statusCode) { navigationError = KinopoiskImportError.unavailable }
        }
        return navigationError == nil ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        activeNavigation = navigation
        committed = false
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if navigation === activeNavigation { committed = true }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if navigation === activeNavigation, navigationError == nil, (error as NSError).code != NSURLErrorCancelled {
            navigationError = NavigationError.temporary
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { navigationError = NavigationError.temporary }

    private static var contentRules: String {
        var rules = [#"{"trigger":{"url-filter":".*"},"action":{"type":"block"}}"#]
        for domain in ["kinopoisk[.]ru", "yandex[.]ru", "yandex[.]net", "yastatic[.]net", "yastat[.]net"] {
            for prefix in ["^https://", "^https://[^/]*[.]"] {
                rules.append(#"{"trigger":{"url-filter":"\#(prefix)\#(domain)/"},"action":{"type":"ignore-previous-rules"}}"#)
            }
        }
        for host in ["mc", "an", "informer"] {
            rules.append(#"{"trigger":{"url-filter":"^https://\#(host)[.]yandex[.]ru/"},"action":{"type":"block"}}"#)
        }
        return "[" + rules.joined(separator: ",") + "]"
    }

    // Same two public document layouts as the server adapter for cododel/kinopoisk-rates-exporter @ 17e5c78.
    // The isolated content world returns rating rows with public title metadata and the pagination link.
    static let inspectPage = #"""
    const pending = {state: 'pending'}, unavailable = {state: 'unavailable'}, limit = {state: 'limit'};
    const here = new URL(location.href);
    if (here.origin !== 'https://www.kinopoisk.ru' || here.pathname !== path ||
        (here.searchParams.get('page') || '') !== pageNumber) return pending;
    if (document.readyState === 'loading') return pending;
    if (document.querySelector('input[type=password],.smart-captcha,#checkbox-captcha-form,[class*="CheckboxCaptcha"],[class*="AdvancedCaptcha"],[class*="SmartCaptcha"]') ||
        /captcha|вы не робот|проверка браузера/i.test(document.title)) return unavailable;
    const table = document.querySelector('table.ratings, table.js-ratings');
    const list = table || document.querySelector('div.profileFilmsList');
    if (!list) return pending;
    const html = document.documentElement.outerHTML;
    if (html.length > 2097152) return limit;
    const bytes = new TextEncoder().encode(html).length;
    if (bytes > 2097152) return limit;
    const rows = list.querySelectorAll(table ? 'tr.js-rating-item' : 'div.item');
    if (rows.length > 10000) return limit;
    if (!rows.length && list.querySelector('a[href*="/film/"], a[href*="/series/"]')) return unavailable;
    const lines = [];
    const text = node => (node?.textContent || '').trim();
    const csvField = value => {
        const cleaned = value.replace(/\s+/gu, ' ').trim();
        if (cleaned.length > 200) return '';
        return /[",]/.test(cleaned) ? '"' + cleaned.replace(/"/g, '""') + '"' : cleaned;
    };
    for (const row of rows) {
        const titleLink = row.querySelector(table ? 'a.js-tooltip' : 'div.nameRus a');
        const href = titleLink?.getAttribute('href');
        let score = table ? text(row.querySelector('td.rating')) : ['vote','myVote','show_vote']
            .map(css => text(row.querySelector('div.' + css))).find(value => /^\d+$/.test(value));
        if (!table && !score) {
            const script = Array.from(row.querySelectorAll('script')).find(s => s.textContent.includes('ur_data.push'));
            score = script?.textContent.match(/\brating:\s*'([0-9]{1,2})'/)?.[1];
        }
        let title;
        try { title = new URL(href || '', 'https://www.kinopoisk.ru/'); } catch {}
        const match = title?.pathname.match(/^\/(film|series)\/([1-9][0-9]{0,15})\/?$/);
        if (!match || !['https://www.kinopoisk.ru','https://kinopoisk.ru'].includes(title.origin) ||
            title.username || title.password || !/^(?:[1-9]|10)$/.test(score)) {
            lines.push(',,,,,,\r\n');
        } else {
            let original = text(row.querySelector(table ? 'span.gray, span.nameEng' : 'div.nameEng'));
            let year = text(row.querySelector('.year, .releaseYear'));
            const extra = table ? original.match(/^(.*),\s*([0-9]{4})(?:\s*[-–—]\s*(?:[0-9]{4}|\.\.\.|…)?)?$/u) : null;
            if (extra) {
                original = extra[1];
                year ||= extra[2];
            }
            lines.push([csvField(text(titleLink)), csvField(original), csvField(year), score, '',
                        'https://www.kinopoisk.ru/' + match[1] + '/' + match[2] + '/', match[2]].join(',') + '\r\n');
        }
    }
    const pager = document.querySelector('div.paginator, div.navigator');
    let next = '', total = null, lastPage = null;
    if (pager) {
        const links = Array.from(pager.querySelectorAll('a'));
        let forward = links.find(a => a.relList.contains('next') || /^(вперёд|вперед|»)$/i.test(text(a)));
        if (!forward) {
            const current = text(pager.querySelector('.current, .active') || pager.querySelector('ul.list span'));
            if (/^\d+$/.test(current)) {
                forward = links.find(a => text(a) === String(Number(current) + 1));
                if (!forward && links.some(a => /^\d+$/.test(text(a)) && Number(text(a)) > Number(current))) return unavailable;
            }
            else if (links.some(a => /^\d+$/.test(text(a)))) return unavailable;
        }
        if (forward) {
            next = forward.getAttribute('href');
            if (!next || next.length > 1024) return unavailable;
        }
        const count = text(pager.querySelector('.pagesFromTo')).match(/(?:из|of)\s+([\d\s\u00a0]+)$/i);
        if (count) total = Number(count[1].replace(/\s/g,''));
        const lastLink = document.querySelector('link[rel~=last]') || links.find(a => a.relList.contains('last') ||
            /^(?:(?:на )?последняя(?: страница)?|в конец|last(?: page)?)$/i.test(a.getAttribute('aria-label') || a.title || text(a)));
        if (lastLink) {
            try {
                const last = new URL(lastLink.getAttribute('href') || '', here);
                const page = last.search.match(/^\?page=([1-9][0-9]{0,3})$/)?.[1];
                if (last.origin === here.origin && last.pathname === here.pathname && !last.username && !last.password && page)
                    lastPage = Number(page);
            } catch {}
        }
    }
    return {state:'ready', bytes, rows:rows.length, csv:lines.join(''), next, total, lastPage};
    """#
}
#endif
