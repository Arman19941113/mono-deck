#if DEBUG
  import Foundation
  import MonoDeckCore

  final class MockWorkspace {
    let fixture: MockWorkspaceFixture
    var directory: URL { fixture.directory }
    let defaults: UserDefaults
    let initialSelection = Resource.member(
      groupName: "feature-store-pickup", repositoryID: "order-service")
    let suite: String
    private let startsTerminals: Bool
    private(set) var demoSessionIDs = Set<UUID>()

    init(workspace: URL, startsTerminals: Bool = false) throws {
      let fixture = try MockWorkspaceFixture(workspace: workspace)
      self.fixture = fixture
      self.startsTerminals = startsTerminals
      suite = "MonoDeckMock.\(fixture.identifier)"
      guard let defaults = UserDefaults(suiteName: suite) else {
        throw MonoDeckError("mock-unavailable", .couldNotCreateMockPreferences)
      }
      self.defaults = defaults
      defaults.savedWorkspacePath = fixture.root.path
      let selectionKey = "sidebar.\(fixture.root.path).selection"
      if defaults.object(forKey: selectionKey) == nil {
        defaults.set(try JSONEncoder().encode(initialSelection), forKey: selectionKey)
        if startsTerminals {
          defaults.set(
            ["feature-store-pickup"], forKey: "sidebar.\(fixture.root.path).expandedGroups")
        }
      }
      if defaults.string(forKey: "appLanguage") == nil {
        defaults.set(AppLanguage.english.rawValue, forKey: "appLanguage")
      }
      for tool in ExternalTool.builtIn
      where ["codex", "fork", "vscode", "terminal"].contains(tool.id) {
        defaults.set(tool.id, forKey: "tool.\(tool.category)")
      }
    }

    func makeModel() -> AppModel {
      let diagnostics = RepositoryReadDiagnostics.fromEnvironment()
      let model = AppModel(
        defaults: defaults, service: fixture.service,
        installer: InstallationService(
          support: fixture.service.store.support, runner: fixture.service.git.runner,
          home: directory.appending(path: "home"), shell: "/bin/sh", shellArguments: ["-c"],
          directoryBoundary: directory),
        cache: RepositoryDiskCache(
          directory: directory.appending(path: "repository-cache"), diagnostics: diagnostics),
        diagnostics: diagnostics)
      model.mockWorkspace = self
      return model
    }

    func startTerminals(in model: AppModel, record: WorkspaceRecord) async {
      guard startsTerminals else { return }
      let resources = [
        initialSelection,
        .member(groupName: "feature-store-pickup", repositoryID: "inventory-service"),
        .member(groupName: "fix-overselling", repositoryID: "inventory-service"),
        .member(groupName: "fix-overselling", repositoryID: "order-service"),
      ]
      for resource in resources where record.contains(resource) {
        guard !Task.isCancelled, !model.presentation.quitPending, model.workspace.record == record
        else { return }
        guard
          let directory = try? PathSafety.child(
            resource.path, of: record.rootURL, allowMissing: false)
        else { continue }
        // End the session with the demo so a later user command gets its own quit confirmation.
        let process = SwiftTermProcess(
          shell: "/bin/zsh",
          arguments: [
            "-f", "-i", "-c", "print 'Demo task · Ctrl-C to stop'; /bin/sleep 3600; exit",
          ])
        guard
          let session = try? await model.terminal.open(
            in: directory, workspace: record.rootURL, resource: resource, process: process),
          session.process === process
        else { continue }
        demoSessionIDs.insert(session.id)
      }
    }

    func remove() {
      defaults.removePersistentDomain(forName: suite)
      fixture.remove()
    }
  }
#endif
