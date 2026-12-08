import AVFoundation
import CoreImage

/// A text PNG (rendered by Flutter) with its timing and animation.
final class TextOverlay {
  let image: CIImage
  let spec: TextSpec

  init?(_ t: TextSpec) {
    guard let img = CIImage(contentsOf: URL(fileURLWithPath: t.png)) else { return nil }
    image = img.transformed(by: CGAffineTransform(translationX: -img.extent.origin.x, y: -img.extent.origin.y))
    spec = t
  }
}

/// One instruction covering the whole edit; the Scene says what to draw at each moment.
final class LSInstruction: NSObject, AVVideoCompositionInstructionProtocol {
  let timeRange: CMTimeRange
  let enablePostProcessing: Bool = false
  let containsTweening: Bool = true
  let requiredSourceTrackIDs: [NSValue]?
  let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
  let scene: Scene

  init(timeRange: CMTimeRange, trackIDs: [NSNumber], scene: Scene) {
    self.timeRange = timeRange
    self.requiredSourceTrackIDs = trackIDs
    self.scene = scene
  }
}

private func ease(_ p: Double) -> Double { p * p * (3 - 2 * p) }
private func lerp(_ a: Double, _ b: Double, _ p: Double) -> Double { a + (b - a) * p }

/// Draws each output frame with Core Image, with the same layering rules as the Android engine:
/// main track (two layers during transitions, layer 0 on top), overlays above it, then zoom,
/// fades and text over everything. Colour management is off, so untouched pixels pass through.
final class LSCompositor: NSObject, AVVideoCompositing {
  private static let bgra: [String: any Sendable] = [
    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
    kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
  ]
  var sourcePixelBufferAttributes: [String: any Sendable]? { Self.bgra }
  var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] { Self.bgra }

  private let queue = DispatchQueue(label: "lossless-studio.compositor")
  private let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

  func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

  func cancelAllPendingVideoCompositionRequests() {}

  func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
    queue.async { [self] in
      guard let ins = request.videoCompositionInstruction as? LSInstruction,
        let out = request.renderContext.newPixelBuffer()
      else {
        request.finish(with: EngineError("Could not draw a frame"))
        return
      }
      let size = request.renderContext.size
      let frame = CGRect(origin: .zero, size: size)
      let t = CMTimeGetSeconds(request.compositionTime) * 1000
      let scene = ins.scene
      var image = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: frame)

      // Main track, bottom layer first.
      for layer in [1, 0] {
        guard let seg = scene.segments.first(where: { $0.spec.layer == layer && t >= Double($0.spec.startMs) && t < Double($0.spec.endMs) }),
          let src = request.sourceFrame(byTrackID: seg.trackID)
        else { continue }
        var clip = Self.clip(CIImage(cvPixelBuffer: src), seg, size, t)
        var alpha = 1.0
        if layer == 0, let tr = scene.transitions.first(where: { $0.window.contains(t) }) {
          (clip, alpha) = Self.transition(clip, tr, t, size)
        }
        image = Self.over(clip, image, alpha: alpha, frame: frame)
      }

      // Overlays: the first one is on top.
      for o in scene.overlays.reversed() where t >= Double(o.spec.startMs) && t < Double(o.spec.endMs) {
        guard let src = request.sourceFrame(byTrackID: o.trackID) else { continue }
        let pic = Self.overlay(CIImage(cvPixelBuffer: src), o, size)
        image = Self.over(pic, image, alpha: o.spec.opacity, frame: frame)
      }

      // Zoom / pan of the whole picture.
      if let z = scene.zooms.first(where: { $0.window.contains(t) }) {
        let p = ease(z.window.progress(t))
        let s = max(1, lerp(z.s0, z.s1, p))
        let x = lerp(z.x0, z.x1, p), y = lerp(z.y0, z.y1, p)
        let cx = size.width / 2, cy = size.height / 2
        let m = CGAffineTransform(translationX: -cx, y: -cy)
          .concatenating(CGAffineTransform(scaleX: s, y: s))
          .concatenating(CGAffineTransform(translationX: cx - x * (s - 1) * cx, y: cy + y * (s - 1) * cy))
        image = image.transformed(by: m).cropped(to: frame)
      }

      // Fades to / from black or white.
      for white in [false, true] {
        var a = 0.0
        for f in scene.blacks where f.white == white && f.window.contains(t) {
          a = max(a, lerp(f.from, f.to, f.window.progress(t)))
        }
        if a > 0.001 {
          let c = white ? CIColor(red: 1, green: 1, blue: 1) : CIColor(red: 0, green: 0, blue: 0)
          image = Self.over(CIImage(color: c).cropped(to: frame), image, alpha: min(1, a), frame: frame)
        }
      }

      // Text, with its animation.
      for text in scene.texts where t >= Double(text.spec.startMs) && t < Double(text.spec.endMs) {
        let a = textAnimAt(text.spec, t)
        if a.opacity < 0.001 { continue }
        let e = text.image.extent
        let k = text.spec.widthFrac * size.width / e.width * a.scale
        let w = e.width * k, h = e.height * k
        let cx = (text.spec.x + a.dx) * size.width
        let cy = (1 - (text.spec.y + a.dy)) * size.height
        let placed = text.image
          .transformed(by: CGAffineTransform(scaleX: k, y: k))
          .transformed(by: CGAffineTransform(translationX: cx - w / 2, y: cy - h / 2))
        image = Self.over(placed, image, alpha: a.opacity, frame: frame)
      }

      context.render(image.cropped(to: frame), to: out, bounds: frame, colorSpace: nil)
      request.finish(withComposedVideoFrame: out)
    }
  }

  /// [top] over [bottom] with an overall opacity.
  static func over(_ top: CIImage, _ bottom: CIImage, alpha: Double, frame: CGRect) -> CIImage {
    let full = top.composited(over: bottom).cropped(to: frame)
    if alpha >= 0.999 { return full }
    if alpha <= 0.001 { return bottom }
    return CIFilter(name: "CIDissolveTransition", parameters: [
      kCIInputImageKey: bottom, kCIInputTargetImageKey: full, kCIInputTimeKey: alpha,
    ])?.outputImage?.cropped(to: frame) ?? full
  }

  /// A main-track clip drawn into the frame (rotation, flip, colour, fit/fill, effects).
  static func clip(_ src: CIImage, _ seg: PlacedSegment, _ size: CGSize, _ t: Double) -> CIImage {
    let s = seg.spec
    var img = orient(src, transform: seg.transform, extra: 0, flip: false)
    if let v = s.view360 { img = Reframe360.apply(img, v, size) }  // first: the rest sees a normal picture
    if s.rotate != 0 || s.flip { img = orient(img, transform: .identity, extra: s.rotate, flip: s.flip) }
    img = adjust(img, s)
    let frame = CGRect(origin: .zero, size: size)
    var out = place(img, in: size, fill: s.fill)
    if let stab = s.stab {
      // Zoom in a little and move the picture back onto its smooth path (y is up in Core Image).
      let (cx, cy) = stab.at(s.sourceMs(t))
      let z = stab.zoom
      let mx = size.width / 2, my = size.height / 2
      out = out.transformed(by: CGAffineTransform(translationX: -mx, y: -my)
        .concatenating(CGAffineTransform(scaleX: z, y: z))
        .concatenating(CGAffineTransform(translationX: mx + cx * z * size.width, y: my - cy * z * size.height)))
        .cropped(to: frame)
    }
    if s.sharpen > 0 {
      out = CIFilter(name: "CISharpenLuminance", parameters: [kCIInputImageKey: out, "inputSharpness": s.sharpen * 1.5])?
        .outputImage ?? out
    }
    if !s.fill && s.blurBackground {
      let bg = place(img, in: size, fill: true).clampedToExtent()
      let blurred = (CIFilter(name: "CIGaussianBlur", parameters: [kCIInputImageKey: bg, kCIInputRadiusKey: 0.04 * max(size.width, size.height)])?
        .outputImage ?? bg).cropped(to: frame)
      let dim = CIFilter(name: "CIColorMatrix", parameters: [
        kCIInputImageKey: blurred,
        "inputRVector": CIVector(x: 0.8, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 0, y: 0.8, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: 0.8, w: 0),
      ])?.outputImage ?? blurred
      out = out.composited(over: dim)
    }
    if s.vignette > 0 {
      out = CIFilter(name: "CIVignetteEffect", parameters: [
        kCIInputImageKey: out,
        kCIInputCenterKey: CIVector(x: size.width / 2, y: size.height / 2),
        kCIInputRadiusKey: 0.5 * hypot(size.width, size.height),
        kCIInputIntensityKey: s.vignette,
        "inputFalloff": 0.6,
      ])?.outputImage ?? out
    }
    if s.fx != "none" { out = style(out.cropped(to: frame), s.fx, max(0, min(1, s.fxAmount)), size, t) }
    if s.blur > 0 {
      out = (CIFilter(name: "CIGaussianBlur", parameters: [kCIInputImageKey: out.clampedToExtent(), kCIInputRadiusKey: 1 + 24 * s.blur])?
        .outputImage ?? out)
    }
    if s.pixelated {  // last, so the pixels stay sharp
      out = pixelate(out.cropped(to: frame), cols: s.pixCols, rows: s.pixRows, size)
    }
    return out.cropped(to: frame)
  }

  /// The picture as a grid of big pixels. Each one is the average of 64 points spread over its
  /// area (8 x 8), as in the Android engine, so a single pixel is the colour of the frame.
  private static let pixelKernel: CIKernel? = CIKernel(source: """
    kernel vec4 pixels(sampler src, vec2 size, vec2 grid) {
      vec2 cell = min(floor(destCoord() / size * grid), grid - 1.0);
      vec4 sum = vec4(0.0);
      for (int i = 0; i < 8; i++) {
        for (int j = 0; j < 8; j++) {
          vec2 p = (cell + (vec2(float(i), float(j)) + 0.5) / 8.0) / grid * size;
          sum += sample(src, samplerTransform(src, p));
        }
      }
      return sum / 64.0;
    }
    """)

  static func pixelate(_ img: CIImage, cols: Int, rows: Int, _ size: CGSize) -> CIImage {
    let frame = CGRect(origin: .zero, size: size)
    guard let kernel = pixelKernel else { return img }
    return kernel.apply(
      extent: frame,
      roiCallback: { _, _ in frame },
      arguments: [
        img.clampedToExtent(), CIVector(x: size.width, y: size.height),
        CIVector(x: CGFloat(max(1, cols)), y: CGFloat(max(1, rows))),
      ]) ?? img
  }

  /// A clip's style (the same looks as FxEffect in the Android engine). [img] fills the frame.
  static func style(_ img: CIImage, _ fx: String, _ a: Double, _ size: CGSize, _ t: Double) -> CIImage {
    let frame = CGRect(origin: .zero, size: size)
    let w = Double(size.width), h = Double(size.height), short = min(w, h)
    func filter(_ name: String, _ input: CIImage, _ params: [String: Any] = [:]) -> CIImage {
      var p = params
      p[kCIInputImageKey] = input
      return CIFilter(name: name, parameters: p)?.outputImage ?? input
    }
    /// Red moved left and blue moved right by [d] pixels.
    func split(_ src: CIImage, _ d: Double) -> CIImage {
      func channel(_ dx: Double, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CIImage {
        filter("CIColorMatrix", src.clampedToExtent().transformed(by: CGAffineTransform(translationX: dx, y: 0)).cropped(to: frame), [
          "inputRVector": CIVector(x: r, y: 0, z: 0, w: 0),
          "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0),
        ])
      }
      let red = channel(-d, 1, 0, 0), green = channel(0, 0, 1, 0), blue = channel(d, 0, 0, 1)
      let rg = filter("CIMaximumCompositing", red, [kCIInputBackgroundImageKey: green])
      return filter("CIMaximumCompositing", blue, [kCIInputBackgroundImageKey: rg]).cropped(to: frame)
    }
    /// Grey noise that changes every frame, mixed in with weight [k]; grains of [cell] pixels.
    func grain(_ src: CIImage, _ k: Double, _ cell: Double) -> CIImage {
      guard let random = CIFilter(name: "CIRandomGenerator")?.outputImage else { return src }
      let jump = CGAffineTransform(translationX: -CGFloat(Int(t * 7.919) % 997), y: -CGFloat(Int(t * 3.571) % 991))
      let noise = filter("CIColorMatrix", random.transformed(by: jump).transformed(by: CGAffineTransform(scaleX: cell, y: cell)), [
        "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
        "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: k),
      ]).cropped(to: frame)
      return noise.composited(over: src).cropped(to: frame)
    }
    switch fx {
    case "glitch":
      return split(img, max(1, (a * 0.02 * w).rounded()))
    case "vhs":
      var out = split(img, max(1, (0.003 * w).rounded()))
      out = filter("CIColorControls", out, [kCIInputSaturationKey: 0.8])
      // Scan lines, counted from the top: the first half of every period is darker.
      let period = max(2, 2 * (2 * short / 1080).rounded())
      let dark = 1 - (0.15 + 0.3 * a)
      if let stripes = CIFilter(name: "CIStripesGenerator", parameters: [
        kCIInputCenterKey: CIVector(x: 0, y: 0),
        "inputColor0": CIColor(red: dark, green: dark, blue: dark),
        "inputColor1": CIColor(red: 1, green: 1, blue: 1),
        kCIInputWidthKey: period / 2, kCIInputSharpnessKey: 1,
      ])?.outputImage {
        // The generator draws upright stripes from x = 0: turned, they run down from the top edge.
        let lines = stripes.transformed(by: CGAffineTransform(rotationAngle: -.pi / 2))
          .transformed(by: CGAffineTransform(translationX: 0, y: h)).cropped(to: frame)
        out = filter("CIMultiplyCompositing", lines, [kCIInputBackgroundImageKey: out]).cropped(to: frame)
      }
      return grain(out, 0.06, 2)
    case "grain":
      return grain(img, a * 0.35, max(1, short / 720))
    case "poster":
      return filter("CIColorPosterize", img, ["inputLevels": (8 - 5 * a).rounded()]).cropped(to: frame)
    case "sketch":
      let grey = filter("CIColorControls", img, [kCIInputSaturationKey: 0])
      let edges = filter("CIEdges", grey.clampedToExtent(), [kCIInputIntensityKey: 2 + 8 * a]).cropped(to: frame)
      // Edges come out without full opacity in places: put them on black before inverting.
      let solid = edges.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: frame))
      return filter("CIColorInvert", solid).cropped(to: frame)
    case "negative":
      return filter("CIColorInvert", img).cropped(to: frame)
    case "mirror":
      let left = img.cropped(to: CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
      let flipped = left.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: size.width, ty: 0))
      return flipped.composited(over: img).cropped(to: frame)
    default:
      return img
    }
  }

  /// A transition's effect on the top layer: (moved / scaled picture, opacity).
  static func transition(_ img: CIImage, _ tr: TransitionSpec, _ t: Double, _ size: CGSize) -> (CIImage, Double) {
    let p = ease(tr.window.progress(t))
    let outgoing = tr.fromLayer == 0
    func moved(_ dx: Double, _ dy: Double) -> CIImage { img.transformed(by: CGAffineTransform(translationX: dx, y: dy)) }
    switch tr.type {
    case "slideLeft": return (moved(outgoing ? -p * size.width : (1 - p) * size.width, 0), 1)
    case "slideRight": return (moved(outgoing ? p * size.width : -(1 - p) * size.width, 0), 1)
    case "slideUp": return (moved(0, outgoing ? p * size.height : -(1 - p) * size.height), 1)
    case "zoom":
      let s = outgoing ? 1 + 0.6 * p : 0.6 + 0.4 * p
      let cx = size.width / 2, cy = size.height / 2
      let m = CGAffineTransform(translationX: -cx, y: -cy).concatenating(CGAffineTransform(scaleX: s, y: s))
        .concatenating(CGAffineTransform(translationX: cx, y: cy))
      return (img.transformed(by: m), outgoing ? 1 - p : p)
    case "black", "white": return (img, (outgoing == (p < 0.5)) ? 1 : 0)
    default: return (img, outgoing ? 1 - p : p)  // dissolve
    }
  }

  /// A picture-in-picture layer: oriented, cropped to its box, placed at its centre.
  static func overlay(_ src: CIImage, _ o: PlacedOverlay, _ size: CGSize) -> CIImage {
    let img = orient(src, transform: o.transform, extra: 0, flip: false)
    let box = CGSize(width: o.spec.w, height: o.spec.h)
    let fitted = place(img, in: box, fill: true).cropped(to: CGRect(origin: .zero, size: box))
    let cx = o.spec.x * size.width, cy = (1 - o.spec.y) * size.height
    return fitted.transformed(by: CGAffineTransform(translationX: cx - box.width / 2, y: cy - box.height / 2))
  }

  /// Applies the track's display rotation, the user's clockwise rotation and a mirror flip.
  static func orient(_ img: CIImage, transform: CGAffineTransform, extra: Int, flip: Bool) -> CIImage {
    let deg = ((Media.rotation(transform) + extra) % 360 + 360) % 360
    let o: CGImagePropertyOrientation
    switch deg {
    case 90: o = .right
    case 180: o = .down
    case 270: o = .left
    default: o = .up
    }
    var r = img.oriented(o)
    r = r.transformed(by: CGAffineTransform(translationX: -r.extent.origin.x, y: -r.extent.origin.y))
    if flip {
      r = r.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -r.extent.width, y: 0))
    }
    return r
  }

  /// Brightness / contrast / saturation / warmth, with the same maths as Media3's effects.
  static func adjust(_ img: CIImage, _ s: SegSpec) -> CIImage {
    var out = img
    if s.brightness != 0 || s.contrast != 0 || s.saturation != 0 {
      let c = max(-1, min(1, s.contrast))
      out = CIFilter(name: "CIColorControls", parameters: [
        kCIInputImageKey: out,
        kCIInputBrightnessKey: max(-1, min(1, s.brightness)),
        kCIInputContrastKey: (1 + c) / (1.0001 - c),
        kCIInputSaturationKey: max(0, 1 + s.saturation),
      ])?.outputImage ?? out
    }
    if s.warmth != 0 {
      let k = max(-1, min(1, s.warmth)) * 0.15
      out = CIFilter(name: "CIColorMatrix", parameters: [
        kCIInputImageKey: out,
        "inputRVector": CIVector(x: 1 + k, y: 0, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: 1 - k, w: 0),
      ])?.outputImage ?? out
    }
    return out
  }

  /// Scales the picture to fit (bars) or fill (crop) a box of [size], centred.
  static func place(_ img: CIImage, in size: CGSize, fill: Bool) -> CIImage {
    let e = img.extent
    guard e.width > 0, e.height > 0 else { return img }
    let sx = size.width / e.width, sy = size.height / e.height
    let k = fill ? max(sx, sy) : min(sx, sy)
    let w = e.width * k, h = e.height * k
    return img
      .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
      .transformed(by: CGAffineTransform(scaleX: k, y: k))
      .transformed(by: CGAffineTransform(translationX: (size.width - w) / 2, y: (size.height - h) / 2))
  }
}
