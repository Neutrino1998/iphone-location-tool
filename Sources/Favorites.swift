import Foundation

struct FavoriteCoordinate: Codable, Identifiable {
    let id: UUID
    var name: String
    let latitude: Double
    let longitude: Double
}

struct FavoritesFile {
    let url: URL

    func load() throws -> [FavoriteCoordinate] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([FavoriteCoordinate].self, from: Data(contentsOf: url))
    }

    func save(_ favorites: [FavoriteCoordinate]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(favorites).write(to: url, options: .atomic)
    }
}

struct FavoriteDraft: Identifiable {
    let id = UUID()
    let favoriteID: UUID?
    let name: String
    let latitude: Double
    let longitude: Double
}
