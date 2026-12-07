import CryptoKit
import Foundation

public struct AppUpdate: Sendable {
  public let version: String
  public let releaseURL: URL
  public let asset: Asset

  public struct Asset: Decodable, Sendable {
    public let name: String
    public let size: Int64
    public let browserDownloadURL: URL
    public let digest: String?

    enum CodingKeys: String, CodingKey {
      case name, size, digest
      case browserDownloadURL = "browser_download_url"
    }
  }
}

public enum AppUpdateDownloadProgress: Sendable {
  case downloading(receivedBytes: Int64, totalBytes: Int64)
  case verifying
}

public struct AppUpdateService: Sendable {
  public var releasesURL: URL? { repositoryURL?.appending(path: "releases/latest") }
  private let repositoryURL: URL?
  private let session: URLSession
  private let cacheDirectory: URL

  public init(session: URLSession = .shared, cacheDirectory: URL? = nil) {
    self.init(
      session: session, cacheDirectory: cacheDirectory, repository: MonoDeckVersion.githubRepository
    )
  }

  init(session: URLSession = .shared, cacheDirectory: URL? = nil, repository: String?) {
    self.repositoryURL = repository.flatMap { URL(string: "https://github.com/\($0)") }
    self.session = session
    self.cacheDirectory =
      cacheDirectory
      ?? URL.cachesDirectory.appending(
        path: "fun.armantang.MonoDeck/Updates", directoryHint: .isDirectory)
  }

  public func check(currentVersion: String = MonoDeckVersion.current) async throws -> AppUpdate? {
    guard let releasesURL else { return nil }
    let (data, response) = try await releaseData(
      at: releasesURL.appending(path: "download/MonoDeck-update.json"),
      accept: "application/json", currentVersion: currentVersion)
    // Releases published before the update manifest still use GitHub's API.
    if (response as? HTTPURLResponse)?.statusCode == 404 {
      let (legacyData, legacyResponse) = try await releaseData(
        at: URL(string: "https://api.github.com/repos\(releasesURL.path)")!,
        accept: "application/vnd.github+json", currentVersion: currentVersion)
      try validate(legacyResponse)
      return try update(from: legacyData, currentVersion: currentVersion)
    }
    try validate(response)
    return try update(from: data, currentVersion: currentVersion)
  }

  public func download(
    _ update: AppUpdate,
    progress: @escaping @Sendable (AppUpdateDownloadProgress) -> Void = { _ in }
  ) async throws -> URL {
    var request = URLRequest(url: update.asset.browserDownloadURL)
    request.timeoutInterval = 60
    let delegate = AppUpdateDownloadDelegate(totalBytes: update.asset.size, progress: progress)
    let (temporary, response) = try await delegate.download(
      request, configuration: session.configuration)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try Task.checkCancellation()
    try validate(response)
    progress(.verifying)
    return try cacheDownload(at: temporary, asset: update.asset)
  }

  public func discardDownload(at url: URL) {
    let directory = url.deletingLastPathComponent()
    guard
      PathSafety.canonical(directory.deletingLastPathComponent()).path
        == PathSafety.canonical(cacheDirectory).path,
      UUID(uuidString: directory.lastPathComponent) != nil
    else { return }
    try? FileManager.default.removeItem(at: directory)
  }

  func cacheDownload(at temporary: URL, asset: AppUpdate.Asset) throws -> URL {
    try verifyDownload(at: temporary, asset: asset)
    try Task.checkCancellation()
    try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    let directory = cacheDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
      let destination = directory.appendingPathComponent(asset.name)
      try FileManager.default.moveItem(at: temporary, to: destination)
      try Task.checkCancellation()
      return destination
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  func update(from data: Data, currentVersion: String) throws -> AppUpdate? {
    guard let repositoryPath = repositoryURL?.path else { return nil }
    let release = try JSONDecoder().decode(Release.self, from: data)
    guard !release.draft, !release.prerelease else { return nil }
    let version =
      release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
    let available = try versionComponents(version)
    let installed = try versionComponents(currentVersion)
    guard installed.lexicographicallyPrecedes(available) else { return nil }
    let filename = "MonoDeck-\(version)-arm64.dmg"
    guard let asset = release.assets.first(where: { $0.name == filename }), asset.size > 0,
      matchesReleaseURL(
        asset.browserDownloadURL, repositoryPath: repositoryPath,
        suffix: "/releases/download/\(release.tagName)/\(filename)"),
      matchesReleaseURL(
        release.htmlURL, repositoryPath: repositoryPath, suffix: "/releases/tag/\(release.tagName)")
    else {
      throw MonoDeckError(
        "update-asset-unavailable", .latestReleaseHasNoCompatibleMonoDeckInstaller)
    }
    return AppUpdate(version: version, releaseURL: release.htmlURL, asset: asset)
  }

  private func matchesReleaseURL(_ url: URL, repositoryPath: String, suffix: String) -> Bool {
    let path = url.path
    guard url.scheme == "https", url.host == "github.com", path.hasSuffix(suffix) else {
      return false
    }
    // GitHub treats only the ASCII owner and repository names as case-insensitive here.
    let repository = path.dropLast(suffix.count)
    return repository.allSatisfy(\.isASCII)
      && repository.lowercased() == repositoryPath.lowercased()
  }

  func verifyDownload(at url: URL, asset: AppUpdate.Asset) throws {
    let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
    guard size?.int64Value == asset.size else {
      throw MonoDeckError("update-integrity-failed", .downloadedInstallerIsIncompletePleaseTryAgain)
    }
    guard let digest = asset.digest else { return }
    let parts = digest.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0] == "sha256", parts[1].count == 64,
      parts[1].allSatisfy({ $0.isASCII && $0.isHexDigit })
    else {
      throw MonoDeckError("update-integrity-failed", .releaseContainsUnsupportedInstallerChecksum)
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
      try Task.checkCancellation()
      hash.update(data: chunk)
    }
    let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
    guard actual == parts[1].lowercased() else {
      throw MonoDeckError("update-integrity-failed", .installerChecksumDoesNotMatchPleaseTryAgain)
    }
  }

