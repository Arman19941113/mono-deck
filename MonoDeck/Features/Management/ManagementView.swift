import AppKit
import MonoDeckCore
import SwiftUI

struct ManagementView: View {
  @Bindable var management: ManagementModel
  var workspace: WorkspaceModel
  var operations: OperationLifecycle
  var presentation: OperationPresentation
  let sheet: ManagementSheet
  @State private var url = ""
  @State private var displayName = ""
  @State private var groupName = ""
  @State private var branchName = ""
  @State private var selectedRepositoryIDs = Set<String>()
  @State private var repositoryFilter = ""
  @State private var repositoryFilterFocused = false
  @State private var fieldError: String?
  @FocusState private var focused: Bool

  var body: some View {
    let deletion = sheet == .delete ? management.deletionPresentation : nil
    return Group {
      if let progress = management.progressPresentation {
        OperationProgressView(
          operations: operations, operationPresentation: presentation,
          title: progressTitle(deletion: deletion),
          context: progress.importFileName ?? (groupName.isEmpty ? nil : "worktrees/\(groupName)"),
          keepsCompletedItems: sheet != .add || progress.importFileName != nil,
          presentation: progress)
      } else {
        VStack(alignment: .leading, spacing: 0) {
          VStack(alignment: .leading, spacing: 6) {
            dialogTitle(deletion: deletion)
            if let deletion {
              ForEach(deletion.consequences, id: \.key) { consequence in
                Text(presentation.text.string(consequence))
                  .font(DialogTypography.body).fixedSize(horizontal: false, vertical: true)
              }
            } else if sheet == .importRepositories {
              Text(presentation.text.string(.uiChooseRepositoriesCloneIntoWorkspace))
                .font(DialogTypography.body).foregroundStyle(DesignStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
          }.padding(.horizontal, 24).padding(.top, 24).padding(.bottom, sheet == .delete ? 12 : 18)
          if hasSectionDividers { Divider() }
          VStack(alignment: .leading, spacing: 16) {
            switch sheet {
            case .add: addForm
            case .importRepositories:
              RepositoryImportForm(management: management, text: presentation.text)
            case .create, .edit: groupForm
            case .delete:
              if let deletion { deletionForm(deletion) }
            }
            if let error = management.formError {
              FormErrorView(
                message: error,
                title: sheet == .add && management.formErrorDetails != nil
                  ? presentation.text.string(.uiCanTAddRepository) : nil,
                details: management.formErrorDetails,
                detailsTitle: presentation.text.string(.uiDetails))
            }
          }.padding(.horizontal, 24).padding(.top, hasSectionDividers ? 20 : 0).padding(
            .bottom, sheet == .delete ? 12 : 24)
          if hasSectionDividers { Divider() }
          actions(deletion: deletion).padding(.horizontal, 24).padding(
            .top, hasSectionDividers ? 16 : 0
          ).padding(.bottom, 24)
        }.frame(width: DesignStyle.sheetWidth)
      }
    }
    .font(DialogTypography.body).background(
      sheet == .importRepositories ? Color.clear : DesignStyle.background
    ).fixedSize(horizontal: false, vertical: true)
    .interactiveDismissDisabled(operations.busy)
    .onAppear {
      focused = true
      if sheet != .delete { management.formError = nil }
      if sheet == .edit, let name = workspace.selection?.groupName {
        groupName = name
        selectedRepositoryIDs = management.editingRepositoryIDs(for: name)
      }
    }
  }

  private var hasSectionDividers: Bool { sheet != .importRepositories && sheet != .delete }

  private func dialogTitle(deletion: DeletionPresentation?) -> some View {
    HStack(spacing: 8) {
      if deletion != nil { DialogStatusIcon.caution }
      Text(title(deletion: deletion)).font(DialogTypography.title).frame(minHeight: 22)
    }
  }

  private var addForm: some View {
    VStack(spacing: 0) {
      HStack(spacing: 16) {
        Text(presentation.text.string(.uiRepositoryURL)).fixedSize()
        TextField(String("https://github.com/user/project"), text: $url).focused($focused)
          .accessibilityIdentifier("repositoryURL")
          .accessibilityLabel(presentation.text.string(.uiRepositoryURL)).onChange(of: url) {
            fieldError = nil
            management.formError = nil
          }
          .multilineTextAlignment(.trailing)
      }.padding(.horizontal, 16).frame(height: 36)
      if let fieldError {
        FormErrorView(message: fieldError).padding(.horizontal, 16).padding(.bottom, 8)
      }
      Divider().padding(.leading, 16)
      HStack(spacing: 16) {
        Text(presentation.text.string(.uiDisplayName)).fixedSize()
        TextField(presentation.text.string(.uiOptional), text: $displayName).multilineTextAlignment(
          .trailing
        )
        .accessibilityLabel(presentation.text.string(.uiDisplayName))
      }.padding(.horizontal, 16).frame(height: 36)
    }.textFieldStyle(.plain).formPlate()
  }

  private var groupForm: some View {
    let all = formRepositories
    let query = repositoryFilter.trimmingCharacters(in: .whitespacesAndNewlines)
    let repositories =
      query.isEmpty ? all : all.filter { $0.displayName.localizedStandardContains(query) }
    let reservedRowCount = min(all.count, 7)
    return VStack(alignment: .leading, spacing: 12) {
      VStack(spacing: 0) {
        HStack(spacing: 16) {
          Text(presentation.text.string(.uiGroupName)).fixedSize()
          if sheet == .edit {
            Text(groupName).frame(maxWidth: .infinity, alignment: .trailing).textSelection(.enabled)
              .foregroundStyle(DesignStyle.secondary)
          } else {
            TextField(String("feature-name"), text: $groupName).focused($focused)
              .accessibilityIdentifier("groupName")
              .accessibilityLabel(presentation.text.string(.uiGroupName)).onChange(of: groupName) {
                fieldError = nil
                management.formError = nil
              }
              .multilineTextAlignment(.trailing)
          }
        }.padding(.horizontal, 16).frame(height: 36)
        if let fieldError {
          FormErrorView(message: fieldError).padding(.horizontal, 16).padding(.bottom, 8)
        }
        Divider().padding(.leading, 16)
        HStack(spacing: 16) {
          Text(presentation.text.string(.uiBranchName)).fixedSize()
          if sheet == .edit {
            Text(workspace.record?.groups[groupName]?.branchName ?? "").frame(
              maxWidth: .infinity, alignment: .trailing
            ).textSelection(.enabled).foregroundStyle(DesignStyle.secondary)
          } else {
            TextField(presentation.text.string(.uiDefaultGroupBranchName), text: $branchName)
              .multilineTextAlignment(.trailing)
              .accessibilityIdentifier("branchName").accessibilityLabel(
                presentation.text.string(.uiBranchName)
              )
              .onChange(of: branchName) { management.formError = nil }
          }
        }.padding(.horizontal, 16).frame(height: 36)
      }.textFieldStyle(.plain).formPlate()
      VStack(alignment: .leading, spacing: 12) {
        RepositoryFilterField(
          text: $repositoryFilter, focused: $repositoryFilterFocused,
          placeholder: presentation.text.string(.uiFilterRepositories)
        )
        .padding(.horizontal, 8).frame(height: 28)
        .background(DesignStyle.background, in: Capsule())
        .overlay {
          Capsule().strokeBorder(
            repositoryFilterFocused ? Color.accentColor : DesignStyle.secondary.opacity(0.4),
            lineWidth: 1
          )
          .allowsHitTesting(false)
        }
        .background {
          Button(presentation.text.string(.uiFilterRepositories)) {
            focused = false
            repositoryFilterFocused = true
          }
          .keyboardShortcut("f").hidden().accessibilityHidden(true)
        }
        ScrollView {
          VStack(spacing: 0) {
            ForEach(repositories) { repository in
              Toggle(
                isOn: Binding(
                  get: { selectedRepositoryIDs.contains(repository.id) },
                  set: { isSelected in
                    if isSelected {
                      selectedRepositoryIDs.insert(repository.id)
                    } else {
                      selectedRepositoryIDs.remove(repository.id)
                    }
                  })
              ) {
                HStack {
                  Text(repository.displayName).padding(.leading, 2)
                  Spacer(minLength: 8)
                  if sheet == .edit {
                    WorkingTreeStatus(text: presentation.text, status: memberStatus(repository.id))
                      .frame(width: 96, alignment: .leading)
                  }
                }.frame(maxWidth: .infinity, minHeight: 28).contentShape(Rectangle())
              }.toggleStyle(.checkbox).accessibilityIdentifier("repository-\(repository.id)")
                .padding(.horizontal, 16).frame(height: 28).contentShape(Rectangle())
                .overlay(alignment: .bottom) {
                  if repository.id != repositories.last?.id || repositories.count < reservedRowCount
                  {
                    Divider().opacity(0.3)
                  }
                }
            }
          }
        }.frame(maxWidth: .infinity).overlay {
          if repositories.isEmpty {
            HStack(spacing: 8) {
              Text(presentation.text.string(.uiNoMatchingRepositories)).foregroundStyle(
                DesignStyle.secondary)
              Button(presentation.text.string(.uiClearFilter)) { repositoryFilter = "" }
                .buttonStyle(.link)
                .accessibilityIdentifier("clearRepositoryFilter")
            }.font(DialogTypography.auxiliary)
          }
        }.frame(height: CGFloat(reservedRowCount * 28)).formPlate()
      }
    }
  }

  private var formRepositories: [Repository] {
    sheet == .create ? management.creationRepositories : workspace.sortedRepositories
  }

  private var orderedRepositoryIDs: [String] {
    let ordered = formRepositories.filter { selectedRepositoryIDs.contains($0.id) }.map(\.id)
    return sheet == .create
      ? ordered + selectedRepositoryIDs.subtracting(ordered).sorted() : ordered
  }

  @ViewBuilder private func deletionForm(_ deletion: DeletionPresentation) -> some View {
    let rows = deletion.rows
    if !rows.isEmpty {
      DialogResourceTable(
        rows: rows,
        targetHeading: presentation.text.string(.uiPath),
        statusHeading: presentation.text.string(.uiStatus),
        visibleRowLimit: 7,
        showsBottomDivider: true
      ) { row in
        deletionTargetLabel(row.resource, target: row.target)
      } status: { row in
        if let target = row.target {
          WorkingTreeStatus(text: presentation.text, status: deletionStatus(target)).padding(
            .leading, 6)
        }
      }.textSelection(.enabled)
    }
    if !deletion.terminalPaths.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        Text(presentation.text.string(.terminalSessionsWillEnd))
          .font(DialogTypography.auxiliary).foregroundStyle(DesignStyle.secondary)
        ScrollView {
          VStack(alignment: .leading, spacing: 2) {
            ForEach(deletion.terminalPaths, id: \.self) { path in
              Text(path).font(DialogTypography.path).lineLimit(1).truncationMode(.middle)
                .help(path)
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: CGFloat(min(deletion.terminalPaths.count, 5)) * 16)
      }.textSelection(.enabled)
    }
  }

  private func deletionTargetLabel(_ resource: Resource, target: DeletionTarget?) -> some View {
    let path =
      target?.path ?? workspace.record?.rootURL.appending(path: resource.path).path ?? resource.path
    let risks = target?.riskMessages.map(presentation.text.message).joined(separator: "\n") ?? ""
    return DialogResourceLabel(
      resource: resource, title: resource.path, font: DialogTypography.auxiliary
    )
    .help([path, risks].filter { !$0.isEmpty }.joined(separator: "\n"))
    .accessibilityHint(risks)
  }

  private func deletionStatus(_ target: DeletionTarget) -> WorkingTreeStatus.State {
    guard target.exists, let dirty = target.dirty else { return .unavailable }
    return dirty ? .dirty : .clean
  }

  private func actions(deletion: DeletionPresentation?) -> some View {
    HStack(spacing: 8) {
      if sheet == .add {
        Menu {
          Button {
            Task { await chooseLocalRepositories() }
          } label: {
            Label(presentation.text.string(.uiLocalRepositories2), systemImage: "folder")
          }
          Button {
            Task { await chooseRepositoryYAML() }
          } label: {
            Label(presentation.text.string(.uiYamlFile), systemImage: "doc")
          }
        } label: {
          Text(presentation.text.string(.uiImport)).padding(.horizontal, 4)
        }
        .fixedSize()
      }
      if sheet == .importRepositories {
        Button(presentation.text.string(.uiBack)) { management.sheet = .add }
      }
      if deletion?.editingGroup == true {
        Button(presentation.text.string(.uiBackEdit)) { management.sheet = .edit }
      }
      Spacer()
      Button(role: .cancel) {
        management.sheet = nil
      } label: {
        Text(presentation.text.string(.uiCancel)).padding(.horizontal, 4)
      }.keyboardShortcut(.cancelAction)
      if sheet == .importRepositories {
        submitButton(deletion: deletion).buttonStyle(.borderedProminent)
      } else {
        submitButton(deletion: deletion)
      }
    }.controlSize(.regular)
  }

  private func submitButton(deletion: DeletionPresentation?) -> some View {
    Button(role: sheet == .delete ? .destructive : nil) {
      submit()
    } label: {
      Text(actionTitle(editingGroup: deletion?.editingGroup == true)).padding(.horizontal, 4)
    }
    .keyboardShortcut(sheet == .delete || repositoryFilterFocused ? nil : .defaultAction).disabled(
      disabled)
  }

  private func title(deletion: DeletionPresentation?) -> String {
    switch sheet {
    case .add: presentation.text.string(.dialogAddRepository)
    case .importRepositories: presentation.text.string(.dialogImportRepositories)
    case .create: presentation.text.string(.dialogCreateWorktreeGroup)
    case .edit: presentation.text.string(.dialogEditGroupMembership)
    case .delete: presentation.text.string(deletion?.confirmationTitle ?? .uiDeleteMemberWorktree)
    }
  }

  private func progressTitle(deletion: DeletionPresentation?) -> String {
    if management.progressPresentation?.scanningRepositories == true {
      return presentation.text.string(.uiScanningLocalRepositories)
    }
    if management.progressPresentation?.importFileName != nil {
      return presentation.text.string(.uiImportingRepositories)
    }
    switch sheet {
    case .add: return presentation.text.string(.uiAddingRepository)
    case .importRepositories: return presentation.text.string(.uiImportingRepositories)
    case .create: return presentation.text.string(.uiCreatingWorktreeGroup)
    case .edit: return presentation.text.string(.uiEditingWorktreeGroup)
    case .delete:
      return presentation.text.string(deletion?.progressTitle ?? .dialogDeletingMemberWorktree)
    }
  }

  private func actionTitle(editingGroup: Bool) -> String {
    switch sheet {
    case .add: presentation.text.string(.uiAdd)
    case .importRepositories: presentation.text.string(.uiImport)
    case .create: presentation.text.string(.uiCreate)
    case .edit: presentation.text.string(.uiSaveChanges)
    case .delete: presentation.text.string(editingGroup ? .uiSaveChanges : .uiDelete2)
    }
  }
  private var disabled: Bool {
    switch sheet {
    case .add: url.isEmpty
    case .importRepositories: !management.canConfirmRepositoryImport
    case .create: groupName.isEmpty || selectedRepositoryIDs.isEmpty
    case .edit:
      selectedRepositoryIDs == Set(workspace.record?.groups[groupName]?.repositoryIDs ?? [])
    case .delete: !management.canConfirmDelete
    }
  }
  private func memberStatus(_ repositoryID: String) -> WorkingTreeStatus.State {
    let member = Resource.member(groupName: groupName, repositoryID: repositoryID)
    guard workspace.record?.contains(member) == true else { return .unset }
    let state = workspace.state(for: member)
    if state?.available != true { return .unavailable }
    return state?.dirty == true ? .dirty : .clean
  }
  private func submit() {
    fieldError = nil
    management.formError = nil
    switch sheet {
    case .add:
      do {
        _ = try RepositoryIdentity(url.trimmingCharacters(in: .whitespacesAndNewlines))
        management.add(url, displayName: displayName)
      } catch { fieldError = presentation.text.message(error) }
    case .importRepositories: management.confirmRepositoryImport()
    case .create:
      do {
        try PathSafety.groupName(groupName)
        management.create(
          groupName, branchName: branchName.isEmpty ? nil : branchName,
          members: orderedRepositoryIDs)
      } catch { fieldError = presentation.text.message(error) }
    case .edit: management.edit(groupName, members: orderedRepositoryIDs)
    case .delete: management.confirmDelete()
    }
  }

  private func chooseRepositoryYAML() async {
    let root = workspace.record?.rootURL
    fieldError = nil
    management.formError = nil
    do {
      guard let file = try await FilePanels.readYAML(prompt: presentation.text.string(.uiImport)),
        management.sheet == .add, workspace.record?.rootURL == root
      else { return }
      management.prepareRepositoryImport(file.text, filename: file.name)
    } catch {
      guard management.sheet == .add, workspace.record?.rootURL == root else { return }
      management.presentError(error)
    }
  }

  private func chooseLocalRepositories() async {
    let root = workspace.record?.rootURL
    fieldError = nil
    management.formError = nil
    guard
      let directories = await FilePanels.repositoryDirectories(
        prompt: presentation.text.string(.uiScan),
        message: presentation.text.string(.uiSelectOneOrMoreFoldersFindGitRepositories)),
      management.sheet == .add, workspace.record?.rootURL == root
    else { return }
    management.prepareLocalRepositoryImport(directories)
  }
}
