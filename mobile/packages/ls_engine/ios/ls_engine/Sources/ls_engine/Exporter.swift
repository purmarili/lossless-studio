import AVFoundation

/// Writes the edit to a file and saves it to Photos.
/// Lossless edits use AVAssetExportPresetPassthrough (no re-encoding); everything else is
/// re-encoded by the hardware encoder at the highest quality preset.
final class Exporter {
  private let spec: ProjectSpec
  private let name: String
  private let emit: ([String: Any]) -> Void
  private var session: AVAssetExportSession?
  private var timer: Timer?
  private var cancelled = false

  init(spec: ProjectSpec, name: String, emit: @escaping ([String: Any]) -> Void) {
    self.spec = spec
    self.name = name
    self.emit = emit
  }

  func start() {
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
      let overlays = spec.texts.compactMap { TextOverlay($0) }
      let built = try Composer.build(
        spec, renderSize: CGSize(width: spec.width, height: spec.height), overlays: overlays)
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
        Media.saveToPhotos(url) { error in
          if let error {
            self.fail(error.localizedDescription)
          } else {
            self.send(["type": "exportDone", "uri": url.absoluteString, "how": how])
          }
        }
      default:
        if fallback {
          runEncode()   // the copy was refused (unusual formats): re-encode instead
        } else {
          fail(s.error?.localizedDescription ?? "Export failed")
        }
      }
    }
  }

  private func fail(_ message: String) {
    send(["type": "exportError", "message": message])
  }

  private func send(_ event: [String: Any]) {
    DispatchQueue.main.async { self.emit(event) }
  }
}
