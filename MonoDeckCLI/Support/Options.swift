import ArgumentParser
import Foundation
import MonoDeckCore

struct Options: ParsableArguments {
  @Option(name: .long, help: "An existing workspace root.") var workspace: String?
  @Flag(name: .long, help: "Write one final JSON document to stdout.") var json = false

  func list(_ scope: InspectionScope, command: String) async throws -> Never {
    let service = WorkspaceService()
    var result = await service.inspect(try await root(service), scope: scope)
    result.command = command
    result.items.removeAll { $0.resource.kind == .workspace && $0.status != .failed }
    if result.reasonCode == nil { result.summarize() }
    finish(result, json: json)
  }

  func root(_ service: WorkspaceService) async throws -> URL {
    try await service.store.locate(
      explicit: workspace, cwd: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
  }
}
