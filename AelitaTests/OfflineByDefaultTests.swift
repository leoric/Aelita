import Foundation
import Testing
@testable import Aelita

extension SharedState {
    @Suite struct OfflineByDefaultTests {
        @Test func requestsWithoutAStubNeverLeaveTheMachine() async {
            await #expect(throws: URLError.self) {
                try await AppInfo.urlSession.data(from: URL(string: "https://example.com")!)
            }
        }
    }
}
