import Foundation

/// BR-02 (S0-B, frozen after merge; later orders add their rows in their own step 0): one row per command the panel
/// may call. The NAMES and argument keys are computed from the routers' own tables (never retyped), so a tool and its
/// router can't drift (BR-C2); only the words for Claude and the turn-card templates are written here.
public struct ClaudeTool: Sendable, Equatable {
  /// MCP tool name (Claude sees `mcp__editbetter__<name>`); equals the dispatcher `cmd`.
  public let name: String
  public let cmd: String
  public let description: String
  /// Argument names the dispatcher accepts (plus the envelope).
  public let keys: [String]
  /// The turn card's one line ("Volume {db} dB on {items}"); `{key}` = that argument, formatted for Chris.
  public let summary: String
  public let family: String
  /// MCP `inputSchema`: an object with exactly these properties, nothing else.
  public var inputSchema: [String: Any] {
    if name == "scan_asset" || name == "look_source" {
      let number: [String: Any] = ["type": "number", "minimum": 0]
      var properties: [String: Any] = ["asset": ["type": "string", "description": "Imported asset UUID from list_assets"]]
      if name == "scan_asset" {
        properties.merge(["from_s": number, "to_s": number,
          "every_s": ["type": "number", "minimum": 1, "default": 4],
          "max_samples": ["type": "integer", "minimum": 1, "maximum": 120, "default": 40]]) { _, new in new }
      } else {
        properties["time_s"] = number
        properties["crop"] = ["type": "array", "items": number, "minItems": 4, "maxItems": 4]
      }
      return ["type": "object", "properties": properties,
        "required": name == "scan_asset" ? ["asset"] : ["asset", "time_s"], "additionalProperties": false]
    }
    if name == "master_plan" {
      return ["type": "object", "properties": [
        "stage": ["type": "string", "enum": ["cut", "graphics"]],
        "remove": ["type": "array", "items": ["type": "object", "properties": ["start_frame": ["type": "integer"], "end_frame": ["type": "integer"]], "required": ["start_frame", "end_frame"], "additionalProperties": false]],
        "beats": ["type": "array", "items": ["type": "object", "properties": ["name": ["type": "string"], "purpose": ["type": "string"], "layout": ["type": "string"], "seconds": ["type": "number"], "at": ["type": "object"], "command": ["type": "object"], "commands": ["type": "array", "items": ["type": "object"]], "camera": ["type": "array", "items": ["type": "string"]]], "required": ["name", "purpose", "layout", "seconds", "at"], "oneOf": [["required": ["command"], "not": ["required": ["commands"]]], ["required": ["commands"], "not": ["required": ["command"]]]], "additionalProperties": false]],
        "sample": ["type": "string"]], "required": ["stage"], "additionalProperties": false]
    }
    return ["type": "object", "properties": Dictionary(uniqueKeysWithValues: keys.map { ($0, [String: Any]()) }), "additionalProperties": false]
  }
}

