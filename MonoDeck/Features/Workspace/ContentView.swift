import AppKit
import MonoDeckCore
import SwiftUI

struct ContentView: View {
  @Bindable var model: AppModel
  var startupCompleted = false
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    let title = windowTitle
    WorkspaceSplitView(
      sidebar: WorkspaceSidebar(
        workspace: model.workspace, management: model.management,
        preferences: model.preferences, terminal: model.terminal
      ).id(model.workspace.record?.root),
      detail: detail.frame(maxWidth: .infinity, maxHeight: .infinity),
      defaults: model.preferences.defaults
    )
    .background(DesignStyle.background)
    .focusedSceneValue(model.presentation.mainSheetVisible ? nil : model.workspace)
    .overlay(alignment: .top) {
      Rectangle()
        .fill(DesignStyle.cardBorder)
        .frame(height: DesignStyle.workspaceDividerThickness)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    .navigationTitle(title.name)
    .toolbar(removing: .title)
    .toolbar {
      ToolbarItem(placement: .principal) {
        if model.showsMainOperationProgress {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(model.mainOperationProgressText).monospacedDigit()
            if !model.openingWorkspace, model.operations.canCancel || model.cancelling {
              Button {
                model.cancel()
              } label: {
                Image(systemName: "xmark.circle.fill").resizable().scaledToFit()
                  .symbolRenderingMode(.palette).foregroundStyle(.white, DesignStyle.secondary)
                  .frame(width: 13, height: 13).frame(width: 14, height: 14, alignment: .bottom)
                  .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .disabled(!model.operations.canCancel)
              .help(model.text.string(.uiCancelUpdate))
              .accessibilityLabel(model.text.string(.uiCancelUpdate))
            }
          }
        } else if model.showsWorkspacePreparation {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(model.text.string(.uiPreparingWorkspace))
          }
        } else if model.workspace.record != nil, model.workspace.maintenanceState == .failed {
          maintenanceRequiredStatus
        } else if let completion = model.presentation.updateCompletion {
          InlineStatusLabel(
            title: completion, symbol: "checkmark.circle", iconColor: .green, font: .body
          )
          .onAppear { AccessibilityNotification.Announcement(completion).post() }
        } else {
          Text(title.name).font(.system(size: 13, weight: .semibold))
            .lineLimit(1).truncationMode(.middle).help(title.path)
        }
      }.sharedBackgroundVisibility(.hidden)
    }
    .sheet(
      isPresented: mainSheetPresentation,
      onDismiss: {
        model.presentation.mainSheetVisible = false
        model.management.finishDismissal()
        model.presentActionFailureIfPossible()
        model.presentMaintenanceFailureIfPossible()
      }
    ) {
      Group {
        if let result = model.presentation.result, model.presentation.resultHost == .main {
          ResultView(
            text: model.presentation.text, result: result,
            retry: model.presentation.isMaintenanceFailure && !model.presentation.quitPending
              ? { Task { await model.retryWorkspaceMaintenance() } } : nil,
            retryTitle: model.text.string(.uiRetryMaintenance),
            isWorkspaceMaintenance: model.presentation.isMaintenanceFailure
              && model.workspace.record != nil,
            dismissTitle: model.presentation.isMaintenanceFailure
              ? model.text.string(.uiClose) : nil,
            deletionInterruption: model.presentation.deletionInterruption
          ) { model.presentation.dismissResult() }
        } else if let sheet = model.management.sheet {
          ManagementView(
            management: model.management, workspace: model.workspace, operations: model.operations,
            presentation: model.presentation, sheet: sheet
          ).id(sheet)
        }
      }.onAppear { model.presentation.mainSheetVisible = true }
    }
    .onChange(of: model.actionFailurePresentationID, initial: true) { _, id in
      if id != nil { model.presentActionFailureIfPossible() }
    }
    .onChange(of: model.canPresentMaintenanceFailure, initial: true) { _, canPresent in
      if canPresent { model.presentMaintenanceFailureIfPossible() }
    }
    .onChange(of: model.detailFailurePresentationID, initial: true) { _, id in
      if id != nil { model.presentDetailFailureIfPossible() }
    }
    .alert(
      model.presentation.messageTitle ?? model.text.string(.uiOperationFailed),
      isPresented: Binding(
        get: { model.presentation.message != nil && model.presentation.messageHost == .main },
        set: { if !$0 && model.presentation.messageHost == .main { model.dismissMessage() } })
    ) {
      Button(model.text.string(.uiOk)) {}
    } message: {
      Text(model.presentation.message ?? "")
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      if startupCompleted {
        Task { await model.activate() }
      } else {
        model.workspace.setActive(true)
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification))
    { _ in
      model.workspace.setActive(false)
    }
    .onAppear { if !NSApp.isActive { model.workspace.setActive(false) } }
  }

  private var windowTitle: (name: String, path: String) {
    let workspace = model.workspace
    guard let record = workspace.record else { return ("MonoDeck", "") }
    guard let selection = workspace.selection else {
      return (record.rootURL.lastPathComponent, record.root)
    }
    let name =
      selection.repositoryID.map { id in
        workspace.sidebarStructure.repositories.first { $0.id == id }?.title ?? id
      } ?? selection.groupName ?? selection.path
    return (name, record.rootURL.appending(path: selection.path).path)
  }

  private var maintenanceRequiredStatus: some View {
    HStack(spacing: 6) {
      Image(systemName: "exclamationmark.triangle")
        .foregroundStyle(.orange).accessibilityHidden(true)
      Menu {
        Button(model.text.string(.uiDetails)) { model.showMaintenanceFailure() }
          .disabled(!model.canShowMaintenanceFailure)
        Button(model.text.string(.uiRetryMaintenance)) {
          Task { await model.retryWorkspaceMaintenance() }
        }
        .disabled(!model.canShowMaintenanceFailure)
      } label: {
        Text(model.text.string(.uiWorkspaceMaintenanceRequiredStatus)).foregroundStyle(.primary)
      }.menuStyle(.borderlessButton)
    }.fixedSize()
  }

  var mainSheetPresentation: Binding<Bool> {
    Binding(
      get: {
        model.management.sheet != nil
          || (model.presentation.result != nil && model.presentation.resultHost == .main)
      },
      set: {
        if !$0 {
          model.management.sheet = nil
          if model.presentation.resultHost == .main { model.presentation.dismissResult() }
        }
      })
  }

  @ViewBuilder private var detail: some View {
    if let blocked = model.workspace.blocked {
      ContentUnavailableView {
        Label(
          model.text.string(.uiWorkspaceDataCouldnTBeLoaded),
          systemImage: "exclamationmark.triangle")
      } description: {
        IssueDescriptionView(
          message: blocked, details: model.workspace.blockedDetails, text: model.text)
      } actions: {
        Button(model.text.string(.uiReload)) { Task { await model.workspace.maintainWorkspace() } }
          .disabled(model.busy)
        Button(model.text.string(.uiSetUpWorkspace)) { openWindow(id: "setup") }
        Button(model.text.string(.uiQuit)) { NSApp.terminate(nil) }
      }
    } else if model.workspace.record == nil, model.hasSavedWorkspace {
      Color.clear.accessibilityElement()
        .accessibilityLabel(model.text.string(.uiLoadingWorkspace))
    } else if model.workspace.record == nil {
      ContentUnavailableView {
        Label(model.text.string(.uiNoWorkspaceSelected), systemImage: "folder")
      } actions: {
        Button(model.text.string(.uiSetUpWorkspace)) { openWindow(id: "setup") }
      }
    } else if let record = model.workspace.record, model.workspace.selection == nil {
      workspaceHome(record)
    } else {
      GitBrowserView(
        workspace: model.workspace, preferences: model.preferences, tools: model.tools,
        preferredToolIDs: model.preferredToolIDs, openTool: { model.openTool($0) },
        terminalContent: { resource, context in
          TerminalPane(
            terminal: model.terminal, workspace: model.workspace,
            resource: resource, context: context,
            canStart: {
              !model.busy && !model.presentation.quitPending && model.management.sheet == nil
            }
          )
        })
    }
  }

  private func workspaceHome(_ record: WorkspaceRecord) -> some View {
    let text = model.text
    let isEmpty = record.repositories.isEmpty && record.groups.isEmpty
    let buttonWidth: CGFloat = 136
    let categories = ["Git GUI", "Editor", "Agent"].filter { category in
      model.tools.contains { $0.category == category }
    }
    return VStack(spacing: 28) {
      VStack(spacing: 4) {
        Text(text.string(isEmpty ? .uiGetStarted : .uiWorkspace))
          .font(DesignStyle.welcomeTitle).frame(height: 32)
          .help(record.root)
        Group {
          if isEmpty {
            Text(text.string(.uiAddFirstRepository)).multilineTextAlignment(.center)
          } else {
            let repositories = text.string(.uiMemberRepositoryCount(record.repositories.count))
            let groups = text.string(.uiWorktreeGroupCount(record.groups.count))
            Text(repositories + " · " + groups)
          }
        }.foregroundStyle(.secondary)
      }
      if isEmpty {
        Button {
          model.management.requestForm(.addRepository)
        } label: {
          HStack(spacing: ToolBarLayout.labelSpacing) {
            WorkspaceAddIcon()
            Text(text.string(.uiAddRepository2)).lineLimit(1)
          }
          .font(.system(size: ToolBarLayout.labelFontSize, weight: .medium))
          .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(HoverPlainButtonStyle(shape: Rectangle()))
        .toolBarButtonFrame(width: text.locale == .english ? 144 : buttonWidth)
        .disabled(!model.workspace.canManage)
      } else if !categories.isEmpty {
        HStack(spacing: 12) {
          ForEach(categories, id: \.self) { category in
            ToolBarView(
              tools: model.tools, preferredToolIDs: model.preferredToolIDs, text: text,
              open: { model.openTool($0, workspaceRoot: true) }, category: category,
              availableWidth: buttonWidth)
          }
        }
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).offset(y: -36)
  }
}
