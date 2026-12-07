import AppKit
import Testing

@testable import MonoDeck
@testable import MonoDeckCore

struct VersionTests {
  @Test func bundledAppAndCLIShareConfiguredVersion() async throws {
    #expect(
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        == MonoDeckVersion.current)
    #expect(
      Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        == MonoDeckVersion.buildNumber)
    let executable = try #require(Bundle.main.url(forResource: "mono-deck", withExtension: nil))
    let result = try await CommandRunner().run(executable.path, ["--version"], timeout: 10)
    #expect(result.status == 0)
    #expect(result.text == MonoDeckVersion.current)
  }

  @Test @MainActor func aboutLinkAndUpdateFeedUseTheEmbeddedRepository() throws {
    let credits = AppDelegate.aboutPanelCredits
    if let repository = MonoDeckVersion.githubRepository {
      try #require(credits.length > 0)
      let link = credits.attribute(.link, at: 0, effectiveRange: nil) as? URL
      #expect(link?.absoluteString == "https://github.com/\(repository)")
    } else {
      #expect(credits.length == 0)
    }
    let feed = MonoDeckVersion.githubRepository.map { "https://github.com/\($0)/releases/latest" }
    #expect(AppUpdateService().releasesURL?.absoluteString == feed)
  }
}