@MainActor public enum ClaudeToolCatalog {
  /// The dispatcher's own WO-04 cases (WorkspaceCommands `switch`), outside any router table.
  public static let dispatcherCommands: [String: Set<String>] = [
    "master_plan": CommandKeys.masterPlan,
    "state": CommandKeys.color["state"]!, "measure": ["source", "region", "time"], "scope": ["mode", "skin_line", "targets", "region"],
    "select": CommandKeys.color["select"]!, "playhead": ["time"], "undo": [], "redo": [], "compare_conversion": CommandKeys.color["compare_conversion"]!,
  ]
  /// Every name the panel can call, computed from the tables: dispatcher ∪ colour ∪ motion ∪ kit ∪ step 3.
  public static var expectedNames: Set<String> {
    Set(dispatcherCommands.keys).union(CommandKeys.color.keys).union(MotionCommandRouter.names).union(KitCommandRouter.names).union(StepThreeRouters.names)
      .union(KeyerCommandRouter.names).union(FaceColorCommandRouter.names)
  }
  static func keys(_ name: String) -> (Set<String>, String)? {
    if let k = dispatcherCommands[name] { return (k, "dispatcher") }
    if let k = ReadCommandRouter.sourceKeys[name] { return (k, "step3") }
    // WO-07 S0-B: add_effect also takes the keyer/matte keys (time, mask).
    if name == "add_effect", let k = CommandKeys.color[name] { return (k.union(CommandKeys.keyerAddEffect), "colour") }
    if let k = CommandKeys.color[name] { return (k, "colour") }
    if name == "add_mask" { return (CommandKeys.keyer[name]!.union(CommandKeys.faceMaskAdd["face"]!).union(CommandKeys.faceMaskAdd["color"]!),"keyer") }
    if KeyerCommandRouter.names.contains(name) { return (CommandKeys.keyer[name] ?? [], "keyer") }
    if FaceColorCommandRouter.names.contains(name) { return (CommandKeys.faceColor[name] ?? [],"face") }
    if MotionCommandRouter.names.contains(name) { return (CommandKeys.motion[name] ?? [], "motion") }
    if KitCommandRouter.names.contains(name) { return (KitCommandRouter.keys[name] ?? [], "kit") }
    if StepThreeRouters.names.contains(name) { return (CommandKeys.stepThree[name] ?? [], "step3") }
    return nil
  }
  public static var tools: [ClaudeTool] {
    expectedNames.sorted().compactMap { name in
      guard let (keys, family) = keys(name) else { return nil }
      let words = text[name]
      return ClaudeTool(name: name, cmd: name, description: words?.0 ?? missingDescription, keys: keys.sorted(), summary: words?.1 ?? name, family: family)
    }
  }
  public static func tool(_ name: String) -> ClaudeTool? { tools.first { $0.name == name } }
  /// A row with no words written yet (BR-C2 fails on it, so a new router name can't ship without them).
  public static let missingDescription = "(no description yet)"

  /// The turn-card line for one request, from its row's template. Item ids become clip names (asset file name);
  /// time-like keys become timecode in the project rate; everything else is printed as given.
  /// B12 (Chris 10/18: a "Tighten pauses" receipt listed ~40 raw clip ids): `before` = the project before the change (the
  /// turn's start), so a clip the change deleted still has its name; a list of more than 3 clips is a count ("38 pieces of
  /// IMG_0714"); an id found in neither project reads "a clip". The card never prints a raw id.
  public static func summary(_ q: [String: Any], project: Project, before: Project? = nil) -> String {
    guard let cmd = q["cmd"] as? String, let row = tool(cmd) else { return (q["cmd"] as? String) ?? "?" }
    let names = Names(after: project, before: before)
    var out = row.summary
    for key in row.keys {
      guard out.contains("{\(key)}") else { continue }
      out = out.replacingOccurrences(of: "{\(key)}", with: format(q[key], key: key, names: names))
    }
    return out.replacingOccurrences(of: #"\{[a-z_]+\}"#, with: "…", options: .regularExpression)
  }
  /// Where the card looks names up: the project now, then the project before the change.
  @MainActor struct Names {
    let after: Project, before: Project?
    var rate: FrameRate { after.settings.frameRate }
    func clip(_ id: String) -> String {
      ClaudeToolCatalog.knownClipName(id, project: after) ?? before.flatMap { ClaudeToolCatalog.knownClipName(id, project: $0) } ?? "a clip"
    }
    func effect(_ id: UUID) -> String? {
      ClaudeToolCatalog.effectName(id, in: after.root.items) ?? before.flatMap { ClaudeToolCatalog.effectName(id, in: $0.root.items) }
    }
  }
  static func format(_ value: Any?, key: String, names: Names) -> String {
    guard let value, !(value is NSNull) else { return "…" }
    if let ids = value as? [String] { return clipList(ids.map(names.clip)) }
    if let s = value as? String {
      if key == "effect", let id = UUID(uuidString: s), let name = names.effect(id) { return name }
      if UUID(uuidString: s) != nil { return names.clip(s) }
      return s
    }
    if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
      if ["at", "time", "start", "to"].contains(key), let t = try? Time(Int64((n.doubleValue * 1_000_000).rounded()), 1_000_000) {
        return Timecode.format(t, rate: names.rate)
      }
      let d = n.doubleValue
      return d == d.rounded() ? String(Int64(d)) : String(format: "%.2f", d)
    }
    if let b = value as? Bool { return b ? "on" : "off" }
    if let dict = value as? [String: Any] { return dict.keys.sorted().map { "\($0) \(format(dict[$0], key: $0, names: names))" }.joined(separator: ", ") }
    return String(describing: value)
  }
  /// Up to 3 names as a list; more = a count: "38 pieces of IMG_0714", "12 pieces of IMG_0714 and IMG_0715", or "40 clips".
  static func clipList(_ names: [String]) -> String {
    guard names.count > 3 else { return names.joined(separator: ", ") }
    var distinct: [String] = []
    for n in names where !distinct.contains(n) { distinct.append(n) }
    if distinct.count == 1 { return "\(names.count) pieces of \(distinct[0])" }
    if distinct.count == 2 { return "\(names.count) pieces of \(distinct[0]) and \(distinct[1])" }
    return "\(names.count) clips"
  }
  static func clipName(_ id: String, project: Project) -> String { knownClipName(id, project: project) ?? id }
  /// The clip's name (asset file name, else its own name) when the project holds it.
  static func knownClipName(_ id: String, project: Project) -> String? {
    guard let uuid = UUID(uuidString: id), let item = Self.item(uuid, in: project.root.items) else { return nil }
    if case .asset(let clip) = item.content, let a = project.assets.first(where: { $0.id == clip.assetID }) {
      return URL(fileURLWithPath: a.path).deletingPathExtension().lastPathComponent
    }
    return item.name.isEmpty ? nil : item.name
  }
  static func effectName(_ id: UUID, in items: [TimelineItem]) -> String? {
    for item in items {
      if let e = item.effects.first(where: { $0.id == id }) { return e.name }
      if let hit = item.connected.lazy.compactMap({ Self.effectName(id, in: [$0.item]) }).first { return hit }
      switch item.content {
      case .compound(let s), .storyline(let s): if let hit = Self.effectName(id, in: s.items) { return hit }
      default: break
      }
    }
    return nil
  }
  static func item(_ id: UUID, in items: [TimelineItem]) -> TimelineItem? {
    for item in items {
      if item.id == id { return item }
      if let hit = item.connected.lazy.compactMap({ Self.item(id, in: [$0.item]) }).first { return hit }
      switch item.content {
      case .compound(let s), .storyline(let s): if let hit = Self.item(id, in: s.items) { return hit }
      default: break
      }
    }
    return nil
  }

