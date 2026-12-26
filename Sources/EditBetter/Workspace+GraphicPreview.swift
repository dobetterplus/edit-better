import AppKit
import CoreImage
import CoreVideo
import EditBetterCore
@preconcurrency import WebKit
import UniformTypeIdentifiers

/// Each load gets a fresh, private origin. Only files copied into that validated stage can be read.
@MainActor final class GraphicStageScheme: NSObject, WKURLSchemeHandler {
  var root: URL?, origin: String = ""
  func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
    do {
      guard let url=task.request.url, url.scheme == "ebstage", url.host == origin,
        task.request.httpMethod == "GET", url.query == nil, url.fragment == nil,
        let root, let path=url.path.removingPercentEncoding,
        !path.contains("\\"), !path.contains("\0"),
        !path.split(separator:"/",omittingEmptySubsequences:false).contains(where:{ $0 == ".." || $0 == "." }) else {
        throw URLError(.noPermissionsToReadFile)
      }
      let file=root.appendingPathComponent(String(path.dropFirst())).standardizedFileURL
      let canonical=root.resolvingSymlinksInPath().standardizedFileURL
      guard file.path.hasPrefix(canonical.path + "/"), file.resolvingSymlinksInPath() == file,
        try file.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true,
        try file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else { throw URLError(.noPermissionsToReadFile) }
      let ext=file.pathExtension.lowercased()
      let allowed:Set<String>=["js","mjs","css","json","ttf","otf","woff","woff2","png","jpg","jpeg","webp","gif","svg","avif"]
      guard file.lastPathComponent == "index.html" && file.deletingLastPathComponent() == canonical || allowed.contains(ext) else {
        throw URLError(.noPermissionsToReadFile)
      }
      let data=try Data(contentsOf:file)
      let mime=ext == "js" || ext == "mjs" ? "text/javascript" : UTType(filenameExtension:ext)?.preferredMIMEType ?? "application/octet-stream"
      task.didReceive(URLResponse(url:url,mimeType:mime,expectedContentLength:data.count,textEncodingName:["html","js","mjs","css","json","svg"].contains(ext) ? "utf-8" : nil))
      task.didReceive(data); task.didFinish()
    } catch { task.didFailWithError(error) }
  }
  func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// Two fixed WebKit capture sizes per workspace; serial, latest-generation captures.
