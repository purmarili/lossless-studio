import AVFoundation
import CoreImage

/// A text PNG (rendered by Flutter) shown between two output times, centred on (x, y).
final class TextOverlay {
  let image: CIImage
  let start: CMTime
  let end: CMTime
  let x: Double
  let y: Double
  let widthFrac: Double

  init?(_ t: TextSpec) {
    guard let img = CIImage(contentsOf: URL(fileURLWithPath: t.png)) else { return nil }
    image = img
    start = ms(t.startMs)
    end = ms(t.endMs)
    x = t.x
    y = t.y
    widthFrac = t.widthFrac
  }

  func isVisible(at time: CMTime) -> Bool {
    CMTimeCompare(time, start) >= 0 && CMTimeCompare(time, end) < 0
  }

  /// The overlay placed in a frame of [size] (Core Image's origin is bottom-left).
  func placed(in size: CGSize) -> CIImage {
    let e = image.extent
    let scale = widthFrac * size.width / e.width
    let w = e.width * scale, h = e.height * scale
    let tx = x * size.width - w / 2
    let ty = (1 - y) * size.height - h / 2
    return image
      .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
      .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
      .transformed(by: CGAffineTransform(translationX: tx, y: ty))
  }
}

/// One clip's stretch of the timeline, with everything the compositor needs to draw it.
final class LSInstruction: NSObject, AVVideoCompositionInstructionProtocol {
  let timeRange: CMTimeRange
  let enablePostProcessing: Bool = false
  let containsTweening: Bool = true
  let requiredSourceTrackIDs: [NSValue]?
  let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

  let trackID: CMPersistentTrackID
  let segment: SegSpec
  let transform: CGAffineTransform
  let overlays: [TextOverlay]

  init(timeRange: CMTimeRange, trackID: CMPersistentTrackID, segment: SegSpec, transform: CGAffineTransform,
       overlays: [TextOverlay]) {
    self.timeRange = timeRange
    self.trackID = trackID
    self.requiredSourceTrackIDs = [NSNumber(value: trackID)]
    self.segment = segment
    self.transform = transform
    self.overlays = overlays
  }
}

/// Draws each output frame with Core Image. Colour management is off so pixels pass through
/// unchanged unless an effect is applied (the same behaviour as the Android engine).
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
      let frameRect = CGRect(origin: .zero, size: size)
      var image = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: frameRect)
      if let src = request.sourceFrame(byTrackID: ins.trackID) {
        var clip = CIImage(cvPixelBuffer: src)
        clip = Self.orient(clip, transform: ins.transform, extra: ins.segment.rotate)
        clip = Self.adjust(clip, ins.segment)
        clip = Self.place(clip, in: size, fill: ins.segment.fill)
        image = clip.composited(over: image)
      }
      for t in ins.overlays where t.isVisible(at: request.compositionTime) {
        image = t.placed(in: size).composited(over: image)
      }
      context.render(image.cropped(to: frameRect), to: out, bounds: frameRect, colorSpace: nil)
      request.finish(withComposedVideoFrame: out)
    }
  }

  /// Applies the track's display rotation plus the user's clockwise rotation.
  static func orient(_ img: CIImage, transform: CGAffineTransform, extra: Int) -> CIImage {
    let deg = ((Media.rotation(transform) + extra) % 360 + 360) % 360
    let o: CGImagePropertyOrientation
    switch deg {
    case 90: o = .right
    case 180: o = .down
    case 270: o = .left
    default: o = .up
    }
    let r = img.oriented(o)
    return r.transformed(by: CGAffineTransform(translationX: -r.extent.origin.x, y: -r.extent.origin.y))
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

  /// Scales the clip to fit (bars) or fill (crop) the frame, centred.
  static func place(_ img: CIImage, in size: CGSize, fill: Bool) -> CIImage {
    let e = img.extent
    guard e.width > 0, e.height > 0 else { return img }
    let sx = size.width / e.width, sy = size.height / e.height
    let k = fill ? max(sx, sy) : min(sx, sy)
    let w = e.width * k, h = e.height * k
    return img
      .transformed(by: CGAffineTransform(scaleX: k, y: k))
      .transformed(by: CGAffineTransform(translationX: (size.width - w) / 2, y: (size.height - h) / 2))
  }
}
