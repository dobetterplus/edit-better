import CoreGraphics
import Foundation

public enum MaskSide: String, Codable, Sendable { case inside, outside }
public enum MaskCombine: String, Codable, Sendable { case add, subtract, intersect }
public struct MaskRect: Codable, Equatable, Sendable {
  public var cx, cy, halfWidth, halfHeight, rotation: Double
  public init(cx: Double, cy: Double, halfWidth: Double, halfHeight: Double, rotation: Double = 0) {
    self.cx = cx; self.cy = cy; self.halfWidth = halfWidth; self.halfHeight = halfHeight; self.rotation = rotation
  }
  enum CodingKeys: String, CodingKey { case cx, cy, halfWidth, halfHeight, rotation }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(cx, forKey: .cx)
    try c.encode(cy, forKey: .cy)
    try c.encode(halfWidth, forKey: .halfWidth)
    try c.encode(halfHeight, forKey: .halfHeight)
    try c.encode(rotation, forKey: .rotation)
  }

}
public struct BezierPoint: Codable, Equatable, Sendable {
  public var x, y: Double
  public var inX = 0.0, inY = 0.0, outX = 0.0, outY = 0.0
  public init(x: Double, y: Double, inX: Double = 0, inY: Double = 0, outX: Double = 0, outY: Double = 0) {
    self.x = x; self.y = y; self.inX = inX; self.inY = inY; self.outX = outX; self.outY = outY
  }
  enum CodingKeys: String, CodingKey { case x, y, inX, inY, outX, outY }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(x, forKey: .x)
    try c.encode(y, forKey: .y)
    try c.encode(inX, forKey: .inX)
    try c.encode(inY, forKey: .inY)
    try c.encode(outX, forKey: .outX)
    try c.encode(outY, forKey: .outY)
  }

}
public struct ColorQualifier: Codable, Equatable, Sendable {
  public var key: [Double]
  public var tolerance = 10.0
  public var softness = 70.0
  public init(key: [Double], tolerance: Double = 10, softness: Double = 70) {
    self.key = key; self.tolerance = tolerance; self.softness = softness
  }
  enum CodingKeys: String, CodingKey { case key, tolerance, softness }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(key, forKey: .key)
    try c.encode(tolerance, forKey: .tolerance)
    try c.encode(softness, forKey: .softness)
  }

}
public enum MaskShape: Equatable, Sendable, Codable {
  case rectangle(MaskRect), ellipse(MaskRect), path([BezierPoint]), color(ColorQualifier), face(FaceMaskParams)
  enum Keys: String, CodingKey { case kind, params }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    switch try c.decode(String.self, forKey: .kind) {
    case "rectangle": self = .rectangle(try c.decode(MaskRect.self, forKey: .params))
    case "ellipse": self = .ellipse(try c.decode(MaskRect.self, forKey: .params))
    case "path": self = .path(try c.decode([BezierPoint].self, forKey: .params))
    case "face": self = .face(try c.decode(FaceMaskParams.self,forKey:.params))
    case "color": self = .color(try c.decode(ColorQualifier.self, forKey: .params))
    default: throw EditError.invalid("Unsupported mask kind. Project cannot be opened.")
    }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: Keys.self)
    switch self {
    case .rectangle(let p): try c.encode("rectangle", forKey: .kind); try c.encode(p, forKey: .params)
    case .ellipse(let p): try c.encode("ellipse", forKey: .kind); try c.encode(p, forKey: .params)
    case .path(let p): try c.encode("path", forKey: .kind); try c.encode(p, forKey: .params)
    case .face(let p): try c.encode("face",forKey:.kind);try c.encode(p,forKey:.params)
    case .color(let p): try c.encode("color", forKey: .kind); try c.encode(p, forKey: .params)
    }
  }
}
public struct MaskKeyTrack: Codable, Equatable, Sendable {
  public var path: String
  public var keys: [Keyframe]
  public init(path: String, keys: [Keyframe]) { self.path = path; self.keys = keys }
  enum CodingKeys: String, CodingKey { case path, keys }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(path, forKey: .path)
    try c.encode(keys, forKey: .keys)
  }

}
public struct ShapeKey: Codable, Equatable, Sendable {
  public var time: Time
  public var points: [BezierPoint]
  public var interp: KeyInterp = .smooth
  public init(time: Time, points: [BezierPoint], interp: KeyInterp = .smooth) { self.time = time; self.points = points; self.interp = interp }
  enum CodingKeys: String, CodingKey { case time, points, interp }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(time, forKey: .time)
    try c.encode(points, forKey: .points)
    try c.encode(interp, forKey: .interp)
  }

}
public struct EffectMask: Codable, Equatable, Sendable, Identifiable {
  public var id: UUID
  public var name: String
  public var enabled = true
  public var shape: MaskShape
  public var feather = 0.0
  public var combine = MaskCombine.add
  public var invert = false
  public var tracks: [MaskKeyTrack] = []
  public var shapeKeys: [ShapeKey] = []
  public init(id: UUID = UUID(), name: String, enabled: Bool = true, shape: MaskShape, feather: Double = 0,
    combine: MaskCombine = .add, invert: Bool = false, tracks: [MaskKeyTrack] = [], shapeKeys: [ShapeKey] = []) {
    self.id = id; self.name = name; self.enabled = enabled; self.shape = shape; self.feather = feather
    self.combine = combine; self.invert = invert; self.tracks = tracks; self.shapeKeys = shapeKeys
  }
  enum CodingKeys: String, CodingKey { case id, name, enabled, shape, feather, combine, invert, tracks, shapeKeys }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(enabled, forKey: .enabled)
    try c.encode(shape, forKey: .shape)
    try c.encode(feather, forKey: .feather)
    try c.encode(combine, forKey: .combine)
    try c.encode(invert, forKey: .invert)
    try c.encode(tracks.sorted { $0.path < $1.path }, forKey: .tracks)
    try c.encode(shapeKeys, forKey: .shapeKeys)
  }

}
public struct MaskSet: Codable, Equatable, Sendable {
  public var side = MaskSide.inside
  public var masks: [EffectMask] = []
  public init(side: MaskSide = .inside, masks: [EffectMask] = []) { self.side = side; self.masks = masks }
  enum CodingKeys: String, CodingKey { case side, masks }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(side, forKey: .side)
    try c.encode(masks, forKey: .masks)
  }

}

