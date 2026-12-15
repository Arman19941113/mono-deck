import Foundation

public enum GitBranchName {
  public static func validate(_ value: String) throws {
    guard isValid(value) else {
      throw MonoDeckError("invalid-input", .invalidGroupBranchName(value))
    }
  }

  static func isValid(_ value: String) -> Bool {
    let components = value.split(separator: "/", omittingEmptySubsequences: false)
    return !value.isEmpty && !value.hasPrefix("-") && !value.hasSuffix(".")
      && !value.contains("..") && !value.contains("@{")
      && value.range(of: #"[\x00-\x20\x7f~^:?*\[\\]"#, options: .regularExpression) == nil
      && components.allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock") }
  }
}
