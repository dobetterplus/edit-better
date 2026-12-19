import Foundation
import CoreGraphics
public enum ColorPick {
  public static func white(item: TimelineItem,effectID: UUID?,at: Time,point: CGPoint,project: Project) async throws -> EditOperation { throw EditError.invalid("not_built") }
  public static func hue(item: TimelineItem,effectID: UUID?,curve: String,at: Time,point: CGPoint,project: Project) async throws -> EditOperation { throw EditError.invalid("not_built") }
  public static func colorMaskKey(item: TimelineItem,effectID: UUID?,maskID: UUID?,at: Time,point: CGPoint,project: Project) async throws -> EditOperation { throw EditError.invalid("not_built") }
}
