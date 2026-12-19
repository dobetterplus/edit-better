import Foundation

public enum CaptureVerdict {
  public static func validate(exitStatus:Int32,log:String,markers:[String] = []) throws {
    let missing = markers.filter{!log.contains($0)}
    let captureOK = log.contains("WindowServer surface, NOT cacheDisplay")
    let failures = log.split(separator:"\n").filter {
      $0.contains("LIVE CAPTURE FAILED") || $0.contains("LIVE CAPTURE REFUSED") || $0.contains("NAV ERROR") || $0.contains("seek failed")
    }
    guard exitStatus == 0, missing.isEmpty, captureOK,failures.isEmpty else {
      throw EditError.invalid("Child proof failed: exit=\(exitStatus), missingMarkers=\(missing), navigationMarkersPassed=\(missing.isEmpty), WindowServerCapture=\(captureOK); reasons=\(failures.joined(separator:" | "))")
    }
    try CaptureIntegrity.validate(activeNotice:false,log:log)
  }
}
