import AVFoundation
import Flutter
import Photos
import UIKit
import UniformTypeIdentifiers

// Time helpers (milliseconds <-> CMTime).
func ms(_ v: Int64) -> CMTime { CMTime(value: v, timescale: 1000) }
func toMs(_ t: CMTime) -> Int64 {
  guard t.isValid, t.isNumeric else { return 0 }
  return Int64((CMTimeGetSeconds(t) * 1000).rounded())
}

/// A value shared with a callback that runs on another thread (the caller does the locking
/// or waits for the callback before reading it).
final class Box<T>: @unchecked Sendable {
  var value: T
  init(_ value: T) { self.value = value }
}

struct EngineError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

/// Picked media is copied into the app (Documents/media) because iOS only lends picker files
/// for the duration of a callback. The copy is byte-for-byte, so quality is untouched. Projects
/// refer to it as "lsmedia:<file name>", which survives app updates (the container path changes).
enum Media {
  static let scheme = "lsmedia:"

  static var mediaDir: URL {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let dir = docs.appendingPathComponent("media", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  static var exportDir: URL {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let dir = docs.appendingPathComponent("exports", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  static func url(_ uri: String) -> URL {
    if uri.hasPrefix(scheme) {
      return mediaDir.appendingPathComponent(String(uri.dropFirst(scheme.count)))
    }
    if let u = URL(string: uri), u.scheme != nil { return u }
    return URL(fileURLWithPath: uri)
  }

  // MARK: Import

  /// Copies a picked file into the app and returns its probe map. Photos are also turned into
  /// a 60-second still video so the editor can treat them exactly like clips, and animated GIFs
  /// into a video of their own length.
  static func importFile(_ src: URL, isImage: Bool, name: String?) throws -> [String: Any] {
    let ext = src.pathExtension.isEmpty ? (isImage ? "jpg" : "mov") : src.pathExtension.lowercased()
    let id = UUID().uuidString
    let copy = mediaDir.appendingPathComponent("\(id).\(ext)")
    try FileManager.default.copyItem(at: src, to: copy)
    let display = name.map { $0.contains(".") ? $0 : "\($0).\(ext)" } ?? src.lastPathComponent
    if !isImage {
      return try probe(uri: scheme + copy.lastPathComponent, name: display)
    }
    // An animated GIF becomes a normal clip (see GifVideo); a GIF with one picture stays a photo.
    let gif = mediaDir.appendingPathComponent("\(id)_gif.mov")
    if try GifVideo.convert(copy, to: gif) {
      try? FileManager.default.removeItem(at: copy)
      return try probe(uri: scheme + gif.lastPathComponent, name: display)
    }
    guard let image = UIImage(contentsOfFile: copy.path) else { throw EngineError("Could not read the photo") }
    let video = mediaDir.appendingPathComponent("\(id)_photo.mov")
    let size = try makePhotoVideo(image, to: video)
    try? FileManager.default.removeItem(at: copy)
    return [
      "uri": scheme + video.lastPathComponent, "name": display, "kind": "image", "durationMs": 0,
      "width": Int(size.width), "height": Int(size.height), "rotation": 0, "hasAudio": false,
      "videoMime": NSNull(), "audioMime": NSNull(), "sampleRate": 0, "channels": 0, "fps": 30.0,
      "hdr": false, "bitrate": 0,
    ]
  }

  static func importAudio(_ src: URL) throws -> [String: Any] {
    let ext = src.pathExtension.isEmpty ? "m4a" : src.pathExtension.lowercased()
    let copy = mediaDir.appendingPathComponent("\(UUID().uuidString).\(ext)")
    try FileManager.default.copyItem(at: src, to: copy)
    return try probe(uri: scheme + copy.lastPathComponent, name: src.lastPathComponent)
  }

  /// Encodes [image] as a still H.264 movie: one frame per second for 60 seconds (tiny and fast).
  static func makePhotoVideo(_ image: UIImage, to url: URL) throws -> CGSize {
    let maxSide: CGFloat = 2160
    var w = image.size.width * image.scale, h = image.size.height * image.scale
    let k = min(1, maxSide / max(w, h))
    w = (w * k / 2).rounded() * 2
    h = (h * k / 2).rounded() * 2
    let size = CGSize(width: w, height: h)

    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: Int(w),
      AVVideoHeightKey: Int(h),
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: Int(w),
      kCVPixelBufferHeightKey as String: Int(h),
    ])
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? EngineError("Could not convert the photo") }
    writer.startSession(atSourceTime: .zero)

    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(kCFAllocatorDefault, Int(w), Int(h), kCVPixelFormatType_32BGRA, [
      kCVPixelBufferCGImageCompatibilityKey as String: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
    ] as CFDictionary, &buffer)
    guard let pb = buffer else { throw EngineError("Could not convert the photo") }
    CVPixelBufferLockBaseAddress(pb, [])
    if let ctx = CGContext(
      data: CVPixelBufferGetBaseAddress(pb), width: Int(w), height: Int(h), bitsPerComponent: 8,
      bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    {
      // UIKit drawing applies the photo's EXIF orientation.
      UIGraphicsPushContext(ctx)
      ctx.translateBy(x: 0, y: h)
      ctx.scaleBy(x: 1, y: -1)
      image.draw(in: CGRect(origin: .zero, size: size))
      UIGraphicsPopContext()
    }
    CVPixelBufferUnlockBaseAddress(pb, [])

    for second in 0...60 {
      while !input.isReadyForMoreMediaData { usleep(2000) }
      adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(second), timescale: 1))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: 60, timescale: 1))
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    if writer.status != .completed { throw writer.error ?? EngineError("Could not convert the photo") }
    return size
  }

  // MARK: Probe

  static func fourCC(_ v: FourCharCode) -> String {
    let bytes = [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)]
    return String(bytes: bytes, encoding: .ascii) ?? "????"
  }

  static func videoMime(_ code: String) -> String {
    switch code {
    case "avc1", "avc3": return "video/avc"
    case "hvc1", "hev1": return "video/hevc"
    case "dvh1", "dvhe": return "video/dolby-vision"
    case "apcn", "apch", "apcs", "apco", "ap4h", "ap4x": return "video/prores"
    default: return "video/\(code)"
    }
  }

  /// Rotation (degrees clockwise) that the track's preferredTransform applies for display.
  static func rotation(_ t: CGAffineTransform) -> Int {
    let deg = Int((atan2(t.b, t.a) * 180 / .pi).rounded())
    return ((deg % 360) + 360) % 360
  }

  static func probe(uri: String, name: String) throws -> [String: Any] {
    let asset = AVURLAsset(url: url(uri))
    let duration = toMs(asset.duration)
    let v = asset.tracks(withMediaType: .video).first
    let a = asset.tracks(withMediaType: .audio).first
    if v == nil && a == nil { throw EngineError("No video or sound in \(name)") }
    var info: [String: Any] = [
      "uri": uri, "name": name, "kind": v == nil ? "audio" : "video", "durationMs": duration,
      "width": 0, "height": 0, "rotation": 0, "hasAudio": a != nil, "videoMime": NSNull(),
      "audioMime": NSNull(), "sampleRate": 0, "channels": 0, "fps": 30.0, "hdr": false,
      "bitrate": Int(v?.estimatedDataRate ?? 0),
    ]
    if let v {
      let rot = rotation(v.preferredTransform)
      let n = v.naturalSize
      let swap = rot == 90 || rot == 270
      info["width"] = Int(swap ? n.height : n.width)
      info["height"] = Int(swap ? n.width : n.height)
      info["rotation"] = rot
      info["fps"] = Double(v.nominalFrameRate > 0 ? v.nominalFrameRate : 30)
      if let fd = v.formatDescriptions.first {
        let desc = fd as! CMFormatDescription
        info["videoMime"] = videoMime(fourCC(CMFormatDescriptionGetMediaSubType(desc)))
        if let tf = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String {
          info["hdr"] = tf == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
            || tf == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
        }
      }
    }
    if let a, let fd = a.formatDescriptions.first {
      let desc = fd as! CMAudioFormatDescription
      if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
        info["sampleRate"] = Int(asbd.mSampleRate)
        info["channels"] = Int(asbd.mChannelsPerFrame)
        info["audioMime"] = asbd.mFormatID == kAudioFormatMPEG4AAC ? "audio/mp4a-latm" : "audio/\(fourCC(asbd.mFormatID))"
      }
    }
    return info
  }

  // MARK: Thumbnails

  /// One at a time: several decoders at once (next to the preview player's) make frames fail.
  private static let thumbQueue = DispatchQueue(label: "lossless-studio.thumbnails", qos: .userInitiated)

  static func thumbnails(uri: String, image: Bool, timesMs: [Int64], maxW: Int, maxH: Int) -> [Any] {
    thumbQueue.sync { () -> [Any] in
      let asset = AVURLAsset(url: url(uri))
      let gen = AVAssetImageGenerator(asset: asset)
      gen.appliesPreferredTrackTransform = true
      gen.maximumSize = CGSize(width: maxW, height: maxH)
      // The last frames of a clip cannot always be decoded: stay a little before the end.
      let lastMs = max(0, toMs(asset.duration) - 100)

      func frame(_ t: Int64) -> Any {
        let at = ms(min(max(0, t), lastMs))
        // A nearby frame is fine for a filmstrip and much faster; if that fails, take any frame.
        gen.requestedTimeToleranceBefore = CMTime(value: 300, timescale: 1000)
        gen.requestedTimeToleranceAfter = CMTime(value: 300, timescale: 1000)
        var cg = try? gen.copyCGImage(at: at, actualTime: nil)
        if cg == nil {
          gen.requestedTimeToleranceBefore = .positiveInfinity
          gen.requestedTimeToleranceAfter = .positiveInfinity
          cg = try? gen.copyCGImage(at: at, actualTime: nil)
        }
        guard let cg, let jpg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.8) else { return NSNull() }
        return FlutterStandardTypedData(bytes: jpg)
      }

      // A photo is stored as a still video (see importFile): one frame serves every time.
      if image {
        var one = frame(0)
        if one is NSNull { one = stillImage(uri: uri, maxSide: max(maxW, maxH)) }
        return Array(repeating: one, count: timesMs.count)
      }
      return timesMs.map { frame($0) }
    }
  }

  /// Thumbnail of a plain image file (not what importFile makes, but cheap to support).
  private static func stillImage(uri: String, maxSide: Int) -> Any {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,   // respect the photo's rotation
      kCGImageSourceThumbnailMaxPixelSize: maxSide,
    ]
    guard let src = CGImageSourceCreateWithURL(url(uri) as CFURL, nil),
      let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
      let jpg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.8)
    else { return NSNull() }
    return FlutterStandardTypedData(bytes: jpg)
  }

  /// Deletes imported media that no project uses any more.
  static func cleanup(keep: Set<String>) {
    let names = Set(keep.filter { $0.hasPrefix(scheme) }.map { String($0.dropFirst(scheme.count)) })
    let files = (try? FileManager.default.contentsOfDirectory(atPath: mediaDir.path)) ?? []
    let dayAgo = Date().addingTimeInterval(-24 * 3600)
    for f in files where !names.contains(f) {
      let u = mediaDir.appendingPathComponent(f)
      let modified = (try? FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate]) as? Date
      if let modified, modified < dayAgo { try? FileManager.default.removeItem(at: u) }
    }
  }

  // MARK: Photos

  static func saveToPhotos(_ file: URL, completion: @escaping (Error?) -> Void) {
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      guard status == .authorized || status == .limited else {
        completion(EngineError("Allow Lossless Studio to add videos in Settings › Privacy › Photos."))
        return
      }
      PHPhotoLibrary.shared().performChanges({
        let request = PHAssetCreationRequest.forAsset()
        request.addResource(with: .video, fileURL: file, options: nil)
      }) { ok, error in
        completion(ok ? nil : (error ?? EngineError("Could not save to Photos")))
      }
    }
  }
}
