import AVFoundation
import Flutter
import QuartzCore

/// Plays the edit with AVPlayer and hands frames to a Flutter texture. It plays the same
/// composition the exporter writes (text is drawn by Flutter on top).
final class Preview: NSObject, FlutterTexture {
  private let textures: FlutterTextureRegistry
  private let emit: ([String: Any]) -> Void
  private(set) var textureId: Int64 = 0
  private let player = AVPlayer()
  private var output: AVPlayerItemVideoOutput?
  private var latest: CVPixelBuffer?
  private var link: CADisplayLink?
  private var timeObserver: Any?
  private var statusObservation: NSKeyValueObservation?
  private var endObserver: NSObjectProtocol?
  private var generation = 0
  private let buildQueue = DispatchQueue(label: "lossless-studio.preview-build")

  init(textures: FlutterTextureRegistry, emit: @escaping ([String: Any]) -> Void) {
    self.textures = textures
    self.emit = emit
    super.init()
    textureId = textures.register(self)
    player.actionAtItemEnd = .pause
    timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) {
      [weak self] t in
      guard let self else { return }
      self.emit(["type": "position", "ms": toMs(t), "playing": self.player.timeControlStatus == .playing])
    }
    let l = CADisplayLink(target: self, selector: #selector(tick))
    l.add(to: .main, forMode: .common)
    link = l
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    guard let b = latest else { return nil }
    return Unmanaged.passRetained(b)
  }

  @objc private func tick() {
    guard let out = output else { return }
    let t = out.itemTime(forHostTime: CACurrentMediaTime())
    if out.hasNewPixelBuffer(forItemTime: t), let pb = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
      latest = pb
      textures.textureFrameAvailable(textureId)
    }
  }

  /// Shows [spec] at [positionMs]. The composition is built off the main thread.
  func setProject(_ spec: ProjectSpec, width: Int, height: Int, positionMs: Int64, play: Bool) {
    generation += 1
    let gen = generation
    if spec.segments.isEmpty {
      player.pause()
      return
    }
    buildQueue.async { [weak self] in
      let built: BuiltEdit
      do {
        built = try Composer.build(spec, renderSize: CGSize(width: width, height: height), texts: [])
      } catch {
        DispatchQueue.main.async { self?.emit(["type": "error", "message": error.localizedDescription]) }
        return
      }
      DispatchQueue.main.async {
        guard let self, gen == self.generation else { return }
        self.apply(built, positionMs: positionMs, play: play)
      }
    }
  }

  private func apply(_ built: BuiltEdit, positionMs: Int64, play: Bool) {
    let item = AVPlayerItem(asset: built.composition)
    item.videoComposition = built.videoComposition
    item.audioMix = built.audioMix
    item.audioTimePitchAlgorithm = .spectral
    let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
    ])
    item.add(out)
    output = out

    statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
      DispatchQueue.main.async {
        guard let self else { return }
        switch item.status {
        case .readyToPlay:
          self.emit(["type": "ready", "durationMs": toMs(item.duration)])
        case .failed:
          self.emit(["type": "error", "message": item.error?.localizedDescription ?? "Playback failed"])
        default:
          break
        }
      }
    }
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
    ) { [weak self] _ in self?.emit(["type": "ended"]) }

    player.replaceCurrentItem(with: item)
    let maxMs = max(0, toMs(built.duration) - 1)
    player.seek(to: ms(min(max(0, positionMs), maxMs)), toleranceBefore: .zero, toleranceAfter: .zero)
    if play { player.play() } else { player.pause() }
  }

  func play() {
    if let item = player.currentItem, CMTimeCompare(item.currentTime(), CMTimeSubtract(item.duration, ms(50))) >= 0 {
      player.seek(to: .zero)
    }
    player.play()
  }

  func pause() { player.pause() }

  func setVolume(_ v: Float) { player.volume = v }

  func seek(_ positionMs: Int64, done: @escaping () -> Void) {
    player.seek(to: ms(max(0, positionMs)), toleranceBefore: .zero, toleranceAfter: .zero) { _ in done() }
  }

  func dispose() {
    link?.invalidate()
    link = nil
    if let timeObserver { player.removeTimeObserver(timeObserver) }
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    player.replaceCurrentItem(with: nil)
    textures.unregisterTexture(textureId)
  }
}
