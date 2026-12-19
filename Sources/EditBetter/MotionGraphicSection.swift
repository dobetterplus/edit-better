import AppKit
import EditBetterCore

// WO-08 lane 3b (MG-09, MG-11, §3.1, §3.2): the inspector's "Motion Graphic" section and Clip › Save to My Titles….
// - A generated clip selected: one field per declared variable (text, number with its range, colour well, checkbox,
//   menu, local asset picker). Committing a value starts ONE bound render job (MotionGraphicActions.set, the SAME function Claude's
//   motion_graphic_set uses); a paused preview changes immediately while the movie prepares, then swaps in as ONE step; "Cancel Render" stops it.
// - Nothing selected: no section. Saved titles are placed from the Titles browser.
@MainActor final class MotionGraphicSection: NSView, NSTextFieldDelegate {
  weak var workspace: Workspace?
  override var isFlipped: Bool { true }
  private(set) var contentHeight: CGFloat = 0
  private enum Mode: Equatable { case none, editor(item: UUID, generated: GeneratedSource) }
  private var mode: Mode = .none
  private var item: UUID?
  private var asset: Asset?
  private var controls: [String: NSView] = [:]
  private let status = NSTextField(labelWithString: "")
  private var pollTask: Task<Void, Never>?

  func refresh() {
    guard let w = workspace else { show(.none); return }
    if w.selection.count == 1, let id = w.selection.first, let (_, a) = try? MotionGraphicActions.generatedClip(id, project: w.project),
      let g = a.generated {
      let values=MotionGraphicActions.editingValues(for:a,host:w)
      var shown=g;shown.values=values
      let key = Mode.editor(item:id,generated:shown)
      let reuse:Bool
      if case .editor(let previousID,let previous)=mode,previousID == id {
        reuse=ListicleSet.handKnobs(previous) == ListicleSet.handKnobs(shown)
      } else { reuse=false }
      item = id; asset = a
      if mode != key {
        if reuse {
          // A live value change keeps the native colour picker and unfinished text editing attached.
          for variable in ListicleSet.handKnobs(g) {
            let value=values[variable.id] ?? variable.defaultValue
            if let picker=controls[variable.id] as? MotionLibraryPicker,case .string(let value)=value { picker.value=value }
            else if let well=controls[variable.id] as? NSColorWell,case .string(let hex)=value,
              MotionGraphicSection.hex(well.color) != hex,let color=MotionGraphicSection.color(hex) { well.color=color }
            else if let menu=controls[variable.id] as? NSPopUpButton,case .string(let selected)=value,
              let index=variable.options?.firstIndex(where:{$0.value == selected}) { menu.selectItem(at:index) }
            else if let button=controls[variable.id] as? NSButton,case .boolean(let on)=value { button.state=on ? .on : .off }
            else if let field=controls[variable.id] as? NSTextField,field.currentEditor() == nil {
              switch value { case .string(let text):field.stringValue=text
              case .number(let number):field.stringValue=MotionGraphics.stageNumber(number)
              case .boolean,.color:break }
            }
          }
        } else { buildEditor(a,g) }
        mode=key
      }
      updateStatus()
      return
    }
    show(.none)
  }

  private func show(_ m: Mode) {
    if m == .none { isHidden = true; contentHeight = 0; mode = .none; pollTask?.cancel(); pollTask = nil }
  }
  private func reset() {
    subviews.forEach { $0.removeFromSuperview() }
    controls = [:]
    // The section sits hidden at width 0 until a title is first selected; take the inspector's width BEFORE any row is
    // built, so every width-autoresizing row starts at its real size (a 0-wide start made each grow by a whole inspector).
    if let width = superview?.bounds.width { setFrameSize(NSSize(width: width, height: frame.height)) }
    isHidden = false
  }
  private func header(_ text: String, y: inout CGFloat) {
    let h = NSTextField(labelWithString: text)
    InspectorStyle.label(h, heading: true)
    // The section role is uppercase; the generated asset's name keeps its spelling.
    h.attributedStringValue=NSAttributedString(string:text.replacingOccurrences(of:"Motion Graphic: ",with:"MOTION GRAPHIC: "),attributes:[
      .font:Night.labelFont(size:Night.labelSize) as NSFont,.kern:Night.labelTracking,.foregroundColor:InspectorStyle.title,
    ])
    h.frame = NSRect(x: 12, y: y, width: max(100, bounds.width - 24), height: 18); h.autoresizingMask = [.width]
    addSubview(h); y += 24
  }
  private func row(_ label: String, _ control: NSView, y: inout CGFloat, height: CGFloat = 22) {
    let l = NSTextField(labelWithString: label)
    InspectorStyle.label(l)
    l.lineBreakMode = .byTruncatingTail; l.toolTip = label
    l.frame = NSRect(x: 12, y: y + 2, width: 120, height: 18)
    control.frame = NSRect(x: 138, y: y, width: max(80, bounds.width - 150), height: height); control.autoresizingMask = [.width]
    addSubview(l); addSubview(control); y += height + 6
  }

