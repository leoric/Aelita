import Foundation
import Testing
@testable import Aelita

@Suite("Problem report privacy and validation")
struct ProblemReportTests {
    private let manager = ProblemReportManager.shared

    private func draft(category: ProblemReportCategory = .bug) -> ProblemReportDraft {
        ProblemReportDraft(
            category: category,
            summary: "  It broke  ",
            description: "Steps & details",
            email: "private.person@example.com",
            includeDiagnostics: true
        )
    }

    private func query(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
    }

    @Test("the public GitHub link carries no email or diagnostics", arguments: ProblemReportCategory.allCases)
    func gitHubLinkIsPublicSafe(category: ProblemReportCategory) {
        let url = manager.gitHubIssueURL(for: draft(category: category))
        let expected: Set<String> = category == .feature
            ? ["template", "title", "description"]
            : ["template", "title", "description", "version"]

        // An exact set, so that a newly added field has to be looked at here.
        #expect(Set(query(url).keys) == expected)
        #expect(!url.absoluteString.contains("private.person"))
    }

    @Test("the GitHub link is pre-filled with the trimmed draft")
    func gitHubLinkContents() {
        let items = query(manager.gitHubIssueURL(for: draft()))
        #expect(items["template"] == "bug_report.yml")
        #expect(items["title"] == "Bug: It broke")
        #expect(items["description"] == "Steps & details")
    }

    @Test("snapshot blocks are cut from the log and everything else is kept")
    func stripsSnapshots() {
        let log = """
            [2026-12-24 10:00:00] before
            [2026-12-24 10:00:01] DIAGNOSTIC SNAPSHOT (launch)
            {
              "secretSetting": "value",
              "list": [
                1
              ]
            }
            [2026-12-24 10:00:02] between
            [2026-12-24 10:00:03] DIAGNOSTIC SNAPSHOT (quit)
            { "secretSetting": "value" }
            """

        #expect(manager.stripDiagnosticBlocks(from: log) == """
            [2026-12-24 10:00:00] before
            [2026-12-24 10:00:02] between
            """)
    }

    @Test("account names are hidden in paths")
    func redactsUserNames() {
        let text = "Scan /Users/jane.doe/Music/a.mp3, file:///Users/bob/x and /Users/Shared/y: /Users/bob"
        let expected = "Scan /Users/<user>/Music/a.mp3, file:///Users/<user>/x and /Users/Shared/y: /Users/<user>"

        #expect(ProblemReportManager.redactingUserNames(in: text) == expected)
    }

    @Test("a draft needs a summary, a description and a plausible email")
    func submittable() {
        #expect(manager.isSubmittable(draft()))

        var noSummary = draft()
        noSummary.summary = " \n "
        #expect(!manager.isSubmittable(noSummary))

        var noDescription = draft()
        noDescription.description = ""
        #expect(!manager.isSubmittable(noDescription))

        var badEmail = draft()
        badEmail.email = "person@localhost"
        #expect(!manager.isSubmittable(badEmail))
    }
}
