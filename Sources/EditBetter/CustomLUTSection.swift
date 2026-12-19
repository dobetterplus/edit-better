import AppKit
import EditBetterCore
import UniformTypeIdentifiers

/// One small inspector section; all existing audio controls are left alone.
@MainActor final class CustomLUTSection: NSView, NSMenuDelegate {
  weak var workspace: Workspace?
  weak var catalogueSource:CustomLUTSection?
  var selectedEffect: Effect?
  private let heading = NSTextField(labelWithString: "Custom LUT"), popup = InspectorLUTPopup()
  private let mix = ColorPreviewSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
  private let mixLabel = NSTextField(labelWithString: "Mix 100 %"), mixNumber = ColorNumberField()
  private let enabled = InspectorCheckbox(checkboxWithTitle: "Enabled", target: nil, action: nil)
  private let stateLabel = NSTextField(wrappingLabelWithString: "")
  private let input = NSPopUpButton(), output = NSPopUpButton()
  private let lutLabel=NSTextField(labelWithString:"LUT"), inputLabel=NSTextField(labelWithString:"Input"), outputLabel=NSTextField(labelWithString:"Output")
  private let inputValue=NSTextField(labelWithString:""), outputValue=NSTextField(labelWithString:"")
  private let compare=NSButton(title:"Compare",target:nil,action:nil)
  private let remove = NSButton(title: "Remove Custom LUT", target: nil, action: nil)
  private var mixControl:InspectorColorControl!
  private var menuUpdate: Task<Void, Never>?
  private var recents: [LUTReference] = [], recentsRevision: UInt64 = 0
  private static var catalogueCache: [LUTCatalogueEntry] = []
  var menuPresenterForChecks: ((NSMenu,NSView)->Void)?
  private var addingIsTracking=false
  private var scanComplete=false, addingMenu: NSMenu?, addingSelection=Set<UUID>()
  private var entries: [LUTCatalogueEntry] = [], scan: Task<Void, Never>?,
    spotlight: NSMetadataQuery?
  private var spotlightWorkers: [Task<Void, Never>] = []
  private var queryObservers: [NSObjectProtocol] = [], scannedPackage: URL?,
    scannedFolders: [String] = [], scanID = UUID()
  private var current: LUTReference?, eligible = Set<UUID>(), mixed = false
  private var mixShownText = "100"
  private let domains: [LUTDomain] = [.rec709, .vLog, .appleLog]
  override var isFlipped: Bool { true }
  private var diagnosticHeight:CGFloat {
    let width=(superview as? EffectRowView)?.stack?.bounds.width ?? superview?.bounds.width ?? bounds.width
    let size=stateLabel.attributedStringValue.boundingRect(with:CGSize(width:max(40,width-50),height:10000),options:[.usesLineFragmentOrigin,.usesFontLeading]).size
    return max(22,ceil(size.height)+4)
  }
  var contentHeight:CGFloat { 115+diagnosticHeight+6+22+8 }
  var diagnosticFrameForProof:NSRect { stateLabel.frame }
  var removeFrameForProof:NSRect { remove.frame }
  override init(frame: NSRect) {
    super.init(frame: frame)
    InspectorStyle.label(heading,heading:true)
    stateLabel.font = .systemFont(ofSize: 10)
    stateLabel.textColor = InspectorStyle.unit
    popup.autoenablesItems = false
    popup.target = self
    popup.action = #selector(chosen)
    mix.isContinuous = true
    mix.began = { [weak self] in
      guard let self, let w = self.workspace, let effect = self.selectedEffect else { return }
      w.beginColor(effect: effect, items: w.eligibleLUTItems(self.eligible))
    }
    mix.changed = { [weak self] value in
      self?.mixLabel.stringValue = "Mix " + ColorControlValue.text(value) + " %"
      self?.workspace?.colorSession?.preview(["mix": .number(value)])
    }
    mix.ended = { [weak self] commit in
      if let session = self?.workspace?.colorSession { session.finish(commit: commit) }
      else { self?.workspace?.root.inspector.refreshLUTSection() }
    }
    mix.reset = { [weak self] in self?.setMix(100) }
    mixNumber.stringValue="100"
    mixNumber.target = self; mixNumber.action = #selector(mixNumberChanged)
    mixNumber.alignment = .right
    mix.target = self
    mix.action = #selector(mixedAmount)
    enabled.target = self
    enabled.action = #selector(enabledChanged)
    for button in [compare,remove,input,output] { styleInspectorAction(button) }
    compare.setButtonType(.toggle);compare.target=self;compare.action=#selector(compareChanged)
    remove.target = self
    remove.action = #selector(removed)
    for field in [input, output] {
      field.addItems(withTitles: domains.map(\.title))
      field.target = self
      field.action = #selector(domainChanged)
      field.isHidden = true
    }
    for view in [heading, popup, mix, mixLabel, mixNumber, enabled, stateLabel, input, output, remove, compare]
      as [NSView]
    { addSubview(view) }
    for field in [lutLabel,inputLabel,outputLabel,inputValue,outputValue,mixLabel] { InspectorStyle.label(field);addSubview(field) }
    inputValue.textColor=InspectorStyle.value;outputValue.textColor=InspectorStyle.value
    InspectorStyle.field(mixNumber);InspectorSliderCell.install(on:mix,defaultValue:100)
    InspectorStyle.card(self)
    mixControl=InspectorColorControl(title:"Mix",slider:mix,field:mixNumber,defaultValue:100)
    mixLabel.removeFromSuperview();addSubview(mixControl)
    rebuildMenu()
  }
  required init?(coder: NSCoder) { fatalError("Programmatic LUT section") }
  override func layout() {
    super.layout()
    let width=max(40,bounds.width-16), x=max(94,(bounds.width+15)*0.344-6)
    heading.isHidden=true
    lutLabel.frame=NSRect(x:21,y:3,width:x-23,height:18)
    popup.frame=NSRect(x:x,y:0,width:max(100,(bounds.width+15)*0.737-6+15-x),height:22)
    inputLabel.frame=NSRect(x:21,y:25,width:x-23,height:18)
    outputLabel.frame=NSRect(x:21,y:47,width:x-23,height:18)
    input.frame=NSRect(x:x,y:22,width:max(100,(bounds.width+15)*0.737-6+15-x),height:22)
    output.frame=NSRect(x:x,y:44,width:max(100,(bounds.width+15)*0.737-6+15-x),height:22)
    inputValue.frame=input.frame;outputValue.frame=output.frame
    inputValue.alignment = .right;outputValue.alignment = .right
    input.alignment = .right;output.alignment = .right;input.isBordered=false;output.isBordered=false
    input.font = .systemFont(ofSize:12);output.font = .systemFont(ofSize:12)
    inputValue.stringValue=current?.inputDomain.title ?? "—";outputValue.stringValue=current?.outputDomain.title ?? "—"
    inputValue.isHidden = !input.isHidden;outputValue.isHidden = !output.isHidden
    mixControl.frame=NSRect(x:0,y:66,width:bounds.width,height:22)
    mixControl.label.stringValue=mixNumber.stringValue.isEmpty ? "Mix · Mixed" : "Mix"
    mixControl.isHidden=selectedEffect?.payload.kind == "conversion"
    enabled.frame=NSRect(x:6,y:91,width:90,height:20)
    compare.frame=NSRect(x:bounds.width-91,y:89,width:82,height:22)
    stateLabel.frame=NSRect(x:21,y:115,width:width-13,height:diagnosticHeight)
    remove.frame=NSRect(x:21,y:stateLabel.frame.maxY+6,width:width-13,height:22)
  }
  func refresh() {
    guard let w = workspace, let seq = try? Editor.current(w.project) else { return }
    eligible = Set(
      w.selection.filter { TimelineAccess.item($0, in: seq)?.hasVideo(in: w.project) == true })
    let items = eligible.compactMap { TimelineAccess.item($0, in: seq) }
    if let session=w.colorSession, session.effect.id == selectedEffect?.id,
      Set(session.items.map(\.id)) == eligible { return }
    if let selectedEffect,
      let live = items.first?.effects.first(where: { $0.id == selectedEffect.id }) { self.selectedEffect = live }
    let refs = items.map { item -> LUTReference? in
      guard let selectedEffect, let target = ColorInspectorActions.targets(effect: selectedEffect, items: [item]).first,
        let effect = item.effects.first(where: { $0.id == target.1 }), case .customLUT(let ref) = effect.payload else { return nil }
      return ref
    }
    current = refs.first ?? nil
    mixed = refs.dropFirst().contains {
      $0?.digest != current?.digest || $0?.inputDomain != current?.inputDomain
        || $0?.outputDomain != current?.outputDomain
    }
    popup.isEnabled = !eligible.isEmpty && w.mutationsAllowed
    mix.isEnabled = refs.contains { $0 != nil } && w.mutationsAllowed
    mixNumber.isEnabled = mix.isEnabled
    enabled.isEnabled = refs.contains { $0 != nil } && w.mutationsAllowed
    let exact=selectedEffect?.payload.kind == "conversion"
    heading.stringValue=exact ? "Edit Better Conversion" : "Custom LUT";InspectorStyle.label(heading,heading:true)
    mix.isHidden=exact;mixNumber.isHidden=exact;mixLabel.isHidden=exact
    enabled.isEnabled = selectedEffect != nil && w.mutationsAllowed
    compare.state=ColorPreviewStore.shared.compareConversion == nil ? .off : .on
    compare.isEnabled = w.commandBusyReason == nil && ((try? ColorCommandRouter.compareConversion(project:w.editor.project,selection:w.selection,chosen:w.commandComparePairs)) != nil || compare.state == .on)
    compare.toolTip="Viewer and scopes only. Choose a Panasonic LUT first; Compare is never saved or exported."
    remove.title=exact ? "Remove Conversion" : "Remove Custom LUT"
    remove.isEnabled = enabled.isEnabled
    mix.actualValue = current?.mix ?? 100
    mix.doubleValue = mix.actualValue
    mixLabel.stringValue = (mixed || Set(refs.compactMap { $0?.mix }).count > 1) ? "Mix · Mixed" : "Mix " + ColorControlValue.text(mix.actualValue) + " %"
    if Set(refs.compactMap { $0?.mix }).count > 1 { mixNumber.stringValue = ""; mixNumber.placeholderString = "Mixed" }
    else { mixNumber.stringValue = ColorControlValue.text(mix.actualValue) }
    mixShownText = mixNumber.stringValue;mixNumber.resetEditTracking()
    enabled.allowsMixedState = true
    let flags = items.compactMap { item -> Bool? in
      guard let selectedEffect, let target = ColorInspectorActions.targets(effect: selectedEffect, items: [item]).first else { return nil }
      return item.effects.first { $0.id == target.1 }.map(ColorControlValue.combinedEnabled)
    }
    enabled.state =
      flags.isEmpty
      ? .off : flags.allSatisfy({ $0 }) ? .on : flags.allSatisfy({ !$0 }) ? .off : .mixed
    if let ref = current {
      if !ref.enabled { stateLabel.toolTip = "This LUT is disabled. The Enabled control uses the shared row and LUT enable action." }
      else { stateLabel.toolTip = nil }
      if !ref.enabled, let package = w.package,
        !FileManager.default.fileExists(atPath: package.appendingPathComponent(ref.path).path)
      {
        stateLabel.stringValue = "File missing — choose again (LUT disabled)"
        stateLabel.textColor = .systemRed
      } else if let issue = w.lutResources.issues.first(where: { eligible.contains($0.itemID) }) {
        stateLabel.stringValue =
          issue.reason == "LUT missing" ? "File missing — choose again" : issue.reason
        stateLabel.textColor = .systemRed
      } else {
        // The Input and Output rows above already show the domains; only say what they can't.
        stateLabel.stringValue = !ref.enabled ? "Disabled" : ""
        stateLabel.textColor = InspectorStyle.unit
      }
      if let cube = w.lutResources.cubes[ref.digest] {
        input.isHidden = cube.inputDomain != nil
        output.isHidden = cube.outputDomain != nil
        input.selectItem(at: domains.firstIndex(of: ref.inputDomain) ?? 0)
        output.selectItem(at: 0)
      } else {
        input.isHidden = true
        output.isHidden = true
      }
    } else {
      stateLabel.stringValue =
        eligible.isEmpty
        ? "Select a video clip."
        : mixed
          ? "Mixed LUTs"
          : items.contains(where: { $0.effectiveInputProfile(in: w.project) == .unknown })
            ? "Input unknown — choosing a LUT asks for confirmation."
            : "No LUT. Log footage stays flat."
      stateLabel.textColor = InspectorStyle.unit
      input.isHidden = true
      output.isHidden = true
    }
    if catalogueSource != nil { syncSharedCatalogue() }
    else {
      if scannedPackage != w.package || scannedFolders != LUTCatalogue.folders
        || scan == nil && entries.isEmpty { startScan() }
      if recentsRevision != LUTRecents.revision { reloadRecents() }
    }
    stateLabel.stringValue +=
      (stateLabel.stringValue.isEmpty ? "" : "\n") + "Detected input: " + (items.first?.effectiveInputProfile(in: w.project).title ?? "Unknown")
    if exact { stateLabel.stringValue="Exact math · Only for camera log clips" }
    if let notice=w.compareNotice { stateLabel.stringValue += "\n" + notice }
    rebuildMenu()
    needsLayout = true
  }
  private func syncSharedCatalogue() {
    guard let source=catalogueSource else { return }
    source.prepareCatalogue();source.reloadRecents()
    entries=Self.catalogueCache;scanComplete=source.scanComplete
    recents=source.recents;recentsRevision=source.recentsRevision
  }
  private func refreshCatalogueCards() {
    for card in workspace?.root.inspector.effectStack.cardsForProof ?? [] where card.lut.catalogueSource === self {
      if !card.lut.popup.isHighlighted { card.lut.rebuildMenu() }
    }
  }
  func prepareCatalogue() {
    if catalogueSource != nil { syncSharedCatalogue();return }
    if scannedPackage != workspace?.package || scannedFolders != LUTCatalogue.folders || scan == nil { startScan() }
  }
  /// WO-09 L4a (PL-L4-27): a LUT was just saved into the library; rescan even when the last scan already finished
  /// (`prepareCatalogue` rescans only when the package or folders changed), so the new file lands in the list.
  func refreshAfterSave(_ saved: URL) {
    if let source=catalogueSource { source.refreshAfterSave(saved);return }
    startScan()
  }
  /// SELFTEST HOOK: WO09L4SelfTest (L4A-LUT-C2): each entry `land(_:token:)` accepts, with its scan token (nil in
  /// production), and a read-only view of the catalogue state it is checked against.
  var landedForChecks: ((LUTCatalogueEntry, UUID) -> Void)?
  var catalogueForChecks: (complete: Bool, token: UUID, entries: [LUTCatalogueEntry]) { (scanComplete, scanID, entries) }
  private func reloadRecents() {
    recents = (try? LUTStore.libraryFolder()).map { LUTRecents.read(folder:$0) } ?? []
    recentsRevision=LUTRecents.revision
  }
  /// Exactly one builder supplies both the inspector popup and Add LUT menu.
  func makeAddingMenu(selection: Set<UUID>) -> NSMenu {
    prepareCatalogue(); reloadRecents(); addingSelection=selection
    let menu=NSMenu(); addingMenu=menu; rebuildMenu(menu); return menu
  }
  func presentAddingMenu(at view: NSView) {
    guard let w=workspace, w.mutationsAllowed, !w.eligibleLUTItems(w.selection).isEmpty else { return }
    let menu=makeAddingMenu(selection:w.selection)
    addingIsTracking=true
    if let presenter=menuPresenterForChecks { presenter(menu,view) }
    else { menu.popUp(positioning:nil,at:NSPoint(x:0,y:view.bounds.maxY),in:view) }
    addingIsTracking=false;addingMenu=nil
  }
  func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu(menu) }
  private func rebuildMenu(_ existing: NSMenu? = nil) {
    if catalogueSource != nil { syncSharedCatalogue() }
    let menu = existing ?? NSMenu()
    let adding = menu === addingMenu
    let tracking=adding && addingIsTracking
    var built=[NSMenuItem]()
    if !tracking { menu.removeAllItems() }
    menu.delegate = self
    menu.autoenablesItems = false
    func item(_ title: String, _ value: Any? = nil, enabled: Bool = true) {
      let row = NSMenuItem(title: title, action: adding ? #selector(addingChosen(_:)) : nil, keyEquivalent: "")
      if adding { row.target=self }
      row.representedObject = value
      row.isEnabled = enabled
      built.append(row)
    }
    let profile=workspace.flatMap { ColorInspectorActions.items(project:$0.project,selection:$0.selection).first?.effectiveInputProfile(in:$0.project) }
    let merged = LUTCatalogue.merge(entries)
    // Camera LUTs lead the menu. A log clip gets its own profile's LUTs ("Suggested"); any other
    // clip still sees every log → Rec.709 LUT up top, because an exported log clip often loses its
    // camera tag (Chris 10/5: ~35 s scrolling full paths for the Panasonic BaseLUT).
    let suggested=merged.filter({
      (profile?.isLog == true ? $0.inputDomain?.profile == profile : $0.inputDomain?.profile.isLog == true)
        && $0.outputDomain == .rec709 && $0.reason == nil
    }).sorted(by: {
      let a=$0.name.localizedCaseInsensitiveContains("BaseLUT"), b=$1.name.localizedCaseInsensitiveContains("BaseLUT")
      return a != b ? a : $0.name.localizedStandardCompare($1.name) == .orderedAscending
    })
    if profile?.isLog == true || !suggested.isEmpty {
      item(profile?.isLog == true ? "Suggested" : "Camera log LUTs", enabled:false)
      for entry in suggested { item("  " + entry.name,entry);built.last?.toolTip=Self.abbreviated(entry.url.path)+" · "+entry.domainLabel }
    }
    item(profile == .appleLog ? "Edit Better Apple Log to Rec.709 (exact math)" : "Edit Better V-Log to Rec.709 (exact math)","exact",enabled:profile?.isLog == true)
    if !adding { item("None", "none") }
    if mixed && !adding { item("Mixed", enabled: false) }
    if let current, !mixed, !adding {
      item(
        current.fileName.isEmpty ? current.title : current.fileName, current.digest, enabled: false)
    }
    if let folder = try? LUTStore.libraryFolder() {
      let recent = recents
      if !recent.isEmpty {
        item("Recent", enabled: false)
        for ref in recent {
          let url = folder.appendingPathComponent(ref.digest + ".cube")
          let entry =
            entries.first { $0.digest == ref.digest }
            ?? LUTCatalogueEntry(
              url: url, digest: ref.digest, fileName: ref.fileName, title: ref.title,
              inputDomain: ref.inputDomain, outputDomain: ref.outputDomain, error: nil,
              group: "Library", sourceHint: ref.sourceHint)
          item("  " + entry.name, entry, enabled: entry.reason == nil)
          built.last?.toolTip = entry.reason ?? entry.domainLabel
        }
      }
    }
    let groups = Dictionary(grouping: merged, by: \.folder)
    let folderKeys=groups.keys.sorted(by: { a, b in
      a == "Found by Spotlight" ? false : b == "Found by Spotlight" ? true : a < b
    })
    if !folderKeys.isEmpty { item("Folders", enabled:false) }
    let titles=Self.folderTitles(folderKeys)
    for group in folderKeys {
      // One submenu per folder: the row shows the folder's name, its LUTs show their own names.
      // Everything the Mac-wide sweep found sits in one submenu. Its row says how many, and each LUT inside leads with
      // its folder's name, so a first-time reader sees their LUTs were found and where (Chris 12/19: on a fresh Mac the
      // bare "Found by Spotlight" row read as "nothing detected").
      let swept=group == "Found by Spotlight"
      func label(_ entry:LUTCatalogueEntry) -> String { swept ? entry.url.deletingLastPathComponent().lastPathComponent+" › "+entry.name : entry.name }
      let parent=NSMenuItem(title:"  "+(swept ? Self.sweptTitle(groups[group]!.count) : titles[group]!),action:nil,keyEquivalent:"")
      parent.identifier=NSUserInterfaceItemIdentifier("lut-folder:"+group)
      parent.toolTip=group == "Library" || group == "Found by Spotlight" ? group : Self.abbreviated(group)
      let sub=NSMenu(title:titles[group]!);sub.autoenablesItems=false
      for entry in groups[group]!.sorted(by: {
        label($0).localizedStandardCompare(label($1)) == .orderedAscending
      }) {
        let suffix =
          entry.reason.map { " — " + $0 }
          ?? (entry.domainLabel == "domain: ask" ? " · domain: ask" : "")
        let row=NSMenuItem(title:label(entry) + suffix,action:adding ? #selector(addingChosen(_:)) : #selector(folderChosen(_:)),keyEquivalent:"")
        row.target=self;row.representedObject=entry;row.isEnabled=entry.reason == nil
        row.toolTip=Self.abbreviated(entry.url.path)+" · "+(entry.reason ?? entry.domainLabel)
        sub.addItem(row)
      }
      parent.submenu=sub
      built.append(parent)
    }
    if !scanComplete { item("Scanning LUTs…",enabled:false) }
    built.append(.separator())
    item("Choose another file…", "choose")
    item("Add LUT folder…", "folder")
    if !adding { item("Reveal in Finder", "reveal", enabled: current != nil) }
    item("Not seeing a LUT? Add its folder.", enabled: false)
    if tracking {
      // Append newly scanned entries below the existing choices; never move or
      // retarget an enabled row while the person is pointing at it. New LUTs keep
      // the menu's shape (fl-insp 10/8 real window: a cold first opening came out as one
      // flat list): top-level picks under their section title, folder LUTs inside their
      // folder's submenu. The next opening uses the complete ordering.
      // Same LUT = same digest (a Recent row points at the library copy, the scan at its source file).
      func url(_ row:NSMenuItem) -> String? { (row.representedObject as? LUTCatalogueEntry).map { $0.digest.isEmpty ? $0.url.path : $0.digest } }
      var top=Set(menu.items.compactMap(url))
      var nested=Set(menu.items.flatMap { $0.submenu?.items ?? [] }.compactMap(url))
      func header(before index:Int) {
        guard let title=built[..<index].last(where: { $0.representedObject == nil && $0.submenu == nil && !$0.isEnabled && !$0.isSeparatorItem }),
          !menu.items.contains(where: { $0.title == title.title }) else { return }
        menu.addItem(title)
      }
      for (index,row) in built.enumerated() {
        if let entry=url(row) {
          if top.insert(entry).inserted { header(before:index);menu.addItem(row) }
        } else if let sub=row.submenu {
          let fresh=sub.items.filter { url($0).map { nested.insert($0).inserted } ?? false }
          guard !fresh.isEmpty else { continue }
          if let existing=menu.items.first(where: { $0.identifier == row.identifier && $0.submenu != nil })?.submenu {
            for item in fresh { sub.removeItem(item);existing.addItem(item) }
            if row.identifier?.rawValue == "lut-folder:Found by Spotlight" {
              menu.items.first(where: { $0.identifier == row.identifier })?.title="  "+Self.sweptTitle(existing.items.count)
            }
          } else {
            for item in sub.items where !fresh.contains(item) { sub.removeItem(item) }
            header(before:index);menu.addItem(row)
          }
        }
      }
      if scanComplete { menu.items.first(where: { $0.title == "Scanning LUTs…" })?.title="Scan complete · new LUTs below" }
    } else { for row in built { menu.addItem(row) } }
    if existing == nil { popup.menu = menu }
    if !adding {
      if mixed { popup.selectItem(withTitle:"Mixed") }
      else if let current { popup.selectItem(withTitle:current.fileName.isEmpty ? current.title : current.fileName) }
      else if selectedEffect?.payload.kind == "conversion" { popup.selectItem(at:menu.items.firstIndex(where: { ($0.representedObject as? String) == "exact" }) ?? 0) }
      else { popup.selectItem(withTitle:"None") }
    }
  }
  private func startScan() {
    for worker in spotlightWorkers { worker.cancel() }
    spotlightWorkers = []
    scan?.cancel()
    spotlight?.stop()
    for observer in queryObservers { NotificationCenter.default.removeObserver(observer) }
    queryObservers = []
    let token = UUID()
    scanID = token
    scannedPackage = workspace?.package
    reloadRecents()
    scanComplete=false
    scannedFolders = LUTCatalogue.folders
    entries = Self.catalogueCache
    let home = FileManager.default.homeDirectoryForCurrentUser
    var roots = [home.appendingPathComponent("Library/Application Support/Edit Better/LUTs/")]
    if let package = scannedPackage { roots.append(package.appendingPathComponent("luts")) }
    let library = try? LUTStore.libraryFolder()
    if let library { roots.append(library) }
    roots += LUTCatalogue.folders.map { URL(fileURLWithPath: $0) }
    // A LUT folder on a network share would make macOS ask for network-volume access the
    // moment the menu opens (Chris 10/5, 1:34 of his recording). Network shares are skipped.
    let network=LUTVolumes.networkMounts()
    roots = roots.filter { !LUTVolumes.isOnNetwork($0.path,mounts:network) }
    scan = Task.detached(priority: .utility) { [weak self, roots, library] in
      try? await LUTCatalogue.scan(roots, library: library) { [weak self] entry in
        await self?.land(entry, token: token)
      }
      await self?.finishScan(token)
    }
    // NSMetadataQuery must live on a run loop. Only URL attributes are collected here;
    // file I/O, parsing and digesting run in the cancellable worker above/below.
    let query = NSMetadataQuery()
    query.predicate = NSPredicate(format: "kMDItemFSName ENDSWITH[c] %@", ".cube")
    var scopes: [Any] = [NSMetadataQueryLocalComputerScope]
    let mounted: [Any] = NSWorkspace.shared.mountedLocalVolumePaths() ?? []
    let volumes = mounted.compactMap { $0 as? String }
    scopes += volumes.filter { !LUTVolumes.isOnNetwork($0,mounts:network) } as [Any]
    query.searchScopes = scopes
    query.notificationBatchingInterval = 0.5
    for event in [
      NSNotification.Name.NSMetadataQueryDidFinishGathering,
      NSNotification.Name.NSMetadataQueryDidUpdate,
    ] {
      queryObservers.append(
        NotificationCenter.default.addObserver(forName: event, object: query, queue: .main) {
          [weak self] _ in
          Task { @MainActor in self?.spotlightResults(token: token) }
        })
    }
    spotlight = query
    query.start()
  }
  private var spotlightSeen: (token: UUID, paths: Set<String>)?
  private func spotlightResults(token: UUID) {
    guard token == scanID, let query = spotlight else { return }
    query.disableUpdates()
    defer { query.enableUpdates() }
    let known = Set(entries.map { $0.url.path })
    if spotlightSeen?.token != token { spotlightSeen=(token,[]) }
    let paths = (0..<query.resultCount).compactMap { index -> String? in
      guard let item = query.result(at: index) as? NSMetadataItem,
        let path = item.value(forAttribute: NSMetadataItemPathKey) as? String
      else { return nil }
      return path
    }
    let network=LUTVolumes.networkMounts()
    let backlog=LUTCatalogue.spotlightBacklog(results:paths.filter { !LUTVolumes.isOnNetwork($0,mounts:network) },landed:known,seen:spotlightSeen?.paths ?? [])
    spotlightSeen=(token,backlog.seen)
    let urls=backlog.queue.map { URL(fileURLWithPath:$0) }
    guard !urls.isEmpty else { return }
    // A separate worker is retained and cancelled on document change via scanID;
    // stale entries cannot land in the new inspector.
    spotlightWorkers.append(
      Task.detached(priority: .utility) { [weak self] in
        for url in urls {
          if Task.isCancelled { return }
          guard LUTCatalogue.allowsSpotlight(url) else { continue }
          var entry = LUTCatalogue.listingEntry(url)
          entry.group = "Found by Spotlight"
          await self?.land(entry, token: token)
        }
      })
  }
  private func finishScan(_ token: UUID) {
    guard token == scanID else { return }
    scanComplete=true; Self.catalogueCache=entries
    refreshCatalogueCards()
    if let addingMenu { rebuildMenu(addingMenu); addingMenu.update() }
    else if !isHidden && !popup.isHighlighted { rebuildMenu() }
  }
  private func land(_ entry: LUTCatalogueEntry, token: UUID) {
    guard token == scanID else { return }
    landedForChecks?(entry, token)
    if let index=entries.firstIndex(where: { $0.url == entry.url }) { entries[index]=entry } else { entries.append(entry) }
    Self.catalogueCache=entries
    // Don't replace an open menu under the pointer; the next opening sees new results.
    guard menuUpdate == nil else { return }
    menuUpdate = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(250))
      guard let self else { return }
      self.menuUpdate = nil
      if token == self.scanID {
        self.refreshCatalogueCards()
        if let menu=self.addingMenu { self.rebuildMenu(menu); menu.update() }
        else if !self.isHidden && !self.popup.isHighlighted { self.rebuildMenu() }
      }
    }
  }
  @objc private func chosen() {
    guard let value = popup.selectedItem?.representedObject else { return }
    chooseMenuValue(value,adding:false)
  }
  @objc private func addingChosen(_ sender:NSMenuItem) {
    if let value=sender.representedObject { chooseMenuValue(value,adding:true) }
  }
  /// A LUT picked inside a folder submenu of the inspector popup (the popup's own action only sees top-level rows).
  @objc private func folderChosen(_ sender:NSMenuItem) {
    if let value=sender.representedObject { chooseMenuValue(value,adding:false) }
  }
  /// Every row, folder submenus included (checks and the scanning append path).
  static func catalogueRows(_ menu:NSMenu) -> [NSMenuItem] {
    menu.items.flatMap { [$0]+($0.submenu.map(catalogueRows) ?? []) }
  }
  static func abbreviated(_ path:String) -> String {
    let home=FileManager.default.homeDirectoryForCurrentUser.path
    guard path == home || path.hasPrefix(home+"/") else { return path }
    return "~"+String(path.dropFirst(home.count))
  }
  /// Folder name only; two folders with the same name add their parent's name.
  static func sweptTitle(_ count:Int) -> String { "Found on this Mac ("+String(count)+(count == 1 ? " LUT)" : " LUTs)") }
  /// Hidden test runs only: the menu as text, submenu rows indented (first `limit` of each).
  func menuTextForTests(selection:Set<UUID>,limit:Int=8) -> [String] {
    let fresh=makeAddingMenu(selection:selection); addingMenu=nil
    return fresh.items.flatMap { row -> [String] in
      let line=(row.isSeparatorItem ? "----" : row.title)+(row.isEnabled ? "" : "  [gray]")
      guard let sub=row.submenu else { return [line] }
      return [line]+sub.items.prefix(limit).map { "      "+$0.title }+(sub.items.count > limit ? ["      … "+String(sub.items.count-limit)+" more"] : [])
    }
  }
  var scanFinishedForTests:Bool { scanComplete }
  static func folderTitles(_ groups:[String]) -> [String:String] {
    func name(_ group:String,_ depth:Int) -> String {
      guard group != "Library", group != "Found by Spotlight" else { return group }
      let parts=URL(fileURLWithPath:group).pathComponents.filter { $0 != "/" }
      return parts.suffix(depth).joined(separator:" › ")
    }
    var result=[String:String]()
    for group in groups {
      var depth=1
      while depth<6, groups.contains(where: { $0 != group && name($0,depth) == name(group,depth) }) { depth+=1 }
      result[group]=name(group,depth).isEmpty ? group : name(group,depth)
    }
    return result
  }
  func chooseMenuValue(_ value: Any, adding: Bool) {
    let ids=adding ? addingSelection : eligible
    let effect=adding ? nil : selectedEffect
    if let entry = value as? LUTCatalogueEntry {
      workspace?.chooseCustomLUT(entry.url, selection: ids, entry: entry, effect: effect)
      return
    }
    guard let action = value as? String else { return }
    switch action {
    case "exact":
      if let w=workspace { w.chooseExactConversion(effect:effect,items:w.eligibleLUTItems(ids)) }
    case "none": removed()
    case "choose":
      let panel = NSOpenPanel()
      panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
      panel.directoryURL=Self.chooseFileStartFolder(recents:recents,folders:LUTCatalogue.folders)
      if panel.runModal() == .OK, let url = panel.url {
        workspace?.chooseCustomLUT(url, selection: ids, effect: effect)
      }
    case "folder": addFolder()
    case "reveal":
      if let ref = current {
        let hinted = ref.sourceHint.map { URL(fileURLWithPath: $0) }
        let url =
          hinted.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
          ?? workspace?.package?.appendingPathComponent(ref.path)
        if let url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
      }
    default: break
    }
  }
  static func chooseFileStartFolder(recents:[LUTReference],folders:[String],home:URL=FileManager.default.homeDirectoryForCurrentUser) -> URL {
    let fm=FileManager.default
    if let source=recents.first?.sourceHint {
      let folder=URL(fileURLWithPath:source).deletingLastPathComponent()
      var directory: ObjCBool=false
      if fm.fileExists(atPath:folder.path,isDirectory:&directory),directory.boolValue { return folder }
    }
    for path in folders {
      var directory: ObjCBool=false
      if fm.fileExists(atPath:path,isDirectory:&directory),directory.boolValue { return URL(fileURLWithPath:path) }
    }
    return home.appendingPathComponent("Movies",isDirectory:true)
  }
  var stateForProof:String { stateLabel.stringValue }
  func scanCompletionPreservesTrackedPopupForProof() -> Bool {
    let menu=popup.menu, titles=menu?.items.map(\.title)
    popup.highlight(true)
    let tracked=popup.isHighlighted
    finishScan(scanID)
    let preserved=popup.menu === menu && popup.menu?.items.map(\.title) == titles
    popup.highlight(false)
    if let menu=popup.menu { menuNeedsUpdate(menu) }
    return tracked && preserved
  }
  var popupNameForProof: String { popup.titleOfSelectedItem ?? "" }
  func setCatalogueForProof(_ values:[LUTCatalogueEntry]) {
    prepareCatalogue();scan?.cancel();scanID=UUID()
    entries=values;scanComplete=true;Self.catalogueCache=values
    refreshCatalogueCards()
  }
  func chooseExact() {
    guard let w=workspace else { return }
    w.chooseExactConversion(effect:selectedEffect,items:w.eligibleLUTItems(eligible))
  }
  func setCompare(_ on:Bool) { workspace?.setCompare(on) }
  @objc private func compareChanged() { setCompare(compare.state == .on) }
  func cancelInteraction() { mixControl.cancelFieldScrub();mix.cancelTracking() }
  func setMix(_ value: Double) {
    guard let w = workspace, let effect = selectedEffect else { return }
    w.setColor(effect: effect, items: w.eligibleLUTItems(eligible), values: ["mix": .number(value)])
  }
  @objc private func mixNumberChanged() {
    let common = Set(workspace?.eligibleLUTItems(eligible).compactMap { item -> Double? in
      guard let selectedEffect, let target=ColorInspectorActions.targets(effect:selectedEffect,items:[item]).first,
        let row=item.effects.first(where: { $0.id == target.1 }), case .customLUT(let ref)=row.payload else { return nil }
      return ref.mix
    } ?? [])
    if let value=ColorControlValue.editedNumber(mixNumber.stringValue,displayed:mixShownText,
      current:common.count == 1 ? common.first : nil,didChange:mixNumber.consumeEdit()) { setMix(value) }
  }
  @objc private func mixedAmount() { setMix(mix.doubleValue) }
  func setEnabled(_ value: Bool) {
    guard let w=workspace, let effect=selectedEffect else { return }
    w.setColor(effect:effect,items:w.eligibleLUTItems(eligible),values:["enabled":.bool(value)])
  }
  @objc private func enabledChanged() { setEnabled(enabled.state != .off) }
  @objc private func removed() {
    guard let w = workspace, let effect = selectedEffect else { return }
    w.apply(.named("Remove Custom LUT", .batch(ColorInspectorActions.targets(effect: effect, items: w.eligibleLUTItems(eligible)).map { ColorEdits.remove(items: [$0.0], effectID: $0.1) })))
  }
  @objc private func domainChanged() {
    guard let current, let w = workspace else { return }
    var ref = current
    ref.confirmedInputProfile = nil
    if !input.isHidden { ref.inputDomain = domains[input.indexOfSelectedItem] }
    if !output.isHidden { ref.outputDomain = domains[output.indexOfSelectedItem] }
    w.confirmAndApplyLUT(ref, selection: eligible, effect: selectedEffect)
  }
  func addFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    var folders = LUTCatalogue.folders
    if !folders.contains(url.path) {
      folders.append(url.path)
      LUTCatalogue.folders = folders
    }
    startScan()
    rebuildMenu()
  }
}

