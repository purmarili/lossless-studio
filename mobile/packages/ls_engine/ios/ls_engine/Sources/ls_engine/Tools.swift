import AVFoundation
import UIKit

/// The exact frame at a time, as a photo clip (a still video, like imported photos).
enum FreezeFrame {
  static func capture(uri: String, timeMs: Int64) throws -> [String: Any] {
    let gen = AVAssetImageGenerator(asset: AVURLAsset(url: Media.url(uri)))
    gen.appliesPreferredTrackTransform = true
    gen.requestedTimeToleranceBefore = .zero
    gen.requestedTimeToleranceAfter = .zero
    let cg = try gen.copyCGImage(at: ms(timeMs), actualTime: nil)
    let id = UUID().uuidString
    let video = Media.mediaDir.appendingPathComponent("\(id)_freeze.mov")
    let size = try Media.makePhotoVideo(UIImage(cgImage: cg), to: video)
    return [
      "uri": Media.scheme + video.lastPathComponent, "name": "Freeze frame.jpg", "kind": "image", "durationMs": 0,
      "width": Int(size.width), "height": Int(size.height), "rotation": 0, "hasAudio": false,
      "videoMime": NSNull(), "audioMime": NSNull(), "sampleRate": 0, "channels": 0, "fps": 30.0,
      "hdr": false, "bitrate": 0,
    ]
  }
}

/// Writes [inMs, outMs] of a clip backwards into a new H.264 file (picture only).
/// Frames are read forwards one second at a time and written in reverse order.
enum Reverser {
  static func reverse(uri: String, inMs: Int64, outMs: Int64, progress: @escaping (Double) -> Void) throws -> [String: Any] {
    let asset = AVURLAsset(url: Media.url(uri), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    guard let track = asset.tracks(withMediaType: .video).first else { throw EngineError("This clip has no picture") }
    let start = ms(inMs)
    let end = CMTimeMinimum(ms(outMs), asset.duration)
    let total = CMTimeSubtract(end, start)
    guard total.seconds > 0 else { throw EngineError("This clip is too short to reverse") }

    let out = Media.mediaDir.appendingPathComponent("\(UUID().uuidString)_reversed.mov")
    let writer = try AVAssetWriter(outputURL: out, fileType: .mov)
    let n = track.naturalSize
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: Int(n.width),
      AVVideoHeightKey: Int(n.height),
    ])
    input.expectsMediaDataInRealTime = false
    input.transform = track.preferredTransform
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? EngineError("Could not reverse the clip") }
    writer.startSession(atSourceTime: .zero)

    let fps = Double(track.nominalFrameRate > 0 ? track.nominalFrameRate : 30)
    let chunk = CMTime(seconds: 1, preferredTimescale: 600)
    var chunkEnd = end
    var written = 0
    let expected = max(1.0, total.seconds * fps)
    while CMTimeCompare(chunkEnd, start) > 0 {
      let chunkStart = CMTimeMaximum(start, CMTimeSubtract(chunkEnd, chunk))
      let reader = try AVAssetReader(asset: asset)
      reader.timeRange = CMTimeRange(start: chunkStart, end: chunkEnd)
      let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      ])
      output.alwaysCopiesSampleData = false
      reader.add(output)
      guard reader.startReading() else { throw reader.error ?? EngineError("Could not read the clip") }
      var frames: [(CVPixelBuffer, CMTime)] = []
      while let sample = output.copyNextSampleBuffer() {
        guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        if CMTimeCompare(pts, chunkStart) >= 0 && CMTimeCompare(pts, chunkEnd) < 0 { frames.append((pb, pts)) }
      }
      for (pb, pts) in frames.reversed() {
        // Output time mirrors the source time inside the range.
        let t = CMTimeSubtract(end, pts)
        let outTime = CMTimeMaximum(.zero, CMTimeSubtract(t, CMTime(seconds: 1 / fps, preferredTimescale: 600)))
        while !input.isReadyForMoreMediaData { usleep(2000) }
        adaptor.append(pb, withPresentationTime: outTime)
        written += 1
      }
      progress(min(1, Double(written) / expected))
      chunkEnd = chunkStart
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    if writer.status != .completed { throw writer.error ?? EngineError("Could not reverse the clip") }
    var info = try Media.probe(uri: Media.scheme + out.lastPathComponent, name: "Reversed clip")
    info["hasAudio"] = false
    return info
  }
}

/// Voice-over recorder (AAC). Records straight into the app's media folder.
final class VoiceRecorder {
  private var recorder: AVAudioRecorder?
  private var file: URL?

  static func requestPermission(_ done: @escaping (Bool) -> Void) {
    AVAudioSession.sharedInstance().requestRecordPermission { ok in
      DispatchQueue.main.async { done(ok) }
    }
  }

  func start() throws {
    cancel()
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
    try session.setActive(true)
    let url = Media.mediaDir.appendingPathComponent("\(UUID().uuidString)_voice.m4a")
    let r = try AVAudioRecorder(url: url, settings: [
      AVFormatIDKey: kAudioFormatMPEG4AAC,
      AVSampleRateKey: 48000,
      AVNumberOfChannelsKey: 1,
      AVEncoderBitRateKey: 128_000,
    ])
    guard r.record() else { throw EngineError("Could not start recording") }
    recorder = r
    file = url
  }

  func stop() throws -> [String: Any]? {
    guard let r = recorder, let url = file else { return nil }
    r.stop()
    recorder = nil
    file = nil
    try? AVAudioSession.sharedInstance().setCategory(.playback)
    var info = try Media.probe(uri: Media.scheme + url.lastPathComponent, name: "Voice-over")
    info["kind"] = "audio"
    return info
  }

  func cancel() {
    recorder?.stop()
    recorder?.deleteRecording()
    recorder = nil
    file = nil
  }
}