@MainActor final class GraphicPreviewCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
  struct Request {
    let plan: MotionGraphics.RenderPlan, job: JobID, binding: JobBinding, source: URL, began: Double, anchor: Time
    var provisional=false
  }
  private weak var workspace: Workspace?
  private let owner=UUID(), scheme=GraphicStageScheme()
  private var requests:[UUID:Request]=[:], frames:[UUID:GraphicPreviewStore.Frame]=[:]
  private var drafts:[UUID:[Int64:GraphicPreviewStore.Frame]]=[:]
  static let draftByteLimit=400_000_000
  static let draftLongEdge:CGFloat=960
  static let titleFlashLogging=ProcessInfo.processInfo.environment["EB_TITLEFLASH_LOG"] == "1"
  // A private session reuses the same loading/capture/cancellation path, with its own state.
  private var draftSession:GraphicPreviewCoordinator?, draftFactor:CGFloat?
  private var capturePlanSize:CGSize?
  var draftByteCount:Int { drafts.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height } } }
  private(set) var draftCaptureMS:[Double]=[]
  private var failures:[JobID:String]=[:]
  private var monitor:Task<Void,Never>?, worker:Task<Void,Never>?, loadTimeout:Task<Void,Never>?
  private var colorDelay:Task<Void,Never>?, colorMouseUp:Any?
  private var colorCommit:(asset:UUID,run:()->Void)?
  private var epoch:UInt64=0, document:UInt64
  private var time:Time?, output:CGSize = .zero, context:UInt64?
  private var segments:[RenderSegment]=[], visible:[RenderSegment]=[]
  private var web:WKWebView?, window:NSPanel?, stage:URL?, loadedKey:String?
  private var navigation:WKNavigation?, loaded:CheckedContinuation<Void,Error>?
  private var snapshotReady:CheckedContinuation<NSImage,Error>?, snapshotTimeout:Task<Void,Never>?
  private var snapshotGeneration:UInt64=0
  private(set) var presented:[JobID:Double]=[:]
  var isActive:Bool { !requests.isEmpty }
  init(_ workspace:Workspace) {
    self.workspace=workspace; document=workspace.documentGeneration
    super.init()
    Self.removeAbandonedPages()
  }
  private override init() {
    document=0
    super.init()
  }
  /// A private capture lifetime; it never participates in editor requests, jobs or preview-store state.
  static func thumbnail(plan:MotionGraphics.RenderPlan,source:URL,size:CGSize) async throws -> CGImage {
    try Task.checkCancellation()
    guard size.width.isFinite,size.height.isFinite,size.width>0,size.height>0 else {
      throw EditError.invalid("Graphic thumbnail size is invalid")
    }
    let session=GraphicPreviewCoordinator()
    defer { session.releaseWeb() }
    return try await withTaskCancellationHandler {
      let image=try await session.capture(plan:plan,source:source,mediaTime:nil,size:size)
      try Task.checkCancellation()
      let factor=min(1,min(size.width/CGFloat(image.width),size.height/CGFloat(image.height)))
      let width=max(1,Int((CGFloat(image.width)*factor).rounded())),height=max(1,Int((CGFloat(image.height)*factor).rounded()))
      guard let space=image.colorSpace,let bitmap=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,
        bytesPerRow:width*4,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
        throw EditError.invalid("Graphic thumbnail buffer unavailable")
      }
      bitmap.interpolationQuality = .high
      bitmap.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
      guard let picture=bitmap.makeImage() else { throw EditError.invalid("Graphic thumbnail unavailable") }
      return picture
    } onCancel: {
      Task { @MainActor in session.releaseWeb() }
    }
  }
  /// Explicit media times share the exact live capture path, with one private page for the sheet.
  static func captureFrames(plan:MotionGraphics.RenderPlan,source:URL,mediaTimes:[Time],mediaRange:ClosedRange<Double>,size:CGSize) async throws -> [(mediaTime:Time,image:CGImage)] {
    let session=GraphicPreviewCoordinator()
    defer { session.releaseWeb() }
    return try await withTaskCancellationHandler {
      var times=mediaTimes
      if times.isEmpty {
        // Titles without movie Build In/Out marks use their loaded animation's quiet hold.
        // Pure rotation can continue during a hold; entrance/reveal/exit motion cannot.
        _=try await session.capture(plan:plan,source:source,mediaTime:nil,size:size)
        guard let web=session.web,let bounds=try await web.callAsyncJavaScript("""
          const tl=window.__timelines.main, origin=tl.globalTime(0);
          const keys=['x','y','xPercent','yPercent','scale','scaleX','scaleY','opacity','autoAlpha','clipPath','drawSVG','fillOpacity','width','height','keyframes'];
          const spans=tl.getChildren(true,true,false).filter(t=>t.targets().some(x=>x instanceof Element) && keys.some(k=>k in t.vars))
            .map(t=>[Math.max(lo,t.globalTime(0)-origin),Math.min(hi,t.globalTime(t.totalDuration())-origin)])
            .filter(s=>s[1]>s[0]).sort((a,b)=>a[0]-b[0]);
          let cursor=lo,best=[lo,lo];
          for(const s of spans){if(s[0]-cursor>best[1]-best[0])best=[cursor,s[0]];cursor=Math.max(cursor,s[1]);}
          if(hi-cursor>best[1]-best[0])best=[cursor,hi];
          return best;
          """,arguments:["lo":mediaRange.lowerBound,"hi":mediaRange.upperBound],in:nil,contentWorld:.page) as? [Double],bounds.count == 2 else {
          throw EditError.invalid("The graphic has no readable settled interval")
        }
        let first=Int64((bounds[0]*Double(plan.fps)-1e-7).rounded(.up))
        let last=Int64((bounds[1]*Double(plan.fps)-1e-7).rounded(.down))
        guard last>=first else { throw EditError.invalid("The graphic has no fully settled frame in this trim") }
        times=try [first,(first+last)/2,last].map { try Time($0,Int32(plan.fps)) }
      }
      var images:[(mediaTime:Time,image:CGImage)]=[]
      for time in times {
        try Task.checkCancellation()
        let image=try await session.capture(plan:plan,source:source,mediaTime:time,size:size)
        if mediaTimes.isEmpty {
          guard let data=image.dataProvider?.data,let bytes=CFDataGetBytePtr(data) else { throw EditError.invalid("Graphic visibility pixels unavailable") }
          var visible=false
          for row in 0..<image.height {
            for column in 0..<image.width where bytes[row*image.bytesPerRow+column*4+3]>0 { visible=true;break }
            if visible { break }
          }
          guard visible else { throw EditError.invalid("The graphic has no fully visible settled interval; inspect explicit times with look") }
        }
        images.append((time,image))
      }
      return images
    } onCancel: { Task { @MainActor in session.releaseWeb() } }
  }
  private func trace(_ message:String) {
    if ProcessInfo.processInfo.environment["EB_GFX1_CASE"] != nil { print("GFX1 COORD "+message);fflush(nil) }
  }
  static func placementDuration(plan:MotionGraphics.RenderPlan) async throws -> Double {
    // A preflight owns its page: workspace synchronization may clear an idle live-preview page.
    let session=GraphicPreviewCoordinator()
    defer { session.releaseWeb() }
    _ = try await session.prepareCapture(plan:plan,source:plan.source,mediaTime:nil,size:CGSize(width:320,height:180))
    guard let web=session.web, let seconds = try await web.evaluateJavaScript("Number(document.querySelector('[data-composition-id=main]').dataset.duration || window.__timelines.main.duration())") as? Double,
      seconds.isFinite, seconds > 0 else { throw EditError.invalid("The title has no authored duration") }
    return seconds
  }
  func offer(plan:MotionGraphics.RenderPlan,job:JobID,binding:JobBinding) {
    guard let w=workspace, let folder=MotionGraphicActions.jobFolder(job) else { return }
    document=w.documentGeneration
    if colorCommit?.asset == binding.assetID { discardColorCommit() }
    requests[binding.assetID]=Request(plan:plan,job:job,binding:binding,source:folder.appendingPathComponent("src"),began:ProcessInfo.processInfo.systemUptime,anchor:w.graphicPreviewTime)
    drafts=drafts.filter { $0.value.values.first?.asset.id != binding.assetID };draftCaptureMS.removeAll()
    frames=frames.filter { $0.value.asset.id != binding.assetID }; presented=presented.filter { id,_ in requests.values.contains { $0.job == id } }; failures=failures.filter { $0.key == job || w.s3Jobs.status($0.key)?.state == .waiting }
    trace("offer \(job) doc=\(document) epoch=\(epoch)")
    changed(); synchronize()
    Task { @MainActor [weak self] in self?.workspace?.root.refresh() }
    if monitor == nil {
      monitor=Task { @MainActor [weak self] in
        while !Task.isCancelled {
          guard self?.tick() == true else { return }
          do { try await Task.sleep(for:.milliseconds(20)) } catch { return }
        }
      }
    }
  }
  /// Dragging uses the same preview request; only its settled value enters set/job/history.
  func changeColor(item:UUID,id:String,hex:String,mouseUp:Bool) throws {
    guard let w=workspace else { return }
    synchronize()
    let (_,asset)=try MotionGraphicActions.generatedClip(item,project:w.project)
    if MotionGraphicActions.editingValues(for:asset,host:w)[id] == .string(hex) {
      if mouseUp { flushColorCommit() };return
    }
    if let pending=colorCommit,pending.asset != asset.id { flushColorCommit() }
    let plan:MotionGraphics.RenderPlan,source:URL
    if let request=requests[asset.id],request.provisional {
      var next=request.plan
      for (key,value) in try MotionGraphics.typedValues([id:hex],variables:next.variables) { next.values[key]=value }
      plan=next;source=request.source
    } else {
      (_,plan)=try MotionGraphicActions.changePlan(item:item,explicit:[id:hex],host:w)
      source=plan.source
      if let job=MotionGraphicActions.latestJob[asset.id] { w.s3Jobs.cancel(job) }
    }
    let binding=JobBinding(documentGeneration:w.documentGeneration,source:.hand,assetID:asset.id,identity:asset.identity,expected:.generated(asset.generated!))
    let token=UUID()
    document=w.documentGeneration
    requests[asset.id]=Request(plan:plan,job:token,binding:binding,source:source,began:ProcessInfo.processInfo.systemUptime,anchor:w.graphicPreviewTime,provisional:true)
    drafts=drafts.filter { $0.value.values.first?.asset.id != asset.id };draftCaptureMS.removeAll()
    frames=frames.filter { $0.value.asset.id != asset.id };presented.removeAll()
    changed();synchronize()
    discardColorCommit()
    colorCommit=(asset.id,{ [weak self] in
      guard let self,let w=self.workspace,self.document == w.documentGeneration,
        self.requests[asset.id]?.job == token else { return }
      do { _=try MotionGraphicActions.set(item:item,explicit:[id:hex],host:w,source:.external) }
      catch { self.clear();w.s3Status(MotionGraphicSection.plain(error)) }
    })
    if mouseUp { flushColorCommit() }
    else {
      colorDelay=Task { @MainActor [weak self] in
        do { try await Task.sleep(for:.milliseconds(100)) } catch { return }
        self?.flushColorCommit()
      }
      colorMouseUp=NSEvent.addLocalMonitorForEvents(matching:.leftMouseUp) { [weak self] event in
        MainActor.assumeIsolated { self?.flushColorCommit() };return event
      }
    }
    if monitor == nil {
      monitor=Task { @MainActor [weak self] in
        while !Task.isCancelled {
          guard self?.tick() == true else { return }
          do { try await Task.sleep(for:.milliseconds(20)) } catch { return }
        }
      }
    }
  }
  private func discardColorCommit() {
    colorDelay?.cancel();colorDelay=nil;colorCommit=nil
    if let colorMouseUp { NSEvent.removeMonitor(colorMouseUp) };colorMouseUp=nil
  }
  fileprivate func flushColorCommit() {
    let action=colorCommit?.run
    discardColorCommit()
    action?()
  }
  func provisionalPlan(asset:UUID) -> MotionGraphics.RenderPlan? {
    guard let w=workspace,document == w.documentGeneration,let r=requests[asset],r.provisional,
      let a=w.project.assets.first(where:{$0.id == asset}),let generated=a.generated,a.identity == r.binding.identity,
      r.binding.expected == .generated(generated),MotionGraphics.generatedReferenceCount(asset,in:w.project)>0 else { return nil }
    return r.plan
  }
  func finish(_ job:JobID) {
    // A hand job may wait for Claude's open turn. Keep its preview until the existing waiting commit settles.
    guard workspace?.s3Jobs.status(job)?.state != .waiting else { return }
    if workspace?.s3Jobs.status(job)?.state == .cancelled {
      drafts=drafts.filter { $0.value.values.first?.job != job }
      GraphicPreviewStore.shared.replaceDrafts(owner:owner,drafts:drafts)
    }
    // Stopping a movie leaves the accepted value and its paused live picture intact.
    if let w=workspace, requests.values.contains(where: { r in
      r.job == job && w.project.assets.first(where: { $0.id == r.binding.assetID })?.generated?.pendingPlan?.key == r.plan.key
    }) { return }
    let ids=requests.filter { $0.value.job == job }.map(\.key)
    guard !ids.isEmpty else { return }
    for id in ids { requests.removeValue(forKey:id); drafts=drafts.filter { $0.value.values.first?.asset.id != id }; frames=frames.filter { $0.value.asset.id != id } }
    failures.removeValue(forKey:job);presented.removeValue(forKey:job); changed()
    if requests.isEmpty { segments=[];visible=[];context=nil;worker?.cancel(); releaseWeb(); monitor?.cancel(); monitor=nil }
  }
  func message(_ asset:UUID) -> String? {
    guard let request=requests[asset] else { return nil }
    if let failure=failures[request.job] { return "Preview unavailable: " + failure + " Movie is still preparing." }
    if drafts.values.contains(where:{ $0.values.first?.asset.id == asset }) { return "Showing a quick preview of your change; the full-quality version is finishing." }
    return !frames.values.contains(where:{ $0.asset.id == asset }) ? "Preparing graphic preview…" : "Preview — preparing the finished movie…"
  }
  private func tick() -> Bool {
    synchronize()
    if requests.isEmpty { monitor=nil; return false }
    return true
  }
  func synchronize() {
    guard let w=workspace else { clear(); return }
    if document != w.documentGeneration { trace("revoke document \(w.documentGeneration)");clear(cancel:true); document=w.documentGeneration; return }
    let projectChanged=context != w.viewerContextGeneration
    let expired=requests.filter { id,request in
      if !request.provisional {
        guard let s=w.s3Jobs.status(request.job) else { return true }
        let accepted=w.project.assets.first(where:{$0.id == id})?.generated?.pendingPlan?.key == request.plan.key
        guard accepted || ([.queued,.running,.completed,.waiting].contains(s.state) && MotionGraphicActions.latestJob[id] == request.job) else { return true }
      }
      guard projectChanged else { return false }
      guard let a=w.project.assets.first(where:{ $0.id == id }), a.identity == request.binding.identity, let generated=a.generated,
        request.binding.expected == .generated(generated),
        MotionGraphics.generatedReferenceCount(id,in:w.project) > 0 else { return true }
      return false
    }
    if !expired.isEmpty {
      trace("expired \(expired.values.map { $0.job.uuidString })")
      for (id,r) in expired { w.s3Jobs.cancel(r.job); requests.removeValue(forKey:id); drafts=drafts.filter { $0.value.values.first?.asset.id != id }; frames=frames.filter { $0.value.asset.id != id }; failures.removeValue(forKey:r.job);presented.removeValue(forKey:r.job) }
      changed()
    }
    guard !requests.isEmpty else { segments=[];visible=[];context=nil;worker?.cancel();releaseWeb(); return }
    if projectChanged {
      segments=(try? RenderPlan.make(w.project,sequencePath:w.project.timelineHistory).segments) ?? []
      context=w.viewerContextGeneration
      let ids=Set(segments.map(\.itemID))
      drafts=drafts.filter { ids.contains($0.key) }
      GraphicPreviewStore.shared.replaceDrafts(owner:owner,drafts:drafts)
    }
    let nextTime=w.graphicPreviewTime, size=w.viewerSize()
    if w.viewerIsMoving || w.currentSession.effectiveRate != 0 || w.activeSource != nil {
      if !frames.isEmpty || time != nil { frames.removeAll();time=nil;changed() }
      if w.activeSource == nil { pump() }
      return
    }
    if projectChanged || time != nextTime || output != size {
      time=nextTime;output=size;frames.removeAll()
      visible=segments.filter { $0.components != .audioOnly && $0.start <= nextTime && ((try? $0.end) ?? .zero) > nextTime }
      changed()
    }
    pump()
  }
  private func changed() {
    epoch &+= 1
    GraphicPreviewStore.shared.replace(owner:owner,frames:frames,drafts:drafts)
    workspace?.graphicPreviewChanged()
  }
  func clear(cancel:Bool=false) {
    if cancel, let w=workspace { for r in requests.values { w.s3Jobs.cancel(r.job) } }
    requests.removeAll(); frames.removeAll(); drafts.removeAll();draftCaptureMS.removeAll(); failures.removeAll();presented.removeAll();segments=[];visible=[];context=nil;time=nil;epoch &+= 1
    discardColorCommit()
    monitor?.cancel();monitor=nil;worker?.cancel()
    // The cancelled worker owns its slot until its continuation unwinds. A new document
    // cannot overlap a second web capture or have an old defer clear the new worker.
    GraphicPreviewStore.shared.clear(owner:owner);releaseWeb()
    workspace?.graphicPreviewChanged()
  }
  private func pump() {
    guard worker == nil, workspace != nil else { return }
    guard let at=time else { pumpDraft();return }
    let visible=visible.filter { requests[$0.asset.id] != nil }
    // Retain pixels only for visible pending graphics, never a timeline's worth of 6K surfaces.
    let visibleIDs=Set(visible.map { $0.itemID })
    if frames.keys.contains(where:{ !visibleIDs.contains($0) }) { frames=frames.filter { visibleIDs.contains($0.key) };changed() }
    guard let segment=visible.first(where:{ frames[$0.itemID] == nil && requests[$0.asset.id].map { failures[$0.job] == nil } == true }),
      let request=requests[segment.asset.id], let media=try? segment.mediaTime(at:at) else { pumpDraft();return }
    let version=epoch, size=output
    worker=Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.worker=nil; self.pump() }
      do {
        self.trace("capture \(request.job) t=\(media) epoch=\(version) accepted-to-start-ms=\((ProcessInfo.processInfo.systemUptime-request.began)*1000)")
        let image=try await self.capture(plan:request.plan,source:request.source,mediaTime:media,size:size)
        self.trace("captured \(request.job) \(image.width)x\(image.height) epoch=\(self.epoch) accepted-to-bitmap-ms=\((ProcessInfo.processInfo.systemUptime-request.began)*1000)")
        guard !Task.isCancelled, version == self.epoch, self.requests[segment.asset.id]?.job == request.job,
          self.time == at else { return }
        let index=Int64((media.cmTime.seconds * Double(request.plan.fps) + 1e-7).rounded(.down))
        self.frames[segment.itemID] = .init(job:request.job,asset:segment.asset,timelineTime:at,mediaFrame:index,fps:request.plan.fps,image:image)
        self.changed()
      } catch {
        guard !Task.isCancelled, version == self.epoch, self.requests[segment.asset.id]?.job == request.job else { return }
        self.trace("capture error \(request.job): \(error)")
        self.failures[request.job]=MotionGraphicSection.plain(error)
        self.releaseWeb()
        self.workspace?.s3Status("Graphic preview unavailable: " + MotionGraphicSection.plain(error) + " The movie renderer is still available.")
        self.workspace?.root.refresh()
      }
    }
  }
  /// The same serial capture slot serves full-size stills first, then cached plan frames.
  /// Nothing on the player's render/draw path waits for WebKit.
  private func pumpDraft() {
    guard worker == nil, let w=workspace, w.activeSource == nil else { return }
    let playhead=w.graphicPreviewTime
    let candidates=segments.filter { $0.components != .audioOnly && requests[$0.asset.id] != nil }
      .sorted { abs($0.start.cmTime.seconds-playhead.cmTime.seconds) < abs($1.start.cmTime.seconds-playhead.cmTime.seconds) }
    for segment in candidates {
      guard let request=requests[segment.asset.id], failures[request.job] == nil,
        request.provisional || w.s3Jobs.status(request.job)?.state != .cancelled,
        let end=try? segment.end, end>segment.start,
        let lastTime=try? end-Time(1,60000),
        let first=try? segment.mediaTime(at:segment.start), let last=try? segment.mediaTime(at:max(segment.start,lastTime)),
        let near=try? segment.mediaTime(at:min(max(request.anchor,segment.start),max(segment.start,lastTime))) else { continue }
      let sample=drafts.values.lazy.flatMap({ $0.values }).first
      let full=sample.map { draftByteCount+$0.image.bytesPerRow*$0.image.height>Self.draftByteLimit } ?? false
      let fps=request.plan.fps
      func index(_ t:Time) -> Int64 { Int64((t.cmTime.seconds*Double(fps)+1e-7).rounded(.down)) }
      let low=max(0,min(index(first),index(last))),high=min(Int64(((request.plan.seconds ?? segment.asset.duration.cmTime.seconds)*Double(fps)).rounded(.up))-1,max(index(first),index(last)))
      guard high>=low else { continue }
      let current=try? segment.mediaTime(at:min(max(playhead,segment.start),max(segment.start,lastTime)))
      // Fill the accepted playhead first. Once full, follow the current playhead
      // so a long hold or a jump cannot leave its current frame behind the fill cursor.
      let center=min(high,max(low,index(full ? (current ?? near) : near)))
      // Serve the displayed frame even while a slow page is filling from the edit anchor.
      // Then keep the original contiguous prefill, including its measured first-four-second workload.
      let displayed=min(high,max(low,index(current ?? near)))
      let order=[displayed]+Array(center...high)+(center>low ? Array((low..<center).reversed()) : [])
      // Once full, only replace a farther frame. Filter before choosing the next
      // index, so an evicted tail cannot prevent filling closer missing frames.
      let farthest=full ? drafts.flatMap { item,samples in samples.values.map {
        draftDistance(item:item,mediaFrame:$0.mediaFrame,fps:$0.fps,at:playhead)
      } }.max() ?? 0 : .infinity
      guard let next=order.first(where:{ index in
        guard drafts[segment.itemID]?[index] == nil else { return false }
        return draftDistance(item:segment.itemID,mediaFrame:index,fps:fps,at:playhead)<farthest
      }) else { continue }
      let media=try! Time(next,Int32(fps))
      let at=(try? segment.timelineTime(ofContent:media)) ?? segment.start
      let version=epoch, generation=document
      worker=Task { @MainActor [weak self] in
        guard let self else { return }
        defer { self.worker=nil;self.pump() }
        do {
          let began=ProcessInfo.processInfo.systemUptime
          let image=try await self.capture(plan:request.plan,source:request.source,mediaTime:media,
            size:CGSize(width:960,height:960),reduced:true)
          guard !Task.isCancelled,version == self.epoch,generation == self.document,
            self.requests[segment.asset.id]?.job == request.job else { return }
          self.draftCaptureMS.append((ProcessInfo.processInfo.systemUptime-began)*1000)
          let wasEmpty=self.drafts.isEmpty
          self.drafts[segment.itemID,default:[:]][next] = .init(job:request.job,asset:segment.asset,timelineTime:at,mediaFrame:next,fps:fps,image:image)
          self.trimDrafts(around:self.workspace?.graphicPreviewTime ?? playhead)
          GraphicPreviewStore.shared.replaceDrafts(owner:self.owner,drafts:self.drafts)
          if wasEmpty {
            self.workspace?.s3Status("Showing a quick preview of your change; the full-quality version is finishing.")
            self.workspace?.root.refresh()
          }
        } catch {
          guard !Task.isCancelled,version == self.epoch,self.requests[segment.asset.id]?.job == request.job else { return }
          self.failures[request.job]=MotionGraphicSection.plain(error)
          self.releaseWeb()
        }
      }
      return
    }
  }
  private func draftDistance(item:UUID,mediaFrame:Int64,fps:Int,at playhead:Time) -> Double {
    var distance=Double.infinity
    for segment in segments where segment.itemID == item {
      guard let end=try? segment.end,let last=try? end-Time(1,60000),
        let media=try? segment.mediaTime(at:min(max(playhead,segment.start),max(segment.start,last))) else { continue }
      let gap=max(0,max(segment.start.cmTime.seconds-playhead.cmTime.seconds,playhead.cmTime.seconds-end.cmTime.seconds))
      distance=min(distance,gap+abs(Double(mediaFrame)/Double(fps)-media.cmTime.seconds))
    }
    return distance
  }
  private func trimDrafts(around playhead:Time) {
    var bytes=draftByteCount
    guard bytes>Self.draftByteLimit else { return }
    let farthest=drafts.flatMap { item,samples in samples.map { (item:item,index:$0.key,frame:$0.value) } }
      .sorted { draftDistance(item:$0.item,mediaFrame:$0.frame.mediaFrame,fps:$0.frame.fps,at:playhead)>draftDistance(item:$1.item,mediaFrame:$1.frame.mediaFrame,fps:$1.frame.fps,at:playhead) }
    for sample in farthest where bytes>Self.draftByteLimit {
      drafts[sample.item]?.removeValue(forKey:sample.index)
      bytes -= sample.frame.image.bytesPerRow*sample.frame.image.height
    }
  }
  private func buildWeb(size:CGSize,plan:MotionGraphics.RenderPlan) {
    let planSize=CGSize(width:plan.width,height:plan.height)
    if let capturePlanSize,capturePlanSize != planSize { releaseWeb() }
    guard web == nil else { return }
    let host=NSPanel(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
    host.isReleasedWhenClosed=false;host.isOpaque=false;host.backgroundColor = .clear
    host.ignoresMouseEvents=true
    let scale=host.backingScaleFactor,factor=draftFactor ?? 1
    let points=CGSize(width:CGFloat(plan.width)*factor/scale,height:CGFloat(plan.height)*factor/scale)
    let config=WKWebViewConfiguration();config.websiteDataStore = .nonPersistent()
    config.setURLSchemeHandler(scheme,forURLScheme:"ebstage")
    config.preferences.javaScriptCanOpenWindowsAutomatically=false
    let view=WKWebView(frame:CGRect(origin:.zero,size:points),configuration:config)
    view.setValue(false,forKey:"drawsBackground");view.underPageBackgroundColor = .clear
    view.navigationDelegate=self;view.uiDelegate=self
    // Keep WebKit font computation identical; only the draft root scales down.
    view.pageZoom=1/scale
    host.setFrame(CGRect(origin:CGPoint(x:-30000,y:-30000),size:points),display:false)
    host.contentView=view;window=host;web=view;capturePlanSize=planSize
  }

  private func prepareCapture(plan:MotionGraphics.RenderPlan,source:URL,mediaTime:Time?,size:CGSize) async throws -> WKWebView {
    buildWeb(size:size,plan:plan)
    let began=ProcessInfo.processInfo.systemUptime
    let reloading=loadedKey != plan.key
    if reloading {
      let work=FileManager.default.temporaryDirectory.appendingPathComponent("eb-graphic-preview-"+UUID().uuidString)
      let prep=Task.detached(priority:.userInitiated) {
        do { try MotionGraphics.preparePreview(plan,src:source,into:work) }
        catch { try? FileManager.default.removeItem(at:work);throw error }
      }
      do { try await prep.value; try Task.checkCancellation() }
      catch { try? FileManager.default.removeItem(at:work);throw error }
      if let stage { try? FileManager.default.removeItem(at:stage) }
      stage=work;scheme.root=work.appendingPathComponent("stage").resolvingSymlinksInPath();scheme.origin=UUID().uuidString.lowercased()
      buildWeb(size:size,plan:plan)
      guard let web else { throw EditError.invalid("WebKit preview unavailable") }
      let json=String(decoding:try MotionGraphics.valuesJSON(plan.values),as:UTF8.self)
      web.configuration.userContentController.removeAllUserScripts()
      web.configuration.userContentController.addUserScript(WKUserScript(source:"""
        window.__timelines={};window.__hfVariables=\(json);
        window.__hyperframes={getVariables:()=>window.__hfVariables};window.__ebProblems=[];
        addEventListener('securitypolicyviolation',e=>window.__ebProblems.push('Blocked '+e.violatedDirective+' '+e.blockedURI));
        addEventListener('error',e=>window.__ebProblems.push(e.message));
        addEventListener('unhandledrejection',e=>window.__ebProblems.push(String(e.reason)));
        """,injectionTime:.atDocumentStart,forMainFrameOnly:true))
      if let draftFactor {
        web.configuration.userContentController.addUserScript(WKUserScript(source:"""
          window.__ebApplyDraftStyle=()=>{
            const root=document.querySelector('[data-composition-id]');
            if(!root) return;
            root.style.setProperty('width','\(plan.width)px','important');
            root.style.setProperty('height','\(plan.height)px','important');
            root.style.setProperty('transform','scale(\(draftFactor))','important');
            root.style.setProperty('transform-origin','0 0','important');
          };
          window.__ebApplyDraftStyle();
          """,injectionTime:.atDocumentStart,forMainFrameOnly:true))
      }
      try await withCheckedThrowingContinuation { continuation in
        loaded=continuation
        navigation=web.load(URLRequest(url:URL(string:"ebstage://\(scheme.origin)/index.html")!))
        loadTimeout=Task { @MainActor [weak self] in
          do { try await Task.sleep(for:.seconds(5)) } catch { return }
          self?.completeLoad(.failure(EditError.invalid("Graphic preview timed out")))
        }
      }
      trace("navigation loaded \(plan.key) accepted-ms=\((ProcessInfo.processInfo.systemUptime-began)*1000)")
      loadedKey=plan.key
    } else { buildWeb(size:size,plan:plan) }
    guard let web else { throw EditError.invalid("Graphic preview closed") }
    let seek=mediaTime.map { Double(max(0,Int64(($0.cmTime.seconds*Double(plan.fps)+1e-7).rounded(.down))))/Double(plan.fps) } ?? -1
    _ = try await web.callAsyncJavaScript("""
      const ready = async () => {
      // Document-start may precede the root; readiness applies it before every capture.
      if(window.__ebApplyDraftStyle) window.__ebApplyDraftStyle();
      document.documentElement.getBoundingClientRect();
      await document.fonts.ready;
      if (window.__hfReady) await window.__hfReady;
      if (window.__hf && window.__hf.buildReady) await Promise.all(Object.values(window.__hf.buildReady));
      const until=performance.now()+3000;
      while (!(window.__timelines && window.__timelines.main) || ('__renderReady' in window && !window.__renderReady)) {
        if(performance.now()>until) throw Error('The graphic did not register its timeline');
        await new Promise(r=>setTimeout(r,10));
      }
      await Promise.all(Array.from(document.images).map(i=>i.decode()));
      const tl=window.__timelines.main;tl.pause();
      const at=t<0 ? tl.duration()/2 : t;
      if(!Number.isFinite(at) || at<0) throw Error('The graphic has no representative time');
      tl.seek(at,false);
      document.documentElement.getBoundingClientRect();
      await document.fonts.ready;
      if(window.__ebProblems.length) throw Error(window.__ebProblems.join('; '));
      return true;
      };
      return await Promise.race([ready(),new Promise((_,reject)=>setTimeout(()=>reject(Error('Graphic preview readiness timed out')),4000))]);
      """,arguments:["t":seek],in:nil,contentWorld:.page)
    if reloading && Self.titleFlashLogging {
      let font=try await web.evaluateJavaScript("""
        (()=>{const word=document.querySelector('.txt');return JSON.stringify(word ?
          {text:word.textContent,fontSize:getComputedStyle(word).fontSize} : null);})()
        """)
      print("TITLE-FLASH FONT source=\(draftFactor != nil ? "draft" : "full-preview") plan=\(plan.key) word=\(font)")
      fflush(nil)
    }
    trace("seek ready \(plan.key) accepted-ms=\((ProcessInfo.processInfo.systemUptime-began)*1000)")
    try Task.checkCancellation()
    return web
  }
  private func capture(plan:MotionGraphics.RenderPlan,source:URL,mediaTime:Time?,size:CGSize,reduced:Bool=false) async throws -> CGImage {
    // Attach bitmap captures before loading/seeking so WebKit paints the requested frame.
    // Duration reads use prepareCapture directly and never open a window.
    buildWeb(size:size,plan:plan)
    if reduced {
      if draftSession == nil {
        let session=GraphicPreviewCoordinator()
        session.draftFactor=min(1,Self.draftLongEdge/CGFloat(max(plan.width,plan.height)))
        draftSession=session
      }
      return try await draftSession!.capture(plan:plan,source:source,mediaTime:mediaTime,size:size)
    }
    guard let web,let window else { throw EditError.invalid("WebKit preview unavailable") }
    window.orderFrontRegardless()
    _ = try await prepareCapture(plan:plan,source:source,mediaTime:mediaTime,size:size)
    let config=WKSnapshotConfiguration();config.afterScreenUpdates=true
    config.snapshotWidth=NSNumber(value:Double(web.bounds.width))
    snapshotGeneration &+= 1
    let token=snapshotGeneration
    let image:NSImage=try await withCheckedThrowingContinuation { continuation in
      snapshotReady=continuation
      web.takeSnapshot(with:config) { [weak self] image,error in
        if let image { self?.completeSnapshot(token,.success(image)) }
        else { self?.completeSnapshot(token,.failure(error ?? EditError.invalid("Graphic preview produced no image"))) }
      }
      snapshotTimeout=Task { @MainActor [weak self] in
        do { try await Task.sleep(for:.seconds(5)) } catch { return }
        self?.completeSnapshot(token,.failure(EditError.invalid("Graphic preview snapshot timed out")))
      }
    }
    var rect=CGRect(origin:.zero,size:image.size)
    guard let cg=image.cgImage(forProposedRect:&rect,context:nil,hints:nil) else { throw EditError.invalid("Graphic preview produced no image") }
    // The pinned movie renderer writes untagged ProRes. Its RGB code values are interpreted
    // by the existing video declaration policy, not as WebKit's display-profile sRGB light.
    // Normalize the snapshot to CSS sRGB code values, then attach that SAME movie declaration.
    guard let css=CGColorSpace(name:CGColorSpace.sRGB),
      let bitmap=CGContext(data:nil,width:cg.width,height:cg.height,bitsPerComponent:8,bytesPerRow:cg.width*4,
        space:css,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
      throw EditError.invalid("Graphic preview colour buffer unavailable")
    }
    bitmap.setBlendMode(.copy);bitmap.draw(cg,in:CGRect(x:0,y:0,width:cg.width,height:cg.height))
    let colour=VideoColorMetadata(width:plan.width,height:plan.height).resolved
    var info:[String:Any]=[kCVImageBufferColorPrimariesKey as String:colour.primaries!,
      kCVImageBufferTransferFunctionKey as String:colour.transfer!,kCVImageBufferYCbCrMatrixKey as String:colour.matrix!]
    if let gamma=colour.gamma { info[kCVImageBufferGammaLevelKey as String]=gamma }
    if let profile=colour.iccProfile { info[kCVImageBufferICCProfileKey as String]=profile }
    guard let encoded=CVImageBufferCreateColorSpaceFromAttachments(info as CFDictionary)?.takeRetainedValue(),
      let frame=bitmap.makeImage()?.copy(colorSpace:encoded) else { throw EditError.invalid("Graphic preview colour declaration unavailable") }
    if Self.titleFlashLogging {
      let item=segments.first(where:{ requests[$0.asset.id]?.plan.key == plan.key })?.itemID.uuidString ?? "private-capture"
      let generation=GraphicPreviewStore.shared.generation
      print("TITLE-FLASH item=\(item) time=\(mediaTime?.cmTime.seconds ?? -1) source=\(draftFactor != nil ? "draft" : "full-preview") previewGen=\(generation) currentGen=\(generation) pixels=\(frame.width)x\(frame.height) phase=capture plan=\(plan.key)")
      fflush(nil)
    }
    return frame
  }
  private func completeSnapshot(_ token:UInt64,_ result:Result<NSImage,Error>) {
    guard token == snapshotGeneration else { return }
    let continuation=snapshotReady;snapshotReady=nil;snapshotTimeout?.cancel();snapshotTimeout=nil
    continuation?.resume(with:result)
  }
  private func completeLoad(_ result:Result<Void,Error>) {
    let continuation=loaded;loaded=nil;navigation=nil;loadTimeout?.cancel();loadTimeout=nil
    continuation?.resume(with:result)
  }
  func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!) {
    if navigation === self.navigation { completeLoad(.success(())) }
  }
  func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error) {
    if navigation === self.navigation { completeLoad(.failure(error)) }
  }
  func webView(_ webView:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error) {
    if navigation === self.navigation { completeLoad(.failure(error)) }
  }
  func webViewWebContentProcessDidTerminate(_ webView:WKWebView) {
    completeLoad(.failure(EditError.invalid("Graphic preview process stopped")));loadedKey=nil
  }
  func webView(_ webView:WKWebView,decidePolicyFor action:WKNavigationAction,decisionHandler:@escaping @MainActor @Sendable (WKNavigationActionPolicy)->Void) {
    let url=action.request.url
    let allowed=action.targetFrame?.isMainFrame == true && loaded != nil && url?.scheme == "ebstage" && url?.host == scheme.origin && url?.path == "/index.html"
    decisionHandler(allowed ? .allow : .cancel)
  }
  func webView(_ webView:WKWebView,createWebViewWith configuration:WKWebViewConfiguration,for action:WKNavigationAction,windowFeatures:WKWindowFeatures)->WKWebView? { nil }
  private static func removeAbandonedPages() {
    let fm=FileManager.default,root=fm.temporaryDirectory
    let keys:Set<URLResourceKey>=[.isDirectoryKey,.isSymbolicLinkKey,.contentModificationDateKey]
    guard let entries=try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:Array(keys)) else { return }
    for entry in entries where entry.lastPathComponent.hasPrefix("eb-graphic-preview-") {
      let suffix=String(entry.lastPathComponent.dropFirst("eb-graphic-preview-".count))
      guard UUID(uuidString:suffix) != nil,let info=try? entry.resourceValues(forKeys:keys),
        info.isDirectory == true,info.isSymbolicLink != true,let modified=info.contentModificationDate,
        modified < Date().addingTimeInterval(-3600) else { continue }
      try? fm.removeItem(at:entry)
    }
  }
  private func releaseWeb() {
    draftSession?.releaseWeb();draftSession=nil;capturePlanSize=nil
    completeSnapshot(snapshotGeneration,.failure(CancellationError()))
    completeLoad(.failure(CancellationError()))
    web?.stopLoading();web?.navigationDelegate=nil;web?.uiDelegate=nil
    web?.configuration.userContentController.removeAllUserScripts()
    window?.orderOut(nil);window?.close();window=nil;web=nil;loadedKey=nil;scheme.root=nil
    if let stage { try? FileManager.default.removeItem(at:stage) };stage=nil
  }
  // Read-only evidence for the named long-text fit requirement; never used by the editor.
  func textSizesForChecks() async throws -> [Double] {
    guard let web else { throw EditError.invalid("Graphic preview is not loaded") }
    let values=try await web.evaluateJavaScript("Array.from(document.querySelectorAll('text')).map(e=>parseFloat(e.getAttribute('font-size')||getComputedStyle(e).fontSize))")
    return (values as? [NSNumber])?.map(\.doubleValue) ?? []
  }
  func textBoxesForChecks(matching texts:[String]) async throws -> [CGRect] {
    guard let web else { return [] }
    let script="""
      const nodes=Array.from(document.querySelectorAll('.txt,.lbl,text')).filter(e=>texts.includes(e.textContent.trim()));
      return JSON.stringify({viewport:[innerWidth,innerHeight,devicePixelRatio],fonts:Array.from(document.fonts).map(f=>[f.family,f.weight,f.status]),metrics:nodes.map(e=>{const s=getComputedStyle(e);return [e.textContent,s.fontFamily,s.fontWeight,s.fontSize,e.clientWidth,e.scrollWidth]}),boxes:nodes.map(e=>{const r=e.getBoundingClientRect();return [r.x/innerWidth,r.y/innerHeight,r.width/innerWidth,r.height/innerHeight]})});
      """
    guard let json=try await web.callAsyncJavaScript(script,arguments:["texts":texts],in:nil,contentWorld:.page) as? String,
      let values=try JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any] else { throw EditError.invalid("Graphic text layout evidence unavailable") }
    print("GFX1 TEXT LAYOUT "+json);fflush(nil)
    return (values["boxes"] as? [[Double]] ?? []).filter{$0.count == 4 && $0[2]>0 && $0[3]>0}.map{CGRect(x:$0[0],y:$0[1],width:$0[2],height:$0[3])}
  }
  func localFontReadyForChecks() async throws -> Bool {
    guard let web else { return false }
    return try await web.evaluateJavaScript("Array.from(document.fonts).some(f=>f.family==='gfxLocal' && f.status==='loaded')") as? Bool ?? false
  }
  func notePresented(_ generations:PreviewGenerations?) {
    guard generations?.graphic == GraphicPreviewStore.shared.generation else { return }
    for frame in frames.values where presented[frame.job] == nil {
      if let r=requests[frame.asset.id] { presented[frame.job]=(ProcessInfo.processInfo.systemUptime-r.began)*1000;trace("presented \(frame.job) \(presented[frame.job]!) ms") }
    }
  }
}