extension Workspace {
  func eligibleLUTItems(_ ids: Set<UUID>) -> [TimelineItem] {
    guard let seq = try? Editor.current(project) else { return [] }
    return ids.compactMap { TimelineAccess.item($0, in: seq) }.filter { $0.hasVideo(in: project) }
  }
  func chooseCustomLUT(_ url: URL, selection: Set<UUID>, entry: LUTCatalogueEntry? = nil, effect: Effect? = nil) {
    guard mutationsAllowed, !snapshotMode else { return }
    if package == nil && !saveAs() { return }
    let items = eligibleLUTItems(selection)
    let document = lutDocumentGeneration
    let revision = lutRevision
    guard !items.isEmpty else {
      notice(EditError.invalid("Select a video clip for Custom LUT"))
      return
    }
    let ids = Set(items.map(\.id))
    let token = lutRequests.begin(ids)
    lutSelectionTask?.cancel()
    lutSelectionTask = Task {
      do {
        let cube = try await Task.detached(priority: .utility) { try LUTStore.snapshot(url) }.value
        try Task.checkCancellation()
        guard document == lutDocumentGeneration, revision == lutRevision,
          lutRequests.accepts(token, ids: ids)
        else { return }
        var i = cube.inputDomain ?? entry?.inputDomain
        var o = cube.outputDomain ?? entry?.outputDomain
        if i == .unsupported || o == .unsupported {
          throw EditError.invalid(
            "This LUT declares an unsupported domain. Rec.709 output is required.")
        }
        if i == nil || o == nil {
          let alert = NSAlert()
          alert.messageText = "Choose the LUT's undeclared domains"
          alert.informativeText =
            "The header does not declare \(i == nil ? "input" : "")\(i == nil && o == nil ? " and " : "")\(o == nil ? "output" : ""). Choose explicitly; declared domains cannot be changed."
          let controls = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 70))
          let input = NSPopUpButton(frame: NSRect(x: 0, y: 38, width: 360, height: 28))
          let output = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 28))
          let choices: [LUTDomain] = [.rec709, .vLog, .appleLog]
          input.addItems(withTitles: choices.map(\.title))
          output.addItems(withTitles: ["Rec.709"])
          input.isEnabled = i == nil
          output.isEnabled = o == nil
          if let i { input.selectItem(at: choices.firstIndex(of: i) ?? 0) }
          controls.addSubview(input)
          controls.addSubview(output)
          alert.accessoryView = controls
          alert.addButton(withTitle: "Use these domains")
          alert.addButton(withTitle: "Cancel")
          guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
          i = i ?? choices[input.indexOfSelectedItem]
          o = o ?? .rec709
        }
        let ref = try LUTCatalogue.reference(cube, entry: entry, url: url, input: i, output: o)
        let choice = await confirmDomains(ref, items: items)
        if case .cancel = choice { return }
        guard document == lutDocumentGeneration, revision == lutRevision,
          lutRequests.accepts(token, ids: ids), mutationsAllowed, let package
        else { return }
        // Resolve destination only now: Save As keeps document generation and this request.
        try LUTStore.install(cube, package: package, reference: ref)
        let library = try LUTStore.libraryFolder()
        try LUTStore.install(cube, into: library, reference: ref)
        try LUTRecents.record(ref, folder: library)
        // All selected video items enter history in ONE commit. Different profiles carry
        // individual explicit mismatch confirmations, preserving declared domains.
        try applyLUTReference(ref, items: items, replacing: effect, choice: choice)
      } catch { if document == lutDocumentGeneration { notice(error) } }
    }
  }
  private func confirmDomains(_ ref: LUTReference, items: [TimelineItem]) async -> LUTMismatchChoice {
    let mismatches = items.filter {
      $0.effectiveInputProfile(in: project) != ref.inputDomain.profile
        && !ref.accepts($0.effectiveInputProfile(in: project))
    }
    guard !mismatches.isEmpty else { return .apply }
    // Treat as retags the clips' MEDIA (one tag per media file), so: a selection holding a compound or title (no
    // media of its own to retag) is never offered it, and the question names every other use it would retag.
    let retaggable = LUTMismatchPrompt.retaggable(items)
    let text = LUTMismatchPrompt.text(lut: ref.inputDomain.profile, clips: mismatches.map { ($0.name, $0.effectiveInputProfile(in: project)) },
      retaggable: retaggable, otherUses: retaggable ? LUTMismatchPrompt.otherUses(of: mismatches, in: project) : 0)
    // Only a button the question actually offered can act; anything else is Cancel.
    func choice(_ button: String) -> LUTMismatchChoice {
      text.buttons.contains(button) ? LUTMismatchPrompt.choice(button, lut: ref.inputDomain.profile, clips: Set(mismatches.map(\.id))) : .cancel
    }
    if let answer = LUTMismatchPrompt.answerForChecks { return choice(answer(text)) }
    let alert = NSAlert()
    alert.messageText = text.message
    alert.informativeText = text.info
    for title in text.buttons { alert.addButton(withTitle: title) }
    let response = await alert.beginSheetModal(for: window)
    let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    return choice(text.buttons.indices.contains(index) ? text.buttons[index] : "Cancel")
  }
  func confirmAndApplyLUT(_ reference: LUTReference, selection: Set<UUID>, effect: Effect? = nil) {
    let document = lutDocumentGeneration
    let revision = lutRevision
    let items = eligibleLUTItems(selection)
    let ids = Set(eligibleLUTItems(selection).map(\.id))
    let token = lutRequests.begin(ids)
    Task {
      let choice = await confirmDomains(reference, items: items)
      if case .cancel = choice { return }
      guard document == lutDocumentGeneration,
        revision == lutRevision, lutRequests.accepts(token, ids: ids)
      else { return }
      do { try applyLUTReference(reference, items: items, replacing: effect, choice: choice) }
      catch { notice(error) }
    }
  }
  /// Full-reference replacement preserves row id/name/enable; adding appends a fresh row.
  func applyLUTReference(_ reference: LUTReference, items: [TimelineItem], replacing effect: Effect?, choice: LUTMismatchChoice = .apply) throws {
    // "Treat as V-Log": the clips' camera log changes in the SAME undo step as the LUT, so
    // the LUT then matches its footage and needs no mismatch confirmation.
    var camera: [EditOperation] = [], disabled = 0, after = project
    if case .treatAs(let profile, let clips) = choice {
      let plan = ColorInspectorActions.inputProfile(project: project, selection: clips, profile: profile)
      disabled = plan.disabled
      let replaced = Set(effect.map { ColorInspectorActions.targets(effect: $0, items: items).map(\.1) } ?? [])
      var inner = plan.0
      while case .named(_, let op) = inner { inner = op }
      var children = [inner]
      if case .batch(let ops) = inner { children = ops }
      camera = children.filter {
        // The LUT row being replaced is rewritten below; don't also switch it off.
        if case .setEffectParam(_, let id, "enabled", _) = $0, replaced.contains(id) { disabled -= 1; return false }
        return true
      }
      var scratch = try Editor(project); try scratch.apply(.batch(camera)); after = scratch.project
    }
    func confirmed(_ item: TimelineItem) -> LUTReference {
      var own = reference
      let profile = item.effectiveInputProfile(in: after)
      if own.inputDomain.profile != profile { own.confirmedInputProfile = profile }
      return own
    }
    let operation: EditOperation
    var selectedID: UUID?
    if let effect {
      let targets = ColorInspectorActions.targets(effect: effect, items: items)
      operation = .batch(try targets.map { itemID, effectID in
        try { () -> EditOperation in
          let item=items.first { $0.id == itemID }!
          if effect.payload.kind == "conversion" {
            return try ColorEdits.replaceConversion(items:[itemID],effectID:effectID,payload:.customLUT(confirmed(item)),project:project)
          }
          return try ColorEdits.replaceLUT(items:[itemID],effectID:effectID,reference:confirmed(item),project:project)
        }()
      })
      selectedID = effect.id
    } else {
      let (built, id) = try ColorEdits.add(payload: .customLUT(reference), items: Set(items.map(\.id)), project: project)
      guard case .batch(let adds) = built else { throw EditError.invalid("Unexpected ColorEdits add plan") }
      operation = .batch(adds.map { op in
        guard case .addEffect(let ids, var row, let placement) = op, let item = items.first(where: { ids.contains($0.id) }) else { return op }
        row.payload = .customLUT(confirmed(item))
        return .addEffect(ids, row, at: placement)
      })
      selectedID = id
    }
    try applyReporting(.named(effect == nil ? "Add Custom LUT" : "Replace Custom LUT", camera.isEmpty ? operation : .batch(camera + [operation])))
    if disabled > 0 { notice(EditError.invalid("Camera log changed: incompatible LUTs kept and disabled (\(disabled)).")) }
    if let selectedID { root.inspector.selectEffect(selectedID) }
  }
  func addCustomLUT() {
    let section=root.inspector.editors.lut
    section.workspace=self
    section.presentAddingMenu(at:root.inspector.effectStack.lutMenuAnchor)
  }
  func discardCompoundLUT() {
    guard selection.count == 1, let id = selection.first else { return }
    let alert = NSAlert()
    alert.messageText = "Break Apart and Discard Treatment?"
    alert.informativeText = "Everything on this compound itself is discarded: its effects and LUTs, its Transform, crop and opacity, its keyframes, focus point and frame, and any fades and transitions on it. The clips inside keep their own effects and moves."
    alert.addButton(withTitle: "Break Apart and Discard")
    alert.addButton(withTitle: "Cancel")
    if alert.runModal() == .alertFirstButtonReturn { apply(.breakApartDiscardLUT(id)) }
  }
}

