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

    init(workspace: URL) throws {
      let fixture = try MockWorkspaceFixture(workspace: workspace)
      self.fixture = fixture
      suite = "MonoDeckMock.\(fixture.identifier)"
      guard let defaults = UserDefaults(suiteName: suite) else {
        throw MonoDeckError("mock-unavailable", .couldNotCreateMockPreferences)
      }
      self.defaults = defaults
      defaults.savedWorkspacePath = fixture.root.path
      let selectionKey = "sidebar.\(fixture.root.path).selection"
      if defaults.object(forKey: selectionKey) == nil {
        defaults.set(try JSONEncoder().encode(initialSelection), forKey: selectionKey)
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

    func remove() {
      defaults.removePersistentDomain(forName: suite)
      fixture.remove()
    }
  }
#endif
