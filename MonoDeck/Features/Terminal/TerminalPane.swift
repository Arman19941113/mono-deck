import MonoDeckCore
import SwiftUI

struct TerminalPane: View {
  let terminal: TerminalModel
  let workspace: WorkspaceModel
  var canStart: @MainActor () -> Bool
  @State private var needsConnection = true
  @State private var connectionError: String?

  var body: some View {
    let context = workspace.contextID
    let resource = workspace.selection
    let startAllowed = canStart()
    Group {
      if let connectionError {
        failure(connectionError)
      } else if let root = workspace.record?.rootURL, let resource,
        let session = terminal.session(in: root, for: resource)
      {
        if case .failed(let message) = session.exit {
          failure(message)
        } else {
          VStack(spacing: 0) {
            TerminalProcessView(process: session.process)
              .id(session.id)
              .padding(12)
              .accessibilityIdentifier("embeddedTerminal")
            if session.exit != nil, !session.isEnding, !needsConnection {
              Button(text.string(.terminalOpen), action: requestConnection)
                .disabled(!startAllowed)
                .padding([.horizontal, .bottom], 12)
            }
          }
        }
      } else if !needsConnection {
        ContentUnavailableView {
          Label(text.string(.terminalSessionEnded), systemImage: "terminal")
        } actions: {
          Button(text.string(.terminalOpen), action: requestConnection).disabled(!startAllowed)
        }
      } else {
        ProgressView().controlSize(.small)
          .accessibilityLabel(text.string(.terminalConnecting))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .task(id: needsConnection && startAllowed) {
      guard needsConnection, !Task.isCancelled, workspace.contextID == context,
        let resource, workspace.selection == resource, let root = workspace.record?.rootURL
      else { return }
      if terminal.session(in: root, for: resource)?.isRunning == true {
        needsConnection = false
      } else if startAllowed {
        await connect(in: root, resource: resource, context: context)
      }
    }
  }

  private var text: InterfaceText { workspace.text }

  private func failure(_ description: String) -> some View {
    ContentUnavailableView {
      Label(text.string(.terminalCannotStart), systemImage: "terminal")
    } description: {
      Text(description).textSelection(.enabled)
    } actions: {
      Button(text.string(.uiRetry), action: requestConnection).disabled(!canStart())
    }
  }

  private func requestConnection() {
    connectionError = nil
    needsConnection = true
  }

  private func connect(in root: URL, resource: Resource, context: UUID) async {
    func openingIsCurrent() -> Bool {
      !Task.isCancelled && workspace.contextID == context
        && workspace.selection == resource && workspace.details.selectedTab == .terminal
        && canStart()
    }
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
    if openingIsCurrent() { needsConnection = false }
  }
}
