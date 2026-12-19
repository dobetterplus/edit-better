import Foundation
public enum ExportVideoWindow {
  public static let count:Int64 = 8
  public static let receiptCapacity = 10
  public static func range(start:Int64,total:Int64) throws -> Range<Int64> {
    guard start >= 0,start < total else { throw EditError.invalid("Export video window outside frame extent") }
    return start..<min(total,start+count)
  }
}
