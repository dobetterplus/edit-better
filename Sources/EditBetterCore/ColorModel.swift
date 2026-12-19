import Foundation
import CryptoKit
import CoreVideo

public struct WheelZone: Codable, Equatable, Sendable {
  public var brightness = 0.0, angle = 0.0, amount = 0.0, saturation = 1.0
  public init() {}
}
public struct WheelsParams: Codable, Equatable, Sendable {
  public var global = WheelZone(), shadows = WheelZone(), midtones = WheelZone(), highlights = WheelZone()
  public var exposure = 0.0, temperature = 6504.0, tint = 0.0, hue = 0.0, mix = 100.0, spanStops = 5.0
  public init() {}
}
public struct CurvePoint: Codable, Equatable, Sendable {
  public var x: Double, y: Double
  public init(x: Double, y: Double) { self.x = x; self.y = y }
}
public struct Curve: Codable, Equatable, Sendable {
  public var points: [CurvePoint] = []
  public init(points: [CurvePoint] = []) { self.points = points }
}
public struct CurvesParams: Codable, Equatable, Sendable {
  public var luma = Curve(), red = Curve(), green = Curve(), blue = Curve()
  public var mix = 100.0
  public init() {}
}
public struct HueSatParams: Codable, Equatable, Sendable {
  public static let chromaGateRange: ClosedRange<Double> = 0...0.2
  public var hueVsHue = Curve(), hueVsSat = Curve(), hueVsLuma = Curve(), lumaVsSat = Curve(), satVsSat = Curve()
  public var chromaGate = 0.02, mix = 100.0
  public init() {}
  enum CodingKeys: String, CodingKey {
    case hueVsHue = "hue_vs_hue", hueVsSat = "hue_vs_sat", hueVsLuma = "hue_vs_luma"
    case lumaVsSat = "luma_vs_sat", satVsSat = "sat_vs_sat", chromaGate = "chroma_gate", mix
  }
}
public enum BuiltinConversion: String, Codable, Sendable { case ebExactV1 = "eb_exact_v1" }
public struct Look: Codable, Equatable, Sendable, Identifiable {
  public var id: UUID, name: String, effects: [Effect]
  public init(id: UUID = UUID(), name: String, effects: [Effect]) { self.id = id; self.name = name; self.effects = effects }
}
public enum EffectPayload: Equatable, Sendable, Codable {
  case heal(HealParams), skinSmooth(SkinSmoothParams), matchColor(MatchColorParams), whitenTeeth(WhitenTeethParams)
  case keyer(KeyerParams), matte(MatteParams)
  case colorWheels(WheelsParams), hueSatCurves(HueSatParams), colorCurves(CurvesParams)
  case customLUT(LUTReference), conversion(BuiltinConversion), look(UUID)
  case coreImage(filter: String, parameters: [String: Double])
  public var kind: String {
    switch self {
    case .heal: return "heal"
    case .skinSmooth: return "skin_smooth"
    case .whitenTeeth: return "whiten_teeth"
    case .matchColor: return "match_color"
    case .keyer: return "keyer"
    case .matte: return "matte"
    case .colorWheels: return "color_wheels"
    case .hueSatCurves: return "hue_sat_curves"
    case .colorCurves: return "color_curves"
    case .customLUT: return "custom_lut"
    case .conversion: return "conversion"
    case .look: return "look"
    case .coreImage: return "core_image"
    }
  }
  private enum Keys: String, CodingKey { case kind, params }
  private struct CIParams: Codable { var filter: String; var parameters: [String: Double] }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    let kind = try c.decode(String.self, forKey: .kind)
    switch kind {
    case "heal": self = .heal(try c.decode(HealParams.self, forKey: .params))
    case "skin_smooth": self = .skinSmooth(try c.decode(SkinSmoothParams.self, forKey: .params))
    case "whiten_teeth": self = .whitenTeeth(try c.decode(WhitenTeethParams.self,forKey:.params))
    case "match_color": self = .matchColor(try c.decode(MatchColorParams.self, forKey: .params))
    case "keyer": self = .keyer(try c.decode(KeyerParams.self, forKey: .params))
    case "matte": self = .matte(try c.decode(MatteParams.self, forKey: .params))
    case "color_wheels": self = .colorWheels(try c.decode(WheelsParams.self, forKey: .params))
    case "hue_sat_curves": self = .hueSatCurves(try c.decode(HueSatParams.self, forKey: .params))
    case "color_curves": self = .colorCurves(try c.decode(CurvesParams.self, forKey: .params))
    case "custom_lut": self = .customLUT(try c.decode(LUTReference.self, forKey: .params))
    case "conversion": self = .conversion(try c.decode(BuiltinConversion.self, forKey: .params))
    case "look": self = .look(try c.decode(UUID.self, forKey: .params))
    case "core_image": let p = try c.decode(CIParams.self, forKey: .params); self = .coreImage(filter: p.filter, parameters: p.parameters)
    default: throw EditError.invalid("Unsupported effect kind: \(kind). Project cannot be opened.")
    }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: Keys.self)
    try c.encode(kind, forKey: .kind)
    switch self {
    case .heal(let p): try c.encode(p, forKey: .params)
    case .skinSmooth(let p): try c.encode(p, forKey: .params)
    case .whitenTeeth(let p): try c.encode(p,forKey:.params)
    case .matchColor(let p): try c.encode(p, forKey: .params)
    case .keyer(let p): try c.encode(p, forKey: .params)
    case .matte(let p): try c.encode(p, forKey: .params)
    case .colorWheels(let p): try c.encode(p, forKey: .params)
    case .hueSatCurves(let p): try c.encode(p, forKey: .params)
    case .colorCurves(let p): try c.encode(p, forKey: .params)
    case .customLUT(let p): try c.encode(p, forKey: .params)
    case .conversion(let p): try c.encode(p, forKey: .params)
    case .look(let p): try c.encode(p, forKey: .params)
    case .coreImage(let f, let p): try c.encode(CIParams(filter: f, parameters: p), forKey: .params)
    }
  }
}
public struct Effect: Codable, Equatable, Sendable, Identifiable {
  public var id: UUID, name: String, enabled: Bool = true, payload: EffectPayload
  public var masks: MaskSet? = nil
  public init(id: UUID = UUID(), name: String, enabled: Bool = true, payload: EffectPayload) {
    self.id = id; self.name = name; self.enabled = enabled; self.payload = payload
  }
  public init(name: String, parameters: [String: Double] = [:]) {
    self.init(name: name, payload: .coreImage(filter: name, parameters: parameters))
  }
  /// UUID v5: the item's stable id is the namespace; kind/index name the entry.
  public static func migratedID(itemID: UUID, kind: String, index: Int) -> UUID {
    var namespace = itemID.uuid
    var name = withUnsafeBytes(of: &namespace) { Data($0) }
    name.append(Data("\(kind):\(index)".utf8))
    var bytes = Array(Insecure.SHA1.hash(data: name).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x50
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
  }
  public var parameters: [String: Double] { if case .coreImage(_, let p) = payload { return p }; return [:] }
  enum Keys: String, CodingKey { case id, name, enabled, parameters, kind, masks }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    name = try c.decode(String.self, forKey: .name)
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    masks = try c.decodeIfPresent(MaskSet.self, forKey: .masks)
    if c.contains(.kind) { payload = try EffectPayload(from: decoder) }
    else { payload = .coreImage(filter: name, parameters: try c.decodeIfPresent([String: Double].self, forKey: .parameters) ?? [:]) }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: Keys.self)
    try c.encode(id, forKey: .id); try c.encode(name, forKey: .name); try c.encode(enabled, forKey: .enabled)
    try payload.encode(to: encoder)
    if let masks, !masks.masks.isEmpty || masks.side != .inside { try c.encode(masks, forKey: .masks) }
  }
  public func validate() throws {
    func bound(_ v: Double, _ r: ClosedRange<Double>) throws {
      guard v.isFinite, r.contains(v) else { throw EditError.invalid("out_of_bounds") }
    }
    func finite(_ v: Double) throws { guard v.isFinite else { throw EditError.invalid("out_of_bounds: nonfinite") } }
    func curve(_ c: Curve, hue: Bool = false) throws {
      guard c.points.count <= 32 else { throw EditError.invalid("out_of_bounds: 32 curve points maximum") }
      let points = c.points.sorted { $0.x < $1.x }
      for (i, p) in points.enumerated() {
        try finite(p.x); try finite(p.y)
        if hue { guard p.x >= 0 && p.x < 360 else { throw EditError.invalid("out_of_bounds: hue x") } }
        if i > 0 && points[i-1].x >= p.x { throw EditError.invalid("out_of_bounds: duplicate curve x") }
      }
    }
    try KeyerValidation.validate(masks, payload: payload)
    switch payload {
    case .heal,.skinSmooth,.matchColor,.whitenTeeth: try FaceValidation.payload(payload)
    case .keyer(let p): try KeyerValidation.validate(p)
    case .matte(let p): try bound(p.mix, 0...100)
    case .colorWheels(let p):
      try bound(p.mix, 0...100); try bound(p.exposure, -10...10); try bound(p.temperature, 1500...25000); try bound(p.tint, -150...150)
      try finite(p.hue); try bound(p.spanStops, 0.5...10)
      for z in [p.global, p.shadows, p.midtones, p.highlights] {
        try finite(z.brightness); try finite(z.angle); try finite(z.amount); try bound(z.saturation, 0...Double.greatestFiniteMagnitude)
      }
    case .colorCurves(let p): try bound(p.mix, 0...100); for c in [p.luma,p.red,p.green,p.blue] { try curve(c) }
    case .hueSatCurves(let p):
      try bound(p.mix, 0...100); try bound(p.chromaGate, HueSatParams.chromaGateRange)
      for c in [p.hueVsHue,p.hueVsSat,p.hueVsLuma] { try curve(c, hue: true) }
      for c in [p.lumaVsSat,p.satVsSat] { try curve(c) }
    case .customLUT(let p): try p.validate()
    case .coreImage(_, let p): for v in p.values { try finite(v) }
    case .conversion, .look: break
    }
  }
}
public enum ParamValue: Codable, Equatable, Sendable {
  case number(Double), points([[Double]]), bool(Bool), string(String)
  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if let v = try? c.decode(Bool.self) { self = .bool(v) }
    else if let v = try? c.decode(Double.self) { self = .number(v) }
    else if let v = try? c.decode(String.self) { self = .string(v) }
    else { self = .points(try c.decode([[Double]].self)) }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self { case .number(let v): try c.encode(v); case .points(let v): try c.encode(v); case .bool(let v): try c.encode(v); case .string(let v): try c.encode(v) }
  }
}
public enum EffectPathError: Error, Equatable, CustomStringConvertible {
  case readOnlyLUTReplacement
  public var description: String { "replace a LUT with setEffect and a full LUTReference" }
}
public enum EffectPath {
  private static func nativeCurve(_ value:ParamValue) throws -> Curve {
    guard case .points(let pairs)=value,pairs.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isFinite) }) else { throw EditError.invalid("out_of_bounds") }
    return Curve(points:pairs.sorted { $0[0]<$1[0] }.map { CurvePoint(x:$0[0],y:$0[1]) })
  }
  public static func paths(for kind: String) -> [String] {
    let common = ["enabled", "name"]
    switch kind {
    case "color_wheels": return common + ["exposure","temperature","tint","hue","mix"] + ["global","shadows","midtones","highlights"].flatMap { z in ["brightness","angle","amount","saturation"].map { z + "." + $0 } }
    case "color_curves": return common + ["mix"] + ["luma","red","green","blue"].map { $0 + ".points" }
    case "hue_sat_curves": return common + ["mix","chroma_gate"] + ["hue_vs_hue","hue_vs_sat","hue_vs_luma","luma_vs_sat","sat_vs_sat"].map { $0 + ".points" }
    case "keyer": return common + ["key", "key_picked", "tolerance", "softness", "chroma_smoothing", "spill_level", "fill_holes", "edge_distance", "shrink_expand", "soften", "invert", "mix"]
    case "heal": return common + ["strength","mix"]
    case "skin_smooth": return common + ["amount","detail","edge","mix"]
    case "match_color": return common + ["light","color","mix"]
    case "matte": return common + ["mix"]
    case "custom_lut": return common + ["mix"]
    default: return common
    }
  }
  public static func get(_ effect: Effect, path: String) throws -> ParamValue {
    guard paths(for: effect.payload.kind).contains(path) || (path == "lut" && effect.payload.kind == "custom_lut") else { throw EditError.invalid("bad_path: \(path)") }
    // One enable state per entry (foreman, 10/3 D4): a migrated LUT may carry LUTReference.enabled == false;
    // reading and writing "enabled" covers both gates so the row checkbox and Claude can always turn it back on.
    if path == "enabled" { if case .customLUT(let r) = effect.payload { return .bool(effect.enabled && r.enabled) }; return .bool(effect.enabled) }
    if path == "name" { return .string(effect.name) }
    if case .keyer(let p) = effect.payload {
      switch path {
      case "key": return .points(p.key.map { [$0] } ?? [])
      case "key_picked": return .bool(p.keyPicked)
      case "invert": return .bool(p.invert)
      case "tolerance": return .number(p.tolerance)
      case "softness": return .number(p.softness)
      case "chroma_smoothing": return .number(p.chromaSmoothing)
      case "spill_level": return .number(p.spillLevel)
      case "fill_holes": return .number(p.fillHoles)
      case "edge_distance": return .number(p.edgeDistance)
      case "shrink_expand": return .number(p.shrinkExpand)
      case "soften": return .number(p.soften)
      case "mix": return .number(p.mix)
      default: throw EditError.invalid("bad_path")
      }
    }
    if case .heal(let p)=effect.payload { switch path { case "strength":return .number(p.strength);case "mix":return .number(p.mix);default:throw EditError.invalid("bad_path") } }
    if case .whitenTeeth(let p)=effect.payload {if path == "mix" {return .number(p.mix)};throw EditError.invalid("bad_path")}
    if case .skinSmooth(let p)=effect.payload { switch path { case "amount":return .number(p.amount);case "detail":return .number(p.detail);case "edge":return .number(p.edge);case "mix":return .number(p.mix);default:throw EditError.invalid("bad_path") } }
    if case .matchColor(let p)=effect.payload { switch path { case "light":return .number(p.light);case "color":return .number(p.color);case "mix":return .number(p.mix);default:throw EditError.invalid("bad_path") } }
    if case .matte(let p) = effect.payload, path == "mix" { return .number(p.mix) }
    switch effect.payload {
    case .customLUT(let p) where path == "mix": return .number(p.mix)
    case .colorCurves(let p) where path == "mix": return .number(p.mix)
    case .hueSatCurves(let p) where path == "mix": return .number(p.mix)
    case .hueSatCurves(let p) where path == "chroma_gate": return .number(p.chromaGate)
    default: break
    }
    func points(_ curve:Curve)->ParamValue { .points(curve.points.map { [$0.x,$0.y] }) }
    switch effect.payload {
    case .customLUT(let p) where path == "lut":return .string(p.digest)
    case .colorCurves(let p):
      switch path { case "luma.points":return points(p.luma);case "red.points":return points(p.red);case "green.points":return points(p.green);case "blue.points":return points(p.blue);default:break }
    case .hueSatCurves(let p):
      switch path { case "hue_vs_hue.points":return points(p.hueVsHue);case "hue_vs_sat.points":return points(p.hueVsSat);case "hue_vs_luma.points":return points(p.hueVsLuma);case "luma_vs_sat.points":return points(p.lumaVsSat);case "sat_vs_sat.points":return points(p.satVsSat);default:break }
    default:break
    }
    if case .colorWheels(let p)=effect.payload {
      switch path {
      case "exposure":return .number(p.exposure)
      case "temperature":return .number(p.temperature)
      case "tint":return .number(p.tint)
      case "hue":return .number(p.hue)
      case "mix":return .number(p.mix)
      default:
        let parts=path.components(separatedBy:".")
        guard parts.count==2 else { throw EditError.invalid("bad_path") }
        let zone:WheelZone
        switch parts[0] { case "global":zone=p.global;case "shadows":zone=p.shadows;case "midtones":zone=p.midtones;case "highlights":zone=p.highlights;default:throw EditError.invalid("bad_path") }
        switch parts[1] { case "brightness":return .number(zone.brightness);case "angle":return .number(zone.angle);case "amount":return .number(zone.amount);case "saturation":return .number(zone.saturation);default:throw EditError.invalid("bad_path") }
      }
    }
    let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(effect.payload)) as! [String: Any]
    var value: Any = object["params"]!
    for key in path == "lut" ? ["digest"] : path.components(separatedBy: ".") { value = (value as! [String: Any])[key]! }
    if path.hasSuffix(".points") { return .points((value as! [[String: Double]]).map { [$0["x"]!, $0["y"]!] }) }
    if let v = value as? String { return .string(v) }
    return .number((value as! NSNumber).doubleValue)
  }
  public static func set(_ effect: Effect, path: String, value: ParamValue) throws -> Effect {
    if path == "lut", case .customLUT = effect.payload { throw EffectPathError.readOnlyLUTReplacement }
    guard paths(for: effect.payload.kind).contains(path) else { throw EditError.invalid("bad_path: \(path)") }
    var result = effect
    if path == "enabled", case .bool(let v) = value {
      result.enabled = v
      if case .customLUT(var r) = result.payload { r.enabled = v; result.payload = .customLUT(r) }
    }
    else if path == "name", case .string(let v) = value { result.name = v }
    else if case .keyer(var p) = effect.payload {
      switch path {
      case "key":
        guard case .points(let pairs) = value, pairs.isEmpty || (pairs.count == 1 && pairs[0].count == 2) else { throw EditError.invalid("bad_path: wrong value type") }
        p.key = pairs.first
      case "key_picked", "invert":
        guard case .bool(let b) = value else { throw EditError.invalid("bad_path: wrong value type") }
        if path == "key_picked" { p.keyPicked=b } else { p.invert=b }
      default:
        guard case .number(let n) = value else { throw EditError.invalid("bad_path: wrong value type") }
        switch path {
        case "tolerance": p.tolerance=n
        case "softness": p.softness=n
        case "chroma_smoothing": p.chromaSmoothing=n
        case "spill_level": p.spillLevel=n
        case "fill_holes": p.fillHoles=n
        case "edge_distance": p.edgeDistance=n
        case "shrink_expand": p.shrinkExpand=n
        case "soften": p.soften=n
        case "mix": p.mix=n
        default: throw EditError.invalid("bad_path")
        }
      }
      result.payload = .keyer(p)
    }
    else if case .heal(var p)=effect.payload {
      guard case .number(let n)=value else { throw EditError.invalid("bad_path: wrong value type") }
      switch path { case "strength":p.strength=n;case "mix":p.mix=n;default:throw EditError.invalid("bad_path") }
      result.payload = .heal(p)
    }
    else if case .whitenTeeth(var p)=effect.payload {guard path == "mix",case .number(let value)=value else {throw EditError.invalid("bad_path")};p.mix=value;result.payload = .whitenTeeth(p)}
    else if case .skinSmooth(var p)=effect.payload {
      guard case .number(let n)=value else { throw EditError.invalid("bad_path: wrong value type") }
      switch path { case "amount":p.amount=n;case "detail":p.detail=n;case "edge":p.edge=n;case "mix":p.mix=n;default:throw EditError.invalid("bad_path") }
      result.payload = .skinSmooth(p)
    }
    else if case .matchColor(var p)=effect.payload {
      guard case .number(let n)=value else { throw EditError.invalid("bad_path: wrong value type") }
      switch path { case "light":p.light=n;case "color":p.color=n;case "mix":p.mix=n;default:throw EditError.invalid("bad_path") }
      result.payload = .matchColor(p)
    }
    else if case .matte(var p) = effect.payload, path == "mix" {
      guard case .number(let n) = value else { throw EditError.invalid("bad_path: wrong value type") }
      p.mix=n; result.payload = .matte(p)
    }
    else if case .customLUT(var p)=effect.payload, path == "mix" {
      guard case .number(let number)=value else { throw EditError.invalid("bad_path: wrong value type") }
      p.mix=number;result.payload = .customLUT(p)
    }
    else if case .colorCurves(var p)=effect.payload, path == "mix" {
      guard case .number(let number)=value else { throw EditError.invalid("bad_path: wrong value type") }
      p.mix=number;result.payload = .colorCurves(p)
    }
    else if case .hueSatCurves(var p)=effect.payload, path == "mix" || path == "chroma_gate" {
      guard case .number(let number)=value else { throw EditError.invalid("bad_path: wrong value type") }
      if path == "mix" { p.mix=number } else { p.chromaGate=number }
      result.payload = .hueSatCurves(p)
    }
    else if case .colorWheels(var p)=effect.payload {
      // JSONSerialization can round an NSNumber on re-encoding. Manual wheel
      // values are assigned directly so every accepted Double keeps its bits.
      guard case .number(let number)=value else { throw EditError.invalid("bad_path: wrong value type") }
      switch path {
      case "exposure":p.exposure=number
      case "temperature":p.temperature=number
      case "tint":p.tint=number
      case "hue":p.hue=number
      case "mix":p.mix=number
      default:
        let parts=path.components(separatedBy:".")
        guard parts.count==2 else { throw EditError.invalid("bad_path") }
        var zone:WheelZone
        switch parts[0] { case "global":zone=p.global;case "shadows":zone=p.shadows;case "midtones":zone=p.midtones;case "highlights":zone=p.highlights;default:throw EditError.invalid("bad_path") }
        switch parts[1] { case "brightness":zone.brightness=number;case "angle":zone.angle=number;case "amount":zone.amount=number;case "saturation":zone.saturation=number;default:throw EditError.invalid("bad_path") }
        switch parts[0] { case "global":p.global=zone;case "shadows":p.shadows=zone;case "midtones":p.midtones=zone;default:p.highlights=zone }
      }
      result.payload = .colorWheels(p)
    }
    else if case .colorCurves(var p)=effect.payload {
      let curve=try nativeCurve(value)
      switch path { case "luma.points":p.luma=curve;case "red.points":p.red=curve;case "green.points":p.green=curve;case "blue.points":p.blue=curve;default:throw EditError.invalid("bad_path") }
      result.payload = .colorCurves(p)
    }
    else if case .hueSatCurves(var p)=effect.payload {
      let curve=try nativeCurve(value)
      switch path { case "hue_vs_hue.points":p.hueVsHue=curve;case "hue_vs_sat.points":p.hueVsSat=curve;case "hue_vs_luma.points":p.hueVsLuma=curve;case "luma_vs_sat.points":p.lumaVsSat=curve;case "sat_vs_sat.points":p.satVsSat=curve;default:throw EditError.invalid("bad_path") }
      result.payload = .hueSatCurves(p)
    }
    else {
      guard path != "enabled" && path != "name" else { throw EditError.invalid("bad_path: wrong value type") }
      var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(effect.payload)) as! [String: Any]
      var params = object["params"] as! [String: Any]
      let keys = path == "lut" ? ["digest"] : path.components(separatedBy: ".")
      let v: Any
      switch value {
      case .number(let n): guard n.isFinite, path != "lut", !path.hasSuffix(".points") else { throw EditError.invalid("out_of_bounds") }; v = n
      case .points(let pairs):
        guard path.hasSuffix(".points"), pairs.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isFinite) }) else { throw EditError.invalid("out_of_bounds") }
        v = pairs.sorted { $0[0] < $1[0] }.map { ["x": $0[0], "y": $0[1]] }
      case .string(let s): guard path == "lut" else { throw EditError.invalid("bad_path: wrong value type") }; v = s
      case .bool: throw EditError.invalid("bad_path: wrong value type")
      }
      if keys.count == 2 { var inner = params[keys[0]] as! [String: Any]; inner[keys[1]] = v; params[keys[0]] = inner }
      else { params[keys[0]] = v }
      object["params"] = params
      result.payload = try JSONDecoder().decode(EffectPayload.self, from: JSONSerialization.data(withJSONObject: object))
    }
    try result.validate(); return result
  }
}
public enum EffectPlacement: Equatable, Sendable { case top, bottom, aboveConversion, index(Int) }
public enum ColorDomain: String, Codable, Sendable { case log, conversion, display }
public enum ColorDomains {
  public static func expanded(_ effects: [Effect], looks: [Look]) -> [Effect] {
    effects.flatMap { effect -> [Effect] in
      guard case .look(let id) = effect.payload else { return [effect] }
      guard let look = looks.first(where: { $0.id == id }) else {
        var placeholder = effect; placeholder.enabled = false
        return [placeholder]
      }
      return look.effects.map { entry in
        var entry = entry; entry.enabled = effect.enabled && entry.enabled
        return entry
      }
    }
  }
  /// Index in the expanded list, for renderer evaluation.
  public static func boundary(_ effects: [Effect], profile: InputProfile, looks: [Look]) -> Int? {
    guard profile.isLog else { return nil }
    return expanded(effects, looks: looks).firstIndex {
      guard $0.enabled else { return false }
      switch $0.payload {
      case .conversion: return true
      case .customLUT(let r): return r.enabled && r.accepts(profile) && r.inputDomain.profile.isLog && r.outputDomain == .rec709
      default: return false
      }
    }
  }
  /// The index supplied here is also in the expanded list.
  public static func domain(at index: Int, in effects: [Effect], profile: InputProfile, looks: [Look]) -> ColorDomain {
    guard profile.isLog else { return .display }
    guard let b = boundary(effects, profile: profile, looks: looks) else { return .log }
    return index < b ? .log : (index == b ? .conversion : .display)
  }
  /// Inspector/state row index. A Look containing the boundary is a conversion row.
  public static func topLevelDomain(row: Int, in effects: [Effect], profile: InputProfile, looks: [Look]) -> ColorDomain {
    guard profile.isLog else { return .display }
    guard effects.indices.contains(row), let b = boundary(effects, profile: profile, looks: looks) else { return .log }
    let first = expanded(Array(effects.prefix(row)), looks: looks).count
    let count = expanded([effects[row]], looks: looks).count
    if (first..<(first + count)).contains(b) { return .conversion }
    return first > b ? .display : .log
  }
  public static func showsTags(profile: InputProfile) -> Bool { profile.isLog }
}
extension TimelineItem {
  /// Exact EM-06 selection when a reader knows the item's effective input profile.
  public func customLUT(for profile: InputProfile) -> LUTReference? {
    let references = effects.compactMap { effect -> LUTReference? in
      if case .customLUT(let reference) = effect.payload { return reference }; return nil
    }
    return references.first { $0.accepts(profile) && $0.inputDomain.profile.isLog && $0.outputDomain == .rec709 }
      ?? references.first
  }
  /// Compatibility shim ONLY for setCustomLUT and CustomLUTSection. Other readers
  /// must use customLUT(for:) with the effective profile, or iterate the effect list.
  public var customLUT: LUTReference? {
    get { guard let index = customLUTIndex else { return nil }; if case .customLUT(let r) = effects[index].payload { return r }; return nil }
    set {
      if let r = newValue {
        if let i = customLUTIndex { effects[i].payload = .customLUT(r) }
        else { effects.append(Effect(name: "Custom LUT 1", payload: .customLUT(r))) }
      } else { effects.removeAll { if case .customLUT = $0.payload { return true }; return false } }
    }
  }
  private var customLUTIndex: Int? {
    // The compatibility setter has no project/profile argument.
    effects.firstIndex { if case .customLUT(let r) = $0.payload { return r.inputDomain.profile.isLog && r.outputDomain == .rec709 }; return false }
      ?? effects.firstIndex { if case .customLUT = $0.payload { return true }; return false }
  }
}

