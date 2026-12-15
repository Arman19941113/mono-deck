import ArgumentParser
import MonoDeckCore

struct Group: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Manage worktree groups and their members.",
    subcommands: [List.self, Create.self, Edit.self, Delete.self, Member.self])

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "List group roots and member worktrees with their inspection results.",
      discussion:
        "Use --json to see each worktree's HEAD and whether it has local changes. MonoDeck checks the group root and each member separately."
    )
    @OptionGroup var options: Options
    func run() async throws {
      try await options.list(.worktrees, command: "group.list")
    }
  }

  struct Create: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Create a worktree group from selected repositories.",
      discussion:
        "The group must not already exist. Uses local Git refs without fetching. Use group member add to extend an existing group."
    )
    @OptionGroup var options: Options
    @OptionGroup var mutation: MutationOptions
    @Argument(
      help: ArgumentHelp(
        "The group name used for its directory and identity.", valueName: "group-name"))
    var groupName: String
    @Option(
      name: .customLong("branch"),
      help: ArgumentHelp(
        "The initial branch for the group root and members, also used for future members. Defaults to the group name; allows '/' and cannot be changed after creation.",
        valueName: "branch-name")) var branchName: String?
    @Option(
      name: .customLong("repo"), parsing: .singleValue,
      help: ArgumentHelp(
        "Specify at least one repository ID. Repeat --repo for each additional repository.",
        valueName: "repository-id"))
    var repositoryIDs: [String] = []
    func validate() throws {
      guard !repositoryIDs.isEmpty else {
        throw ValidationError("At least one --repo is required.")
      }
    }
    func run() async throws {
      let service = WorkspaceService()
      let root = try await options.root(service)
      finish(
        await service.createGroup(
          groupName, branchName: branchName, repositoryIDs: repositoryIDs, at: root,
          dryRun: mutation.dryRun, progress: reportProgress), json: options.json)
    }
  }

  struct Edit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Choose which repositories have worktrees in an existing group.",
      discussion: """
        Pass --repo once for each repository to keep or add. Use --clear-members to remove all members. Both forms keep the group root and name.

        For each omitted member, MonoDeck permanently deletes its worktree, including ignored files, and its current local branch, if any.
        """
    )
    @OptionGroup var options: Options
    @OptionGroup var mutation: MutationOptions
    @Argument(
      help: ArgumentHelp("The name of the worktree group to edit.", valueName: "group-name"))
    var groupName: String
    @Option(
      name: .customLong("repo"), parsing: .singleValue,
      help: ArgumentHelp("A repository ID to include in the group.", valueName: "repository-id"))
    var repositoryIDs: [String] = []
    @Flag(
      help: "Delete all member worktrees and their current local branches. Keep the group root.")
    var clearMembers = false
    func validate() throws {
      guard clearMembers == repositoryIDs.isEmpty else {
        throw ValidationError("Specify either one or more --repo options or --clear-members.")
      }
    }
    func run() async throws {
      let service = WorkspaceService()
      let root = try await options.root(service)
      await runMutation(
        options: options, mutation: mutation,
        preview: await service.editGroup(
          groupName, repositoryIDs: repositoryIDs, at: root, dryRun: true),
        execute: { authorization in
          await service.editGroup(
            groupName, repositoryIDs: repositoryIDs, at: root, authorization: authorization,
            progress: reportProgress)
        })
    }
  }

  struct Delete: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Delete a worktree group, its worktrees, and their current local branches.",
      discussion: """
        This permanently removes the entire group directory, including ignored files and independent Git repositories inside it.

        Use --dry-run to review the targets and risks. With --yes, MonoDeck determines the current targets under the workspace lock and skips the preview of local changes and risks.
        """
    )
    @OptionGroup var options: Options
    @OptionGroup var mutation: MutationOptions
    @Argument(help: ArgumentHelp("The group to delete.", valueName: "group-name")) var groupName:
      String
    func run() async throws {
      try await runDeletion(.group(groupName), options: options, mutation: mutation)
    }
  }

  struct Member: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Add or delete individual worktrees in a group.",
      subcommands: [Add.self, Delete.self])
    struct Add: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Add missing worktrees to an existing group.")
      @OptionGroup var options: Options
      @OptionGroup var mutation: MutationOptions
      @Argument(help: ArgumentHelp("The existing group name.", valueName: "group-name"))
      var groupName: String
      @Argument(
        help: ArgumentHelp("One or more repository IDs to add.", valueName: "repository-id"))
      var repositoryIDs: [String] = []
      func validate() throws {
        guard !repositoryIDs.isEmpty else {
          throw ValidationError("At least one repository ID is required.")
        }
      }
      func run() async throws {
        let service = WorkspaceService()
        let root = try await options.root(service)
        finish(
          await service.addGroupMembers(
            groupName, repositoryIDs: repositoryIDs, at: root, dryRun: mutation.dryRun,
            progress: reportProgress), json: options.json)
      }
    }
    struct Delete: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        abstract:
          "Delete member worktrees and their current local branches, keeping the group root.",
        discussion:
          "This permanently removes all files in the selected worktrees, including ignored files. Use --dry-run to review the targets and risks."
      )
      @OptionGroup var options: Options
      @OptionGroup var mutation: MutationOptions
      @Argument(help: ArgumentHelp("The existing group name.", valueName: "group-name"))
      var groupName: String
      @Argument(
        help: ArgumentHelp(
          "One or more repository IDs to remove from the group.", valueName: "repository-id"))
      var repositoryIDs: [String] = []
      func validate() throws {
        guard !repositoryIDs.isEmpty else {
          throw ValidationError("At least one repository ID is required.")
        }
      }
      func run() async throws {
        try await runDeletion(
          .members(groupName: groupName, repositoryIDs: repositoryIDs),
          options: options, mutation: mutation)
      }
    }
  }
}