/// The answer to the LUT-input mismatch question.
enum LUTMismatchChoice: Equatable {
  case apply, cancel
  /// Mark these clips' camera log as `profile` (same undo step as the LUT).
  case treatAs(InputProfile, Set<UUID>)
}

/// Plain-words mismatch question (Chris 10/5: his V-Log clip came back from an export tagged Rec.709).
@MainActor enum LUTMismatchPrompt {
  /// Checks answer the question by button title instead of a sheet.
  static var answerForChecks: ((_ text: (message: String, info: String, buttons: [String])) -> String)?
  /// Short camera name for buttons and sentences ("V-Log", not "V-Log / V-Gamut").
  static func name(_ profile: InputProfile) -> String { profile == .vLog ? "V-Log" : profile.title }
  static func treatTitle(_ profile: InputProfile) -> String { "Treat as \(name(profile))" }
  /// Only media clips can be retagged: a compound or title enters the LUT as its one composed Rec.709 picture.
  static func retaggable(_ items: [TimelineItem]) -> Bool {
    items.allSatisfy { if case .asset = $0.content { return true }; return false }
  }
  /// Uses of the clips' media OUTSIDE the clips themselves (other timeline clips, compound and storyline children,
  /// connected clips), walked like ColorInspectorActions.inputProfile so the count is exactly what Treat as retags.
  static func otherUses(of clips: [TimelineItem], in project: Project) -> Int {
    let media = Set(clips.compactMap { item -> UUID? in if case .asset(let clip) = item.content { return clip.assetID }; return nil })
    let picked = Set(clips.map(\.id))
    var count = 0
    func visit(_ item: TimelineItem) {
      if case .asset(let clip) = item.content, media.contains(clip.assetID), !picked.contains(item.id) { count += 1 }
      switch item.content { case .compound(let s), .storyline(let s): s.items.forEach(visit); default: break }
      item.connected.forEach { visit($0.item) }
    }
    project.root.items.forEach(visit)
    return count
  }
  /// Chris 10/8: "The less verbose warning is the better one." Line 1 says what the clip is tagged; line 2 appears
  /// only when there is something the buttons don't already say (other uses Treat as retags, or a container).
  static func text(lut: InputProfile, clips: [(String, InputProfile)], retaggable: Bool = true, otherUses: Int = 0) -> (message: String, info: String, buttons: [String]) {
    let one = clips.count == 1
    var tags: [String] = []
    for (_, profile) in clips where !tags.contains(name(profile)) { tags.append(name(profile)) }
    let tagged = one ? "\(clips[0].0) is tagged \(name(clips[0].1))."
      : "\(clips.count) clips are tagged \(tags.count <= 1 ? tags.joined() : tags.dropLast().joined(separator: ", ") + " or " + tags.last!)."
    let message = "This LUT expects \(name(lut)) footage"
    if lut.isLog && retaggable {
      let shared = otherUses == 0 ? ""
        : "\n\(treatTitle(lut)) also retags \(one ? "its" : "their") \(otherUses) other use\(otherUses == 1 ? "" : "s") in this project."
      return (message, tagged + shared, [treatTitle(lut), "Apply Anyway", "Cancel"])
    }
    let container = lut.isLog ? "\nA compound or title can't be marked \(name(lut))." : ""
    return (message, tagged + container, ["Apply Anyway", "Cancel"])
  }
  static func choice(_ button: String, lut: InputProfile, clips: Set<UUID>) -> LUTMismatchChoice {
    if lut.isLog && button == treatTitle(lut) { return .treatAs(lut, clips) }
    return button == "Apply Anyway" ? .apply : .cancel
  }
}

