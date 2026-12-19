import Foundation
import CoreML
import CryptoKit

public enum TeethReadError: Error, CustomStringConvertible, Sendable {
  case unavailable(String), prediction(String), unreadableBlock(String)
  public var description: String {
    switch self {
    case .unavailable(let reason):"teeth reader unavailable: \(reason)"
    case .prediction(let reason):"teeth reader unavailable: Core ML \(reason)"
    case .unreadableBlock(let reason):"teeth reader unavailable: unreadable block \(reason)"
    }
  }
}
/// An owned, contiguous fp32 tensor. No Core ML output storage survives prediction.
struct TeethTensor: @unchecked Sendable {
  var shape: [Int]
  private var owned: [Float]
  private var borrowed: MLMultiArray?
  var values: [Float] {
    get {if let borrowed {return Array(UnsafeBufferPointer(start:borrowed.dataPointer.assumingMemoryBound(to:Float.self),count:borrowed.count))};return owned}
    set {owned=newValue;borrowed=nil}
  }
  init(_ shape: [Int],_ values: [Float]) { self.shape=shape;self.owned=values;self.borrowed=nil }
  static var noCopyFault: Bool {ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_TEETH_NOCOPY"] == "1"}
  func multiArray() throws -> MLMultiArray {
    guard shape.reduce(1,*) == values.count else { throw TeethReadError.prediction("tensor shape mismatch") }
    let a=try MLMultiArray(shape:shape.map(NSNumber.init),dataType:.float32)
    values.withUnsafeBufferPointer { a.dataPointer.assumingMemoryBound(to:Float.self).update(from:$0.baseAddress!,count:values.count) }
    return a
  }
  init(copying a: MLMultiArray) throws {
    guard a.dataType == .float32 else { throw TeethReadError.prediction("non-fp32 output") }
    shape=a.shape.map(\.intValue);owned=[];borrowed=nil
    if Self.noCopyFault {borrowed=a;return}
    let strides=a.strides.map(\.intValue),ptr=a.dataPointer.assumingMemoryBound(to:Float.self)
    let contiguous=strides == shape.indices.map { shape.dropFirst($0+1).reduce(1,*) }
    if contiguous { owned=Array(UnsafeBufferPointer(start:ptr,count:a.count)) }
    else {
      owned=[Float](repeating:0,count:a.count)
      for i in owned.indices { var q=i,offset=0;for axis in shape.indices.reversed() { offset+=(q%shape[axis])*strides[axis];q/=shape[axis] };owned[i]=ptr[offset] }
    }
  }
}
public final class TeethModels: @unchecked Sendable {
  public static let modelDigest="5e86d709d42fcbd20e11733832864ae1702e7f831f8215d3155e30699450327f"
  /// SHA-256 of the kit's SHA256SUMS as shipped. Separate from `modelDigest` (which names the model set in saved
  /// face readings and must not change with a credits edit): the 12/19 credits rewording changed only this.
  static let manifestDigest="f41b3d89a190844bf3dcd418b99bf41413cdb7b14fbddd816185886deb7f37aa"
  public static var directory: URL {
    if Bundle.main.bundleURL.pathExtension == "app" { return Bundle.main.resourceURL!.appendingPathComponent("TeethModels") }
    return URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/TeethModels")
  }
  private static let singleton: Result<TeethModels,Error> = Result { try TeethModels(directory:directory) }
  public static func shared() throws -> TeethModels { try singleton.get() }
  private let lock=NSLock()
  private let modelDirectory: URL
  private var models=[String:MLModel](),calls=[String:Int]()
  var constants=[String:TeethTensor]()
  public var callCounts: [String:Int] { lock.withLock { calls } }
  public static func verify(directory: URL) throws {
    do {
      let manifest=try Data(contentsOf:directory.appendingPathComponent("SHA256SUMS"))
      guard hex(manifest) == manifestDigest else { throw TeethReadError.unavailable("model manifest changed") }
      guard let lines=String(data:manifest,encoding:.utf8) else { throw TeethReadError.unavailable("invalid manifest") }
      for line in lines.split(separator:"\n") {
        let parts=line.split(maxSplits:1,whereSeparator:{$0 == " " || $0 == "\t"})
        guard parts.count == 2 else { throw TeethReadError.unavailable("invalid manifest row") }
        let path=String(parts[1]).trimmingCharacters(in:.whitespaces)
        guard path.hasPrefix("./"),!path.split(separator:"/").contains(".."),
          hex(try Data(contentsOf:directory.appendingPathComponent(path),options:.mappedIfSafe)) == parts[0] else {
          throw TeethReadError.unavailable("model checksum mismatch: \(path)")
        }
      }
    } catch let e as TeethReadError { throw e }
    catch { throw TeethReadError.unavailable(String(describing:error)) }
  }
  static func hex(_ data: Data) -> String { SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() }
  private init(directory: URL) throws {
    modelDirectory=directory
    try Self.verify(directory:directory)
    struct TensorSpec: Decodable { var shape: [Int];var offset,bytes: Int }
    struct Metadata: Decodable { var tensors: [String:TensorSpec] }
    let meta=try JSONDecoder().decode(Metadata.self,from:Data(contentsOf:directory.appendingPathComponent("constants.json")))
    let blob=try Data(contentsOf:directory.appendingPathComponent("constants.bin"))
    for (name,t) in meta.tensors {
      guard t.offset >= 0,t.bytes == t.shape.reduce(1,*)*4,t.offset+t.bytes <= blob.count else { throw TeethReadError.unavailable("invalid constant \(name)") }
      let values=blob[t.offset..<t.offset+t.bytes].withUnsafeBytes { raw in (0..<(t.bytes/4)).map { Float(bitPattern:UInt32(littleEndian:raw.loadUnaligned(fromByteOffset:$0*4,as:UInt32.self))) } }
      constants[name]=TeethTensor(t.shape,values)
    }
    let configuration=MLModelConfiguration();configuration.computeUnits = .cpuAndGPU
    for name in ["easyportrait_1024_fp32"] {
      do { models[name]=try autoreleasepool {try MLModel(contentsOf:directory.appendingPathComponent(name+".mlmodelc"),configuration:configuration)} }
      catch { throw TeethReadError.unavailable("\(name): \(error)") }
    }
  }
  func run(_ name: String,_ feeds: [String:TeethTensor]) throws -> [String:TeethTensor] {
    try TeethPredictionLifetime.begin();defer {TeethPredictionLifetime.end()}
    return try autoreleasepool {try lock.withLock {
      // EdgeTAM is loaded only when the legacy fallback actually asks for it.
      if models[name] == nil {
        let config=MLModelConfiguration();config.computeUnits = .cpuAndGPU
        models[name]=try MLModel(contentsOf:modelDirectory.appendingPathComponent(name+".mlmodelc"),configuration:config)
      }
      guard let model=models[name] else { throw TeethReadError.prediction("missing model \(name)") }
      do {
        let trace=TeethTracker.timingForChecks,begin=TeethTracker.timingForChecks == nil ? 0 : CFAbsoluteTimeGetCurrent()
        var arrays=try feeds.mapValues {try $0.multiArray()}
        if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_TEETH_PREDICT"] == "1",name == "easyportrait_1024_fp32" {
          arrays["image"]=try MLMultiArray(shape:[1],dataType:.float32) // actual Core ML constraint failure
        }
        let input=try MLDictionaryFeatureProvider(dictionary:arrays)
        let predicted=trace == nil ? 0 : CFAbsoluteTimeGetCurrent()
        trace?("ML/"+name+"/feeds",predicted-begin)
        calls[name,default:0]+=1
        let result=try model.prediction(from:input)
        let copied=trace == nil ? 0 : CFAbsoluteTimeGetCurrent()
        trace?("ML/"+name+"/predict",copied-predicted)
        var owned=[String:TeethTensor]()
        for key in result.featureNames {
          guard let a=result.featureValue(for:key)?.multiArrayValue else { throw TeethReadError.prediction("missing tensor \(key)") }
          owned[key]=try TeethTensor(copying:a)
        }
        trace?("ML/"+name+"/copy",CFAbsoluteTimeGetCurrent()-copied)
        return owned
      } catch let e as TeethReadError { throw e }
      catch { throw TeethReadError.prediction("\(name): \(error)") }
    }}
  }
}
