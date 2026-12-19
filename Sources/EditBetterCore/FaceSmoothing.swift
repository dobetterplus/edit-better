import Foundation

/// Stateless source-aligned windows. Sweep direction/order never initializes a filter or gate.
public enum FaceSmoothing {
  public static let blockFrames=300, marginFrames=60
  public static func median(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil };let a=values.sorted(),n=a.count
    return n%2 == 1 ? a[n/2] : (a[n/2-1]+a[n/2])/2
  }
  public static func forwardBackward(_ values: [Double],fps: Double,fcMin: Double=0.7,beta: Double=1.5,dCutoff: Double=1) -> [Double] {
    guard values.count > 1 else { return values }
    let fc=FaceEngineFault.enabled("smoothing-default") ? 1.0 : fcMin,b=FaceEngineFault.enabled("smoothing-default") ? 0.7 : beta
    func one(_ x: [Double]) -> [Double] {
      func alpha(_ cutoff: Double) -> Double { 1/(1+(1/(2*Double.pi*cutoff))/(1/fps)) }
      var filtered=x[0],derivative=0.0,result=[x[0]];let ad=alpha(dCutoff)
      for value in x.dropFirst() {
        let dx=(value-filtered)*fps;derivative=ad*dx+(1-ad)*derivative
        let a=alpha(fc+b*abs(derivative));filtered=a*value+(1-a)*filtered;result.append(filtered)
      }
      return result
    }
    let forward=one(values),backward=Array(one(Array(values.reversed())).reversed())
    return zip(forward,backward).map { ($0+$1)/2 }
  }
  public static func gates(_ values: [Double],on: Double,off: Double) -> [Double] {
    guard let first=values.first else { return [] }
    let lower=FaceEngineFault.enabled("gate-hysteresis") ? on : off
    var state=first >= on,value=state ? 1.0 : 0.0,remaining=0,result=[Double(Float16(value))]
    for sample in values.dropFirst() {
      let next=sample >= on ? true : sample <= lower ? false : state
      if next != state { state=next;remaining=3 }
      if remaining > 0 { value+=((state ? 1.0 : 0.0)-value)/Double(remaining);remaining-=1 }
      result.append(Double(Float16(value)))
    }
    return result
  }
  public static func area(_ points: [FacePoint]) -> Double {
    guard points.count >= 3 else { return 0 }
    return abs(points.indices.reduce(0.0) { sum,i in let j=(i+1)%points.count;return sum+points[i].x*points[j].y-points[j].x*points[i].y })/2
  }
  public static func eyeOpen(_ points: [FacePoint]) -> Double {
    guard points.count >= 4 else { return 0 }
    let a=points[0],b=points[points.count/2],dx=b.x-a.x,dy=b.y-a.y,width=hypot(dx,dy)
    guard width > 0 else { return 0 }
    let heights=points.map { (($0.y-a.y)*dx-($0.x-a.x)*dy)/width }
    return ((heights.max() ?? 0)-(heights.min() ?? 0))/width
  }
  private static var regions: [WritableKeyPath<FaceLandmarks,[FacePoint]>] {
    [\.faceContour,\.leftEye,\.rightEye,\.leftEyebrow,\.rightEyebrow,\.nose,\.noseCrest,\.medianLine,\.outerLips,\.innerLips,\.leftPupil,\.rightPupil]
  }
  public static func block(_ ordinal: Int,frames: [FaceAnalyzedFrame],identity: [Int:FaceLookup],fps: Double,sweepStart: Int=0) throws -> [FaceCacheStore.Record] {
    let rows=frames.sorted { $0.index < $1.index },first=ordinal*300,last=first+300
    let margin=FaceEngineFault.enabled("smoothing-margin") ? 0 : 60
    let shift=FaceEngineFault.enabled("block-alignment") ? sweepStart%300 : 0
    let lower=first-margin+shift,upper=last+margin+shift
    var smoothed=[Int:FaceFrame](),skinMedians=[Int:[Double]](),segment=[(FaceAnalyzedFrame,FaceFrame)]()
    func flush() throws {
      defer { segment=[] }
      let window=segment.filter { $0.0.index >= lower && $0.0.index < upper }
      guard !window.isEmpty else { return }
      guard let normalizer=median(window.map { FaceRegions.height($0.1) }),normalizer > 0 else { throw FaceReadError.unreadable }
      let originals=window.map { $0.1 };var output=originals
      func filtered(_ values: [Double],scale: Double) -> [Double] { forwardBackward(values.map { $0/scale },fps:fps).map { $0*scale } }
      for path in regions {
        let maximum=originals.map { $0.landmarks[keyPath:path].count }.max() ?? 0
        for coordinate in 0..<maximum {
          // A missing region has no invented point; filter only each contiguous measured run.
          var start=0
          while start < originals.count {
            while start < originals.count,originals[start].landmarks[keyPath:path].count <= coordinate { start+=1 }
            guard start < originals.count else { break }
            var end=start+1;while end < originals.count,originals[end].landmarks[keyPath:path].count > coordinate { end+=1 }
            let points=originals[start..<end].map { $0.landmarks[keyPath:path][coordinate] }
            let x=filtered(points.map(\.x),scale:normalizer),y=filtered(points.map(\.y),scale:normalizer)
            for i in start..<end { output[i].landmarks[keyPath:path][coordinate] = .init(x:Double(Float(x[i-start])),y:Double(Float(y[i-start]))) }
            start=end
          }
        }
      }
      for c in 0..<4 where originals.allSatisfy({$0.box.count == 4}) {
        let values=filtered(originals.map { $0.box[c] },scale:normalizer)
        for i in output.indices { output[i].box[c]=Double(Float(values[i])) }
      }
      if originals.allSatisfy({$0.box.count == 4}) {
        let cx=filtered(originals.map {$0.box[0]+$0.box[2]/2},scale:normalizer),cy=filtered(originals.map {$0.box[1]+$0.box[3]/2},scale:normalizer)
        for i in output.indices { output[i].box[0]=Double(Float(cx[i]-output[i].box[2]/2));output[i].box[1]=Double(Float(cy[i]-output[i].box[3]/2)) }
      }
      // P5 FR-R2 pose normalization is degrees / 90; the rectangle pose remains in raw.
      let yaw=filtered(originals.map(\.yaw),scale:90),roll=filtered(originals.map(\.roll),scale:90)
      let pitch=originals.allSatisfy({$0.pitch != nil}) ? filtered(originals.map {$0.pitch!},scale:90) : []
      let mouth=gates(output.map { area($0.landmarks.innerLips)/(normalizer*normalizer) },on:0.004,off:0.002)
      let left=gates(output.map { eyeOpen($0.landmarks.leftEye) },on:0.18,off:0.12),right=gates(output.map { eyeOpen($0.landmarks.rightEye) },on:0.18,off:0.12)
      let face=gates(originals.map { abs($0.yaw) <= 50 ? 1 : 0 },on:1,off:0)
      for i in output.indices {
        output[i].yaw=yaw[i];output[i].roll=roll[i];if !pitch.isEmpty { output[i].pitch=pitch[i] }
        output[i].faceGate=face[i];output[i].mouthGate=mouth[i];output[i].leftEyeGate=left[i];output[i].rightEyeGate=right[i]
        // Stats use +/-7 SOURCE frames within the identity segment, not a decoder re-read.
        let sourcePosition=segment.firstIndex { $0.0.index == window[i].0.index }!
        // SELFTEST HOOK: WO09L1 FA-GPU-STATS. A raw single-frame statistic flickers instead of using FA-06's median.
        let lower=FaceEngineFault.enabled("stats-median") ? sourcePosition : max(0,sourcePosition-7)
        let upper=FaceEngineFault.enabled("stats-median") ? sourcePosition+1 : min(segment.count,sourcePosition+8)
        let statistics=segment[lower..<upper]
        let neighbours=statistics.map { $0.1 }
        let centres=statistics.compactMap { row,face in row.faces.first(where:{$0.frame == face})?.skinMedian }.filter {$0.count == 3}
        if !centres.isEmpty { skinMedians[window[i].0.index]=(0..<3).map { c in median(centres.map {$0[c]})! } }
        if originals[i].teethYMeasured { output[i].teethY=median(neighbours.filter(\.teethYMeasured).map(\.teethY)) ?? originals[i].teethY }
        for c in 0..<3 {
          if output[i].skinLow.count == 3 { output[i].skinLow[c]=median(neighbours.filter {$0.skinLow.count == 3}.map {$0.skinLow[c]}) ?? output[i].skinLow[c] }
          if output[i].skinHigh.count == 3 { output[i].skinHigh[c]=median(neighbours.filter {$0.skinHigh.count == 3}.map {$0.skinHigh[c]}) ?? output[i].skinHigh[c] }
        }
        smoothed[window[i].0.index]=output[i]
      }
    }
    var prior: Int?
    for row in rows {
      if let prior,row.index != prior+1 { try flush() }
      if row.cutScore > 0.05 { try flush() }
      prior=row.index
      if case .found(let frame)=identity[row.index] { segment.append((row,frame)) } else { try flush() }
    }
    try flush()
    return rows.filter { $0.index >= first && $0.index < last }.compactMap { row in
      guard let lookup=identity[row.index] else { return nil }
      switch lookup {
      case .found(let raw):guard let frame=smoothed[row.index] else { return nil };return .init(index:row.index,time:row.time,duration:row.duration,raw:raw,lookup:.found(frame),skinMedian:skinMedians[row.index])
      case .missing:return .init(index:row.index,time:row.time,duration:row.duration,lookup:lookup)
      case .uncovered:return nil
      }
    }
  }
  public static func stillPairs(_ frames: [FaceFrame]) -> [Int] {
    guard frames.count >= 30 else { return [] }
    var pairs=[Int](),run=[Int]()
    for i in 1...frames.count {
      var still=false
      if i < frames.count {
        let a=frames[i-1],b=frames[i],h=FaceRegions.height(b)
        if a.box.count == 4,b.box.count == 4,let ap=a.pitch,let bp=b.pitch,h > 0 {
          still=abs(a.yaw-b.yaw) < 1 && abs(a.roll-b.roll) < 1 && abs(ap-bp) < 1 && hypot(a.box[0]+a.box[2]/2-b.box[0]-b.box[2]/2,a.box[1]+a.box[3]/2-b.box[1]-b.box[3]/2) < 0.005*h
        }
      }
      if still { run.append(i-1) } else { if run.count >= 29 { pairs+=run };run=[] }
    }
    return pairs
  }
}
