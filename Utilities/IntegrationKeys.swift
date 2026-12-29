import Foundation

// Secrets packed by Scripts/integration-keys.py: a version byte, a random 32-byte mask, then a JSON object
// XORed with that mask. This is obfuscation, not protection.
enum IntegrationKeys {
    enum Name: String {
        case tmdbReadToken = "TMDB_READ_ACCESS_TOKEN"
        case reportAppKey = "REPORT_APP_KEY"
    }

    private static let version: UInt8 = 1
    private static let maskLength = 32

    private static let packed: Data? = Bundle.main
        .url(forResource: "IntegrationKeys", withExtension: "bin")
        .flatMap { try? Data(contentsOf: $0) }

    static func value(_ name: Name) -> String? {
        packed.flatMap { value(name, in: $0) }
    }

    static func value(_ name: Name, in packed: Data) -> String? {
        guard packed.count > 1 + maskLength, packed.first == version else { return nil }
        let mask = Array(packed.dropFirst().prefix(maskLength))
        let body = Data(packed.dropFirst(1 + maskLength).enumerated().map { $0.element ^ mask[$0.offset % maskLength] })
        guard let values = try? JSONDecoder().decode([String: String].self, from: body),
              let value = values[name.rawValue], !value.isEmpty
        else { return nil }
        return value
    }
}
