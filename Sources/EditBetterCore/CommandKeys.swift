import Foundation

/// One allow-list for the selection-fallback commands. The socket envelope is universal.
public enum CommandKeys {
  public static let masterPlan: Set<String> = ["stage", "remove", "beats", "sample"]
  public static let envelope: Set<String> = ["v", "id", "cmd"]
  public static let motion: [String: Set<String>] = [
    "motion_state": ["items", "time"],
    "set_motion": ["items", "params", "reset", "mode", "confirm"],
    "set_keyframe": ["items", "path", "time", "value", "interp", "in_slope", "out_slope", "confirm"],
    "remove_keyframe": ["items", "path", "time"],
    "move_keyframe": ["item", "path", "from", "to", "value", "confirm"],
    "clear_animation": ["items", "paths"],
    "move_row": ["clip", "row", "action", "to"],
    "set_move": ["items", "row", "amount", "duration", "ease", "enabled", "confirm"],
    "apply_move": ["items", "move", "amount", "duration", "start", "ease", "direction", "confirm"],
    "set_focus": ["items", "point"],
    "moves_list": [], "save_move": ["item", "name", "replace"],
    "apply_saved_move": ["items", "start", "move_id", "name"],
    "rename_move": ["move_id", "name", "to"], "delete_move": ["move_id", "name", "confirm"],
    "evaluate": ["item", "path", "times"],
    "picture_in_picture": ["item", "corner", "scale", "confirm"], "split_layout": ["items"],
  ]
  public static let color: [String: Set<String>] = [
    "state": ["items"], "select": ["items"],
    "add_effect": ["items", "kind", "lut", "look", "filter", "parameters", "at", "params", "confirm"],
    "set_params": ["items", "effect", "params", "confirm"],
    "move_effect": ["items", "effect", "to"],
    "remove_effect": ["items", "effect"], "reset_effect": ["items", "effect"],
    "set_enabled": ["items", "effect", "enabled", "confirm"],
    "rename_effect": ["items", "effect", "name"],
    // ParitySelfTest's camera request includes effect; the foreman explicitly tolerates it.
    "set_input_profile": ["profile", "assets", "items", "effect"],
    "compare_conversion": ["on"], "batch": ["name", "commands", "dry_run"],
  ]
  /// WO-08 (S0-B): every step-3 command and its accepted keys. One row per name in `StepThreeRouters.names`
  /// (BR-C2 asserts the two sets are equal). Lanes fill the routers; a new key here is a foreman decision.
  public static let stepThree: [String: Set<String>] = [
    // Timeline parity (P1/P2 contract).
    "list_assets": [], "import_file": ["path"],
    "place_clip": ["asset", "source_in_s", "source_out_s", "at_s", "mode", "lane", "video_only"],
    "lift_to_lane": ["clip", "lane"], "duplicate": ["clip", "at_s", "lane"],
    "copy": ["clips"], "cut": ["clips"], "paste": ["at_s", "connected"],
    "set_clip_enabled": ["clip", "enabled"], "detach_audio": ["clip"], "set_audio_track": ["clip", "track", "on"],
    "assign_role": ["clip", "role"], "compound": ["clips"], "break_apart": ["clip"],
    "enter_compound": ["clip"], "leave_compound": [], "move_selection": ["clips", "at_s", "lane", "tool"],
    "hold_length": ["clip", "hold", "length_s"],
    // lane 1 reads (RD-01..04)
    "timeline": ["sequence", "range", "detail", "page"], "look": ["time", "size", "captions"],
    "look_graphic": ["item", "size"],
    "find_faces": ["item", "time"], "transcript_search": ["text", "sequence", "items", "max"],
    "sound_word_overlaps": ["sequence"],   // FX-DUCK E5
    // lane 2-B captions (CE-07, TR-05)
    "captions_state": ["range"], "transcribe": ["items", "assets"], "transcription_status": ["items", "assets", "job"],
    "set_captions": ["enabled", "style"], "fix_words": ["asset", "tracks", "first", "last", "text", "page"],
    "caption_break": ["asset", "tracks", "word", "mode"], "transfer_corrections": ["asset", "tracks"],
    "set_caption_source": ["items", "on"], "export_captions": [],
    // lane 3b titles (MG-01..13, delta 3.1/3.3) and lane 3c sounds (SF-01..05)
    "motion_graphic_create": ["name", "html", "seconds", "purpose", "variables_note"],
    "motion_graphic_place": ["job", "item_from_job", "at", "lane"], "motion_graphic_set": ["item", "values"],
    "motion_graphic_rewrite": ["item", "html"], "motion_graphic_save": ["item", "name"],
    "motion_graphic_from_saved": ["name", "values", "at"], "motion_graphic_list": ["heading", "items", "at", "spacing", "style"], "motion_graphic_retime": ["item", "seconds", "edge"],
    "motion_graphics_state": ["items"], "motion_asset_add": ["job_or_item", "asset"], "my_titles_list": [],
    "motion_guide": ["topic"], "sounds_search": ["query", "max"],
    "place_sound": ["sound", "at", "align", "volume_db", "lane", "stretch"],
    // lane 4 notes
    "add_note": ["time", "point", "text"], "edit_note": ["note", "text"], "note_done": ["note", "done"],
    "remove_note": ["note"], "notes_list": ["open_only"],   // L4: "note", not "id" (the envelope's request id)
    // lane 5 cut handle (delta 3.4)
    "blade": ["at", "items", "all"], "delete": ["items", "leave_gap"], "trim": ["item", "edge", "to", "by"],
    "roll": ["left_item", "by"], "move": ["item", "to"], "move_connected": ["item", "at", "lane"], "words": ["range", "items"],
    "insert_gap": ["at"],   // INSGAP: Option-W's twin (no length key: Claude trims inside the same turn)
    // WO10-P2 retime (the Clip ▸ Retime menu's twins)
    "set_speed": ["items", "percent"], "hold": ["item", "at"], "reset_speed": ["items"], "set_preserve_pitch": ["items", "on"],
    // the dispatcher's own (jobs D17, take-back delta 3.5)
    "job_wait": ["job", "seconds"], "job_status": ["job"], "job_cancel": ["job"], "take_back": [],
  ].merging(ReadCommandRouter.sourceKeys) { _, source in source }
  /// WO-07 S0-B (order KC-02): the keyer and mask commands' accepted keys, one row per `KeyerCommandRouter.names`.
  public static let keyer: [String: Set<String>] = [
    "sample_key": ["items", "effect", "time", "point", "box"],
    "set_key_view": ["item", "effect", "view"],
    "add_mask": ["items", "effect", "shape", "rect", "points", "feather", "combine", "invert"],
    "set_mask": ["items", "effect", "mask", "params", "mode"],
    "set_mask_points": ["items", "effect", "mask", "points", "time"],
    "remove_mask": ["items", "effect", "mask"],
    "move_mask": ["items", "effect", "mask", "to"],
    "set_mask_side": ["items", "effect", "side"],
    "set_mask_keyframe": ["items", "effect", "mask", "path", "time", "value", "interp"],
    "remove_mask_keyframe": ["items", "effect", "mask", "path", "time"],
    "mask_state": ["items", "time"],
    "evaluate_mask": ["item", "effect", "points", "time"],
    "measure_matte": ["item", "effect", "time", "regions"],
  ]
  /// `add_effect` with kind keyer or matte (KC-02); every other kind keeps the colour keys.
  public static let keyerAddEffect: Set<String> = ["items", "kind", "at", "params", "time", "mask"]
  public static func refusal(_ q: [String: Any], accepted: Set<String>) -> String? {
    let unknown = Set(q.keys).subtracting(accepted.union(envelope)).sorted()
    guard !unknown.isEmpty else { return nil }
    let quoted = unknown.map { "\"" + $0 + "\"" }.joined(separator: ", ")
    let usage = accepted.isEmpty ? "It takes no keys (besides cmd, id, v)." : "It takes: \(accepted.sorted().joined(separator: ", ")) (plus cmd, id, v)."
    var message = "\(q["cmd"] as? String ?? "Command") doesn't use \(quoted). \(usage) Nothing was changed."
    if unknown.contains("items"), accepted.contains("item") { message += " Did you mean \"item\"?" }
    if unknown.contains("item"), accepted.contains("items") { message += " Did you mean \"items\"?" }
    return message
  }
  public static let faceColor: [String:Set<String>] = [
    "add_face_fix":["items","fix","pick"],
    "pick_face":["item","effect","mask","time","point"],
    "continue_face":["item","effect","mask","time","point"],
    "analyze_faces":["items","from"],
    "face_state":["item","time","target"],
    "add_blemish":["item","time","point","radius","effect"],
    "correct_blemish":["item","effect","spot","time","point"],
    "remove_blemish_correction":["item","effect","spot","time"],
    "remove_blemish":["item","effect","spot"],
    "set_blemish":["item","effect","spot","radius","feather","enabled"],
    "blemish_state":["item","effect"],
    "match_color":["items","reference","region","effect"],
    "rematch":["items","effect"],
    "balance":["items","time","whole_clip"],
    "skin_to_line":["items","time"],
    "pick_white":["item","effect","time","point"],
    "pick_hue":["item","effect","curve","time","point"],
    "save_lut":["item","name","size","copy_to","overwrite"],
    "fit_lut":["before","after","name","size","offset","copy_to","overwrite"],
    "service_state":["service"],
    "cancel_service":["service"],
  ]
  public static let faceMaskAdd: [String:Set<String>] = [
    "face":["items","effect","shape","region","shrink_expand","erode","blur","color_test","pick","combine","invert"],
    "color":["items","effect","shape","point","tolerance","softness","combine","invert"]
  ]
  /// Preflight a socket request before resolving/installing any LUT. Preserve the motion batch
  /// name-first library/read refusal; those children can never install a LUT or execute.
  public static func refusal(_ q: [String: Any]) -> String? {
    guard let cmd = q["cmd"] as? String else { return nil }
    let keyerKind = cmd == "add_effect" && ["keyer", "matte"].contains(q["kind"] as? String ?? "")
    let faceMask = cmd == "add_mask" ? faceMaskAdd[q["shape"] as? String ?? ""] : nil
    if let accepted = (cmd == "master_plan" ? masterPlan : nil) ?? faceMask ?? (keyerKind ? keyerAddEffect : motion[cmd] ?? color[cmd] ?? stepThree[cmd] ?? keyer[cmd] ?? faceColor[cmd]), let message = refusal(q, accepted: accepted) { return message }
    if cmd == "batch", let children = q["commands"] as? [[String: Any]] {
      for child in children {
        if let name = child["cmd"] as? String,
          MotionCommandRouter.libraryCommands.contains(name) || MotionCommandRouter.readCommands.contains(name) { continue }
        if let message = refusal(child) { return message }
      }
    }
    return nil
  }
}
