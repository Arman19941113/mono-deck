import MonoDeckCore
import SwiftUI

struct TerminalPane: View {
  let terminal: TerminalModel
  let workspace: WorkspaceModel
  let presentation: OperationPresentation
  let resource: Resource
  let context: UUID
  var canStart: @MainActor () -> Bool
  private enum OpenRequest { case automatic, manual }
  @State private var openRequest: OpenRequest? = .automatic
  @State private var connectionError: String?

  var body: some View {
    let startAllowed = canStart()
    Group {
      if let connectionError {
        failure(connectionError)
      } else if workspace.contextID == context, let root = workspace.record?.rootURL,
        let layout = terminal.tab(in: root, for: resource)?.layout
      {
        panes(layout, focused: layout.focused, hasSplit: false)
      } else if openRequest == nil {
        GitBrowserEmptyState(
          title: text.string(.terminalOpen), icon: "EmptyTerminal", action: requestConnection
        ).disabled(!startAllowed)
      } else {
        ProgressView().controlSize(.small)
          .accessibilityLabel(text.string(.terminalConnecting))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .task(id: openRequest != nil && startAllowed) {
      guard let openRequest, !Task.isCancelled, workspace.contextID == context,
        workspace.selection == resource, let root = workspace.record?.rootURL
      else { return }
      if openRequest == .automatic, terminal.tab(in: root, for: resource) != nil {
        self.openRequest = nil
      } else if startAllowed {
        await connect(in: root)
      }
    }
  }

  private var text: InterfaceText { workspace.text }

  private func panes(
    _ layout: TerminalLayout, focused: TerminalModel.Session, hasSplit: Bool
  ) -> AnyView {
    switch layout {
    case .pane(let session):
      return AnyView(pane(session, focused: session === focused, hasSplit: hasSplit).id(session.id))
    case .split(let divider, let first, let second):
      let axis: KeyPath<CGSize, CGFloat> = divider.direction == .right ? \.width : \.height
      return AnyView(
        TerminalSplitView(
          divider: divider,
          first: panes(first, focused: focused, hasSplit: true),
          second: panes(second, focused: focused, hasSplit: true),
          firstMinimum: first.minimumSize[keyPath: axis],
          secondMinimum: second.minimumSize[keyPath: axis]
        ).id(ObjectIdentifier(divider)))
    }
  }

  @ViewBuilder private func pane(
    _ session: TerminalModel.Session, focused: Bool, hasSplit: Bool
  ) -> some View {
    if case .failed(let reason) = session.exit, !session.isEnding {
      failure(reason, session: session)
    } else {
      TerminalProcessView(
        session: session, text: text, isFocused: focused, hasSplit: hasSplit,
        enabled: canStart() && !session.isEnding,
        split: { direction in changePanes { try terminal.split(session, toward: direction) } },
        close: { close(session) }
      )
      .accessibilityIdentifier("embeddedTerminal")
    }
  }

  private func failure(_ description: String, session: TerminalModel.Session? = nil) -> some View {
    ContentUnavailableView {
      Label(text.string(.terminalCannotStart), systemImage: "terminal")
    } description: {
      Text(description).textSelection(.enabled)
    } actions: {
      if let session {
        Button(text.string(.uiRetry)) { changePanes { try terminal.retry(session) } }
          .disabled(!canStart())
        Button(text.string(.terminalClosePane)) { close(session) }.disabled(!canStart())
      } else {
        Button(text.string(.uiRetry), action: requestConnection).disabled(!canStart())
      }
    }
  }

  private func changePanes(_ action: () throws -> Void) {
    guard openingIsCurrent() else { return }
    do {
      try action()
    } catch {
      guard !(error is CancellationError) else { return }
      presentation.enqueueActionError(
        error, title: text.string(.terminalCannotStart),
        contextID: context, target: resource.path)
    }
  }

  private func close(_ session: TerminalModel.Session) {
    Task {
      guard openingIsCurrent() else { return }
      do {
        try await terminal.close(session)
      } catch {
        guard workspace.contextID == context else { return }
        presentation.enqueueActionError(
          error, title: text.string(.terminalCannotEndSessions),
          contextID: context, target: resource.path)
      }
    }
  }

  private func requestConnection() {
    connectionError = nil
    openRequest = .manual
  }

  private func openingIsCurrent() -> Bool {
    !Task.isCancelled && workspace.contextID == context
      && workspace.selection == resource && workspace.details.selectedTab == .terminal
      && canStart()
  }

  private func connect(in root: URL) async {
    do {
      let directory = try workspace.toolDirectory()
      try await terminal.open(
        in: directory, workspace: root, resource: resource, canStart: openingIsCurrent)
    } catch {
      guard openingIsCurrent(), !(error is CancellationError) else { return }
      connectionError =
        switch error {
        case TerminalModel.StartError.endingPreviousSession:
          text.string(.terminalEndingPreviousSession)
        case TerminalModel.StartError.directoryUnavailable:
          text.string(.terminalDirectoryUnavailable)
        case TerminalProcessStopError.timedOut: text.string(.terminalCannotEndSessions)
        default: text.message(error)
        }
    }
    if openingIsCurrent() { openRequest = nil }
  }
}
