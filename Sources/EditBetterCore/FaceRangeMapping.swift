import Foundation

public enum FaceRangeMapping {
  public static func sequenceRanges(_ change: FaceDataChange, project: Project, sequencePath: [UUID]) throws -> [Range<Time>] {
    let plan=try RenderPlan.make(project,sequencePath:sequencePath)
    let frame=try plan.settings.frameRate.time(1)
    let segments=Dictionary(uniqueKeysWithValues:plan.segments.map { ($0.order,$0) })
    var ranges=[FaceRange]()
    func visit(_ nodes: [RenderNode]) throws {
      for node in nodes {
        if let order=node.segmentOrder,let segment=segments[order],FaceMediaKey.of(segment.asset) == change.key.media {
          let end=try node.end
          if segment.asset.buildMarks != nil {
            ranges.append(.init(start:node.start,end:end))
          } else {
            for source in change.sourceRanges {
              let shownStart = try node.contentTime(at: node.start), shownEnd = try node.contentTime(at: end)
              if segment.isHold {
                if source.lowerBound <= shownStart, try source.upperBound + frame > shownStart { ranges.append(.init(start:node.start,end:end)) }
                continue
              }
              let lower = max(source.lowerBound, shownStart), upper = min(try source.upperBound + frame, shownEnd)
              guard upper > lower, let first = try node.timelineTime(ofContent: lower), let last = try node.timelineTime(ofContent: upper) else { continue }
              let a=max(node.start,first),b=min(end,last)
              if b > a { ranges.append(.init(start:a,end:b)) }
            }
          }
        }
        try visit(node.children)
      }
    }
    try visit(plan.roots)
    return FacePrerequisites.merged(ranges).map { $0.start..<$0.end }
  }
}