extension Workspace: GraphicPreviewHost {
  func graphicPlacementDuration(plan:MotionGraphics.RenderPlan) async throws -> Double {
    try await GraphicPreviewCoordinator.placementDuration(plan:plan)
  }
  var graphicPreview:GraphicPreviewCoordinator {
    if let existing=stepThreeState.graphicPreview { return existing }
    let coordinator=GraphicPreviewCoordinator(self);stepThreeState.graphicPreview=coordinator;return coordinator
  }
  var hasGraphicPreview:Bool { stepThreeState.graphicPreview?.isActive == true }
  func offerGraphicPreview(plan:MotionGraphics.RenderPlan,job:JobID,binding:JobBinding) {
    guard !snapshotMode else { return } // Snapshot/headless app hosts keep committed-only picture inputs.
    // Committing the project value can start a rest request before this preview exists.
    // Replace that request through the ordinary live-preview path, preserving the visible picture.
    cancelViewerSettle(clear:false)
    graphicPreview.offer(plan:plan,job:job,binding:binding)
    if currentSession.effectiveRate != 0 { s3Status("Preparing a quick preview of your change…") }
  }
  func graphicPreviewPlan(asset:UUID) -> MotionGraphics.RenderPlan? {
    stepThreeState.graphicPreview?.provisionalPlan(asset:asset)
  }
  func acceptGraphicChange(asset:UUID,plan:MotionGraphics.RenderPlan,title:String) throws {
    guard !snapshotMode else { return }
    let revision=editor.revision
    try editor.acceptGraphicChange(asset:asset,plan:plan,title:title)
    if editor.revision != revision {
      dirty=true
      autosave()
      // The playing composition must carry the accepted generated state too,
      // so exact draft lookup can reject a superseded edit after Undo.
      rebuild(preserve:true,refreshInspector:false)
    }
  }
  func resumeGraphicChanges() {
    guard let library=LibraryLocator.shared.location else { return }
    let revision=editor.revision,document=documentGeneration
    Task { @MainActor [weak self] in
      guard let self,self.editor.revision == revision,self.documentGeneration == document else { return }
      for asset in self.project.assets {
        let id=asset.id
        guard var plan=asset.generated?.pendingPlan,
          MotionGraphics.generatedReferenceCount(id,in:self.project)>0 else { continue }
        do {
          plan.source=library.appendingPathComponent(plan.relativeFolder()).appendingPathComponent("src")
          try MotionGraphicActions.resume(plan:plan,asset:asset,host:self)
        }
        catch { self.s3Status(MotionGraphicSection.plain(error)) }
      }
      self.root.refresh()
    }
  }
  func finishGraphicPreview(job:JobID) { stepThreeState.graphicPreview?.finish(job) }
  func graphicPreviewChanged() {
    guard !viewerIsMoving else { return }
    // Reuse the existing coalesced recomposition path and its retained original sources.
    // scheduleViewerSettle refuses any graphic generation superseded while a frame was rendering.
    colorPreviewChanged()
  }
  /// Share waits before ExportSheet captures the document and resource snapshot.
  func finishGraphicsBeforeExport(_ doing: String = "Share") async -> Bool {
    stepThreeState.graphicPreview?.flushColorCommit()
    let document=documentGeneration
    var observed=Set<JobID>()
    var announced=false
    while document == documentGeneration {
      let ids=MotionGraphicActions.latestJob.values.filter { id in
        guard let s=s3Jobs.status(id), s.binding?.documentGeneration == document,
          case .generated?=s.binding?.expected else { return false }
        return [.queued,.running,.completed,.waiting].contains(s.state)
      }
      observed.formUnion(ids)
      for id in observed {
        guard let s=s3Jobs.status(id), let asset=s.binding?.assetID,
          MotionGraphicActions.latestJob[asset] == id else { continue }
        if [.failed,.cancelled,.dropped].contains(s.state) {
          s3Status("\(doing) stopped because the graphic change did not finish. The previous movie is kept.");return false
        }
      }
      if ids.isEmpty { return true }
      if !announced { s3Status("Finishing graphics before \(doing)… Cancel Render to stop.");announced=true }
      do { try await Task.sleep(for:.milliseconds(20)) } catch { return false }
    }
    return false
  }
}