public enum MaskModel {
  public static func scaleSpatial(_ effects: inout [Effect], k: Double, from: CGSize, to: CGSize) {
    guard k != 1 || from != to else { return }
    let keyLimit=Double(max(to.width,to.height)),limit=8*keyLimit
    // Leave invalid values invalid; the existing validation path refuses them.
    func snap(_ value: Double, _ bounds: ClosedRange<Double>) -> Double { (try? KeyerValidation.snap(value,bounds)) ?? value }
    func position(_ v: Double, axis: String) -> Double {
      let a = axis == "cx" ? Double(from.width) : Double(from.height)
      let b = axis == "cx" ? Double(to.width) : Double(to.height)
      return b / 2 + snap(k * (v - a / 2),-limit...limit)
    }
    func points(_ input: [BezierPoint]) -> [BezierPoint] {
      input.map { p in BezierPoint(x: position(p.x, axis: "cx"), y: position(p.y, axis: "cy"),
        inX: snap(p.inX*k,-limit...limit), inY: snap(p.inY*k,-limit...limit), outX: snap(p.outX*k,-limit...limit), outY: snap(p.outY*k,-limit...limit)) }
    }
    func rect(_ p: MaskRect) -> MaskRect {
      MaskRect(cx: position(p.cx, axis: "cx"), cy: position(p.cy, axis: "cy"),
        halfWidth: snap(p.halfWidth*k,0...limit), halfHeight: snap(p.halfHeight*k,0...limit), rotation: p.rotation)
    }
    for i in effects.indices {
      if case .keyer(var p) = effects[i].payload {
        p.chromaSmoothing = snap(p.chromaSmoothing*k,0...keyLimit); p.fillHoles = snap(p.fillHoles*k,0...keyLimit); p.edgeDistance = snap(p.edgeDistance*k,0...keyLimit); p.shrinkExpand = snap(p.shrinkExpand*k,-keyLimit...keyLimit); p.soften = snap(p.soften*k,0...keyLimit)
        effects[i].payload = .keyer(p)
      }
      guard var set = effects[i].masks else { continue }
      for j in set.masks.indices {
        switch set.masks[j].shape {
        case .rectangle(let p): set.masks[j].shape = .rectangle(rect(p))
        case .ellipse(let p): set.masks[j].shape = .ellipse(rect(p))
        case .path(let p): set.masks[j].shape = .path(points(p))
        case .face(var p):
          for i in p.target.seeds.indices {
            p.target.seeds[i].box[0]=position(p.target.seeds[i].box[0],axis:"cx")
            p.target.seeds[i].box[1]=position(p.target.seeds[i].box[1],axis:"cy")
            p.target.seeds[i].box[2] *= k;p.target.seeds[i].box[3] *= k
          }
          p.shrinkExpand *= k;p.erode *= k;p.blur *= k
          set.masks[j].shape = .face(p)
        case .color: break
        }
        set.masks[j].feather = snap(set.masks[j].feather*k,0...limit)
        for t in set.masks[j].tracks.indices {
          let path = set.masks[j].tracks[t].path
          guard path != "rotation" else { continue }
          for n in set.masks[j].tracks[t].keys.indices {
            var key = set.masks[j].tracks[t].keys[n]
            key.value = path == "cx" || path == "cy" ? position(key.value, axis: path) : snap(key.value*k,0...limit)
            key.inSlope = key.inSlope.map { $0 * k }; key.outSlope = key.outSlope.map { $0 * k }
            set.masks[j].tracks[t].keys[n] = key
          }
        }
        for n in set.masks[j].shapeKeys.indices { set.masks[j].shapeKeys[n].points = points(set.masks[j].shapeKeys[n].points) }
      }
      effects[i].masks = set
    }
  }
}