  /// (description for Claude, turn-card template). Plain words; Chris's vocabulary rule (delta 1.2): "punch-in" the
  /// animated move = `apply_move push_in` / `snap_zoom` / a My Moves starter; `apply_move punch_in` is a static scale.
  static let text: [String: (String, String)] = [
    "import_file": ("Import an existing absolute file path through the normal importer; returns asset (ID) after completion. References the original without moving or copying it. Keep media you create in Claude Media, outside Work, then use place_clip with the returned asset.", "Import {path}"),
    "list_assets": ("List imported assets with asset IDs, name, kind (video/audio/image/title), duration_s, width, height and has_audio. Use asset IDs with place_clip; placed clip IDs come back in its reply.", "List imported assets"),
    "place_clip": ("Place an imported asset's source_in_s…source_out_s range at at_s. mode: connect, insert, overwrite or append. connect alone accepts lane (default 1 above; audio below). video_only true excludes the asset's audio. Returns clip and ids. Overwrite fills a lifted gap without shifting dialogue; insert ripples later clips.", "Place {asset} at {at_s}"),
    "lift_to_lane": ("Lift the ORIGINAL storyline clip into a connected lane at the same time, leaving a gap. Audio stays on; no duplicate. Use lane 2 above a graphic, then place_clip overwrite to fill the gap. Returns clip and ids.", "Lift {clip} to lane {lane}"),
    "duplicate": ("Option-drag duplicate of clip to at_s and lane (0 is storyline). Same builder as the user's drag. Returns the new clip and ids.", "Duplicate {clip} at {at_s}"),
    "copy": ("Copy clips (clip ID array) to the window's timeline clipboard, exactly like Copy. No edit and nothing to undo. Standalone only.", "Copy {clips}"),
    "cut": ("Cut clips to the clipboard (like Cmd-X): copies them and ripple-deletes them (clip ID array). One undoable edit. Standalone only. NOT for splitting a clip: when the person says \"cut here\" or \"cut at\", use blade.", "Cut {clips}"),
    "paste": ("Paste the timeline clipboard at at_s; connected true is Paste as Connected. Normal undo; returns the pasted ids. Standalone only.", "Paste at {at_s}"),
    "set_clip_enabled": ("Enable or disable the whole clip (enabled boolean), the same control as V. This affects picture and sound, separate from enabling an effect. Returns clip and ids.", "Set {clip} enabled {enabled}"),
    "detach_audio": ("Detach clip's attached audio using the user's command. Sound remains once on a new audio clip. Returns audio_clip, clip and ids.", "Detach audio from {clip}"),
    "set_audio_track": ("Switch imported audio track index on/off for clip (on boolean), using the inspector's track checkbox. Returns clip and ids.", "Set audio track {track} on {clip} {on}"),
    "assign_role": ("Assign clip's audio role: dialogue, music or effects. On a compound this explicitly relabels its media, like Relabel All. Returns clip and ids.", "Assign {role} to {clip}"),
    "compound": ("Make clips (clip ID array) into a Compound Clip using the user's command. Returns the actual resulting clip and ids.", "Compound {clips}"),
    "break_apart": ("Break apart a compound clip through the user's command. Returns the resulting ids.", "Break apart {clip}"),
    "enter_compound": ("Open compound clip's timeline. Without clip, go forward into the compound just left. Subsequent edit times use that open timeline.", "Enter {clip}"),
    "leave_compound": ("Go back to the containing timeline, like the timeline Back control. Returns visible clip ids.", "Leave compound"),
    "move_selection": ("Drag clips together to at_s and lane using tool select or position. Select snaps storyline moves to cuts; Position preserves time with gaps. Same builder as the user's selection drag. Returns clip and ids.", "Move {clips} at {at_s}"),
    "hold_length": ("Resize clip's hold segment (hold is its zero-based retime piece index) to length_s, using the retime bar's drag builder. Returns clip and ids.", "Resize hold on {clip} to {length_s} seconds"),
    "move_row": ("Reset, remove or reorder one move row on clip. row is the move row ID; action is reset/remove/reorder. Reorder puts it before to (another row ID), or at the end if to is null/omitted. Same builders as the row menu and drag.", "{action} move on {clip}"),
    "add_face_fix": ("Whiten teeth, brighten eyes or smooth skin on selected clips; resolve and save the chosen face in one edit.", "Whiten teeth, brighten eyes or smooth skin on selected clips; resolve and save the chosen face in one edit."),
    "pick_face": ("Choose the face an existing fix follows.", "Choose the face an existing fix follows."),
    "continue_face": ("Confirm a face at this moment and save a new content-time seed.", "Confirm a face at this moment and save a new content-time seed."),
    "analyze_faces": ("Read face data for clips without changing the project.", "Read face data for clips without changing the project."),
    "face_state": ("Read face coverage, targets, missing moments and the status of the frame on screen.", "Read face coverage, targets, missing moments and the status of the frame on screen."),
    "add_blemish": ("Remove a blemish at a chosen point in one undo step.", "Remove a blemish at a chosen point in one undo step."),
    "correct_blemish": ("Correct where a tracked blemish should be at this moment.", "Correct where a tracked blemish should be at this moment."),
    "remove_blemish_correction": ("Remove one tracking correction while keeping the reference.", "Remove one tracking correction while keeping the reference."),
    "remove_blemish": ("Remove a saved blemish spot.", "Remove a saved blemish spot."),
    "set_blemish": ("Change a blemish spot radius, feather or enable state.", "Change a blemish spot radius, feather or enable state."),
    "blemish_state": ("Read tracking coverage and visibility for each blemish spot.", "Read tracking coverage and visibility for each blemish spot."),
    "match_color": ("Measure a reference and match color in one undo step. Optional effect re-measures that entry.", "Measure a reference and match color in one undo step. Optional effect re-measures that entry."),
    "rematch": ("Measure an existing Match Color reference again.", "Measure an existing Match Color reference again."),
    "balance": ("Measure and balance selected clips; leave an already balanced scene alone.", "Measure and balance selected clips; leave an already balanced scene alone."),
    "skin_to_line": ("Measure forehead color and rotate it toward the skin tone line.", "Measure forehead color and rotate it toward the skin tone line."),
    "pick_white": ("Pick a neutral point for a white balance correction.", "Pick a neutral point for a white balance correction."),
    "pick_hue": ("Pick the hue for a named Hue/Sat curve.", "Pick the hue for a named Hue/Sat curve."),
    "save_lut": ("Save the active global color stack as a LUT without changing the project.", "Save the active global color stack as a LUT without changing the project."),
    "fit_lut": ("Make a LUT from a before clip and an after movie; return a service ID.", "Make a LUT from a before clip and an after movie; return a service ID."),
    "service_state": ("Read a color or face analysis service status and result.", "Read a color or face analysis service status and result."),
    "cancel_service": ("Cancel a running color or face analysis service.", "Cancel a running color or face analysis service."),

    // dispatcher (WO-04)
    "state": ("Read the project: selected clips, the playhead, each clip's colour effects and the kit state.", "Read the project"),
    "measure": ("Measure the picture's levels (luma, RGB, skin line) at a time, from a fresh render or the viewer.", "Measure at {time}"),
    "scope": ("Set the video scope's mode, targets, skin line or measured region.", "Scope {mode}"),
    "select": ("Select clips by id.", "Select {items}"),
    "playhead": ("Move the playhead to a time (seconds or timecode).", "Playhead to {time}"),
    "undo": ("Undo your last change in this request (only changes you made in this turn).", "Undo"),
    "redo": ("Redo a change you undid in this request.", "Redo"),
    "compare_conversion": ("Show (not save) the exact log conversion in place of the LUT, to compare.", "Compare conversion {on}"),
    // colour (WO-04)
    "add_effect": ("Add a colour effect (wheels, curves, LUT, conversion, look) to clips.", "Add {kind} on {items}"),
    "set_params": ("Change a colour effect's settings.", "Set {effect} on {items}"),
    "move_effect": ("Reorder a colour effect in a clip's stack.", "Move {effect} on {items}"),
    "remove_effect": ("Remove a colour effect.", "Remove {effect} from {items}"),
    "reset_effect": ("Reset a colour effect to its defaults.", "Reset {effect} on {items}"),
    "set_enabled": ("Turn a colour effect on or off.", "{effect} {enabled} on {items}"),
    "rename_effect": ("Rename a colour effect.", "Rename {effect} to {name}"),
    "set_input_profile": ("Set the camera log profile of clips or assets.", "Camera profile {profile}"),
    "batch": ("Run several edit commands as ONE undo step; with dry_run true, list what would change without changing anything.", "{name}"),
    // keyer and masks (WO-07): plane px, top-left, y down; degrees counter-clockwise; percent
    "sample_key": ("Sample a keyer's key colour from the clip (auto, or at a point on the picture; or box [x,y,w,h] in plane px to ADD the darker greens inside it, keeping the main key); one undo step.", "Sample key on {items}"),
    "set_key_view": ("Show a keyer's composite, matte or original in the viewer (not an edit).", "Keyer view {view}"),
    "add_mask": ("Add a shape, tracked face or color mask to an effect.", "Draw Mask {shape} on {items}"),
    "set_mask": ("Change a mask's settings (position, size, feather, invert, combine).", "Mask changed on {items}"),
    "set_mask_points": ("Replace a path mask's points.", "Mask points on {items}"),
    "remove_mask": ("Remove a mask from an effect.", "Remove mask on {items}"),
    "move_mask": ("Reorder a mask in its effect's list.", "Mask moved"),
    "set_mask_side": ("Apply an effect inside or outside its masks.", "Mask side {side} on {items}"),
    "set_mask_keyframe": ("Add or change a keyframe on a mask value.", "Mask keyframe {path} at {time}"),
    "remove_mask_keyframe": ("Remove a mask keyframe.", "Remove mask keyframe {path} at {time}"),
    "mask_state": ("Read effects' masks, sides and keyframes at a time.", "Read masks"),
    "evaluate_mask": ("Evaluate a mask's coverage at points on the picture, as numbers.", "Evaluate mask"),
    "measure_matte": ("Measure a keyer's matte as numbers (transparent, opaque, edge, regions) from a fresh render.", "Measure matte at {time}"),
    // motion (WO-05)
    "motion_state": ("Read clips' base Transform, keyframes and move rows, including row ids, controls and warnings. Move rows start at the clip's first frame.", "Read motion"),
    "set_motion": ("Set clips' transform values (position, scale, rotation, crop, opacity).", "Motion on {items}"),
    "set_keyframe": ("Add or change a keyframe on a motion value.", "Keyframe {path} at {time} on {items}"),
    "remove_keyframe": ("Remove a motion keyframe.", "Remove keyframe {path} at {time}"),
    "move_keyframe": ("Move a motion keyframe to another time.", "Move keyframe {path} to {to}"),
    "clear_animation": ("Remove keyframes from base motion values. With paths: moves, also remove move rows. Move rows start at the clip's first frame.", "Clear animation on {items}"),
    "set_move": ("Change an existing move row by its row id in one undo step. Amount, duration, ease and enabled are optional. Move rows start at the clip's first frame; for “punch in right here”, blade at the playhead and apply to the right-hand piece.", "Change move on {items}"),
    "apply_move": ("Add a camera-move effect row, starting at the clip's first frame. Amount is relative to the clip's own Transform (Punch In 116 = multiply by 1.16). For “punch in right here”, blade at the playhead, then apply Punch In to the right-hand piece. Push In, Snap Zoom and Pan may explicitly use start: playhead. blur_punch_in is the 18% blur move (about 1 s: zooms to ~2x toward the face while it blurs, splits red/blue and loses color, then lands sharp and holds the zoom); amount = the scale it lands on (default 202); start: playhead puts it right there.", "{move} on {items}"),
    "set_focus": ("Set the focus point moves aim at (percent of the frame).", "Focus point on {items}"),
    "moves_list": ("List the person's saved moves (My Moves).", "List My Moves"),
    "save_move": ("Save a clip's move to My Moves (not undoable).", "Save move {name}"),
    "apply_saved_move": ("Add a copy of a My Moves preset as a move row starting at the clip's first frame. For “punch in right here”, blade at the playhead and apply to the right-hand piece.", "{name} on {items}"),
    "rename_move": ("Rename a saved move.", "Rename move {name} to {to}"),
    "delete_move": ("Delete a saved move (asks for confirm).", "Delete move {name}"),
    "evaluate": ("Read a motion value's exact numbers at given times.", "Evaluate {path}"),
    "picture_in_picture": ("Put a clip in a corner as picture in picture.", "Picture in picture {item}"),
    "split_layout": ("Lay two overlapping clips side by side.", "Split layout {items}"),
    // kit (WO-06)
    "kit_state": ("Read transitions, fades, volume, volume keys and titles near a time.", "Read kit"),
    "evaluate_audio": ("Read a clip's volume at given times.", "Evaluate volume {item}"),
    "evaluate_alpha": ("Read a clip's opacity at given times.", "Evaluate opacity {item}"),
    "evaluate_transition": ("Read a transition's progress at given times.", "Evaluate transition {id}"),
    "add_transition": ("Add a transition (cross dissolve, dip, slide, push, whip, zoom_through) at an edit point.", "Add {kind} at {at}"),
    "set_transition": ("Change a transition's kind, length or settings.", "Transition {kind} {duration} s"),
    "remove_transition": ("Remove transitions.", "Remove transitions"),
    "set_fade": ("Set a clip's fade in or out length and shape.", "Fade {edge} {length} s on {items}"),
    "crossfade_audio": ("Crossfade audio across an edit.", "Crossfade audio on {items}"),
    "set_volume": ("Set clips' volume in dB (absolute: read kit_state first, then write current − 6 for 'down 6').", "Volume {db} dB on {items}"),
    "set_volume_key": ("Add or change a volume keyframe.", "Volume key {db} dB at {time}"),
    "move_volume_key": ("Move a volume keyframe.", "Move volume key to {to}"),
    "remove_volume_key": ("Remove a volume keyframe.", "Remove volume key at {time}"),
    "clear_volume_keys": ("Remove all volume keyframes from clips.", "Clear volume keys on {items}"),
    "add_title": ("Connect a basic title or lower third at a time.", "{template} at {time}"),
    "set_title": ("Change a title's text and look.", "Title {lines}"),
    // step 3: lane 1 reads
    "timeline": ("List the timeline's clips with times, lanes, names and roles (paged), plus where the playhead is and which clips are selected.", "Read the timeline"),
    "scan_asset": ("Watch an imported source before choosing B-roll. Returns one timecoded contact sheet, sample times and OCR lines with source-pixel boxes and consecutive spans. from_s defaults 0, to_s to source end, every_s defaults 4 (minimum 1), max_samples defaults 40 (maximum 120); follow next_from_s if truncated. Boxes use upright source pixels, top-left origin. Does not change the project.", "Scan source {asset}"),
    "look_source": ("Inspect an imported source frame at time_s without placing it. Optional crop [x,y,width,height] uses upright source pixels with top-left origin. Returns a picture up to 1920 px and OCR lines with boxes in the full source coordinates. Does not change the project.", "Look at source {asset}"),
    "look": ("See the committed frame at a time as a picture.", "Look at {time}"),
    "master_plan": ("Apply a cut or place beats immediately in the active panel conversation. stage cut: remove [{start_frame,end_frame}] on the selected camera clip. stage graphics: beats [{name,purpose,layout,seconds,at:{word,occurrence},command:{cmd,...}}]. No approval or sample wait. Exactly one command or commands per beat. Footage commands are an ordered recipe: lift_to_lane original $camera (camera lists storyline clip IDs), place_clip video_only:true (connect lane or overwrite after lift), set_motion/set_focus/set_keyframe. Bind returned clips with bind:name, then reference $name; never duplicate the speaker's clip. Use imported asset/source_in_s/source_out_s, beat-contained at_s and timeline key time. Whole product first, readable zoom, corner/back; voice stays on across cuts. Returns ordinary editable clip IDs. Use normal tools for later corrections; do not replay placements.", "Apply {stage}"),
    "look_graphic": ("Inspect a graphic over the real footage at its settled in, middle and out frames. Returns one contact sheet and face/caption overlap per frame; use after every graphic change.", "Look at {item}"),
    "find_faces": ("Find faces in a clip's footage at a time (boxes, on-device).", "Find faces in {item}"),
    "transcript_search": ("Find where words are heard on the timeline (needs a transcript).", "Search “{text}”"),
    // lane 2-B captions
    "captions_state": ("Read caption pages, words and transcript status.", "Read captions"),
    "transcribe": ("Start transcribing clips (a background job; wait with job_wait).", "Transcribe {items}"),
    "transcription_status": ("Read transcription progress.", "Transcription status"),
    "set_captions": ("Turn captions on or off, or change their style. style.look picks a moving look and its colors in one go: pop (the spoken word jumps bigger, gold), glass (ice capsule slides word to word), goldBox (solid box slides), build (words land as spoken), oneWord (one big word at a time, for shorts), fill (color sweeps through each word), hop, marker (highlighter stroke); null is the old still look. style.pop_scale 1.0-1.45 sets the jump size for pop and glass. Colors after a look: text_color (words), spoken_color (the spoken word, kept readable against its outline), box_color (the box, capsule or stroke).", "Captions {enabled}"),
    "fix_words": ("Correct words in the transcript (the captions follow).", "Fix words to “{text}”"),
    "caption_break": ("Force or remove a caption page break at a word.", "Caption break {mode}"),
    "transfer_corrections": ("Re-apply earlier word fixes to a re-transcribed take.", "Transfer word fixes"),
    "set_caption_source": ("Choose whether clips' speech becomes captions.", "Caption source {on} on {items}"),
    "export_captions": ("Write the captions file (.srt) next to the export.", "Export captions"),
    // lane 3b titles, 3c sounds
    "motion_graphic_create": ("Make an animated title or transition from HTML (a background render job).", "Make {name}"),
    "motion_graphic_place": ("Place a finished render on the timeline. Use at: {word: \"forty percent\", occurrence: 1} for a spoken word or phrase on the edited timeline (first occurrence by default); it lands on the first token’s frame, even with captions off. Seconds, playhead and edit pairs also work.", "Place graphic at {at}"),
    "motion_graphic_set": ("Change only the named graphic's own values in one undo step; instant preview while its movie prepares. Use its declared color and size/scale knobs, then look_graphic.", "Change {item}"),
    "motion_graphic_rewrite": ("Rewrite a graphic's HTML (re-renders).", "Rewrite {item}"),
    "motion_graphic_save": ("Save a graphic to My Titles.", "Save {name} to My Titles"),
    "motion_graphic_from_saved": ("Place one of My Titles (e.g. Listicle, Keyword Slam only when asked) with values. Use at: {word: \"forty percent\", occurrence: 1} for a spoken word or phrase on the edited timeline (first occurrence by default); it lands on the first token’s frame, even with captions off. Seconds, playhead and edit pairs also work.", "{name} at {at}"),
    "motion_graphic_list": ("Add a list: one clip per bullet plus an optional heading; bullet k lands at start + k × spacing (1.2 s), all leave together. style {side, accent, captionSafe, exit}. Use at: {word: \"forty percent\", occurrence: 1} for a spoken word or phrase on the edited timeline (first occurrence by default); it lands on the first token’s frame, even with captions off. Seconds, playhead and edit pairs also work.", "{items} at {at}"),
    "motion_graphic_retime": ("Make a graphic longer or shorter. Three-piece titles stretch their hold without re-rendering; others re-render, keeping their entrance and exit. Optional edge: left or right (default right).", "{item} to {seconds} s"),
    "motion_graphics_state": ("Read the graphics on the timeline and their values.", "Read graphics"),
    "motion_asset_add": ("Add an imported still to a graphic's folder.", "Add picture to graphic"),
    "my_titles_list": ("List My Titles: names, purposes, knobs.", "List My Titles"),
    "motion_guide": ("Read the guide for writing graphics (topics).", "Guide: {topic}"),
    "sounds_search": ("Search the person's sound folders.", "Search sounds “{query}”"),
    "place_sound": ("Place a sound effect at a time, word or edit. Use at: {word: \"forty percent\", occurrence: 1} for a spoken word or phrase on the edited timeline (first occurrence by default); it lands on the first token’s frame, even with captions off. Seconds, playhead and edit pairs also work.", "Sound at {at}"),
    // lane 4 notes
    "add_note": ("Pin a note on the picture at a time.", "Note “{text}”"),
    "edit_note": ("Change a note's text.", "Edit note"),
    "note_done": ("Mark a note done or not done.", "Note done {done}"),
    "remove_note": ("Remove a note.", "Remove note"),
    "notes_list": ("List the notes.", "List notes"),
    // lane 5 cuts
    "blade": ("Cut clips at a time (all = every lane).", "Blade at {at}"),
    "delete": ("Delete clips (ripple; leave_gap keeps the space).", "Delete {items}"),
    "trim": ("Trim a clip's start or end to a time or by an amount.", "Trim {edge} of {item}"),
    "roll": ("Roll an edit point by an amount.", "Roll edit by {by} s"),
    "move": ("Move a storyline clip to a time.", "Move {item} to {to}"),
    "move_connected": ("Move a connected clip to a time and lane.", "Move {item} to {at}"),
    "words": ("Read heard words and the gaps between them in a range (for tightening).", "Read words"),
    "set_speed": ("Change clips' speed: percent 2–2000 (100 = normal, 200 = twice as fast, 50 = half speed). The clip gets shorter or longer and later clips move; Holds keep their length.", "Speed {percent}% on {items}"),
    "hold": ("Freeze the frame at a time inside a clip for 2 seconds (60 frames, no sound); later clips move right (Final Cut's Shift-H).", "Hold at {at}"),
    "reset_speed": ("Put clips back to normal speed and remove their Holds.", "Reset speed on {items}"),
    "set_preserve_pitch": ("Keep the voice's pitch when a clip is sped up or slowed down (on), or let it rise and fall with speed (off).", "Preserve pitch {on} on {items}"),
    "insert_gap": ("Insert a 3-second gap at a time, pushing later clips right (Final Cut's Option-W). Trim it after if it should be shorter.", "Insert gap at {at}"),
    // the dispatcher's step-3 rows
    "job_wait": ("Wait (a short slice, default 20 s) for a background job; call again until it finishes.", "Wait for job"),
    "job_status": ("Read a background job's progress.", "Job status"),
    "job_cancel": ("Cancel a background job.", "Cancel job"),
    "take_back": ("Take back your last finished request, only if the person hasn't edited since.", "Take back"),
    // FX-DUCK
    "set_music_ducking": ("Make music clips dip automatically whenever the speaker talks and come back up in the pauses (on:false turns it off). amount_db default -12 (-40 to -1), attack_s 0.25 (the music is fully down as the first word starts), release_s 0.6. The dips follow the words through every later cut; the speech clip's own volume and fades still apply. Needs a transcript of the speech: a warning names any speech clip without one.", "Duck {items} under voice"),
    "sound_word_overlaps": ("List every placed sound effect that overlaps a spoken word on the edited timeline: sound clip, word and overlap start/end seconds (including a sound's lead-in). A clip with no current transcript makes the answer incomplete, never 'no overlaps'. Does not change the project.", "Check sounds over words"),
  ]
}
