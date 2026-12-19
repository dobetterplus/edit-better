import Foundation
import CoreImage
import CoreGraphics

public final class FaceOnDemand: FaceOnDemandProviding {
  private static let readLock=NSLock()
  nonisolated(unsafe) private static var readCount: UInt64=0
  public static var readsForChecks: UInt64 { readLock.withLock { readCount } }
  private let prioritize: @Sendable (Time) -> Void
  public init(prioritize: @escaping @Sendable (Time) -> Void={ FaceAnalysisQueue.shared.prioritize(time:$0) }) { self.prioritize=prioritize }
  public func read(image: CIImage,plane: CGSize,target: FaceTarget,at: Time) -> FaceLookup {
    Self.readLock.withLock { Self.readCount &+= 1 }
    prioritize(at)
    return .missing(FaceMissingReason.notConfirmed.rawValue)
  }
}
