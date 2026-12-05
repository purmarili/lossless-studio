import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Turns an animated GIF into a normal video clip (H.264, no sound) when it is added, so the
/// editor can trim it, change its speed or use it as picture-in-picture like any other clip.
/// The frames keep their own timing. Transparent areas become black.
enum GifVideo {
  /// The shortest clip that is made: a shorter animation is repeated until it is this long.
  private static let minSeconds = 1.0

  /// Output size for a GIF of [w] x [h]: the same size with even numbers. Very small GIFs are
  /// enlarged by a whole factor (video encoders refuse tiny pictures), huge ones are reduced.
  static func outputSize(_ w: Int, _ h: Int) -> (Int, Int) {
    var k = 1.0
    let long = Double(max(w, h)), short = Double(max(1, min(w, h)))
    if long > 1920 {
      k = 1920 / long
    } else if short < 240 {
      k = min((240 / short).rounded(.up), max(1, (1920 / long).rounded(.down)))
    }
    func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
    return (even(Double(w) * k), even(Double(h) * k))
  }

  /// Seconds the frame at [index] stays on screen.
  private static func delay(_ src: CGImageSource, _ index: Int) -> Double {
    let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any]
    let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
    let d = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
    return d < 0.011 ? 0.1 : d   // as browsers do: "no delay" means a tenth of a second
  }

  /// Writes [file] as a video to [out]. Returns false when [file] is not an animated GIF.
  static func convert(_ file: URL, to out: URL) throws -> Bool {
    guard let src = CGImageSourceCreateWithURL(file as CFURL, nil),
      let type = CGImageSourceGetType(src) as String?, type == UTType.gif.identifier
    else { return false }
    let count = CGImageSourceGetCount(src)
    guard count > 1, let first = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return false }
    let delays = (0..<count).map { delay(src, $0) }
    let length = delays.reduce(0, +)
    let loops = length >= minSeconds ? 1 : Int((minSeconds / length).rounded(.up))
    let (w, h) = outputSize(first.width, first.height)
    let fps = Double(count) / length

    try? FileManager.default.removeItem(at: out)
    let writer = try AVAssetWriter(outputURL: out, fileType: .mov)
    let bitrate = min(20_000_000, max(1_000_000, Int(Double(w * h) * min(fps, 30) * 0.2)))
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: w,
      AVVideoHeightKey: h,
      AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate],
    ])
    input.expectsMediaDataInRealTime = false
    let attributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: w,
      kCVPixelBufferHeightKey as String: h,
      kCVPixelBufferCGImageCompatibilityKey as String: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? EngineError("Could not convert the GIF") }
    writer.startSession(atSourceTime: .zero)

    let enlarged = w > first.width
    var time = 0.0
    for _ in 0..<loops {
      for i in 0..<count {
        try autoreleasepool {
          guard let frame = i == 0 ? first : CGImageSourceCreateImageAtIndex(src, i, nil) else { return }
          var buffer: CVPixelBuffer?
          CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
          guard let pb = buffer else { throw EngineError("Could not convert the GIF") }
          CVPixelBufferLockBaseAddress(pb, [])
          if let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
          {
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.interpolationQuality = enlarged ? .none : .high   // enlarged pixels stay crisp
            ctx.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))
          }
          CVPixelBufferUnlockBaseAddress(pb, [])
          while !input.isReadyForMoreMediaData { usleep(2000) }
          if !adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue((time * 1000).rounded()), timescale: 1000)) {
            throw writer.error ?? EngineError("Could not convert the GIF")
          }
        }
        time += delays[i]
      }
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: CMTimeValue((time * 1000).rounded()), timescale: 1000))
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    if writer.status != .completed { throw writer.error ?? EngineError("Could not convert the GIF") }
    return true
  }
}
