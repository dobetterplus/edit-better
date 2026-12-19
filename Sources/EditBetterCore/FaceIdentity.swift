import Foundation

/// Shot-local identity. A cut/ambiguity is terminal until a persisted seed; prints never reacquire.
public enum FaceIdentity {
  public static let reacquisition=true, sameDistance=1.25
  public static func distance(_ a: [Float],_ b: [Float]) -> Double {
    guard a.count == b.count,!a.isEmpty else { return .infinity }
    // P5 §2: revision-2 computeDistance is Euclidean on the persisted 768 Float values.
    return sqrt(zip(a,b).reduce(0.0) { $0+pow(Double($1.0)-Double($1.1),2) })
  }
  public static func medianPrint(_ prints: [[Float]]) -> [Float] {
    guard let first=prints.first,!first.isEmpty,prints.allSatisfy({$0.count == first.count}) else { return [] }
    return first.indices.map { c in let a=prints.map { $0[c] }.sorted(),n=a.count;return n%2 == 1 ? a[n/2] : (a[n/2-1]+a[n/2])/2 }
  }
  public static func iou(_ a: [Double],_ b: [Double]) -> Double {
    guard a.count == 4,b.count == 4 else { return 0 }
    let w=max(0,min(a[0]+a[2],b[0]+b[2])-max(a[0],b[0])),h=max(0,min(a[1]+a[3],b[1]+b[3])-max(a[1],b[1]))
    return w*h/max(Double.leastNonzeroMagnitude,a[2]*a[3]+b[2]*b[3]-w*h)
  }
  /// Only supplied L1 frames can produce an answer. A hole stays uncovered, never "done".
  public static func resolve(_ frames: [FaceAnalyzedFrame],target: FaceTarget,media: FaceMediaKey,seedPrints: [FaceCacheStore.SeedPrint]) -> [Int:FaceLookup] {
    let rows=frames.sorted { $0.index < $1.index }
    guard target.media == media else { return Dictionary(uniqueKeysWithValues:rows.map { ($0.index,.missing(FaceMissingReason.otherMedia.rawValue)) }) }
    let seeds=target.seeds.sorted { $0.time < $1.time }
    // A read frame with an unresolved seed is explicitly unconfirmed, never a silent L2 hole.
    var result=Dictionary(uniqueKeysWithValues:rows.map { ($0.index,FaceLookup.missing(FaceMissingReason.notConfirmed.rawValue)) })
    func missing(_ row: FaceAnalyzedFrame,_ reason: FaceMissingReason) { result[row.index] = .missing(reason.rawValue) }
    for (number,seed) in seeds.enumerated() {
      guard let position=rows.indices.min(by:{ abs(MotionTime.seconds(rows[$0].time)-MotionTime.seconds(seed.time)) < abs(MotionTime.seconds(rows[$1].time)-MotionTime.seconds(seed.time)) }),
        abs(MotionTime.seconds(rows[position].time)-MotionTime.seconds(seed.time)) <= MotionTime.seconds(rows[position].duration)/2 else { continue }
      let row=rows[position]
      let candidate=row.faces.max { iou($0.frame.box,seed.box) < iou($1.frame.box,seed.box) }
      let reference=seedPrints.first(where:{$0.seed == seed})?.vector
      guard let face=candidate,iou(face.frame.box,seed.box) >= 0.5,let reference,!reference.isEmpty else {
        missing(row,.notConfirmed)
        continue
      }
      result[row.index] = .found(face.frame)
      func follow(_ direction: Int) {
        var previous=face.frame.box,accepted=[[Float]](),referencePrint=reference,misses=0,halted: FaceMissingReason?
        var p=position+direction,lastIndex=row.index
        while p >= 0,p < rows.count {
          let current=rows[p]
          if direction > 0,number+1 < seeds.count,current.time >= seeds[number+1].time { break }
          if abs(current.index-lastIndex) != 1 { break }
          lastIndex=current.index
          let cut=direction > 0 ? current.cutScore : rows[p+1].cutScore
          if cut > 0.05 && !FaceEngineFault.enabled("identity-cut") && halted == nil { halted = .pastCut }
          // Lean fix 11/30: one person on camera. After a cut, a turn or a few missed frames, pick the face back up
          // on its own when exactly ONE face is in frame and it still looks like the picked face (print distance from
          // the seed within sameDistance, or no print to compare). Was: stop until Chris clicks the face again.
          if halted != nil,halted != .ambiguous,current.faces.count == 1,let only=current.faces.first,
            only.print.map({ distance($0,reference) <= sameDistance }) ?? true {
            halted=nil;misses=0;previous=only.frame.box
          }
          // Lean fix 11/30: a frame with no face at all (title card, B-roll) is "no face here", not "click the face".
          if let halted { missing(current,current.faces.isEmpty ? .notDetected : halted);p+=direction;continue }
          // SELFTEST HOOK: WO09L1 FA-C7. Wrongly re-pick the largest face after reopening.
          let candidates=(FaceEngineFault.enabled("target-reopen") && MotionTime.seconds(current.time) >= 5) ? Array(current.faces.sorted { $0.frame.box[2]*$0.frame.box[3] > $1.frame.box[2]*$1.frame.box[3] }.prefix(1)) : (current.faces.count == 1 ? current.faces : current.faces.filter { iou($0.frame.box,previous) >= 0.3 })
          if candidates.count > 1 { halted = .ambiguous;missing(current,.ambiguous);p+=direction;continue }
          guard let selected=candidates.first else {
            misses+=1;missing(current,current.faces.isEmpty ? .notDetected : .notConfirmed)
            if misses >= 5 { halted = .notConfirmed };p+=direction;continue
          }
          if let print=selected.print,distance(print,referencePrint) > sameDistance {
            misses+=1;missing(current,.notConfirmed);if misses >= 5 { halted = .notConfirmed };p+=direction;continue
          }
          result[current.index] = .found(selected.frame);previous=selected.frame.box;misses=0
          if let print=selected.print {
            accepted.append(print);if accepted.count > 4 { accepted.removeFirst() };referencePrint=medianPrint([reference]+accepted)
          }
          p+=direction
        }
      }
      follow(1);if number == 0 { follow(-1) }
    }
    return result
  }
}

/// SELFTEST HOOK: WO09L1. One named fault per claim; cannot fire in EditBetter.app.
enum FaceEngineFault {
  // Each fail-first starts its own process. Parse its immutable environment once, never per frame/coordinate.
  private static let names: Set<String> = {
    guard URL(fileURLWithPath:CommandLine.arguments[0]).lastPathComponent == "ebcheck" else { return [] }
    return Set((ProcessInfo.processInfo.environment["EB_FACE_FAULT"] ?? "").split(separator:",").map(String.init))
  }()
  static func enabled(_ name: String) -> Bool { names.contains(name) }
}