public enum LUTUsage {
  /// One owner-aware traversal; disabled entries still travel with copy/save.
  public static func entries(items: [TimelineItem], looks: [Look]) -> [(item: TimelineItem, effect: Effect)] {
    var result: [(item: TimelineItem, effect: Effect)] = []
    func visit(_ item: TimelineItem) {
      for effect in ColorDomains.expanded(item.effects, looks: looks) {
        if case .customLUT = effect.payload { result.append((item, effect)) }
      }
      switch item.content { case .compound(let s), .storyline(let s): s.items.forEach(visit); default: break }
      item.connected.map(\.item).forEach(visit)
    }
    items.forEach(visit); return result
  }
  public static func references(items: [TimelineItem], looks: [Look]) -> [(String, LUTReference)] {
    entries(items: items, looks: looks).compactMap { entry in
      guard case .customLUT(let reference) = entry.effect.payload else { return nil }
      return (entry.item.name, reference)
    }
  }
  public static func digests(items: [TimelineItem], looks: [Look]) -> [String] {
    Array(Set(references(items: items, looks: looks).map { $0.1.digest })).sorted()
  }
}
public enum PreviewPolicy: String, Codable, Sendable { case committedOnly, allowLivePreview }
public struct ScopeRegion: Codable, Equatable, Sendable {
  public var x0: Double, y0: Double, x1: Double, y1: Double
  public init(x0: Double, y0: Double, x1: Double, y1: Double) { self.x0=x0; self.y0=y0; self.x1=x1; self.y1=y1 }
  public init(from decoder: Decoder) throws { let c = try decoder.singleValueContainer(); let v = try c.decode([Double].self); guard v.count == 4, v.allSatisfy({ $0.isFinite && (0...1).contains($0) }), v[0] < v[2], v[1] < v[3] else { throw EditError.invalid("Invalid scope region") }; self.init(x0:v[0],y0:v[1],x1:v[2],y1:v[3]) }
  public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode([x0,y0,x1,y1]) }
}
extension Notification.Name { public static let editBetterScopeRegionChanged = Notification.Name("editBetterScopeRegionChanged") }