  private func releaseData(at url: URL, accept: String, currentVersion: String) async throws -> (
    Data, URLResponse
  ) {
    try Task.checkCancellation()
    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 30
    request.setValue(accept, forHTTPHeaderField: "Accept")
    request.setValue("MonoDeck/\(currentVersion)", forHTTPHeaderField: "User-Agent")
    let (data, response) = try await session.data(for: request)
    try Task.checkCancellation()
    return (data, response)
  }

  private func validate(_ response: URLResponse) throws {
    guard let http = response as? HTTPURLResponse else {
      throw MonoDeckError("update-request-failed", .githubReturnedInvalidResponse)
    }
    guard http.statusCode == 200 else {
      throw MonoDeckError(
        "update-request-failed", .githubRequestFailedHTTPPleaseTryAgainLater(Int(http.statusCode)))
    }
  }

  private func versionComponents(_ version: String) throws -> [UInt64] {
    let parts = version.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...3).contains(parts.count),
      parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) })
    else {
      throw MonoDeckError("update-version-invalid", .releaseVersionCouldNotBeCompared)
    }
    let values = parts.compactMap { UInt64($0) }
    guard values.count == parts.count else {
      throw MonoDeckError("update-version-invalid", .releaseVersionCouldNotBeCompared)
    }
    return values + Array(repeating: 0, count: 3 - values.count)
  }

  private struct Release: Decodable {
    let tagName: String
    let htmlURL: URL
    let draft: Bool
    let prerelease: Bool
    let assets: [AppUpdate.Asset]

    enum CodingKeys: String, CodingKey {
      case draft, prerelease, assets
      case tagName = "tag_name"
      case htmlURL = "html_url"
    }
  }
}

private final class AppUpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate,
  @unchecked Sendable
{
  private typealias Download = (URL, URLResponse)
  private let totalBytes: Int64
  private let progress: @Sendable (AppUpdateDownloadProgress) -> Void
  private let lock = NSLock()
  private var lastReport: ContinuousClock.Instant?
  private var task: URLSessionDownloadTask?
  private var continuation: CheckedContinuation<Download, Error>?
  private var result: Result<Download, Error>?
  private var cancelled = false

  init(totalBytes: Int64, progress: @escaping @Sendable (AppUpdateDownloadProgress) -> Void) {
    self.totalBytes = totalBytes
    self.progress = progress
  }

  func download(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> (
    URL, URLResponse
  ) {
    // The async URLSession convenience method suppresses download delegate callbacks.
    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        let task = session.downloadTask(with: request)
        let cancelled = lock.withLock {
          self.task = task
          self.continuation = continuation
          return self.cancelled
        }
        if cancelled { task.cancel() } else { task.resume() }
      }
    } onCancel: {
      let task = self.lock.withLock {
        self.cancelled = true
        return self.task
      }
      task?.cancel()
    }
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) {
    let now = ContinuousClock.now
    let shouldReport = lock.withLock {
      if let lastReport, now - lastReport < .milliseconds(100), totalBytesWritten < totalBytes {
        return false
      }
      lastReport = now
      return true
    }
    if shouldReport {
      progress(.downloading(receivedBytes: totalBytesWritten, totalBytes: totalBytes))
    }
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    let result = Result<Download, Error> {
      guard let response = downloadTask.response else { throw URLError(.badServerResponse) }
      let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      // URLSession removes its file when this callback returns; retain it for async verification.
      try FileManager.default.moveItem(at: location, to: temporary)
      return (temporary, response)
    }
    lock.withLock { self.result = result }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let (continuation, result) = lock.withLock {
      let values = (self.continuation, self.result)
      self.continuation = nil
      self.result = nil
      self.task = nil
      return values
    }
    if let error {
      if case .success((let temporary, _)) = result {
        try? FileManager.default.removeItem(at: temporary)
      }
      continuation?.resume(throwing: error)
    } else {
      continuation?.resume(with: result ?? .failure(URLError(.unknown)))
    }
  }
}
