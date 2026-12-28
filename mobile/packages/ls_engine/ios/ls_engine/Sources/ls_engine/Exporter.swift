import AVFoundation
import UIKit

/// Writes the edit to a file and saves it to Photos.
/// Lossless edits use AVAssetExportPresetPassthrough (no re-encoding); everything else is
/// re-encoded by the hardware encoder at the highest quality preset.
///
/// iOS stops an export when the app leaves the screen (the picture is drawn on the graphics
/// chip, which only the app on screen may use). Such an export is not reported as failed: it
/// starts again by itself when the user comes back.
final class Exporter {
  private let spec: ProjectSpec
  private let name: String
  /// The video is only a step (a GIF is made from it): it is not saved to Photos.
  private let toFile: Bool
  private let emit: ([String: Any]) -> Void
  private var session: AVAssetExportSession?
  private var timer: Timer?
  private var cancelled = false
  private var restarts = 0
  private var leftScreen = false   // the app went to the background during this try
  private var observer: NSObjectProtocol?
  private static let maxRestarts = 3

  init(spec: ProjectSpec, name: String, toFile: Bool = false, emit: @escaping ([String: Any]) -> Void) {
    self.spec = spec
    self.name = name
    self.toFile = toFile
    self.emit = emit
    observer = NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.leftScreen = true }
  }

  deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }

  func start() {
    leftScreen = false
    DispatchQueue.global(qos: .userInitiated).async { [self] in
      // Keep only the newest export (it backs the Share / Play buttons).
      let dir = Media.exportDir
      for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
        try? FileManager.default.removeItem(at: f)
      }
      let (mode, _) = Planner.plan(spec)
      if mode == "copy" {
        runCopy()
      } else {
        runEncode()
      }
    }
  }

  func cancel() {
    cancelled = true
    session?.cancelExport()
    DispatchQueue.main.async { self.timer?.invalidate() }
  }

  private func outputURL(_ type: AVFileType) -> URL {
    let base = (name as NSString).deletingPathExtension
    let ext = type == .mp4 ? "mp4" : "mov"
    return Media.exportDir.appendingPathComponent("\(base).\(ext)")
  }

  private func runCopy() {
    do {
      let comp = try Composer.buildCopy(spec)
      guard let s = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
        return runEncode()
      }
      // MP4 plays everywhere; keep MOV when the codecs need it (e.g. ProRes, PCM sound).
      s.outputFileType = s.supportedFileTypes.contains(.mp4) ? .mp4 : .mov
      run(s, how: "lossless", fallback: true)
    } catch {
      runEncode()
    }
  }

  private func runEncode() {
    do {
      let texts = spec.texts.compactMap { TextOverlay($0) }
      let built = try Composer.build(spec, renderSize: CGSize(width: spec.width, height: spec.height), texts: texts)
      let hevc = spec.segments.contains { s in
        guard let info = try? Media.probe(uri: s.uri, name: "") else { return false }
        return (info["videoMime"] as? String)?.contains("hevc") == true || info["hdr"] as? Bool == true
      }
      let preset = hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
      guard let s = AVAssetExportSession(asset: built.composition, presetName: preset) else {
        throw EngineError("This iPhone cannot export this video")
      }
      s.videoComposition = built.videoComposition
      s.audioMix = built.audioMix
      s.audioTimePitchAlgorithm = .spectral
      s.outputFileType = s.supportedFileTypes.contains(.mp4) ? .mp4 : .mov
      s.shouldOptimizeForNetworkUse = true
      if spec.bitrate > 0 {
        // The preset chooses the bit rate itself; a size limit is the way to hold it down
        // (quality "Smaller file", "Balanced" or a custom limit in the export sheet).
        let seconds = Double(spec.durationMs) / 1000
        s.fileLengthLimit = max(200_000, Int64(Double(spec.bitrate + 192_000) / 8 * seconds))
      }
      run(s, how: "encoded", fallback: false)
    } catch {
      fail(error.localizedDescription)
    }
  }

  private func run(_ s: AVAssetExportSession, how: String, fallback: Bool) {
    guard !cancelled else { return }
    let url = outputURL(s.outputFileType ?? .mp4)
    try? FileManager.default.removeItem(at: url)
    s.outputURL = url
    session = s
    DispatchQueue.main.async {
      self.timer?.invalidate()
      self.timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
        guard let self, let s = self.session else { return }
        self.emit(["type": "exportProgress", "progress": Double(s.progress)])
      }
    }
    s.exportAsynchronously { [self] in
      DispatchQueue.main.async { self.timer?.invalidate() }
      if cancelled { return }
      switch s.status {
      case .completed:
        if toFile {
          send(["type": "exportDone", "uri": url.absoluteString, "how": how])
          return
        }
        Media.saveToPhotos(url) { error in
          if let error {
            self.fail(Self.outOfSpace(error as NSError)
              ? "Not enough free storage on this iPhone to save the video to Photos. Free up some space and export again."
              : error.localizedDescription)
          } else {
            self.send(["type": "exportDone", "uri": url.absoluteString, "how": how])
          }
        }
      default:
        let error = s.error as NSError?
        try? FileManager.default.removeItem(at: url)
        DispatchQueue.main.async { self.failed(error, fallback: fallback) }
      }
    }
  }

  /// Decides what a failed try means. Runs on the main thread.
  private func failed(_ error: NSError?, fallback: Bool) {
    if cancelled { return }
    if Self.outOfSpace(error) {
      fail("Not enough free storage on this iPhone for the video. Free up some space and export again.")
    } else if leftScreen || UIApplication.shared.applicationState == .background || Self.interrupted(error) {
      guard restarts < Self.maxRestarts else {
        fail("The export was interrupted \(restarts + 1) times because the app left the screen. "
          + "Keep Lossless Studio open until the export has finished.")
        return
      }
      restarts += 1
      emit(["type": "exportWaiting"])
      whenActive { [self] in
        if cancelled { return }
        emit(["type": "exportProgress", "progress": 0.0, "restarted": true])
        start()
      }
    } else if fallback {
      DispatchQueue.global(qos: .userInitiated).async { self.runEncode() }   // the copy was refused: re-encode
    } else {
      fail(Self.describe(error))
    }
  }

  /// Runs [block] on the main thread as soon as the app is on screen.
  private func whenActive(_ block: @escaping () -> Void) {
    if UIApplication.shared.applicationState == .active { return block() }
    let token = Box<NSObjectProtocol?>(nil)
    token.value = NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in
      if let t = token.value { NotificationCenter.default.removeObserver(t) }
      token.value = nil
      block()
    }
  }

  /// The error and the errors it wraps.
  private static func chain(_ error: NSError?) -> [NSError] {
    var all: [NSError] = []
    var next = error
    while let e = next, all.count < 5 {
      all.append(e)
      next = e.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return all
  }

  static func outOfSpace(_ error: NSError?) -> Bool {
    chain(error).contains { e in
      (e.domain == AVFoundationErrorDomain && e.code == AVError.Code.diskFull.rawValue)
        || (e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError)
        || (e.domain == NSPOSIXErrorDomain && e.code == 28)
    }
  }

  private static func interrupted(_ error: NSError?) -> Bool {
    let codes: Set<Int> = [
      AVError.Code.operationInterrupted.rawValue, AVError.Code.sessionWasInterrupted.rawValue,
      AVError.Code.mediaServicesWereReset.rawValue,
    ]
    return chain(error).contains { $0.domain == AVFoundationErrorDomain && codes.contains($0.code) }
  }

  /// The system's message with its reason and code, so a report says what really happened.
  private static func describe(_ error: NSError?) -> String {
    guard let error else { return "Export failed" }
    var text = error.localizedDescription
    if let reason = error.localizedFailureReason, !text.contains(reason) { text += " \(reason)" }
    let codes = chain(error).map { "\($0.domain) \($0.code)" }.joined(separator: ", ")
    return "\(text) (\(codes))"
  }

  private func fail(_ message: String) {
    send(["type": "exportError", "message": message])
  }

  private func send(_ event: [String: Any]) {
    DispatchQueue.main.async { self.emit(event) }
  }
}
