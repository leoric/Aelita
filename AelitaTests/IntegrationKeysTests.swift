import Foundation
import Testing
@testable import Aelita

@Suite("Integration keys")
struct IntegrationKeysTests {
    @Test("output of Scripts/integration-keys.py is read back, and blank values are nil")
    func decodesPackedKeys() throws {
        // Packed from `REPORT_APP_KEY = abc=1 // note` and a blank TMDB token.
        let packed = try #require(Data(base64Encoded: "AZuW4JFg6MG+8tBz+BWdzOs6Wk0F3kuHw7YE+mSWVYlN4LS03CSqnuy3kTenVN6PrmkJElGRAMKNlD7YRrp32wjL2bLFP6mR7q2bNqE3p+6KWDlwNPw2"))

        #expect(IntegrationKeys.value(.reportAppKey, in: packed) == "abc=1")
        #expect(IntegrationKeys.value(.tmdbReadToken, in: packed) == nil)
        #expect(IntegrationKeys.value(.reportAppKey, in: Data()) == nil)
    }
}