/// Mount table only (getfsstat with MNT_NOWAIT): reading it never touches a network share.
enum LUTVolumes {
  nonisolated(unsafe) static var networkMountsForChecks: [String]?
  static func networkMounts() -> [String] {
    if let mounts = networkMountsForChecks { return mounts }
    let count = Int(getfsstat(nil, 0, MNT_NOWAIT))
    guard count > 0 else { return [] }
    let table = UnsafeMutablePointer<statfs>.allocate(capacity: count)
    defer { table.deallocate() }
    let read = Int(getfsstat(table, Int32(MemoryLayout<statfs>.stride * count), MNT_NOWAIT))
    var result: [String] = []
    for index in 0..<max(0, min(read, count)) {
      var entry = table[index]
      guard entry.f_flags & UInt32(MNT_LOCAL) == 0 else { continue }
      let path: String = withUnsafeBytes(of: &entry.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
      let kind: String = withUnsafeBytes(of: &entry.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
      // autofs/devfs are bookkeeping mounts, not shares.
      if path == "/" || ["autofs", "devfs", "nullfs"].contains(kind) { continue }
      result.append(path)
    }
    return result
  }
  static func isOnNetwork(_ path: String, mounts: [String]) -> Bool {
    mounts.contains { mount in
      let root = mount.hasSuffix("/") ? String(mount.dropLast()) : mount
      return !root.isEmpty && (path == root || path.hasPrefix(root + "/"))
    }
  }
}
