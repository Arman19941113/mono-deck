import Foundation
import MonoDeckCore

extension GitCommit {
  func displayDate(using style: Date.FormatStyle) -> String {
    guard let value = try? Date(date, strategy: .iso8601) else { return date }
    return value.formatted(style)
  }
}