  // MARK: the editor (MG-09)

  private func buildEditor(_ a: Asset, _ g: GeneratedSource) {
    reset()
    var y: CGFloat = 8
    header("Motion Graphic: " + URL(fileURLWithPath: a.path).deletingPathExtension().lastPathComponent, y: &y)
    let steps = MotionGraphicSection.steps(g)
    for v in ListicleSet.handKnobs(g) {   // F46: a list clip's set knobs stay out of reach
      let value = current(v.id) ?? v.defaultValue
      let control: NSView
      let folder=LibraryLocator.shared.location?.appendingPathComponent(g.folder).appendingPathComponent("src")
      if v.type == .string,let folder,let catalogue=MotionLibraryPicker.load(folder:folder,variable:v.id) {
        let selected: String = { if case .string(let name)=value { return name };return "" }()
        let picker=MotionLibraryPicker(folder:folder,catalogue:catalogue,value:selected)
        picker.identifier=NSUserInterfaceItemIdentifier(v.id)
        picker.changed={ [weak self] name in self?.commit(v.id,name) }
        control=picker
      } else { switch v.type {
      case .string:
        let f = NSTextField(string: { if case .string(let s) = value { return s }; return "" }())
        InspectorStyle.field(f); f.delegate = self; f.target = self; f.action = #selector(commitField(_:)); f.identifier = NSUserInterfaceItemIdentifier(v.id)
        f.cell?.sendsActionOnEndEditing = true
        control = f
      case .number:
        let n: Double = { if case .number(let d) = value { return d }; return 0 }()
        let f = NSTextField(string: MotionGraphics.stageNumber(n))
        InspectorStyle.field(f); f.delegate = self; f.target = self; f.action = #selector(commitField(_:)); f.identifier = NSUserInterfaceItemIdentifier(v.id)
        f.cell?.sendsActionOnEndEditing = true
        var tip = ""
        if let lo = v.min { tip += "min \(MotionGraphics.stageNumber(lo)) " }
        if let hi = v.max { tip += "max \(MotionGraphics.stageNumber(hi)) " }
        if let s = steps[v.id] { tip += "step \(MotionGraphics.stageNumber(s))" }
        f.placeholderString = tip; f.toolTip = tip
        control = f
      case .color:
        let well = NSColorWell(frame: .zero)
        if case .string(let hex) = value, let c = MotionGraphicSection.color(hex) { well.color = c }
        well.target = self; well.action = #selector(colorChanged(_:)); well.identifier = NSUserInterfaceItemIdentifier(v.id)
        control = well
      case .boolean:
        let b = NSButton(checkboxWithTitle: "", target: self, action: #selector(commitCheckbox(_:)))
        if case .boolean(let on) = value { b.state = on ? .on : .off }
        b.identifier = NSUserInterfaceItemIdentifier(v.id)
        control = b
      case .enum:
        let p = NSPopUpButton(frame: .zero, pullsDown: false)
        for o in v.options ?? [] { p.addItem(withTitle: o.label); p.lastItem?.representedObject = o.value }
        if case .string(let s) = value, let i = (v.options ?? []).firstIndex(where: { $0.value == s }) { p.selectItem(at: i) }
        styleInspectorAction(p)
        p.target = self; p.action = #selector(commitMenu(_:)); p.identifier = NSUserInterfaceItemIdentifier(v.id)
        control = p
      }
      }
      controls[v.id] = control
      row(v.id == "captionSafe" ? "Keep Clear" : v.label, control, y: &y)
    }
    status.frame = NSRect(x: 12, y: y, width: max(100, bounds.width - 24), height: 18); status.autoresizingMask = [.width]
    InspectorStyle.label(status); addSubview(status); y += 24
    let cancel = NSButton(title: "Cancel Render", target: self, action: #selector(cancelRender))
    cancel.frame = NSRect(x: 12, y: y, width: 120, height: 24); cancel.identifier = NSUserInterfaceItemIdentifier("cancel"); addSubview(cancel)
    y += 28
    let ask = NSButton(title: "Ask Claude to change this…", target: self, action: #selector(askClaude))
    ask.frame = NSRect(x: 12, y: y, width: 210, height: 24); addSubview(ask)
    y += 32
    contentHeight = y
  }
  static func steps(_ g: GeneratedSource) -> [String: Double] {
    guard let lib = LibraryLocator.shared.location,
      let html = try? String(contentsOf: lib.appendingPathComponent(g.folder).appendingPathComponent("src/index.html"), encoding: .utf8) else { return [:] }
    return MotionGraphics.steps(html: html)
  }
  static func color(_ hex: String) -> NSColor? {
    var s = hex.dropFirst().map(String.init).joined()
    if s.count == 3 || s.count == 4 { s = s.map { "\($0)\($0)" }.joined() }
    guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
    let full = s.count == 8 ? v : (v << 8) | 0xFF
    return NSColor(srgbRed: CGFloat((full >> 24) & 0xFF) / 255, green: CGFloat((full >> 16) & 0xFF) / 255, blue: CGFloat((full >> 8) & 0xFF) / 255, alpha: CGFloat(full & 0xFF) / 255)
  }
  static func hex(_ c: NSColor) -> String? {
    guard let s = c.usingColorSpace(.sRGB) else { return nil }
    func b(_ x: CGFloat) -> String { String(format: "%02x", Int((min(1, max(0, x)) * 255).rounded())) }
    return "#" + b(s.redComponent) + b(s.greenComponent) + b(s.blueComponent)
  }

  private func variable(_ id: String) -> MotionVariable? { asset?.generated?.variables.first { $0.id == id } }
  private func current(_ id: String) -> VariableValue? {
    guard let a=asset, let w=workspace else { return nil }
    return MotionGraphicActions.editingValues(for:a,host:w)[id] ?? a.generated?.variables.first { $0.id == id }?.defaultValue
  }
  /// One value change through the SAME function as motion_graphic_set (PARITY). Unchanged values start nothing.
  private func commit(_ id: String, _ raw: Any) {
    guard let w = workspace, let item else { return }
    do {
      guard let v = variable(id) else { return }
      let typed = try MotionGraphics.typedValues([id: raw], variables: [v])
      if typed[id] == current(id) { return }
      _ = try MotionGraphicActions.set(item: item, explicit: [id: raw], host: w, source: .external)
      w.s3Status("Rendering the new \(v.id == "captionSafe" ? "Keep Clear" : v.label.lowercased())… the preview is preparing while the finished movie renders.")
      updateStatus()
    } catch {
      w.s3Status(MotionGraphicSection.plain(error))
      mode = .none; refresh()
    }
  }
  static func plain(_ error: Error) -> String {
    if let e = error as? ColorCommandError { return e.message }
    let text = String(describing: error)
    if text.hasPrefix("bad_variable: ") { return String(text.dropFirst("bad_variable: ".count)).prefix(1).uppercased() + String(text.dropFirst("bad_variable: ".count + 1)) + "." }
    return text
  }
  @objc private func commitField(_ f: NSTextField) {
    guard let id = f.identifier?.rawValue, let v = variable(id) else { return }
    if v.type == .number {
      guard let d = Double(f.stringValue.trimmingCharacters(in: .whitespaces)) else { workspace?.s3Status("\(v.label) needs a number."); mode = .none; refresh(); return }
      commit(id, NSNumber(value: d))
    } else { commit(id, f.stringValue) }
  }
  func control(_ control:NSControl,textView:NSTextView,doCommandBy selector:Selector) -> Bool {
    guard let field=control as? NSTextField,
      selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) else { return false }
    // Match the existing number inspector: handle Return before AppKit reselects its field editor.
    let window=field.window
    field.stringValue=textView.string
    commitField(field)
    window?.makeFirstResponder(workspace?.root.timeline)
    return true
  }
  @objc private func commitCheckbox(_ b: NSButton) { if let id = b.identifier?.rawValue { commit(id, NSNumber(value: b.state == .on)) } }
  @objc private func commitMenu(_ p: NSPopUpButton) { if let id = p.identifier?.rawValue, let v = p.selectedItem?.representedObject as? String { commit(id, v) } }
  @objc private func colorChanged(_ well: NSColorWell) {
    guard let id = well.identifier?.rawValue, let hex = MotionGraphicSection.hex(well.color), let item, let w=workspace else { return }
    do { try w.graphicPreview.changeColor(item:item,id:id,hex:hex,mouseUp:NSApp.currentEvent?.type == .leftMouseUp) }
    catch { w.s3Status(MotionGraphicSection.plain(error)) }
  }
  @objc private func cancelRender() {
    guard let w = workspace else { return }
    if let a = asset, let job = MotionGraphicActions.latestJob[a.id] { w.s3Jobs.cancel(job) }
    w.s3Status(asset?.generated?.pendingPlan == nil ? "Render stopped." : "Render stopped. Your changes are kept.")
    // Abandon unaccepted field typing without changing accepted values or history.
    for case let f as NSTextField in controls.values where f.currentEditor() != nil { f.abortEditing() }
    if case .editor = mode { mode = .none; refresh() } else { updateStatus() }
  }
  @objc private func askClaude() { if let item { workspace?.s3OpenPanel(referencing: [item]) } }

  // MARK: Titles browser placement

  /// The hand and panel paths share one immediate placement and the existing bound movie swap.
  static func place(name: String, at: Time, workspace w: Workspace, values: [String: Any] = [:], started: ((JobID?) -> Void)? = nil) {
    let generation = MotionGraphicActions.documentGeneration(w)
    Task { @MainActor in
      do {
        let reply = try await MotionGraphicActions.placeSaved(name: name, explicit: values, at: at, host: w, source: .external, generation: generation)
        started?((reply["job"] as? String).flatMap(UUID.init(uuidString:)))
        w.s3Status("Added \(name).")
      } catch { w.s3Status("\(name) wasn't added: " + plain(error)); started?(nil) }
    }
  }

  // MARK: status

  private func updateStatus() {
    guard let w = workspace else { return }
    var job: JobID?
    if let a = asset, case .editor = mode,let id=MotionGraphicActions.latestJob[a.id],w.s3Jobs.status(id)?.binding?.documentGeneration == w.documentGeneration { job=id }
    let s = job.flatMap { w.s3Jobs.status($0) }
    let running = s.map { [.queued, .running, .completed, .waiting].contains($0.state) } ?? false
    switch s?.state {
    case .queued?: status.stringValue = asset.flatMap { w.stepThreeState.graphicPreview?.message($0.id) } ?? "Waiting for the render queue…"
    case .running?: status.stringValue = asset.flatMap { w.stepThreeState.graphicPreview?.message($0.id) } ?? String(format: "Rendering… %.0f%%", (s?.progress ?? 0) * 100)
    case .completed?, .waiting?: status.stringValue = "Preparing the finished graphic…"
    case .failed?: status.stringValue = "Didn't render: " + MotionGraphicActions.failureText(s?.message ?? "")
    case .cancelled?, .dropped?:
      if case .editor = mode { status.stringValue = asset?.generated?.pendingPlan == nil ? "Up to date." : "Render stopped. Your changes are kept." }
      else { status.stringValue = "Render stopped." }
    default: status.stringValue = mode == .none ? "" : "Up to date."
    }
    if let cancel = subviews.first(where: { $0.identifier?.rawValue == "cancel" }) as? NSButton {
      cancel.isEnabled = running
      cancel.isHidden = !running
    }
    pollTask?.cancel(); pollTask = nil
    if running {
      pollTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled, let self else { return }
        if s?.state != nil, let j = job, w.s3Jobs.status(j).map({ ![.queued, .running].contains($0.state) }) == true { w.root.refresh() }
        else { self.updateStatus() }
      }
    }
  }

  // MARK: Clip › Save to My Titles… (MG-11)

  static func saveToMyTitlesEnabled(workspace: Workspace) -> Bool {
    workspace.selection.count == 1 && workspace.selection.first.flatMap { try? MotionGraphicActions.generatedClip($0, project: workspace.project) } != nil
  }
  static func saveToMyTitles(workspace w: Workspace) {
    guard saveToMyTitlesEnabled(workspace: w), let item = w.selection.first, let (clip, _) = try? MotionGraphicActions.generatedClip(item, project: w.project) else {
      w.s3Status("Select one motion graphic on the timeline to save it to My Titles."); return
    }
    let alert = NSAlert()
    alert.messageText = "Save to My Titles"
    alert.informativeText = "The graphic and its current values become a title you can add to any project."
    let field = NSTextField(string: URL(fileURLWithPath: clip.name).deletingPathExtension().lastPathComponent)
    field.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
    alert.accessoryView = field
    alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
    alert.beginSheetModal(for: w.window) { response in
      guard response == .alertFirstButtonReturn else { return }
      let name = field.stringValue
      Task { @MainActor in
        do { _ = try await MotionGraphicActions.save(item: item, name: name, host: w); w.s3Status("Saved \(name) to My Titles."); w.root.refresh() }
        catch { w.s3Status((error as? ColorCommandError)?.message ?? (String(describing: error) == "name_taken" ? "My Titles already has \(name)." : plain(error))) }
      }
    }
  }
}

// GFX-2b: one picker control for local named-asset catalogues. The stored value stays a string.
// Collection-view items and their NSImages exist only for visible/reused cells; closing releases the controller.
@MainActor private final class MotionLibraryPicker: NSButton, NSPopoverDelegate {
  struct Entry: Decodable { let name: String, label: String, asset: String, thumbnail: String }
  struct Catalogue: Decodable { let variable: String, kind: String, entries: [Entry] }
  let folder: URL
  let catalogue: Catalogue
  var changed: ((String) -> Void)?
  private var popover: NSPopover?
  var value: String { didSet { updateLabel() } }
  init(folder: URL, catalogue: Catalogue, value: String) {
    self.folder=folder;self.catalogue=catalogue;self.value=value
    super.init(frame:.zero)
    bezelStyle = .rounded; alignment = .left; target=self;action=#selector(openPicker)
    updateLabel()
  }
  required init?(coder: NSCoder) { fatalError("init(coder:)") }
  static func load(folder: URL, variable: String) -> Catalogue? {
    guard let data=try? Data(contentsOf:folder.appendingPathComponent("picker.json")),
      let catalogue=try? JSONDecoder().decode(Catalogue.self,from:data),catalogue.variable == variable,
      ["lucide","lottie"].contains(catalogue.kind) else { return nil }
    return catalogue
  }
  static func assetURL(_ path:String,folder:URL)->URL? {
    let bundled=path.hasPrefix("bundle:")
    let relative=bundled ? String(path.dropFirst(7)) : path
    let base=bundled ? MotionGraphicActions.resources : folder
    guard !relative.hasPrefix("/"),!relative.split(separator:"/").contains("..") else { return nil }
    let root=base.resolvingSymlinksInPath(),url=base.appendingPathComponent(relative).resolvingSymlinksInPath()
    return url.path.hasPrefix(root.path+"/") ? url : nil
  }
  private func local(_ path: String) -> URL? {
    return Self.assetURL(path,folder:folder)
  }
  private func updateLabel() {
    let entry=catalogue.entries.first{$0.name == value}
    if value.isEmpty && catalogue.kind == "lucide" { title="Choose an icon…";toolTip="Use the icon row, or choose its first icon." }
    else if let entry,let url=local(entry.asset),FileManager.default.fileExists(atPath:url.path) {
      title=entry.label+"…";toolTip="Choose \(catalogue.kind == "lucide" ? "an icon" : "an animation")"
    } else {
      title="Missing \(catalogue.kind == "lucide" ? "icon" : "animation"): \(value)"
      toolTip="The graphic shows a missing-asset placeholder. Choose an available replacement."
    }
    setAccessibilityLabel(title)
  }
  func popoverDidClose(_ notification:Notification) { popover=nil }
  @objc private func openPicker() {
    let content=MotionLibraryPickerContent(entries:catalogue.entries,folder:folder,kind:catalogue.kind)
    let pop=NSPopover();pop.behavior = .transient;pop.contentViewController=content
    pop.contentSize=NSSize(width:560,height:450);pop.delegate=self;popover=pop
    content.chosen={ [weak self, weak pop] name in
      guard let self else { return }
      self.value=name
      // The same commit callback as every inspector knob: preview + bound render + one undo.
      self.changed?(name)
      pop?.close();self.popover=nil
    }
    pop.show(relativeTo:bounds,of:self,preferredEdge:.minX)
  }
}

@MainActor private final class MotionLibraryPickerCell: NSCollectionViewItem {
  override func loadView() {
    let button=NSButton(frame:NSRect(x:0,y:0,width:68,height:64))
    button.isBordered=false;button.imagePosition = .imageAbove;button.font = .systemFont(ofSize:9)
    button.alignment = .center;button.cell?.wraps=true
    view=button
  }
  override func prepareForReuse() {
    super.prepareForReuse()
    if let button=view as? NSButton { button.image=nil;button.title="";button.target=nil;button.action=nil }
  }
}

@MainActor private final class MotionLibraryPickerContent: NSViewController, NSCollectionViewDataSource, NSSearchFieldDelegate {
  private let entries: [MotionLibraryPicker.Entry], folder: URL, kind: String
  private var filtered: [MotionLibraryPicker.Entry]
  private let search=NSSearchField(), collection=NSCollectionView()
  var chosen: ((String)->Void)?
  init(entries:[MotionLibraryPicker.Entry],folder:URL,kind:String) {
    self.entries=entries;self.folder=folder;self.kind=kind;filtered=entries
    super.init(nibName:nil,bundle:nil)
  }
  required init?(coder:NSCoder) { fatalError("init(coder:)") }
  override func loadView() {
    view=NSView(frame:NSRect(x:0,y:0,width:560,height:450))
    search.frame=NSRect(x:12,y:412,width:536,height:26);search.placeholderString="Search \(entries.count) \(kind == "lucide" ? "icons" : "animations")"
    search.identifier=NSUserInterfaceItemIdentifier("motion-picker-search");search.delegate=self
    search.sendsSearchStringImmediately=true;view.addSubview(search)
    let scroll=NSScrollView(frame:NSRect(x:8,y:8,width:544,height:396));scroll.hasVerticalScroller=true
    scroll.autohidesScrollers=true
    let layout=NSCollectionViewFlowLayout();layout.itemSize=NSSize(width:68,height:64)
    layout.minimumInteritemSpacing=8;layout.minimumLineSpacing=8;layout.sectionInset=NSEdgeInsets(top:8,left:8,bottom:8,right:8)
    collection.frame=scroll.contentView.bounds;collection.autoresizingMask=[.width]
    collection.collectionViewLayout=layout;collection.dataSource=self;collection.isSelectable=false
    collection.backgroundColors=[.clear];collection.identifier=NSUserInterfaceItemIdentifier("motion-picker-grid")
    collection.register(MotionLibraryPickerCell.self,forItemWithIdentifier:NSUserInterfaceItemIdentifier("asset"))
    scroll.documentView=collection;view.addSubview(scroll)
  }
  override func viewDidAppear() { super.viewDidAppear();view.window?.makeFirstResponder(search) }
  func controlTextDidChange(_ notification: Notification) {
    let query=search.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
    filtered=query.isEmpty ? entries : entries.filter{$0.name.localizedCaseInsensitiveContains(query) || $0.label.localizedCaseInsensitiveContains(query)}
    collection.deselectAll(nil);collection.reloadData()
  }
  func collectionView(_ collectionView:NSCollectionView,numberOfItemsInSection section:Int)->Int { filtered.count }
  func collectionView(_ collectionView:NSCollectionView,itemForRepresentedObjectAt indexPath:IndexPath)->NSCollectionViewItem {
    let cell=collectionView.makeItem(withIdentifier:NSUserInterfaceItemIdentifier("asset"),for:indexPath)
    let entry=filtered[indexPath.item]
    guard let button=cell.view as? NSButton else { return cell }
    button.title=entry.label;button.toolTip=entry.label;button.tag=indexPath.item
    button.identifier=NSUserInterfaceItemIdentifier("motion-picker-"+entry.name)
    button.target=self;button.action=#selector(choose(_:));button.setAccessibilityLabel(entry.label)
    let image=MotionLibraryPicker.assetURL(entry.thumbnail,folder:folder).flatMap{NSImage(contentsOf:$0)}
    button.image=image ?? NSImage(systemSymbolName:"questionmark.square.dashed",accessibilityDescription:"Preview unavailable")
    button.image?.size=NSSize(width:36,height:36)
    return cell
  }
  @objc private func choose(_ sender:NSButton) {
    guard filtered.indices.contains(sender.tag) else { return }
    chosen?(filtered[sender.tag].name)
  }
}
