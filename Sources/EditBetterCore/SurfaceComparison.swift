import Foundation

public struct SurfaceDifference: Sendable {
  public let mean:[Double], maximum:[Int], percentile95:[Int], samples:Int
  public var aggregateMean:Double { mean.reduce(0,+)/3 }
}
public enum SurfaceComparison {
  public static func acceptsFlat(_ difference:SurfaceDifference) -> Bool {
    difference.mean.allSatisfy { $0 <= 1.0 } && difference.percentile95.allSatisfy { $0 <= 4 }
  }
  /// Fixture has 32-pixel colour bands. 4:2:0 chroma reconstruction legitimately
  /// mixes two pixels near a hard boundary; it must not alter flat interiors.
  public static func measure(_ actual:[UInt8],_ expected:[UInt8],width:Int,height:Int,
    bandWidth:Int = 32,rowBandHeight:Int? = nil,interior:Bool) throws -> SurfaceDifference {
    guard bandWidth > 0,(rowBandHeight == nil || rowBandHeight! > 0),width > 0,height > 0,actual.count == width*height*4,expected.count == actual.count else { throw EditError.invalid("Surface comparison dimensions") }
    var sums = [Double](repeating:0,count:3), maxima = [Int](repeating:0,count:3), hist = [[Int]](repeating:[Int](repeating:0,count:256),count:3), count = 0
    for y in 0..<height { for x in 0..<width {
      if interior && (y < 2 || y >= height-2 || x < 2 || x >= width-2 || x%bandWidth < 2 || x%bandWidth >= bandWidth-2) { continue }
      if interior,let rowBandHeight,y%rowBandHeight < 2 || y%rowBandHeight >= rowBandHeight-2 { continue }
      count += 1
      for c in 0..<3 {
        let d = abs(Int(actual[(y*width+x)*4+c])-Int(expected[(y*width+x)*4+c]))
        sums[c] += Double(d); maxima[c] = max(maxima[c],d); hist[c][d] += 1
      }
    } }
    guard count > 0 else { throw EditError.invalid("No surface interior") }
    let p95 = hist.map { values -> Int in
      var cumulative = 0
      for code in 0..<256 { cumulative += values[code]; if cumulative >= Int(ceil(Double(count)*0.95)) { return code } }
      return 255
    }
    return SurfaceDifference(mean:sums.map{$0/Double(count)},maximum:maxima,percentile95:p95,samples:count)
  }
}
