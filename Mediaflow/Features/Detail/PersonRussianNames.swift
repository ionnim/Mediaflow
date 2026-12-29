import Foundation
import zlib

/// The same CC0 directory as the Spotlight plugin. The rows are sorted by numeric
/// IMDb person ID. Keep the UTF-8 bytes once, without building 188k Swift strings.
nonisolated enum PersonRussianNames {
    // Preferred spellings by the verified IMDb number in the directory.
    private static let preferredSpellings = ["151": "Морган Фриман"]

    private static let directory: Data? = {
        guard let url = Bundle.main.url(forResource: "Wikidata.ru.tsv", withExtension: "gz"),
              let file = gzopen(url.path, "rb") else { return nil }
        defer { gzclose(file) }
        var buffer = [UInt8](repeating: 0, count: 65536)
        var bytes = Data()
        bytes.reserveCapacity(10_000_000)
        while true {
            let count = buffer.withUnsafeMutableBytes { gzread(file, $0.baseAddress, UInt32($0.count)) }
            guard count > 0 else { return count == 0 ? bytes : nil }
            bytes.append(contentsOf: buffer.prefix(Int(count)))
        }
    }()

    // Seerr credits identify people by TMDB alone. Index the same data lazily so
    // opening a cast row never needs a request for each person.
    private static let catalogOffsets: [Int: Int] = {
        guard let directory else { return [:] }
        return directory.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offsets: [Int: Int] = [:]
            var ambiguous = Set<Int>()
            var start = bytes.startIndex
            while start < bytes.endIndex {
                let end = bytes[start...].firstIndex(of: 10) ?? bytes.endIndex
                defer { start = end + 1 }
                let line = bytes[start..<end]
                guard let firstTab = line.firstIndex(of: 9),
                      let secondTab = line[(firstTab + 1)...].firstIndex(of: 9),
                      let id = Int(String(decoding: line[(firstTab + 1)..<secondTab], as: UTF8.self))
                else { continue }
                if offsets.updateValue(start, forKey: id) != nil { ambiguous.insert(id) }
            }
            for id in ambiguous { offsets.removeValue(forKey: id) }
            return offsets
        }
    }()

    @MainActor
    static func preferred(
        people: [LibraryPerson], catalog: PersonProviderIDs? = nil, catalogBirthday: String? = nil,
        spotlightName: ((LibraryPerson) async -> String?)? = nil
    ) async -> String? {
        for person in people {
            guard !Task.isCancelled else { return nil }
            if let name = await lookup(person.identity, birthday: person.birthDate) { return name }
        }
        if let catalog, !Task.isCancelled, let name = await lookupCatalog(catalog, birthday: catalogBirthday) {
            return name
        }
        if let spotlightName {
            for person in people {
                guard !Task.isCancelled else { return nil }
                if let name = await spotlightName(person) { return name }
            }
        }
        return nil
    }

    @concurrent static func lookup(_ ids: PersonProviderIDs, birthday: String?) async -> String? {
        guard let imdb = ids.imdbID.flatMap(Int.init), let tmdb = ids.tmdbID,
              let data = directory else { return nil }
        var low = data.startIndex
        var high = data.endIndex
        while low < high {
            var start = low + (high - low) / 2
            while start > low && data[start - 1] != 10 { start -= 1 }
            let end = data[start...].firstIndex(of: 10) ?? data.endIndex
            let fields = rowFields(in: data, from: start, to: end)
            guard fields.count == 4, let id = Int(fields[0]) else { return nil }
            if id < imdb { low = end + 1 }
            else if id > imdb { high = start }
            else {
                guard Int(fields[1]) == tmdb else { return nil }
                return spelling(fields, birthday: birthday)
            }
        }
        return nil
    }

    // Only use a single provider ID when it came directly from Seerr. When
    // Seerr also supplied an IMDb ID, require it to agree with the snapshot.
    @concurrent private static func lookupCatalog(_ ids: PersonProviderIDs, birthday: String?) async -> String? {
        if ids.imdbID != nil { return await lookup(ids, birthday: birthday) }
        guard let id = ids.tmdbID, let start = catalogOffsets[id], let data = directory else { return nil }
        let end = data[start...].firstIndex(of: 10) ?? data.endIndex
        return spelling(rowFields(in: data, from: start, to: end), birthday: birthday)
    }

    private static func rowFields(in data: Data, from start: Int, to end: Int) -> [Substring] {
        String(decoding: data[start..<end], as: UTF8.self).split(separator: "\t", omittingEmptySubsequences: false)
    }

    private static func spelling(_ fields: [Substring], birthday: String?) -> String? {
        guard fields.count == 4 else { return nil }
        if let birthday, !fields[2].isEmpty, fields[2] != birthday.prefix(10) { return nil }
        return preferredSpellings[String(fields[0])] ?? String(fields[3])
    }
}
