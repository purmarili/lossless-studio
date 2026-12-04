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

/// A clip on a composition video track, with what the compositor needs to draw it.
struct PlacedSegment {
  let spec: SegSpec
  let trackID: CMPersistentTrackID
  let transform: CGAffineTransform
}

struct PlacedOverlay {
  let spec: OverlaySpec
  let trackID: CMPersistentTrackID
  let transform: CGAffineTransform
}

/// Everything drawn over time; read by LSCompositor for every frame.
final class Scene {
  let segments: [PlacedSegment]
  let overlays: [PlacedOverlay]
  let transitions: [TransitionSpec]
  let blacks: [BlackSpec]
  let zooms: [ZoomSpec]
  let texts: [TextOverlay]

  init(segments: [PlacedSegment], overlays: [PlacedOverlay], transitions: [TransitionSpec],
       blacks: [BlackSpec], zooms: [ZoomSpec], texts: [TextOverlay]) {
    self.segments = segments
    self.overlays = overlays
    self.transitions = transitions
    self.blacks = blacks
    self.zooms = zooms
    self.texts = texts
  }
}

enum Composer {

  private static func videoTrack(_ uri: String) throws -> (AVURLAsset, AVAssetTrack, AVAssetTrack?) {
    let asset = AVURLAsset(url: Media.url(uri), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    guard let v = asset.tracks(withMediaType: .video).first else {
      throw EngineError("A clip could not be opened. Was it deleted?")
    }
    return (asset, v, asset.tracks(withMediaType: .audio).first)
  }

  /// Source range [inMs, outMs], clamped to the file.
  private static func range(_ inMs: Int64, _ outMs: Int64, _ asset: AVAsset) -> CMTimeRange {
    let end = min(outMs, max(toMs(asset.duration), inMs + 1))
    return CMTimeRange(start: ms(inMs), end: ms(max(end, inMs + 1)))
  }

  /// Leaves the track empty up to [time] (gaps between clips on a layer).
  private static func pad(_ track: AVMutableCompositionTrack, to time: CMTime) {
    let end = track.timeRange.end
    let from = end.isValid && end.isNumeric ? end : .zero
    if CMTimeCompare(time, from) > 0 {
      track.insertEmptyTimeRange(CMTimeRange(start: from, end: time))
    }
  }

  /// Volume curve as ramps on an audio track.
  private static func applyCurve(_ curve: Curve, to params: AVMutableAudioMixInputParameters) {
    guard curve.t.count > 0 else { return }
    params.setVolume(curve.v[0], at: ms(curve.t[0]))
    for i in 1..<curve.t.count {
      let a = curve.v[i - 1], b = curve.v[i]
      let range = CMTimeRange(start: ms(curve.t[i - 1]), end: ms(curve.t[i]))
      if a == b || range.duration.value <= 0 {
        params.setVolume(b, at: ms(curve.t[i]))
      } else {
        params.setVolumeRamp(fromStartVolume: a, toEndVolume: b, timeRange: range)
      }
    }
  }

  /// Full edit. [texts] are burned in (export); the preview passes none because Flutter draws
  /// text on top so it follows edits instantly.
  static func build(_ p: ProjectSpec, renderSize: CGSize, texts: [TextOverlay]) throws -> BuiltEdit {
    guard !p.segments.isEmpty else { throw EngineError("The project is empty") }
    let comp = AVMutableComposition()
    var mixParams: [AVMutableAudioMixInputParameters] = []
    var placed: [PlacedSegment] = []
    var videoIDs: [NSNumber] = []
    var fps: Int32 = 30
    var total = CMTime.zero

    // Main track: one video + audio track per layer (two when transitions overlap clips).
    let layers = Set(p.segments.map { $0.layer }).sorted()
    for layer in layers {
      guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
        let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
      else { throw EngineError("Could not create the edit") }
      videoIDs.append(NSNumber(value: vTrack.trackID))
      let params = AVMutableAudioMixInputParameters(track: aTrack)
      var hasSound = false
      for s in p.segments.filter({ $0.layer == layer }).sorted(by: { $0.startMs < $1.startMs }) {
        let (asset, v, a) = try videoTrack(s.uri)
        let r = range(s.inMs, s.outMs, asset)
        let at = ms(s.startMs)
        pad(vTrack, to: at)
        pad(aTrack, to: at)
        try vTrack.insertTimeRange(r, of: v, at: at)
        // A time-lapse has no sound of its own: sound sped up 100x cannot be played, and is only noise.
        if let a, !s.timelapse {
          try aTrack.insertTimeRange(r, of: a, at: at)
          hasSound = true
        } else {
          aTrack.insertEmptyTimeRange(CMTimeRange(start: at, duration: r.duration))
        }
        if !s.image && s.speed != 1 && s.speed > 0 {
          let placedRange = CMTimeRange(start: at, duration: r.duration)
          let out = CMTimeMultiplyByFloat64(r.duration, multiplier: 1.0 / s.speed)
          vTrack.scaleTimeRange(placedRange, toDuration: out)
          aTrack.scaleTimeRange(placedRange, toDuration: out)
        }
        applyCurve(s.gain, to: params)
        if !s.image && v.nominalFrameRate >= 50 { fps = 60 }
        placed.append(PlacedSegment(spec: s, trackID: vTrack.trackID, transform: v.preferredTransform))
        total = CMTimeMaximum(total, vTrack.timeRange.end)
      }
      // A sound track with nothing but silence in it (only time-lapses, or clips without sound)
      // makes the export fail ("Operation Stopped"), so it is left out.
      if !hasSound {
        comp.removeTrack(aTrack)
        continue
      }
      let layerSegs = p.segments.filter { $0.layer == layer }
      params.audioTapProcessor = NoiseTap.make(windows: layerSegs.map { (start: $0.startMs, end: $0.endMs, amount: $0.denoise) })
      mixParams.append(params)
    }

    // Picture-in-picture overlays: a track each.
    var overlays: [PlacedOverlay] = []
    for o in p.overlays {
      let (asset, v, a) = try videoTrack(o.uri)
      guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
      else { continue }
      let r = range(o.inMs, o.outMs, asset)
      pad(vTrack, to: ms(o.startMs))
      try vTrack.insertTimeRange(r, of: v, at: ms(o.startMs))
      videoIDs.append(NSNumber(value: vTrack.trackID))
      overlays.append(PlacedOverlay(spec: o, trackID: vTrack.trackID, transform: v.preferredTransform))
      if let a, o.volume > 0,
        let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
      {
        pad(aTrack, to: ms(o.startMs))
        try aTrack.insertTimeRange(r, of: a, at: ms(o.startMs))
        let params = AVMutableAudioMixInputParameters(track: aTrack)
        params.setVolume(o.volume, at: .zero)
        mixParams.append(params)
      }
    }

    // Music and voice-overs: a track per item; looping music arrives as several pieces.
    for a in p.audios {
      let asset = AVURLAsset(url: Media.url(a.uri))
      guard let src = asset.tracks(withMediaType: .audio).first,
        let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
      else { continue }
      let params = AVMutableAudioMixInputParameters(track: track)
      for piece in a.pieces {
        let r = range(piece.inMs, piece.outMs, asset)
        pad(track, to: ms(piece.startMs))
        try track.insertTimeRange(r, of: src, at: ms(piece.startMs))
        applyCurve(piece.gain, to: params)
      }
      if a.denoise > 0 {
        params.audioTapProcessor = NoiseTap.make(windows: [(start: 0, end: Int64.max, amount: a.denoise)])
      }
      mixParams.append(params)
    }

    if p.durationMs > 0 { total = CMTimeMinimum(total, ms(p.durationMs)) }
    let mix = AVMutableAudioMix()
    mix.inputParameters = mixParams

    let scene = Scene(
      segments: placed, overlays: overlays, transitions: p.transitions, blacks: p.blacks,
      zooms: p.zooms, texts: texts)
    let vc = AVMutableVideoComposition()
    vc.customVideoCompositorClass = LSCompositor.self
    vc.renderSize = renderSize
    vc.frameDuration = CMTime(value: 1, timescale: fps)
    vc.instructions = [
      LSInstruction(timeRange: CMTimeRange(start: .zero, duration: total), trackIDs: videoIDs, scene: scene)
    ]
    return BuiltEdit(composition: comp, videoComposition: vc, audioMix: mix, duration: total)
  }

  /// Untouched clips joined for a stream copy (AVAssetExportPresetPassthrough).
  static func buildCopy(_ p: ProjectSpec) throws -> AVMutableComposition {
    let comp = AVMutableComposition()
    guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { throw EngineError("Could not create the edit") }
    let withAudio = try p.segments.allSatisfy { try videoTrack($0.uri).2 != nil }
    let aTrack = withAudio ? comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
    var cursor = CMTime.zero
    for (i, s) in p.segments.enumerated() {
      let (asset, v, a) = try videoTrack(s.uri)
      if i == 0 { vTrack.preferredTransform = v.preferredTransform }
      let r = range(s.inMs, s.outMs, asset)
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
    if !p.audios.isEmpty { return enc("Music or voice-over is mixed into the sound") }
    if !p.overlays.isEmpty { return enc("Picture-in-picture layers are drawn into the picture") }
    if !p.transitions.isEmpty { return enc("Transitions blend clips together") }
    if !p.blacks.isEmpty || !p.zooms.isEmpty { return enc("Fades or zoom change the picture") }
    if !p.original { return enc("The frame size or resolution changes") }
    if p.segments.contains(where: { $0.image }) { return enc("Photos are turned into video") }
    if p.segments.contains(where: { $0.speed != 1 }) { return enc("Speed changes") }
    if p.segments.contains(where: {
      $0.volume != 1 || $0.muted || $0.gain.at(Double($0.startMs)) != 1 || $0.gain.at(Double($0.endMs) - 1) != 1
    }) {
      return enc("Volume changes")
    }
    if p.segments.contains(where: { $0.denoise > 0 }) { return enc("Noise reduction changes the sound") }
    if p.segments.contains(where: { $0.hasLook || $0.hasEffects || $0.rotate % 360 != 0 }) {
      return enc("Colour, effects or rotation change the picture")
    }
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
