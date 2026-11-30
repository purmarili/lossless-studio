import AVFoundation
import CoreImage

/// The edit as AVFoundation objects. The same build is used for the preview (AVPlayer) and the
/// export (AVAssetExportSession), so what you see is what you get.
struct BuiltEdit {
  let composition: AVMutableComposition
  let videoComposition: AVMutableVideoComposition
  let audioMix: AVMutableAudioMix
  let duration: CMTime
}

enum Composer {

  private static func source(_ s: SegSpec) throws -> (AVURLAsset, AVAssetTrack, AVAssetTrack?) {
    let asset = AVURLAsset(url: Media.url(s.uri), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    guard let v = asset.tracks(withMediaType: .video).first else {
      throw EngineError("A clip could not be opened. Was it deleted?")
    }
    return (asset, v, asset.tracks(withMediaType: .audio).first)
  }

  /// Source range of [s], clamped to the file.
  private static func range(_ s: SegSpec, _ asset: AVAsset) -> CMTimeRange {
    let end = min(s.outMs, max(toMs(asset.duration), s.inMs + 1))
    return CMTimeRange(start: ms(s.inMs), end: ms(max(end, s.inMs + 1)))
  }

  /// Full edit. [overlays] are text images burned in (export); the preview passes none because
  /// Flutter draws text on top so it follows edits instantly.
  static func build(_ p: ProjectSpec, renderSize: CGSize, overlays: [TextOverlay]) throws -> BuiltEdit {
    guard !p.segments.isEmpty else { throw EngineError("The project is empty") }
    let comp = AVMutableComposition()
    guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
      let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { throw EngineError("Could not create the edit") }

    let clipAudio = AVMutableAudioMixInputParameters(track: aTrack)
    var instructions: [LSInstruction] = []
    var cursor = CMTime.zero
    var fps: Int32 = 30

    for s in p.segments {
      let (asset, v, a) = try source(s)
      let r = range(s, asset)
      try vTrack.insertTimeRange(r, of: v, at: cursor)
      if let a {
        try aTrack.insertTimeRange(r, of: a, at: cursor)
      } else {
        aTrack.insertEmptyTimeRange(CMTimeRange(start: cursor, duration: r.duration))
      }
      var outDur = r.duration
      if !s.image && s.speed != 1 && s.speed > 0 {
        outDur = CMTimeMultiplyByFloat64(r.duration, multiplier: 1.0 / s.speed)
        let placed = CMTimeRange(start: cursor, duration: r.duration)
        vTrack.scaleTimeRange(placed, toDuration: outDur)
        aTrack.scaleTimeRange(placed, toDuration: outDur)
      }
      clipAudio.setVolume(s.muted ? 0 : s.volume, at: cursor)
      if !s.image && v.nominalFrameRate >= 50 { fps = 60 }
      instructions.append(LSInstruction(
        timeRange: CMTimeRange(start: cursor, duration: outDur), trackID: vTrack.trackID,
        segment: s, transform: v.preferredTransform, overlays: overlays))
      cursor = CMTimeAdd(cursor, outDur)
    }

    var params = [clipAudio]
    if let m = p.music, let musicParams = try addMusic(m, to: comp, length: cursor) {
      params.append(musicParams)
    }
    let mix = AVMutableAudioMix()
    mix.inputParameters = params

    let vc = AVMutableVideoComposition()
    vc.customVideoCompositorClass = LSCompositor.self
    vc.renderSize = renderSize
    vc.frameDuration = CMTime(value: 1, timescale: fps)
    vc.instructions = instructions
    return BuiltEdit(composition: comp, videoComposition: vc, audioMix: mix, duration: cursor)
  }

  private static func addMusic(_ m: MusicSpec, to comp: AVMutableComposition, length: CMTime) throws
    -> AVMutableAudioMixInputParameters?
  {
    let asset = AVURLAsset(url: Media.url(m.uri))
    guard let src = asset.tracks(withMediaType: .audio).first,
      let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { return nil }
    let end = min(m.outMs, toMs(asset.duration))
    guard end > m.inMs else { return nil }
    let piece = CMTimeRange(start: ms(m.inMs), end: ms(end))
    var at = CMTime.zero
    while CMTimeCompare(at, length) < 0 {
      let len = CMTimeMinimum(piece.duration, CMTimeSubtract(length, at))
      try track.insertTimeRange(CMTimeRange(start: piece.start, duration: len), of: src, at: at)
      at = CMTimeAdd(at, len)
      if !m.loop { break }
    }
    let params = AVMutableAudioMixInputParameters(track: track)
    params.setVolume(m.volume, at: .zero)
    return params
  }

  /// Untouched clips joined for a stream copy (AVAssetExportPresetPassthrough).
  static func buildCopy(_ p: ProjectSpec) throws -> AVMutableComposition {
    let comp = AVMutableComposition()
    guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { throw EngineError("Could not create the edit") }
    let withAudio = try p.segments.allSatisfy { try source($0).2 != nil }
    let aTrack = withAudio ? comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
    var cursor = CMTime.zero
    for (i, s) in p.segments.enumerated() {
      let (asset, v, a) = try source(s)
      if i == 0 { vTrack.preferredTransform = v.preferredTransform }
      let r = range(s, asset)
      try vTrack.insertTimeRange(r, of: v, at: cursor)
      if let aTrack, let a { try aTrack.insertTimeRange(r, of: a, at: cursor) }
      cursor = CMTimeAdd(cursor, r.duration)
    }
    return comp
  }
}

// MARK: - Lossless planning

enum Planner {
  /// ("copy" | "encode", reason). Same rules as Android, except that a trimmed clip can still be
  /// copied: AVFoundation's passthrough export keeps the keyframes and trims with an edit list.
  static func plan(_ p: ProjectSpec) -> (String, String) {
    func enc(_ reason: String) -> (String, String) { ("encode", reason) }
    if !p.texts.isEmpty { return enc("Text is drawn into the picture") }
    if p.music != nil { return enc("Music is mixed into the sound") }
    if !p.original { return enc("The frame size or resolution changes") }
    if p.segments.contains(where: { $0.image }) { return enc("Photos are turned into video") }
    if p.segments.contains(where: { $0.speed != 1 }) { return enc("Speed changes") }
    if p.segments.contains(where: { $0.volume != 1 || $0.muted }) { return enc("Volume changes") }
    if p.segments.contains(where: { $0.hasLook || $0.rotate % 360 != 0 }) { return enc("Colour or rotation changes") }
    var keys = Set<String>()
    for s in p.segments {
      guard let info = try? Media.probe(uri: s.uri, name: "") else { return enc("A clip could not be read") }
      let parts: [Any] = [
        info["videoMime"] ?? "", info["width"] ?? 0, info["height"] ?? 0, info["rotation"] ?? 0,
        info["audioMime"] ?? "", info["sampleRate"] ?? 0, info["channels"] ?? 0, info["hasAudio"] ?? false,
      ]
      keys.insert(parts.map { "\($0)" }.joined(separator: "|"))
    }
    if keys.count > 1 { return enc("Clips come from different cameras or settings") }
    return ("copy", "")
  }
}
