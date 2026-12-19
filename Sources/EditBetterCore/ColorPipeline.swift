import CoreImage
import Foundation

public enum KeySourceDomain: Equatable, Sendable { case sceneLinearDWG, display709 }
public struct KeySourceImage {
  public let image: CIImage
  public let domain: KeySourceDomain
  public init(image: CIImage, domain: KeySourceDomain) { self.image=image;self.domain=domain }
}

/// Ordered expanded entries, with one canonical boundary. Color runs stay
/// unmanaged float32; spatial filters split the run in its current linear space.
public enum ColorPipeline {
  /// Actual spatial-kernel input extents during export; nil in production.
  nonisolated(unsafe) public static var facePlaneForChecks: (@Sendable (String,CGRect) -> Void)?

  public static let faceStubText = "requires WO-09 lane 2"
  public static let faceContextMissingText = "face data not attached to this render"
  public static func effects(_ node: RenderNode, policy: PreviewPolicy) -> [Effect] {
    guard policy == .allowLivePreview else { return node.effects }
    let snapshot=ColorPreviewStore.shared.snapshot()
    var effects=node.effects.map { snapshot.effects[.init(itemID:node.itemID,effectID:$0.id)] ?? $0 }
    if let replacement=snapshot.compareConversion,
      let b=ColorDomains.boundary(effects,profile:node.inputProfile,looks:[]) { effects[b].payload=replacement }
    return effects
  }
  public static func warnings(_ effects: [Effect], profile: InputProfile) -> [String] {
    guard profile.isLog else { return [] }
    let b=ColorDomains.boundary(effects,profile:profile,looks:[])
    var result: [String]=[]
    for (i,effect) in effects.enumerated() where effect.enabled {
      if i == b, effect.masks?.masks.contains(where: { $0.enabled }) == true { result.append("Masks don't apply to the conversion.") }
      switch effect.payload {
      case .customLUT(let r) where r.enabled:
        if r.inputDomain == .rec709 && (b == nil || i < b!) { result.append("This LUT expects normal video; it is getting the log picture.") }
        if r.inputDomain.profile.isLog && r.outputDomain == .rec709 && r.accepts(profile) && i != b { result.append("Only the first conversion runs.") }
      case .conversion where i != b: result.append("Only the first conversion runs.")
      default: break
      }
    }
    return result
  }
  static func maskedIdentity(_ effect: Effect) -> Bool {
    switch effect.payload {
    case .colorWheels(let p): return ColorMath.isIdentity(p)
    case .hueSatCurves(let p): return ColorMath.isIdentity(p)
    case .colorCurves(let p): return ColorMath.isIdentity(p)
    case .heal(let p): return p.strength == 0 || p.mix == 0 || !p.spots.contains(where: \.enabled)
    case .skinSmooth(let p): return p.amount == 0 || p.mix == 0
    case .whitenTeeth(let p): return p.mix == 0
    case .matchColor(let p): return p.mix == 0 || (p.light == 0 && p.color == 0)
    case .customLUT(let r): return !r.enabled || r.mix == 0
    default: return false
    }
  }
  /// View Masks belongs only to a live preview; committed renders have no preview item.
  static func showsFaceTint(_ effect: Effect,previewItem: UUID?) -> Bool {
    if FaceEngineFault.enabled("tint-off") {return false}
    guard let previewItem,FaceMaskViewStore.shared.value(itemID:previewItem,effectID:effect.id) == .tint else { return false }
    return effect.masks?.masks.contains(where:{ if case .face=$0.shape { return true };return false }) == true
  }
  static func faceTintIsGreen(_ masks: MaskSet?) -> Bool {
    masks?.masks.allSatisfy { m in
      if case .face(let p)=m.shape { return p.region == .eyes || p.region == .leftEye || p.region == .rightEye };return false
    } ?? false
  }
  public static func active(_ effects: [Effect]) -> Bool {
    effects.contains { e in
      guard e.enabled else { return false }
      if case .heal(let p)=e.payload,p.strength == 0 || p.mix == 0 || !p.spots.contains(where: \.enabled) { return false }
      if case .skinSmooth(let p)=e.payload,p.amount == 0 || p.mix == 0 { return false }
      if case .whitenTeeth(let p)=e.payload,p.mix == 0 {return false}
      if case .matchColor(let p)=e.payload,p.mix == 0 || (p.light == 0 && p.color == 0) { return false }
      if case .keyer(let p)=e.payload, p.key == nil { return false }
      if case .matte=e.payload, !(e.masks?.masks.contains { $0.enabled } ?? false) { return false }
      if case .customLUT(let ref)=e.payload { return ref.enabled && (e.masks?.masks.contains(where: { $0.enabled }) != true || ref.mix != 0) }
      if case .look=e.payload { return false }
      if e.masks?.masks.contains(where: { $0.enabled }) == true {
        switch e.payload {
        case .colorWheels(let p): if ColorMath.isIdentity(p) { return false }
        case .hueSatCurves(let p): if ColorMath.isIdentity(p) { return false }
        case .colorCurves(let p): if ColorMath.isIdentity(p) { return false }
        default: break
        }
      }
      return true
    }
  }
  public static func active(_ effects: [Effect], at time: Time, faces: FaceFrameContext?,profile: InputProfile = .unknown) -> Bool {
    if FaceEngineFault.enabled("missing-contributes") {return active(effects)}
    guard let faces else { return active(effects) }
    let boundary=ColorDomains.boundary(effects,profile:profile,looks:[])
    return active(effects.enumerated().compactMap { index,effect in
      guard effect.enabled else { return nil }
      if index == boundary { return effect }
      if case .heal(let p)=effect.payload {
        if p.strength == 0 || p.mix == 0 || !p.spots.contains(where: \.enabled) { return nil }
        if case .missing=faces.lookup(p.target) { return nil }
      }
      if case .whitenTeeth(let p)=effect.payload {
        if p.mix == 0 {return nil}
        if FinalCutTeeth.available {return effect}
        guard case .found(let f)=faces.lookup(p.target),f.teeth?.gain ?? 0 > 0 else {return nil}
      }
      if case .skinSmooth(let p)=effect.payload {
        if p.amount == 0 || p.mix == 0 { return nil }
        if !FinalCutTeeth.available,case .missing=faces.lookup(p.target) { return nil }
      }
      guard let effective=FaceMath.effectiveEntry(effect,context:faces) else { return nil }
      return !MaskCombine.provablyZero(effective,at:time,faces:faces) ? effective : nil
    })
  }
  static func validateFaceContext(_ effects: [Effect],boundary: Int?,faces: FaceFrameContext?,bypass: Set<UUID>) throws {
    for (index,effect) in effects.enumerated() where effect.enabled && index != boundary && !bypass.contains(effect.id) {
      if case .heal(let p)=effect.payload,p.strength != 0 && p.mix != 0 && p.spots.contains(where: \.enabled),faces == nil {
        throw EditError.invalid(faceContextMissingText)
      }
      if case .skinSmooth(let p)=effect.payload,p.amount != 0 && p.mix != 0,faces == nil {
        throw EditError.invalid(faceContextMissingText)
      }
      if case .whitenTeeth(let p)=effect.payload,p.mix != 0,faces == nil {throw EditError.invalid(faceContextMissingText)}
      guard effect.masks?.masks.contains(where: { m in
        guard m.enabled else { return false };if case .face=m.shape { return true };return false
      }) == true else { continue }
      if effect.payload.kind == "keyer" {
        throw EditError.invalid("face masks on a keyer aren't supported yet")
      }
      guard faces != nil else { throw EditError.invalid(faceContextMissingText) }
    }
  }
  static func samplingBypass(_ effects: [Effect],boundary: Int?) -> Set<UUID> {
    Set(effects.enumerated().compactMap { index,effect in
      guard index != boundary else { return nil }
      if effect.payload.kind == "skin_smooth" || effect.payload.kind == "heal" || effect.payload.kind == "whiten_teeth" { return effect.id }
      guard effect.masks?.masks.contains(where:{ mask in
        guard mask.enabled else { return false };if case .face=mask.shape { return true };return false
      }) == true else { return nil }
      return effect.id
    })
  }
  private static func faceInputs(_ context: FaceFrameContext?,effects: [Effect],input: CIImage,profile: InputProfile,
    unmanaged: Bool,resources: RenderResources,colorSpace: CGColorSpace,state: ColorKernelRenderState,bypass: Set<UUID>) -> FaceMaskInputs? {
    guard let context else { return nil }
    let effects=effects.map { effect in
      var effect=effect;if bypass.contains(effect.id) { effect.enabled=false };return effect
    }
    let makeAutoMask: (() throws -> FinalCutLayers)? = FinalCutTeeth.available ? {
      let recipe=FinalCutAutoMask.recipe(effects:effects,profile:profile)
      // Reuse the teeth entry recipe, on the whole picture. No face input here:
      // keySource's sampling bypass prevents masks from reading themselves.
      let source=try keySource(recipe.effects,before:recipe.before,profile:profile,to:input,
        unmanaged:unmanaged,resources:resources,colorSpace:colorSpace)
      let picture=try FinalCutTeeth.modelInput(source.image,logDomain:source.domain == .sceneLinearDWG,profile:profile,state:state)
      let teethTarget=effects.lazy.filter(\.enabled).compactMap { effect -> FaceTarget? in
        if case .whitenTeeth(let p)=effect.payload {return p.target};return nil
      }.first
      return try FinalCutAutoMask.resolve(input:picture,inputDigest:recipe.digest,context:context,teethTarget:teethTarget)
    } : nil
    return FaceMaskInputs(context:context,makeKeyPicture:{
      var picture=unmanaged ? input : (input.matchedFromWorkingSpace(to:colorSpace) ?? input)
      var crop=CGRect.null
      var seen=Set<String>()
      let smoothMasks=effects.filter(\.enabled).compactMap { effect -> EffectMask? in
        guard case .skinSmooth(let p)=effect.payload,p.amount != 0,p.mix != 0 else { return nil }
        return EffectMask(name:"Skin",shape:.face(.init(region:.skin,target:p.target)))
      }
      for mask in effects.filter(\.enabled).flatMap({ $0.masks?.masks ?? [] })+smoothMasks where mask.enabled {
        guard case .face(let params)=mask.shape,seen.insert(FaceCanonical.digest(params.target)).inserted else { continue }
        if case .found(let frame)=context.lookup(params.target),frame.box.count == 4 {
          let smoothing=smoothMasks.contains { mask in
            if case .face(let p)=mask.shape { return p.target == params.target };return false
          }
          let b=try smoothing ? FaceSpatialKernel.skinBounds(frame) : CGRect(x:frame.box[0],y:frame.box[1],width:frame.box[2],height:frame.box[3])
          crop=crop.union(b.insetBy(dx:-b.width*0.2,dy:-b.height*0.2))
        }
      }
      if profile.isLog {
        // Grade the layer lazily before cropping: the fallback stays one size per
        // layer, while Core Image still computes only the requested face region.
        picture=try GradeKernel.run(picture,ops:[.basic(1,profile:profile),.exactConversion(),.basic(6)],state:state)
      }
      if !crop.isNull {
        picture=picture.cropped(to:crop.applying(MaskGeometry.ciTransform(plane:input.extent.size,origin:input.extent.origin)).integral.intersection(input.extent))
      }
      return picture
    },makeAutoMask:makeAutoMask)
  }
  /// Domain acceptance differs from source-profile acceptance: normal-video
  /// LUTs get D below a boundary, or camera codes above it (with a warning).
  public static func accepts(_ ref: LUTReference, profile: InputProfile) -> Bool {
    ref.inputDomain == .rec709 || ref.accepts(profile)
  }
  /// Enabled keyer/mask entries depend on wo07_image; disabled entries do not.
  public static func usesImageKernel(_ effects: [Effect],profile: InputProfile = .rec709) -> Bool {
    let boundary=ColorDomains.boundary(effects,profile:profile,looks:[])
    return effects.enumerated().contains { index,effect in
      guard effect.enabled else { return false }
      if case .keyer(let p)=effect.payload { return p.key != nil }
      if case .matte=effect.payload { return effect.masks?.masks.contains(where: { $0.enabled }) == true }
      return index != boundary && !maskedIdentity(effect) && effect.masks?.masks.contains(where: { m in
        guard m.enabled else { return false };if case .color=m.shape { return false };return true
      }) == true
    }
  }
  // ci-inputRadius-types-10-9.txt: Gaussian and Sharpen report Scalar for
  // pixel radii. Highlight/Shadow Adjust: unit probe supports23px@320/r8
  // and11px@160/r4 (10/9), confirming pixel units (RT-12).
  // CIVignette is relative; two-input filters cannot run through spatial().
  private static let pixelRadiusOverrides: Set<String> = ["CIGaussianBlur", "CISharpenLuminance", "CIHighlightShadowAdjust"]
  public static func spatial(_ effect: Effect, to input: CIImage, scale: Double = 1) -> CIImage {
    guard effect.enabled, case .coreImage(let name,let parameters)=effect.payload,
      let filter=CIFilter(name:name),filter.inputKeys.contains(kCIInputImageKey) else { return input }
    filter.setValue(input,forKey:kCIInputImageKey)
    for (key,value) in parameters where filter.inputKeys.contains(key) {
      guard let a=filter.attributes[key] as? [String:Any],a[kCIAttributeClass] as? String == "NSNumber" else { continue }
      filter.setValue(NSNumber(value:key == kCIInputRadiusKey && (a[kCIAttributeType] as? String == kCIAttributeTypeDistance || pixelRadiusOverrides.contains(name)) ? value*scale : value),forKey:key)
    }
    return filter.outputImage ?? input
  }
  private static func cube(_ ref: LUTReference, resources: RenderResources) -> CubeLUT? {
    guard let c=resources.cubes[ref.digest],c.digest == ref.digest,
      (c.inputDomain == nil || c.inputDomain == ref.inputDomain),
      (c.outputDomain == nil || c.outputDomain == ref.outputDomain) else { return nil }
    return c
  }
  /// Historical LUT-first mode deliberately retains the old interpolation.
  public static func legacyLUT(_ effects: [Effect], profile: InputProfile, to input: CIImage,
    unmanaged: Bool, resources: RenderResources, colorSpace: CGColorSpace) throws -> CIImage {
    let entries=effects.filter { $0.enabled }.compactMap { e -> LUTReference? in
      if case .customLUT(let r)=e.payload,r.enabled { return r }; return nil
    }
    let ref=entries.first { $0.accepts(profile) && $0.inputDomain.profile.isLog && $0.outputDomain == .rec709 } ?? entries.first
    if entries.isEmpty { return unmanaged ? (input.matchedToWorkingSpace(from:colorSpace) ?? input) : input }
    var encoded=unmanaged ? input : (input.matchedFromWorkingSpace(to:colorSpace) ?? input)
    if let ref,ref.accepts(profile),let c=cube(ref,resources:resources) {
      let mapped=try c.apply(to:encoded,interpolation:.trilinear)
      encoded=encoded.applyingFilter("CIDissolveTransition",parameters:["inputTargetImage":mapped,"inputTime":ref.mix/100])
    }
    return encoded.matchedToWorkingSpace(from:colorSpace) ?? encoded
  }
  public static func apply(_ effects: [Effect], profile: InputProfile, to input: CIImage,
    unmanaged: Bool, resources: RenderResources = .empty, colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.itur_709)!,itemID: UUID? = nil,digest: String? = nil,linearOutput: Bool = false,
    at contentTime: Time? = nil, spatialScale: Double = 1, plane: CGSize? = nil,
    faces: FaceFrameContext? = nil, bypass: Set<UUID> = [], stable: ((CIImage) -> CIImage)? = nil, views: [UUID:KeyerView] = [:], materializeKeySource: ((CIImage) throws -> CIImage)? = nil, previewPolicy: PreviewPolicy = .committedOnly, faceGeometry: ExportGeometry? = nil) throws -> CIImage {
    // The renderer passes the digest it computed once for this node (N2-L1-01);
    // failure state is keyed by that explicit digest, never a shared "current" one.
    let key: String?=try itemID.map { _ in try digest ?? ColorKernelDiagnostics.digest(effects,profile:profile) }
    if let itemID,let key { ColorKernelDiagnostics.shared.beginItem(itemID,digest:key) }
    let original=views.values.contains(.original)
    let effects=original ? effects.filter { if case .keyer=$0.payload { return false };if case .matte=$0.payload { return false };return true } : effects
    let matteIndex=effects.firstIndex { views[$0.id] == .matte && $0.enabled && $0.payload.kind == "keyer" }
    try refuseUnbuilt(effects,boundary:ColorDomains.boundary(effects,profile:profile,looks:[]),bypass:bypass)
    try validateFaceContext(effects,boundary:ColorDomains.boundary(effects,profile:profile,looks:[]),faces:faces,bypass:bypass)
    let previewItem=previewPolicy == .allowLivePreview ? itemID : nil
    if !active(effects,at:contentTime ?? .zero,faces:faces,profile:profile) && matteIndex == nil && !effects.contains(where:{ $0.enabled && showsFaceTint($0,previewItem:previewItem) }) {
      // `stable` materialises the LAST processor output (here the log code decoder)
      // in its own space; later pointwise CI conversions stay lazy (WO06 P4).
      guard unmanaged else { return input }
      let decoded=stable?(input) ?? input
      return decoded.matchedToWorkingSpace(from:colorSpace) ?? decoded
    }
    let state=ColorKernelRenderState(itemID:itemID,digest:key,receipts:resources.receipts)
    let faceMasks=faceInputs(faces,effects:effects,input:input,profile:profile,unmanaged:unmanaged,resources:resources,colorSpace:colorSpace,state:state,bypass:bypass)
    var tints=[(mask:CIImage,green:Bool)]()
    if let itemID,let key,ColorKernelDiagnostics.shared.itemFailed(itemID,digest:key) {
      let error=EditError.invalid("Color kernel unavailable for this layer")
      // N2-F1-R05: an export's own frame of a blocked grade shows the red picture; tell that export.
      resources.receipts?.failed(.init(itemID:itemID,digest:key),error)
      throw error
    }
    var image=unmanaged ? input : (input.matchedFromWorkingSpace(to:colorSpace) ?? input)
    let boundary=ColorDomains.boundary(effects,profile:profile,looks:[])
    var logState=profile.isLog
    var ops: [GradeKernel.Op] = logState ? [.basic(1,profile:profile)] : []
    func flush() throws { image=try GradeKernel.run(image,ops:ops,state:state);ops.removeAll(keepingCapacity:true) }
    try walk(effects,profile:profile,boundary:boundary,image:&image,logState:&logState,ops:&ops,state:state,resources:resources,contentTime:contentTime,spatialScale:spatialScale,plane:plane,faces:faces,stopBefore:matteIndex.map { $0+1 },bypass:bypass,materializeKeySource:materializeKeySource,faceMasks:faceMasks,tints:&tints,previewItem:previewPolicy == .allowLivePreview ? itemID : nil,faceGeometry:faceGeometry)
    if matteIndex != nil {
      try flush();let grey=try KeyerKernel.grey(image)
      let output=stable?(grey) ?? grey
      return output.matchedToWorkingSpace(from:colorSpace) ?? output
    }
    if linearOutput {
      if !logState { ops.append(.basic(3)) }
      try flush()
      let guarded=try GradeKernel.guardLayer(image,state:state)
      return stable?(guarded) ?? guarded
    }
    if logState { ops.append(.basic(2,profile:profile)) }
    ops.append(.basic(6))
    try flush()
    image=try GradeKernel.guardLayer(image,state:state)
    if let stable { image=stable(image) }
    for tint in tints { image=try FaceMaskKernel.tint(image,mask:tint.mask,green:tint.green,state:state) }
    return image.matchedToWorkingSpace(from:colorSpace) ?? image
  }
  /// Per-pixel oracle of the same entry walker (spatial effects require an image).
  public static func reference(_ code: ColorMath.RGB, effects: [Effect], profile: InputProfile,
    resources: RenderResources) throws -> ColorMath.RGB {
    try referenceDetailed(code,effects:effects,profile:profile,resources:resources).rgb
  }
  public struct ReferenceResult: Sendable { public let rgb: ColorMath.RGB, guarded: Bool }
  public static func referenceDetailed(_ code: ColorMath.RGB,effects: [Effect],profile: InputProfile,resources: RenderResources,bypass: Set<UUID> = []) throws -> ReferenceResult {
    var guarded=false
    let b=ColorDomains.boundary(effects,profile:profile,looks:[])
    var log=profile.isLog
    var v=ColorMath.finite(log ? ColorMath.input(code,profile:profile) : code,guarded:&guarded)
    try referenceWalk(effects,profile:profile,boundary:b,v:&v,log:&log,guarded:&guarded,resources:resources,stopBefore:nil,bypass:bypass)
    let output=ColorMath.finiteDisplay(log ? ColorMath.flat(v,profile:profile) : v,guarded:&guarded)
    return ReferenceResult(rgb:output,guarded:guarded)
  }

  /// Export guard includes refused inert entries without changing active()'s
  /// chroma reconstruction semantics (S0-C2 inspection MED-1).
  public static func refuses(_ effects: [Effect], profile: InputProfile) -> Bool {
    do { try refuseUnbuilt(effects,boundary:ColorDomains.boundary(effects,profile:profile,looks:[]));return false } catch { return true }
  }
  private static func refuseUnbuilt(_ effects: [Effect], boundary: Int?, bypass: Set<UUID> = []) throws {
    for (index,effect) in effects.enumerated() where effect.enabled && !bypass.contains(effect.id) {
      let masks=effect.masks?.masks.filter(\.enabled) ?? []
      if index != boundary,masks.contains(where: { if case .color=$0.shape { return true };return false }) {
        throw EditError.invalid("Color Mask is not built; requires WO-09")
      }
      if index != boundary,effect.payload.kind == "keyer",masks.contains(where: { if case .face=$0.shape { return true };return false }) {
        throw EditError.invalid("face masks on a keyer aren't supported yet")
      }
      if effect.payload.kind == "look",!masks.isEmpty { throw EditError.invalid("requires WO-07 lane 1-B: masks on ordinary entries (mask_on_look)") }
    }
  }
  private static func walk(_ effects: [Effect], profile: InputProfile, boundary: Int?, image: inout CIImage,
    logState: inout Bool, ops: inout [GradeKernel.Op], state: ColorKernelRenderState, resources: RenderResources,
    contentTime: Time?, spatialScale: Double, plane: CGSize?, faces: FaceFrameContext? = nil, stopBefore: Int?, bypass: Set<UUID> = [], materializeKeySource: ((CIImage) throws -> CIImage)? = nil,
    faceMasks: FaceMaskInputs? = nil,tints: inout [(mask:CIImage,green:Bool)],previewItem: UUID? = nil,above: [Effect]? = nil,faceGeometry: ExportGeometry? = nil) throws {
    func flush() throws { image=try GradeKernel.run(image,ops:ops,state:state);ops.removeAll(keepingCapacity:true) }
    let walkInput=image
    let geometry=FinalCutTeeth.available ? faceGeometry : nil
    func facePlane(_ picture: CIImage) -> CIImage { geometry?.mapped(picture.clampedToExtent()) ?? picture }
    func restoreFace(_ processed: CIImage,over original: CIImage) -> CIImage {
      guard let geometry else {return processed}
      return processed.transformed(by:geometry.transform.inverted()).composited(over:original).cropped(to:original.extent)
    }
    for (index,effect) in effects.enumerated() where effect.enabled {
      if let n=stopBefore,index >= n { break }
      if bypass.contains(effect.id),index != boundary { continue }
      var effect=effect
      if index != boundary,let faces {
        guard let effective=FaceMath.effectiveEntry(effect,context:faces) else { continue }
        if let faceMasks {
          guard let available=faceMasks.effectiveEntry(effective) else {continue}
          effect=available
        } else {effect=effective}
      }
      if index != boundary,let faces,MaskCombine.provablyZero(effect,at:contentTime ?? .zero,faces:faces) { continue }
      if case .keyer(let p)=effect.payload,p.key == nil { continue }
      if case .matte=effect.payload, !(effect.masks?.masks.contains { $0.enabled } ?? false) { continue }
      if index != boundary,effect.masks?.masks.contains(where: { $0.enabled }) == true,maskedIdentity(effect),showsFaceTint(effect,previewItem:previewItem) {
        // A new, unchanged correction still shows its mask; do no grade work.
        tints.append((try MaskKernel.raster(effect.masks,extent:image.extent,plane:plane,at:contentTime ?? .zero,spatialScale:spatialScale,state:state,faces:faceMasks),faceTintIsGreen(effect.masks)))
        continue
      }
      if index != boundary,effect.masks?.masks.contains(where: { $0.enabled }) == true,maskedIdentity(effect) { continue }
      if ops.count >= 61 { try flush() }
      if index != boundary,effect.payload.kind != "keyer",effect.payload.kind != "matte",
        effect.masks?.masks.contains(where: { $0.enabled }) == true {
        // Each masked entry owns a run. Snapshot in the entry's working domain.
        let spatial=effect.payload.kind == "core_image"
        try flush();let entryInput=image
        if spatial && !logState { ops.append(.basic(3));try flush() }
        let before=image
        let effective=effect.masks
        let mask=try MaskKernel.raster(effective,extent:before.extent,plane:plane,at:contentTime ?? .zero,spatialScale:spatialScale,state:state,faces:faceMasks)
        if showsFaceTint(effect,previewItem:previewItem) { tints.append((mask,faceTintIsGreen(effective))) }
        if spatial {
          let after=Self.spatial(effect,to:before,scale:spatialScale).cropped(to:before.extent)
          image=try MaskKernel.blend(before:before,after:after,mask:mask,mode:.premultiplied,state:state)
          if !logState {
            ops.append(.basic(4));try flush()
            // Exact M=0 uses the entry's original encoded bytes. A float32
            // decode/encode round-trip alone cannot promise that identity.
            image=try MaskKernel.restoreZero(before:entryInput,after:image,mask:mask,state:state)
          }
        } else {
          var bare=effect;bare.masks=nil
          // A masked Whiten Teeth row keeps the identity of the picture entering it: the entries ABOVE it in the
          // full list (Bold, grades), not just itself. SELFTEST HOOK: TI-FCP-MASKED fail-first restores the old key.
          let keepAbove = !(ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_FCP_MASKED"] == "bare")
          try walk([bare],profile:profile,boundary:nil,image:&image,logState:&logState,ops:&ops,state:state,resources:resources,contentTime:contentTime,spatialScale:spatialScale,plane:plane,faces:faces,stopBefore:nil,bypass:bypass,materializeKeySource:materializeKeySource,faceMasks:faceMasks,tints:&tints,above:keepAbove ? (above ?? [])+Array(effects[..<index]) : nil,faceGeometry:faceGeometry)
          try flush();let after=image
          image=try MaskKernel.blend(before:before,after:after,mask:mask,mode:.alphaPreserving,state:state)
        }
        continue
      }
      switch effect.payload {
      case .heal(let p):
        guard p.strength != 0,p.mix != 0,p.spots.contains(where: \.enabled) else { continue }
        guard let faces else { throw EditError.invalid(faceContextMissingText) }
        switch faces.lookup(p.target) {
        case .missing:continue
        case .uncovered:
          if faces.onDemand != nil { continue }
          throw EditError.invalid("analysis_incomplete: heal target not covered")
        case .found(let frame):
          if faces.onDemand != nil,p.spots.filter(\.enabled).contains(where:{ spot in
            switch faces.resources.spotFrame(itemID:faces.itemID,effectID:effect.id,spotID:spot.id,at:faces.time) {
            case .uncovered:return true
            case .found(_,let header):return header == nil
            case .missing:return false
            }
          }) { continue } // Renderer keeps this live item pending; committed frames refuse before color.
          let spots=try FaceMath.healSpots(effect,context:faces)
          if spots.isEmpty { continue }
          try flush()
          // Color-fix spots stay on skin: Final Cut's skin layer (hair, brows, lips excluded) when it is available.
          var skin: CIImage?
          if spots.contains(where:{ $0.0.isColorFix }),let faceMasks {
            let allSkin=FaceMaskParams(region:.allSkin,target:p.target)
            if faceMasks.canRender(allSkin) { skin=try? faceMasks.raster(allSkin,extent:image.extent,spatialScale:spatialScale,state:state) }
          }
          image=try FaceSpatialKernel.heal(image,params:p,spots:spots,frame:frame,spatialScale:spatialScale,
            axisScale:SIMD2(faces.scaleX,faces.scaleY),logDomain:logState,state:state,skin:skin)
        }
      case .matchColor(let p):
        guard p.mix != 0 && (p.light != 0 || p.color != 0) else { continue }
        ops.append(try .matchColor(p,logDomain:logState))
      case .whitenTeeth(let p) where FinalCutTeeth.available:
        // Normal route (TEETH-FCP): Final Cut's soft mask of exactly this entry picture. No face, gate or fence.
        guard p.mix != 0 else {continue}
        guard let faces else {throw EditError.invalid(faceContextMissingText)}
        try flush()
        // SELFTEST HOOK: TI-FCP-ENTRY fail-first (ebcheck only): feed the picture from BEFORE the stack (before the LUT).
        let preLUT=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_FCP_ENTRY"] == "prelut"
        guard let found=try FinalCutTeeth.resolve(effects:(above ?? [])+Array(effects[...index]),profile:profile,entry:preLUT ? walkInput : image,logDomain:preLUT ? false : logState,context:faces,target:p.target,state:state) else {continue}
        let bitmap=FinalCutTeeth.placed(found,size:image.extent.size)
        let mask=try FaceMaskKernel.finalCutTeeth(bitmap,extent:image.extent,state:state)
        let nativeHeight=FinalCutTeeth.faceHeight(p,planeHeight:Double(plane?.height ?? image.extent.height/max(spatialScale,1e-9)))*spatialScale
        let reduction=Double(geometry?.scale ?? 1),fh=nativeHeight*reduction
        let radius=Double(Int(max(0.03*nativeHeight,2)*3))
        let rect=CGRect(x:bitmap.x,y:bitmap.y,width:Double(bitmap.width)*bitmap.scale,height:Double(bitmap.height)*(bitmap.yScale ?? bitmap.scale)).insetBy(dx:-radius,dy:-radius)
          .applying(MaskGeometry.ciTransform(plane:image.extent.size,origin:image.extent.origin)).integral.intersection(image.extent)
        let original=image,work=facePlane(image),workMask=geometry?.mapped(mask) ?? mask
        let workRect=geometry.map {rect.applying($0.transform).integral.intersection(work.extent)} ?? rect
        facePlaneForChecks?("teeth",work.extent)
        image=restoreFace(try TeethLookKernel.apply(work,mask:workMask,k:p.look,faceHeight:fh,mix:p.mix,gain:1,box:workRect,logDomain:logState,state:state),over:original)
      case .whitenTeeth(let p):
        guard p.mix != 0,let faces,let faceMasks,case .found(let frame)=faces.lookup(p.target),let record=frame.teeth,record.gain > 0,let bitmap=record.bitmap else {continue}
        try flush()
        let mask=try faceMasks.raster(.init(region:.teeth,target:p.target),extent:image.extent,spatialScale:spatialScale,state:state)
        let radius=Double(Int(max(0.03*FaceRegions.height(frame),2)*3))
        let rect=CGRect(x:bitmap.x,y:bitmap.y,width:Double(bitmap.width)*bitmap.scale,height:Double(bitmap.height)*(bitmap.yScale ?? bitmap.scale)).insetBy(dx:-radius,dy:-radius)
          .applying(MaskGeometry.ciTransform(plane:image.extent.size,origin:image.extent.origin)).integral.intersection(image.extent)
        image=try TeethLookKernel.apply(image,mask:mask,k:p.look,faceHeight:FaceRegions.height(frame),mix:p.mix,gain:record.gain*frame.faceGate,box:rect,logDomain:logState,state:state)
      case .skinSmooth(let p):
        guard p.amount != 0,p.mix != 0 else { continue }
        guard let faces,let faceMasks else { throw EditError.invalid(faceContextMissingText) }
        let region: FaceRegionKind
        let support: FaceFrame
        var controls=p
        if FinalCutTeeth.available {
          // Same whole-frame, post-LUT model path as an All Skin mask row.
          // The mask owns coverage; no face read or tracked geometry gates it.
          let allSkin=FaceMaskParams(region:.allSkin,target:p.target)
          guard faceMasks.canRender(allSkin) else {continue}
          if ProcessInfo.processInfo.environment["EB_FCPL_SKIN_INPUT"] != nil,
            ProcessInfo.processInfo.environment["EB_FAULT_FCPL"] == "smooth-pending" {continue}
          region = .allSkin
          support=FaceFrame(time:faces.time,box:[0,0,Double(image.extent.width),Double(image.extent.height)],landmarks:FaceLandmarks())
        } else {
          guard case .found(let frame)=faces.lookup(p.target) else {continue}
          region = .skin;support=frame
        }
        try flush()
        let mask=try faceMasks.raster(.init(region:region,target:p.target),extent:image.extent,spatialScale:spatialScale,state:state)
        if ProcessInfo.processInfo.environment["EB_FCPL_SKIN_INPUT"] != nil,
          ProcessInfo.processInfo.environment["EB_FAULT_FCPL"] == "smooth-amount" {controls.amount=40}
        let original=image,work=facePlane(image),workMask=geometry?.mapped(mask) ?? mask
        // The model route uses whole-plane support; the source mask is remapped through the same crop.
        let workSupport=geometry.map {_ in FaceFrame(time:support.time,box:[0,0,Double(work.extent.width),Double(work.extent.height)],landmarks:FaceLandmarks())} ?? support
        facePlaneForChecks?("smooth",work.extent)
        image=restoreFace(try FaceSpatialKernel.smooth(work,params:controls,mSkin:workMask,frame:workSupport,spatialScale:spatialScale*Double(geometry?.scale ?? 1),logDomain:logState,state:state),over:original)
      case .keyer:
        try flush(); let ks = KeySourceImage(image:try materializeKeySource?(image) ?? image, domain: logState ? .sceneLinearDWG : .display709)
        image = try KeyerKernel.apply(image, keySource: ks, effect: effect, contentTime: contentTime, spatialScale: spatialScale, plane: plane, state:state)
      case .matte:
        try flush();let before=image
        image=try MaskKernel.apply(image,before:before,effect:effect,contentTime:contentTime,spatialScale:spatialScale,plane:plane,state:state,faces:PMatteFault.on("no-faces") ? nil : faceMasks)
      case .colorWheels(let p):
        if !ColorMath.isIdentity(p) {
          if !logState { ops.append(.basic(3)) }
          ops.append(.wheels(p,logDomain:logState))
          if !logState { ops.append(.basic(4)) }
        }
      case .customLUT(let ref):
        guard ref.enabled,accepts(ref,profile:profile) else { continue }
        let conversion=ref.inputDomain.profile.isLog && ref.outputDomain == .rec709
        if conversion && profile.isLog && index != boundary { continue }
        if logState { ops.append(.basic(2,profile:profile)) }
        try flush()
        if !bypass.contains(effect.id),let c=cube(ref,resources:resources) {
          image=try c.applyColor(to:image,mix:ref.mix,state:state)
        }
        if index == boundary { logState=false }
        else if logState { ops.append(.basic(1,profile:profile)) }
      case .coreImage:
        if !logState { ops.append(.basic(3)) }
        try flush(); let extent=image.extent
        image=spatial(effect,to:image,scale:spatialScale).cropped(to:extent)
        if !logState { ops.append(.basic(4)) }
      case .look: break // Unresolved Look is a disabled placeholder from STEP 0.
      case .conversion:
        if !profile.isLog || index != boundary { continue }
        ops.append(bypass.contains(effect.id) ? .basic(2,profile:profile) : .exactConversion());logState=false
      case .hueSatCurves(let p):
        if !ColorMath.isIdentity(p) {
          ops.append(.hueSat(p,logDomain:logState))
        }
      case .colorCurves(let p):
        if !ColorMath.isIdentity(p) {
          ops.append(.curves(p,logDomain:logState))
        }
      }
    }
  }
  private static func referenceWalk(_ effects: [Effect], profile: InputProfile, boundary b: Int?, v: inout ColorMath.RGB,
    log: inout Bool, guarded: inout Bool, resources: RenderResources, stopBefore: Int?,bypass: Set<UUID> = []) throws {
    for (i,e) in effects.enumerated() where e.enabled {
      if let n=stopBefore,i >= n { break }
      if bypass.contains(e.id),i != b { continue }
      if case .keyer(let p)=e.payload,p.key == nil { continue }
      if case .matte=e.payload, !(e.masks?.masks.contains { $0.enabled } ?? false) { continue }
      if i != b,e.masks?.masks.contains(where: { $0.enabled }) == true { throw EditError.invalid("Oracle needs an image for masks") }
      switch e.payload {
      case .keyer, .matte: throw EditError.invalid("Oracle needs an image for spatial entries")
      case .colorWheels(let p):
        if !ColorMath.isIdentity(p) {
          let result=ColorMath.wheelsDetailed(log ? v : ColorMath.map(v,ColorMath.displayDecode),p,logDomain:log)
          guarded = guarded || result.guarded
          v=log ? result.rgb : ColorMath.map(result.rgb,ColorMath.displayEncode)
        }
      case .customLUT(let r):
        guard r.enabled,accepts(r,profile:profile) else { continue }
        let conversion=r.inputDomain.profile.isLog && r.outputDomain == .rec709
        if conversion && profile.isLog && i != b { continue }
        let codes=ColorMath.finite(log ? ColorMath.flat(v,profile:profile) : v,guarded:&guarded)
        let result=(bypass.contains(e.id) ? nil : cube(r,resources:resources)).map { ColorMath.blend(codes,$0.sample(codes),fraction:r.mix/100) } ?? codes
        if i == b { v=result;log=false } else { v=log ? ColorMath.input(result,profile:profile) : result }
      case .look: break
      case .conversion where !profile.isLog || i != b: break
      case .conversion:
        if bypass.contains(e.id) { v=ColorMath.flat(v,profile:profile) }
        else { let result=ColorMath.exactConversion(v);v=result.rgb;guarded = guarded || result.guarded };log=false
      case .hueSatCurves(let p):
        if !ColorMath.isIdentity(p) && (log || v.x != v.y || v.y != v.z) {
          let result=ColorMath.hueSat(log ? v : ColorMath.map(v,ColorMath.displayDecode),p,logDomain:log)
          v=log ? result.rgb : ColorMath.map(result.rgb,ColorMath.displayEncode);guarded = guarded || result.guarded
        }
      case .colorCurves(let p):
        if !ColorMath.isIdentity(p) {
          let result=ColorMath.curves(log ? v : ColorMath.map(v,ColorMath.displayDecode),p,logDomain:log)
          v=log ? result.rgb : ColorMath.map(result.rgb,ColorMath.displayEncode);guarded = guarded || result.guarded
        }
      case .matchColor(let p):
        let result=ColorMath.matchColor(v,p,logDomain:log)
        v=result.rgb;guarded = guarded || result.guarded
      default: throw EditError.invalid("Oracle needs an image for spatial entries")
      }
      v=ColorMath.finite(v,guarded:&guarded)
    }
  }
  public static func keySource(_ effects: [Effect], before entryIndex: Int, profile: InputProfile, to input: CIImage,
    unmanaged: Bool, resources: RenderResources, colorSpace: CGColorSpace, itemID: UUID? = nil, digest: String? = nil,
    at contentTime: Time? = nil, spatialScale: Double = 1, plane: CGSize? = nil, faces: FaceFrameContext? = nil, bypass: Set<UUID> = []) throws -> KeySourceImage {
    let n=max(0,min(effects.count,entryIndex))
    let boundary=ColorDomains.boundary(effects,profile:profile,looks:[])
    let bypass=faces == nil ? bypass.union(samplingBypass(effects,boundary:boundary)) : bypass
    try refuseUnbuilt(Array(effects[0..<n]),boundary:boundary,bypass:bypass)
    let state=ColorKernelRenderState(itemID:itemID,digest:digest,receipts:resources.receipts)
    let faceMasks=faceInputs(faces,effects:effects,input:input,profile:profile,unmanaged:unmanaged,resources:resources,colorSpace:colorSpace,state:state,bypass:bypass)
    var tints=[(mask:CIImage,green:Bool)]()
    var image=unmanaged ? input : (input.matchedFromWorkingSpace(to:colorSpace) ?? input)
    var logState=profile.isLog
    var ops: [GradeKernel.Op] = logState ? [.basic(1,profile:profile)] : []
    func flush() throws { image=try GradeKernel.run(image,ops:ops,state:state);ops.removeAll(keepingCapacity:true) }
    try walk(effects,profile:profile,boundary:boundary,image:&image,logState:&logState,ops:&ops,state:state,resources:resources,contentTime:contentTime,spatialScale:spatialScale,plane:plane,faces:faces,stopBefore:n,bypass:bypass,faceMasks:faceMasks,tints:&tints)
    if !ops.isEmpty { try flush() }
    return KeySourceImage(image:image,domain:logState ? .sceneLinearDWG : .display709)
  }
  public static func referenceKeySource(_ code: ColorMath.RGB, effects: [Effect], before entryIndex: Int,
    profile: InputProfile, resources: RenderResources) throws -> (rgb: ColorMath.RGB, domain: KeySourceDomain, guarded: Bool) {
    let n=max(0,min(effects.count,entryIndex))
    var guarded=false
    let b=ColorDomains.boundary(effects,profile:profile,looks:[])
    var log=profile.isLog
    var v=ColorMath.finite(log ? ColorMath.input(code,profile:profile) : code,guarded:&guarded)
    try referenceWalk(effects,profile:profile,boundary:b,v:&v,log:&log,guarded:&guarded,resources:resources,stopBefore:n,bypass:samplingBypass(effects,boundary:b))
    return (v,log ? .sceneLinearDWG : .display709,guarded)
  }

  /// Image-oracle bridge: reuse the existing colour math for one entry without
  /// decoding the camera input again or losing the list's original boundary.
  static func referenceEntry(_ rgb: ColorMath.RGB, effect: Effect, index: Int, boundary: Int?,
    domain: KeySourceDomain, profile: InputProfile, resources: RenderResources) throws
    -> (rgb: ColorMath.RGB, domain: KeySourceDomain, guarded: Bool) {
    if index != boundary,effect.payload.kind != "heal",effect.payload.kind != "skin_smooth",samplingBypass([effect],boundary:nil).contains(effect.id) { return (rgb,domain,false) }
    var effect=effect;effect.masks=nil // The image oracle supplies positional coverage.
    var value=rgb, log=domain == .sceneLinearDWG, guarded=false
    try referenceWalk([effect],profile:profile,boundary:index == boundary ? 0 : nil,
      v:&value,log:&log,guarded:&guarded,resources:resources,stopBefore:nil)
    return (value,log ? .sceneLinearDWG : .display709,guarded)
  }
}
