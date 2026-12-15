import Foundation

extension Git {
  func ensureIgnore(_ names: [String], at root: URL, cancellable: Bool = true) async throws -> Bool
  {
    do { return try await updateIgnore(names, at: root, cancellable: cancellable) } catch let error
      as MonoDeckError
      where ["cancelled", "ignore-write-failed", "ignore-unavailable"].contains(error.code)
    { throw error } catch {
      throw MonoDeckError(
        "ignore-unavailable", .couldNotCheckGitignore(MonoDeckError.wrap(error).userMessage))
    }
  }

  func hasPendingRepositoryIgnoreRules(_ repositoryIDs: [String], at root: URL) async throws -> Bool
  {
    // A failed automatic commit leaves .gitignore staged, but users can also stage unrelated edits.
    guard try await workspaceFilesHaveStagedChanges([".gitignore"], at: root) else { return false }
    let blob = try await run(
      ["rev-parse", "--verify", "--quiet", "HEAD:.gitignore"], at: root, allowFailure: true,
      cancellable: false)
    guard blob.status == 0 || blob.status == 1 else {
      throw MonoDeckError("git-failed", .couldNotCheckGitignoreRules)
    }
    let missing: [String]
    if blob.status == 0 {
      let committed = try await run(["cat-file", "blob", blob.text], at: root, cancellable: false)
        .stdout
      missing = try await directoriesMissingIgnoreRules(
        repositoryIDs, contents: committed, cancellable: false)
    } else {
      missing = repositoryIDs
    }
    // The automatic commit stages the working copy, so check that it still supplies a missing rule.
    guard !missing.isEmpty,
      let pending = try workspaceIgnoreContents(at: root.appending(path: ".gitignore"))
    else { return false }
    return try await directoriesMissingIgnoreRules(missing, contents: pending, cancellable: false)
      .count < missing.count
  }

  func checkRepositoryIgnoreCommit(_ repositoryID: String, at root: URL) async throws {
    guard try await checkedOutLocalBranchRef(at: root) == nil else { return }
    let file = root.appending(path: ".gitignore")
    guard let contents = try workspaceIgnoreContents(at: file),
      try await workspaceFilesNeedCommit([".gitignore"], at: root) == false,
      try await directoriesMissingIgnoreRules([repositoryID], contents: contents).isEmpty
    else {
      throw MonoDeckError("workspace-branch-required", .workspaceCommitRequiresLocalBranch)
    }
  }

  func checkRootCommit(_ oid: String, repositoryIDs: [String], at root: URL) async throws {
    let paths = ["repositories", "worktrees"] + repositoryIDs
    let tracked = try await run(
      ["ls-tree", "-r", "--name-only", "-z", oid, "--"] + paths, at: root)
    guard tracked.stdout.isEmpty else {
      throw MonoDeckError("path-conflict", .groupCommitTracksReservedResourcePath)
    }
    let entry = try await run(["ls-tree", oid, "--", ".gitignore"], at: root).text
    guard entry.hasPrefix("100644 ") || entry.hasPrefix("100755 ") else {
      throw MonoDeckError(
        "workspace-ignore-required", .commitRegularWorkspaceGitignoreBeforeCreatingGroup)
    }
    let contents = try await run(["show", "\(oid):.gitignore"], at: root).stdout
    let missing = try await directoriesMissingIgnoreRules(paths, contents: contents)
    guard missing.isEmpty else {
      throw MonoDeckError(
        "workspace-ignore-required",
        .commitWorkspaceGitignoreBeforeCreatingGroupMissing(
          missing.map { "/\($0)/" }.joined(separator: ", ")))
    }
  }

  private func updateIgnore(_ names: [String], at root: URL, cancellable: Bool) async throws -> Bool
  {
    let file = root.appending(path: ".gitignore")
    var data =
      try workspaceIgnoreContents(at: file)
      ?? Data((Self.defaultWorkspaceIgnoreRules + "\n\n").utf8)
    let missing = try await directoriesMissingIgnoreRules(
      names, contents: data, cancellable: cancellable)
    guard !missing.isEmpty else { return false }
    var section = Data("# mono-deck\n".utf8)
    let lines = data.split(separator: 10, omittingEmptySubsequences: false)
    if let header = lines.firstIndex(where: {
      $0.elementsEqual("# mono-deck".utf8) || $0.elementsEqual("# mono-deck\r".utf8)
    }) {
      let start = lines[header].startIndex
      let end =
        lines.dropFirst(header + 1).first(where: { $0.first == 35 })?.startIndex ?? data.endIndex
      section = data.subdata(in: start..<end)
      data.removeSubrange(start..<end)
    }
    // Keep the MonoDeck section last so later negations cannot override new rules.
    if !data.isEmpty && data.last != 10 { data.append(10) }
    data.append(section)
    if data.last != 10 { data.append(10) }
    data.append(Data(missing.map { "/\($0)/\n" }.joined().utf8))
    do { try data.write(to: file, options: .atomic) } catch {
      throw MonoDeckError(
        "ignore-write-failed", .couldNotUpdateGitignore(MonoDeckError.wrap(error).userMessage))
    }
    return true
  }

  private func workspaceIgnoreContents(at file: URL) throws -> Data? {
    guard PathSafety.exists(file) else { return nil }
    let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
    guard attrs[.type] as? FileAttributeType == .typeRegular,
      FileManager.default.isReadableFile(atPath: file.path),
      FileManager.default.isWritableFile(atPath: file.path)
    else { throw MonoDeckError("ignore-unavailable", .gitignoreMustBeReadableWritableRegularFile) }
    return try Data(contentsOf: file)
  }

  func directoriesMissingIgnoreRules(_ names: [String], contents: Data, cancellable: Bool = true)
    async throws -> [String]
  {
    guard !names.isEmpty else { return [] }
    let temp = FileManager.default.temporaryDirectory.appending(
      path: "mono-deck-ignore-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temp) }
    _ = try await run(
      ["-c", "init.templateDir=", "init", "--quiet"], at: temp, cancellable: cancellable)
    try contents.write(to: temp.appending(path: ".gitignore"))
    let input = Data((names.map { "\($0)/" }.joined(separator: "\0") + "\0").utf8)
    let output = try await run(
      ["-c", "core.excludesFile=/dev/null", "check-ignore", "--no-index", "--stdin", "-z"],
      at: temp, allowFailure: true, cancellable: cancellable, input: input)
    guard output.status == 0 || output.status == 1 else {
      throw MonoDeckError("git-failed", .couldNotCheckGitignoreRules)
    }
    let ignored = Set(output.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    return names.filter { !ignored.contains("\($0)/") }
  }

  private static let defaultWorkspaceIgnoreRules = """
    # Logs
    logs
    *.log
    npm-debug.log*
    yarn-debug.log*
    yarn-error.log*
    pnpm-debug.log*
    lerna-debug.log*

    node_modules
    dist
    dist-ssr
    *.local

    # Editor directories and files
    .vscode/*
    !.vscode/extensions.json
    .idea
    .DS_Store
    *.suo
    *.ntvs*
    *.njsproj
    *.sln
    *.sw?
    """
}
