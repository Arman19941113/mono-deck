import ArgumentParser
import MonoDeckCore

struct Repo: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Manage registered repositories.",
    subcommands: [List.self, Add.self, Delete.self])
  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "List registered repositories with their inspection results.",
      discussion:
        "Use --json to see each repository's HEAD and whether it has local changes. A successful inspection can still report a dirty worktree."
    )
    @OptionGroup var options: Options
    func run() async throws {
      try await options.list(.repositories, command: "repo.list")
    }
  }
  struct Add: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Clone and register a remote repository.",
      discussion: """
        Use an HTTPS, SSH, or SCP-style Git URL. For an existing repository, omit --display-name or repeat the name set at registration.

        MonoDeck may automatically commit the entire workspace .gitignore file, including your edits, even if the repository is already registered.
        """
    )
    @OptionGroup var options: Options
    @OptionGroup var mutation: MutationOptions
    @Argument var url: String
    @Option(
      name: .customLong("display-name"),
      help: ArgumentHelp(
        "An optional display name, independent of the repository ID.", valueName: "display-name"))
    var displayNameOverride: String?
    func run() async throws {
      let service = WorkspaceService()
      let root = try await options.root(service)
      let repository = Repository(url: url, displayNameOverride: displayNameOverride)
      await runMutation(
        options: options, mutation: mutation,
        preview: await service.addRepository(repository, at: root, dryRun: true),
        execute: { _ in
          await service.addRepository(repository, at: root, progress: reportProgress)
        })
    }
  }
  struct Delete: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract:
        "Permanently delete the repository's managed worktrees in groups and their current local branches, then move its local clone to Trash."
    )
    @OptionGroup var options: Options
    @OptionGroup var mutation: MutationOptions
    @Argument(
      help: ArgumentHelp(
        "The repository ID, independent of its display name.", valueName: "repository-id"))
    var repositoryID: String
    func run() async throws {
      try await runDeletion(.repository(repositoryID), options: options, mutation: mutation)
    }
  }
}
