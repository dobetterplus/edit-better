import Foundation

public struct TeethMetrics: Codable, Equatable, Sendable {
  public var aArea, presence, iou, outA, outB, leftOut: Double
  public init(aArea: Double=0,presence: Double=0,iou: Double=0,outA: Double=0,outB: Double=0,leftOut: Double=0) {
    self.aArea=aArea;self.presence=presence;self.iou=iou;self.outA=outA;self.outB=outB;self.leftOut=leftOut
  }
}
/// Scalar-only look-ahead. Missing rows break a run; a bad row never receives a fade.
public enum TeethGate {
  public struct Parameters: Equatable, Sendable {
    public var minArea=0.002, minPresence=5.0, minIoU=0.5, maxOutA=0.05, maxOutB=0.05
    public var runMinimum=3, fade=1
    public var requireNoLeftOut=true
    public init() {}
    @_spi(Checks) public static var current: Parameters {
      var p=Parameters()
      if ProcessInfo.processInfo.processName == "ebcheck" {
        if ProcessInfo.processInfo.environment["EB_FAULT_TEETH_FADE"] == "1" {p.fade=4}
        if ProcessInfo.processInfo.environment["EB_FAULT_TEETH_RUNMIN"] == "1" {p.runMinimum=1}
        if ProcessInfo.processInfo.environment["EB_FAULT_TEETH_NOLEFTOUT"] == "1" {p.requireNoLeftOut=false}
      };return p
    }
  }
  /// Mode belongs to the saved record, not to whichever reader is installed today.
  /// Keeping the two tables separate also breaks runs at a reader-mode boundary.
  public static func gains(_ records: [TeethRecord]) -> [Int:Double] {
    var output=[Int:Double]()
    for (version,rows) in Dictionary(grouping:records,by: \.readerVersion) {
      var p=Parameters.current
      if version == "4" {p.fade=4}
      let table=Dictionary(uniqueKeysWithValues:rows.map {($0.index,$0.metrics)})
      output.merge(gains(table,parameters:p)) {_,new in new}
    }
    return output
  }
  public static func confident(_ m: TeethMetrics,parameters p: Parameters=Parameters()) -> Bool {
    [m.aArea,m.presence,m.iou,m.outA,m.outB,m.leftOut].allSatisfy(\.isFinite)
      && m.aArea >= p.minArea && m.presence >= p.minPresence && m.iou >= p.minIoU
      && m.outA <= p.maxOutA && m.outB <= p.maxOutB && (!p.requireNoLeftOut || m.leftOut == 0)
  }
  public static func gains(_ rows: [Int:TeethMetrics],parameters p: Parameters=Parameters()) -> [Int:Double] {
    var output=rows.mapValues { _ in 0.0 },run=[Int]()
    func finish() {
      if run.count >= p.runMinimum {
        for (i,f) in run.enumerated() { output[f]=min(1,Double(i+1)/Double(max(1,p.fade)),Double(run.count-i)/Double(max(1,p.fade))) }
      }
      run.removeAll(keepingCapacity:true)
    }
    for index in rows.keys.sorted() {
      if !confident(rows[index]!,parameters:p) { finish();continue }
      if let last=run.last,index != last+1 { finish() }
      run.append(index)
    }
    finish();return output
  }
}
