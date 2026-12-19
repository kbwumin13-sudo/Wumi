import Foundation

public struct PanelJumpPolicy {
  public static func native(role: String?, identifier: String?) -> Bool {
    (role == "AXWindow" || role == "AXSheet")
      && (identifier == "open-panel" || identifier == "save-panel")
  }
  public static func accepts(
    role: String?, subrole: String?, identifier: String?, sheetID: String?, newSheet: Bool,
    changedField: Bool,
    stillFront: Bool
  ) -> Bool {
    stillFront && changedField && newSheet && sheetID == "GoToWindow"
      && role == "AXTextField" && identifier == "PathTextField"
      && (subrole == nil || subrole == "AXStandardTextField" || subrole == "AXUnknown")
  }
  public static func canConfirm(
    before: [UInt32], after: [UInt32], expired: Bool, modified: Bool, stillFront: Bool
  ) -> Bool {
    before.count == 4 && before == after && stillFront && !expired && !modified
  }
}
