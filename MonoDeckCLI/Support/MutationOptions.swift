import ArgumentParser
import Darwin
import MonoDeckCore

struct MutationOptions: ParsableArguments {
  @Flag(
    help: "Check local prerequisites and show the plan without making changes. Overrides --yes.")
  var dryRun = false
  @Flag(
    help:
      "Authorize deletions for this run without prompting. Targets may differ from an earlier dry run. Safety checks still apply."
  )
  var yes = false
}

func runDeletion(_ request: DeleteRequest, options: Options, mutation: MutationOptions) async throws
  -> Never
{
  let service = WorkspaceService()
  let root = try await options.root(service)
  if case .group = request, mutation.yes, !mutation.dryRun {
    finish(
      await service.delete(
        request, at: root, confirmCurrentTargets: true, progress: reportProgress),
      json: options.json)
  }
  await runMutation(
    options: options, mutation: mutation,
    preview: await service.delete(request, at: root, dryRun: true),
    execute: { authorization in
      await service.delete(
        request, at: root, authorization: authorization, progress: reportProgress)
    })
}

func runMutation(
  options: Options, mutation: MutationOptions,
  preview: OperationResult,
  execute: ([DeletionTarget]?) async -> OperationResult
) async -> Never {
  var result = preview
  result.dryRun = mutation.dryRun
  guard result.status == .success, !mutation.dryRun else { finish(result, json: options.json) }
  let targets = result.plan?.deletions ?? []
  let needsConfirmation = !targets.isEmpty && !mutation.yes
  if needsConfirmation, options.json || isatty(STDIN_FILENO) != 1 {
    result.status = .confirmationRequired
    result.reasonCode = "confirmation-required"
    finish(result, json: options.json)
  }
  guard !needsConfirmation || confirm(targets), !Task.isCancelled else {
    result.status = .cancelled
    result.reasonCode = "cancelled"
    finish(result, json: options.json)
  }
  finish(await execute(result.plan?.deletions), json: options.json)
}
