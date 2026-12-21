import Foundation

struct FavoriteCoordinate: Codable, Identifiable {
    let id: UUID
    var name: String
    let latitude: Double
    let longitude: Double
}

struct LocalFile<Value: Codable> {
    let url: URL

    func load(or fallback: Value) throws -> Value {
        guard FileManager.default.fileExists(atPath: url.path) else { return fallback }
        return try JSONDecoder().decode(Value.self, from: Data(contentsOf: url))
    }

    func save(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}

struct FavoriteDraft: Identifiable {
    let id = UUID()
    let favoriteID: UUID?
    let name: String
    let latitude: Double
    let longitude: Double
}
