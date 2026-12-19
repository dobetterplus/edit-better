import Foundation

public enum AlphaMode: String, Codable, Sendable { case straight, premultiplied }
public enum VariableValue: Codable, Equatable, Sendable {
  case string(String), number(Double), boolean(Bool), color([Double])
  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if let v = try? c.decode(Bool.self) { self = .boolean(v) }
    else if let v = try? c.decode(Double.self) { self = .number(v) }
    else if let v = try? c.decode(String.self) { self = .string(v) }
    else { self = .color(try c.decode([Double].self)) }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self { case .string(let v): try c.encode(v); case .number(let v): try c.encode(v); case .boolean(let v): try c.encode(v); case .color(let v): try c.encode(v) }
  }
}
public enum MotionVariableType: String, Codable, Sendable { case string, number, color, boolean, `enum` }
/// HyperFrames declarations allow simple values or labelled menu options.
public enum MotionVariableOption: Codable, Equatable, Sendable, ExpressibleByStringLiteral {
  case value(String), labelled(value: String, label: String)
  public var value: String { switch self { case .value(let v), .labelled(let v, _): return v } }
  public var label: String { switch self { case .value(let v): return v; case .labelled(_, let label): return label } }
  public init(stringLiteral value: String) { self = .value(value) }
  private enum CodingKeys: String, CodingKey { case value, label }
  public init(from decoder: Decoder) throws {
    if let value = try? decoder.singleValueContainer().decode(String.self) { self = .value(value) }
    else { let c = try decoder.container(keyedBy: CodingKeys.self); self = .labelled(value: try c.decode(String.self, forKey: .value), label: try c.decode(String.self, forKey: .label)) }
  }
  public func encode(to encoder: Encoder) throws {
    switch self {
    case .value(let value): var c = encoder.singleValueContainer(); try c.encode(value)
    case .labelled(let value, let label): var c = encoder.container(keyedBy: CodingKeys.self); try c.encode(value, forKey: .value); try c.encode(label, forKey: .label)
    }
  }
}
public struct MotionVariable: Codable, Equatable, Sendable {
  public var id: String, type: MotionVariableType, label: String, defaultValue: VariableValue
  public var options: [MotionVariableOption]?, min: Double?, max: Double?
  enum CodingKeys: String, CodingKey { case id, type, label, defaultValue = "default", options, min, max }
  public init(id: String, type: MotionVariableType, label: String, defaultValue: VariableValue, options: [MotionVariableOption]? = nil, min: Double? = nil, max: Double? = nil) {
    self.id = id; self.type = type; self.label = label; self.defaultValue = defaultValue; self.options = options; self.min = min; self.max = max
  }
}
public enum GeneratedPurpose: String, Codable, Sendable { case title, transition }
public struct GeneratedSource: Codable, Equatable, Sendable {
  /// Accepted values awaiting their keyed movie. Absent in existing projects.
  public var pendingPlan: MotionGraphics.RenderPlan?
  public var kind = "hyperframes"
  public var folder: String, toolVersion: String, htmlDigest: String
  public var variables: [MotionVariable], values: [String: VariableValue]
  public var fps: Double, width: Int, height: Int, seconds: Double, purpose: GeneratedPurpose
  public init(folder: String, toolVersion: String, htmlDigest: String, variables: [MotionVariable] = [], values: [String: VariableValue] = [:], fps: Double, width: Int, height: Int, seconds: Double, purpose: GeneratedPurpose = .title) {
    self.folder = folder; self.toolVersion = toolVersion; self.htmlDigest = htmlDigest; self.variables = variables; self.values = values
    self.fps = fps; self.width = width; self.height = height; self.seconds = seconds; self.purpose = purpose
  }
}
