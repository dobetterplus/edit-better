import CoreImage
import Foundation

public enum MaskGeometry {
  /// Plane coordinates are pixel centres, top-left/y-down. CI is y-up. All
  /// call sites use this one mapping, including nonzero decoded extents.
  public static func ciTransform(plane: CGSize, scale: Double = 1, origin: CGPoint = .zero) -> CGAffineTransform {
    CGAffineTransform(a:scale,b:0,c:0,d:-scale,tx:origin.x,ty:origin.y+plane.height*scale)
  }
}
/// SELFTEST HOOK: PERSON-MATTE fail-firsts (EB_PMATTE_FAULT=no-faces,append; ebcheck only, always off in the app).
enum PMatteFault {
  /// ebcheck, or the hidden app child PMATTE launches (EDITBETTER_PMATTE_SELFTEST, set only by ebcheck): never Chris's app.
  private static let names: Set<String> = ProcessInfo.processInfo.processName == "ebcheck" || ProcessInfo.processInfo.environment["EDITBETTER_PMATTE_SELFTEST"] == "1"
    ? Set((ProcessInfo.processInfo.environment["EB_PMATTE_FAULT"] ?? "").split(separator: ",").map(String.init)) : []
  static func on(_ name: String) -> Bool { names.contains(name) }
}
public enum MaskKernel {
  public static func prepare() throws { try L1ImageKernel.prepare() }
  public static func raster(_ set: MaskSet?, extent: CGRect, plane: CGSize? = nil, at tau: Time = .zero, spatialScale: Double = 1, faces: FaceMaskInputs? = nil) throws -> CIImage {
    try raster(set,extent:extent,plane:plane,at:tau,spatialScale:spatialScale,state:ColorKernelRenderState(),faces:faces)
  }
  static func raster(_ set: MaskSet?, extent: CGRect, plane: CGSize?, at tau: Time, spatialScale: Double, state: ColorKernelRenderState, faces: FaceMaskInputs? = nil) throws -> CIImage {
    guard spatialScale.isFinite,spatialScale > 0 else { throw EditError.invalid("mask scale") }
    let size=plane ?? CGSize(width:extent.width/spatialScale,height:extent.height/spatialScale)
    // Inverse mapping to render pixels leaves the signed distance and F in
    // render pixels. Pixel-centre offsets come from the processor's grid.
    let transform=MaskGeometry.ciTransform(plane:size,scale:spatialScale,origin:extent.origin)
    let inverse=transform.inverted()
    let clear=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:extent)
    var result: CIImage?
    func append(_ image: CIImage,mask: EffectMask) throws {
      if let old=result {
        var combine=L1ImageKernel.Uniforms(mode:5);combine.v[0].y=mask.combine == .add ? 0 : mask.combine == .subtract ? 1 : 2
        result=try L1ImageKernel.run(inputs:[old,image],extent:extent,uniforms:combine,state:state)
      } else { result=image }
    }
    for raw in set?.masks ?? [] where raw.enabled {
      let mask=MaskEval.mask(raw,at:tau)
      if case .face(let params)=mask.shape {
        // Nil is the frozen low-level overlay/sampling contract. Real render
        // entrances validate their context before reaching this raster.
        guard let faces,faces.canRender(params) else { continue }
        let value=try faces.raster(params,extent:extent,spatialScale:spatialScale,state:state)
        try append(mask.invert ? FaceMaskKernel.invert(value,state:state) : value,mask:mask)
        continue
      }
      var u=L1ImageKernel.Uniforms(mode:4),segments=Data()
      u.v[0].z=Float(max(mask.feather*spatialScale,1))
      // Compose the inverse with scale so positions/distances stay in render px.
      u.v[6]=SIMD4(Float(inverse.a*spatialScale),Float(inverse.c*spatialScale),Float(inverse.tx*spatialScale),0)
      u.v[7]=SIMD4(Float(inverse.b*spatialScale),Float(inverse.d*spatialScale),Float(inverse.ty*spatialScale),0)
      u.v[2].z=mask.invert ? 1 : 0
      switch mask.shape {
      case .rectangle(let r),.ellipse(let r):
        if case .ellipse=mask.shape { u.v[0].y=1 }
        u.v[1]=SIMD4(Float(r.cx*spatialScale),Float(r.cy*spatialScale),Float(r.halfWidth*spatialScale),Float(r.halfHeight*spatialScale))
        u.v[2].x=Float(cos(r.rotation * .pi/180));u.v[2].y=Float(sin(r.rotation * .pi/180))
      case .path(let points):
        guard points.count <= 64 else { throw EditError.invalid("mask path exceeds 64 points") }
        // Zero handles describe straight segments exactly. Collapsing their
        // collinear subdivisions preserves the SDF and avoids 32x work on a
        // garbage polygon. Curved paths retain MaskMath's 32 taps per edge.
        let straight=points.allSatisfy { $0.inX == 0 && $0.inY == 0 && $0.outX == 0 && $0.outY == 0 }
        let vertices=straight ? points.map { CGPoint(x:$0.x,y:$0.y) } : MaskMath.flatten(points)
        guard vertices.count >= 3 else { throw EditError.invalid("mask path is empty") }
        KeyerKernel.allocation(vertices.count*MemoryLayout<CGPoint>.stride)
        let packed=vertices.indices.map { i -> SIMD4<Float> in
          let a=vertices[i],b=vertices[(i+1)%vertices.count]
          return SIMD4(Float(a.x*spatialScale),Float(a.y*spatialScale),Float(b.x*spatialScale),Float(b.y*spatialScale))
        }
        segments=packed.withUnsafeBytes { Data($0) };KeyerKernel.allocation(segments.count)
        u.v[0].y=2;u.v[0].w=Float(vertices.count)
        u.v[3]=SIMD4(Float(vertices.map(\.x).min()!*spatialScale),Float(vertices.map(\.y).min()!*spatialScale),Float(vertices.map(\.x).max()!*spatialScale),Float(vertices.map(\.y).max()!*spatialScale))
      case .face: continue // handled above
    case .color: throw EditError.invalid("Color Mask is not built; requires WO-09")
      }
      let image=try L1ImageKernel.run(inputs:[clear],extent:extent,uniforms:u,data:segments,state:state)
      try append(image,mask:mask)
    }
    guard let result else { return CIImage(color:CIColor(red:1,green:1,blue:1,alpha:1)).cropped(to:extent) }
    if set?.side == .outside {
      var u=L1ImageKernel.Uniforms(mode:5);u.v[0].y=1
      return try L1ImageKernel.run(inputs:[CIImage(color:CIColor(red:1,green:1,blue:1,alpha:1)).cropped(to:extent),result],extent:extent,uniforms:u,state:state)
    }
    return result
  }
  public enum BlendMode: Sendable { case alphaPreserving, premultiplied }
  public static func blend(before: CIImage,after: CIImage,mask: CIImage,mode: BlendMode) throws -> CIImage {
    try blend(before:before,after:after,mask:mask,mode:mode,state:ColorKernelRenderState())
  }
  static func blend(before: CIImage,after: CIImage,mask: CIImage,mode: BlendMode,state: ColorKernelRenderState) throws -> CIImage {
    var u=L1ImageKernel.Uniforms(mode:11);u.v[0].y=mode == .premultiplied ? 1 : 0
    return try L1ImageKernel.run(inputs:[before,after,mask],extent:before.extent,uniforms:u,state:state)
  }
  static func restoreZero(before: CIImage,after: CIImage,mask: CIImage,state: ColorKernelRenderState) throws -> CIImage {
    try L1ImageKernel.run(inputs:[before,after,mask],extent:before.extent,uniforms:.init(mode:12),state:state)
  }
  public static func apply(_ image: CIImage, before: CIImage, effect: Effect, contentTime: Time?, spatialScale: Double, plane: CGSize?) throws -> CIImage {
    try apply(image,before:before,effect:effect,contentTime:contentTime,spatialScale:spatialScale,plane:plane,state:ColorKernelRenderState())
  }
  /// PERSON-MATTE S2: `faces` carries the layer's face/model masks (Person, Foreground, Background...) into the one raster.
  static func apply(_ image: CIImage, before: CIImage, effect: Effect, contentTime: Time?, spatialScale: Double, plane: CGSize?, state: ColorKernelRenderState, faces: FaceMaskInputs? = nil) throws -> CIImage {
    guard effect.enabled,case .matte(let p)=effect.payload,effect.masks?.masks.contains(where:{ $0.enabled }) == true else { return image }
    let mask=try raster(effect.masks,extent:image.extent,plane:plane,at:contentTime ?? .zero,spatialScale:spatialScale,state:state,faces:faces)
    var u=L1ImageKernel.Uniforms(mode:6);u.v[0].z=Float(p.mix/100)
    return try L1ImageKernel.run(inputs:[image,mask],extent:image.extent,uniforms:u,state:state)
  }
}
