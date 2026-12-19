import Foundation

// WO-08 step-0 STUB (S0-B). Owned by lane 1b (L1b): on-device speech into the panel input (VI-01..05). Info.plist
// carries NSMicrophoneUsageDescription + NSSpeechRecognitionUsageDescription (P2); nothing asks for permission until
// lane 1b's code runs.
@MainActor final class VoiceInput {
  var available: Bool { false }
}
