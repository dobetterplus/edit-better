import Foundation

public struct CameraDetection: Equatable, Sendable {
  public let profile: InputProfile
  public let evidence: String
  public init(profile: InputProfile, evidence: String) { self.profile=profile;self.evidence=evidence }
}
public enum CameraMetadata {
  private final class PanasonicParser: NSObject, XMLParserDelegate {
    var current="", gamma: String?, gamut: String?, text=""
    var gammas: [String]=[], gamuts: [String]=[]
    func parser(_ parser: XMLParser,didStartElement name: String,namespaceURI: String?,qualifiedName qName: String?,attributes attributeDict: [String:String]) {
      current=name.components(separatedBy:":").last!.lowercased();text=""
    }
    func parser(_ parser: XMLParser,foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser,didEndElement name: String,namespaceURI: String?,qualifiedName qName: String?) {
      let tag=name.components(separatedBy:":").last!.lowercased()
      if tag == current {
        if tag == "capturegamma" { gammas.append(text.trimmingCharacters(in:.whitespacesAndNewlines)) }
        if tag == "capturegamut" { gamuts.append(text.trimmingCharacters(in:.whitespacesAndNewlines)) }
      }
      current="";text=""
    }
  }
  public static func panasonic(_ xml: String) -> CameraDetection {
    let delegate=PanasonicParser(), parser=XMLParser(data:Data(xml.utf8))
    parser.delegate=delegate; parser.shouldResolveExternalEntities=false
    guard parser.parse(),Set(delegate.gammas).count == 1,Set(delegate.gamuts).count == 1,
      let gamma=delegate.gammas.first,let gamut=delegate.gamuts.first else {
      return CameraDetection(profile:.unknown,evidence:"Panasonic metadata: missing, conflicting or invalid CaptureGamma/CaptureGamut")
    }
    let evidence="Panasonic metadata: CaptureGamma \(gamma), CaptureGamut \(gamut)"
    return CameraDetection(profile:gamma.lowercased() == "v-log" && gamut.lowercased() == "v-gamut" ? .vLog : .unknown,evidence:evidence)
  }
  public static func detect(transfer: String?, cameraMetadata: [String:String] = [:]) -> CameraDetection {
    var detections: [CameraDetection]=[]
    for (key,value) in cameraMetadata.sorted(by: { $0.key < $1.key }) where InputProfile.knownCameraKey(key) {
      if key.lowercased().contains("semi-pro.metadata.xml") { detections.append(panasonic(value));continue }
      let token=value.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
      if ["apple log","applelog"].contains(token) { detections.append(.init(profile:.appleLog,evidence:"Camera metadata: \(key) = \(value)")) }
      // An isolated Panasonic gamma does not prove the camera gamut.
      if ["v-log","vlog"].contains(token) { detections.append(.init(profile:.unknown,evidence:"Camera metadata: \(key) = \(value); V-Gamut not established")) }
    }
    if !detections.isEmpty {
      let profiles=Set(detections.map(\.profile))
      if profiles.count == 1 { return .init(profile:detections[0].profile,evidence:detections.map(\.evidence).joined(separator:"; ")) }
      return .init(profile:.unknown,evidence:"Conflicting camera metadata: "+detections.map(\.evidence).joined(separator:"; "))
    }
    let token=(transfer ?? "").lowercased().replacingOccurrences(of:"_",with:" ")
    if ["apple log","applelog"].contains(token) { return .init(profile:.appleLog,evidence:"Format transfer function: \(transfer!)") }
    if ["rec.709","rec709","bt.709","itu r 709 2","srgb"].contains(token) { return .init(profile:.rec709,evidence:"Format transfer function: \(transfer!)") }
    return .init(profile:.unknown,evidence:transfer.map { "Unrecognized format transfer function: \($0)" } ?? "No recognized camera-log metadata")
  }
}