/// Frozen SN-01 wire shape. Lane 2 fills these values; nil reasons live in validity.
public struct ScopeSummary: Codable, Equatable, Sendable {
  public struct Frame: Codable, Equatable, Sendable {
    public var time = 0.0, tc = "00:00:00:00", item: UUID?, media = ViewerMedia.original
    public var size: [Int] = [], origin = "top-left, y down", space = "Rec709", scale = "0-100 = codes 64-940"
    public var inputProfile = InputProfile.unknown, conversion = "none", source = "viewer"
    public init() {}
    enum CodingKeys: String, CodingKey { case time, tc, item, media, size, origin, space, scale, inputProfile = "input_profile", conversion, source }
    public func encode(to encoder: Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(time,forKey:.time); try c.encode(tc,forKey:.tc); try c.encode(item,forKey:.item); try c.encode(media,forKey:.media); try c.encode(size,forKey:.size); try c.encode(origin,forKey:.origin); try c.encode(space,forKey:.space); try c.encode(scale,forKey:.scale); try c.encode(inputProfile,forKey:.inputProfile); try c.encode(conversion,forKey:.conversion); try c.encode(source,forKey:.source)
    }
  }
  public struct RGB: Codable, Equatable, Sendable {
    public var R: Double?, G: Double?, B: Double?
    public init(R: Double? = nil, G: Double? = nil, B: Double? = nil) { self.R=R; self.G=G; self.B=B }
    enum CodingKeys: String, CodingKey { case R,G,B }
    public func encode(to encoder: Encoder) throws { var c=encoder.container(keyedBy:CodingKeys.self); try c.encode(R,forKey:.R); try c.encode(G,forKey:.G); try c.encode(B,forKey:.B) }
  }
  public struct Luma: Codable, Equatable, Sendable {
    public var p: [String: Double?] = [:], mean: Double?, extents: [Double]?
    public var pctBelow0: Double?, pctAbove100: Double?, pctAbove105: Double?
    public init() {}
    enum CodingKeys: String, CodingKey { case p,mean,extents,pctBelow0 = "pct_below_0",pctAbove100 = "pct_above_100",pctAbove105 = "pct_above_105" }
    public func encode(to encoder: Encoder) throws { var c=encoder.container(keyedBy:CodingKeys.self); try c.encode(p,forKey:.p); try c.encode(mean,forKey:.mean); try c.encode(extents,forKey:.extents); try c.encode(pctBelow0,forKey:.pctBelow0); try c.encode(pctAbove100,forKey:.pctAbove100); try c.encode(pctAbove105,forKey:.pctAbove105) }
  }
  public struct RGBStats: Codable, Equatable, Sendable {
    public var p1 = RGB(), p50 = RGB(), p99 = RGB(), mean = RGB()
    public init() {}
  }
  public struct Band: Codable, Equatable, Sendable {
    public var R: Double?, G: Double?, B: Double?, Cb: Double?, Cr: Double?, pct = 0.0
    public init() {}
    enum CodingKeys: String, CodingKey { case R,G,B,Cb,Cr,pct }
    public func encode(to encoder: Encoder) throws { var c=encoder.container(keyedBy:CodingKeys.self); try c.encode(R,forKey:.R); try c.encode(G,forKey:.G); try c.encode(B,forKey:.B); try c.encode(Cb,forKey:.Cb); try c.encode(Cr,forKey:.Cr); try c.encode(pct,forKey:.pct) }
  }
  public struct MeanVector: Codable, Equatable, Sendable {
    public var angle: Double?, chroma: Double?
    public init() {}
    enum CodingKeys: String, CodingKey { case angle,chroma }
    public func encode(to encoder: Encoder) throws { var c=encoder.container(keyedBy:CodingKeys.self); try c.encode(angle,forKey:.angle); try c.encode(chroma,forKey:.chroma) }
  }
  public struct Vectorscope: Codable, Equatable, Sendable {
    public var meanVec = MeanVector(), p99Chroma: Double?, hueHist12: [Double]?, skinLineDeg = 123.0, outOfGamutPct: Double?
    public init() {}
    enum CodingKeys: String, CodingKey { case meanVec = "mean_vec",p99Chroma = "p99_chroma",hueHist12 = "hue_hist_12",skinLineDeg = "skin_line_deg",outOfGamutPct = "out_of_gamut_pct" }
    public func encode(to encoder: Encoder) throws { var c=encoder.container(keyedBy:CodingKeys.self); try c.encode(meanVec,forKey:.meanVec); try c.encode(p99Chroma,forKey:.p99Chroma); try c.encode(hueHist12,forKey:.hueHist12); try c.encode(skinLineDeg,forKey:.skinLineDeg); try c.encode(outOfGamutPct,forKey:.outOfGamutPct) }
  }
  public struct SpatialLuma: Codable, Equatable, Sendable {
    public var columns8P50: [Double?] = []
    public init() {}
    enum CodingKeys: String, CodingKey { case columns8P50 = "columns_8_p50" }
  }
  public struct Region: Codable, Equatable, Sendable {
    public var box: ScopeRegion, n: Int, rejectedPct: Double
    public var yMean: Double?, hue: Double?, streakAxis: Double?, chroma: Double?, hueSpread: Double?, deltaToSkinLine: Double?, rgbMean: RGB?
    public init(box: ScopeRegion, n: Int, rejectedPct: Double) { self.box=box; self.n=n; self.rejectedPct=rejectedPct }
    enum CodingKeys: String, CodingKey { case box,n,rejectedPct = "rejected_pct",yMean = "Y_mean",hue,streakAxis = "streak_axis",chroma,hueSpread = "hue_spread",deltaToSkinLine = "delta_to_skin_line",rgbMean = "rgb_mean" }
    public func encode(to encoder: Encoder) throws { var c=encoder.container(keyedBy:CodingKeys.self); try c.encode(box,forKey:.box); try c.encode(n,forKey:.n); try c.encode(rejectedPct,forKey:.rejectedPct); try c.encode(yMean,forKey:.yMean); try c.encode(hue,forKey:.hue); try c.encode(streakAxis,forKey:.streakAxis); try c.encode(chroma,forKey:.chroma); try c.encode(hueSpread,forKey:.hueSpread); try c.encode(deltaToSkinLine,forKey:.deltaToSkinLine); try c.encode(rgbMean,forKey:.rgbMean) }
  }
  public var v = 1, frame = Frame(), luma = Luma(), rgb = RGBStats()
  public var balanceByBand: [String: Band?] = [:], vectorscope = Vectorscope(), spatialLuma = SpatialLuma(), region: Region?
  public var validity: [String: String] = [:]
  public init() {}
  enum CodingKeys: String, CodingKey { case v,frame,luma,rgb,balanceByBand = "balance_by_band",vectorscope,spatialLuma = "spatial_luma",region,validity }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(v,forKey:.v); try c.encode(frame,forKey:.frame); try c.encode(luma,forKey:.luma); try c.encode(rgb,forKey:.rgb); try c.encode(balanceByBand,forKey:.balanceByBand); try c.encode(vectorscope,forKey:.vectorscope); try c.encode(spatialLuma,forKey:.spatialLuma); try c.encode(region,forKey:.region); try c.encode(validity,forKey:.validity)
  }
}
