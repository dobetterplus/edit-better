import Foundation
public struct LUTFitResult: Sendable {
  public var cube: CubeLUT
  public var metadata: Data
  public init(cube: CubeLUT,metadata: Data=Data()) { self.cube=cube;self.metadata=metadata }
}
public enum LUTFit {
  public static func fit(before: TimelineItem,project: Project,after: URL,offset: Time,size: Int,progress: @escaping @Sendable (Double) -> Void) async throws -> LUTFitResult { throw EditError.invalid("not_built") }
}
