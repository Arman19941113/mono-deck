import MonoDeckCore
import SwiftUI

extension Resource.Kind {
  var labelWeight: Font.Weight { self == .group ? .medium : .regular }
}

struct WorkspaceResourceIcon: View {
  let kind: Resource.Kind

  var body: some View {
    switch kind {
    case .workspace: DesignIcon(name: "ChangeTreeFolder")
    case .group: DesignIcon(name: "WorktreeGroup")
    default: DesignIcon(name: "FolderGit")
    }
  }
}

struct WorkspaceAddIcon: View {
  var body: some View {
    Image(systemName: "plus").font(.system(size: 13, weight: .semibold)).accessibilityHidden(true)
  }
}
