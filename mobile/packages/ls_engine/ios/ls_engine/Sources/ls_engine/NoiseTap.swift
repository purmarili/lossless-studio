import AVFoundation
import MediaToolbox
import rnnoise

/// Speech noise reduction (RNNoise, the same code as Android) applied to one audio track of the
/// composition through an MTAudioProcessingTap. [windows] are timeline ranges (ms) with their
/// strength 0...1; outside them the sound passes through. RNNoise works at 48 kHz; other rates
/// pass through unchanged.
final class NoiseTapContext {
  let windows: [(start: Int64, end: Int64, amount: Float)]
  var states: [OpaquePointer] = []
  var pending: [[Float]] = []
  var fill = 0
  var sampleRate: Double = 0
  var channels = 0

  init(windows: [(start: Int64, end: Int64, amount: Float)]) {
    self.windows = windows
  }

  deinit {
    for s in states { rnnoise_destroy(s) }
  }

  func amount(atMs ms: Double) -> Float {
    windows.first { ms >= Double($0.start) && ms < Double($0.end) }?.amount ?? 0
  }

  func prepare(channels: Int, sampleRate: Double) {
    for s in states { rnnoise_destroy(s) }
    states = (0..<channels).compactMap { _ in rnnoise_create(nil) }
    pending = Array(repeating: Array(repeating: 0, count: 480), count: channels)
    fill = 0
    self.channels = channels
    self.sampleRate = sampleRate
  }
}

enum NoiseTap {
  /// Creates the tap; nil when nothing on this track asks for noise reduction.
  static func make(windows: [(start: Int64, end: Int64, amount: Float)]) -> MTAudioProcessingTap? {
    guard windows.contains(where: { $0.amount > 0 }) else { return nil }
    let ctx = NoiseTapContext(windows: windows)
    var callbacks = MTAudioProcessingTapCallbacks(
      version: kMTAudioProcessingTapCallbacksVersion_0,
      clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(ctx).toOpaque()),
      init: { _, clientInfo, storageOut in
        storageOut.pointee = clientInfo
      },
      finalize: { tap in
        Unmanaged<NoiseTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
      },
      prepare: { tap, _, format in
        let ctx = Unmanaged<NoiseTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
        ctx.prepare(channels: Int(format.pointee.mChannelsPerFrame), sampleRate: format.pointee.mSampleRate)
      },
      unprepare: nil,
      process: { tap, numberFrames, _, bufferList, framesOut, flagsOut in
        var range = CMTimeRange()
        let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferList, flagsOut, &range, framesOut)
        guard status == noErr else { return }
        let ctx = Unmanaged<NoiseTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
        guard ctx.sampleRate == 48000, !ctx.states.isEmpty else { return }
        let startMs = range.start.isValid ? CMTimeGetSeconds(range.start) * 1000 : 0
        let amount = ctx.amount(atMs: startMs)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        let frames = Int(framesOut.pointee)
        // Canonical tap format: Float32, one buffer per channel. Output is delayed by one
        // 10 ms RNNoise frame, so the frame count never changes and sync is kept.
        let channels = min(ctx.channels, buffers.count)
        for f in 0..<frames {
          for c in 0..<channels {
            guard let data = buffers[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let input = data[f] * 32768
            data[f] = ctx.pending[c][ctx.fill] / 32768
            ctx.pending[c][ctx.fill] = input
          }
          ctx.fill += 1
          if ctx.fill == 480 {
            for c in 0..<channels {
              let raw = ctx.pending[c]
              var out = raw
              if amount > 0 {
                raw.withUnsafeBufferPointer { inp in
                  out.withUnsafeMutableBufferPointer { o in
                    _ = rnnoise_process_frame(ctx.states[c], o.baseAddress, inp.baseAddress)
                  }
                }
                for k in 0..<480 { out[k] = out[k] * amount + raw[k] * (1 - amount) }
              }
              ctx.pending[c] = out
            }
            ctx.fill = 0
          }
        }
      })
    var tap: MTAudioProcessingTap?
    let err = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
    if err != noErr {
      Unmanaged<NoiseTapContext>.fromOpaque(callbacks.clientInfo!).release()
      return nil
    }
    return tap
  }
}
