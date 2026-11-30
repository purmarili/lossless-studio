import AVFoundation

/// Camera-shake analysis, the same as the Android engine (Stabilizer.kt): read the clip once, keep
/// a small greyscale copy of each frame, measure how the picture moved since the previous frame
/// (block matching, coarse then fine), smooth that path and return the per-frame correction that
/// puts the picture back on the smooth path. Corrections are fractions of the display frame
/// (x right, y down) at source times; the result is JSON {zoom, t[], x[], y[]}.
enum Stabilizer {
  static let zoom: Float = 1.1  // crop that hides the moving edges
  private static let width = 160  // analysis width
  private static let smooth = 15  // frames each side

  static func analyze(uri: String, progress: @escaping (Double) -> Void) throws -> String {
    let asset = AVURLAsset(url: Media.url(uri), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    guard let track = asset.tracks(withMediaType: .video).first else { throw EngineError("This clip has no picture") }
    let rotation = Media.rotation(track.preferredTransform)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ])
    output.alwaysCopiesSampleData = false
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? EngineError("Could not read the clip") }

    let duration = max(0.001, asset.duration.seconds)
    var times: [Int64] = []
    var dxs: [Float] = []
    var dys: [Float] = []
    var prev: [Float]? = nil
    while let sample = output.copyNextSampleBuffer() {
      guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
      let pts = CMSampleBufferGetPresentationTimeStamp(sample)
      CVPixelBufferLockBaseAddress(pb, .readOnly)
      let iw = CVPixelBufferGetWidthOfPlane(pb, 0)
      let ih = CVPixelBufferGetHeightOfPlane(pb, 0)
      let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
      let w = width
      let h = max(8, w * ih / max(1, iw))
      var small = [Float](repeating: 0, count: w * h)
      if let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) {
        for r in 0..<h {
          let row = base + (r * ih / h) * rowBytes
          for c in 0..<w { small[r * w + c] = Float(row[c * iw / w]) }
        }
      }
      CVPixelBufferUnlockBaseAddress(pb, .readOnly)

      var (mx, my): (Float, Float) = (0, 0)
      if let p = prev { (mx, my) = motion(p, small, w, h) }
      // Coded orientation -> display orientation, as fractions of the frame.
      let fx = mx / Float(w), fy = my / Float(h)
      let (dx, dy): (Float, Float)
      switch rotation {
      case 90: (dx, dy) = (-fy, fx)
      case 180: (dx, dy) = (-fx, -fy)
      case 270: (dx, dy) = (fy, -fx)
      default: (dx, dy) = (fx, fy)
      }
      times.append(toMs(pts))
      dxs.append(dx)
      dys.append(dy)
      prev = small
      if times.count % 15 == 0 { progress(min(1, pts.seconds / duration)) }
    }
    if reader.status == .failed { throw reader.error ?? EngineError("Could not read the clip") }

    // Path of the picture, smoothed; correction = smooth - actual, limited to the crop margin.
    let n = times.count
    var px = [Float](repeating: 0, count: n)
    var py = [Float](repeating: 0, count: n)
    for i in stride(from: 1, to: n, by: 1) {
      px[i] = px[i - 1] + dxs[i]
      py[i] = py[i - 1] + dys[i]
    }
    let margin = (zoom - 1) / (2 * zoom)  // largest shift the zoom still hides
    var outX: [Double] = []
    var outY: [Double] = []
    for i in 0..<n {
      let lo = max(0, i - smooth), hi = min(n - 1, i + smooth)
      var sx: Float = 0, sy: Float = 0
      for k in lo...hi {
        sx += px[k]
        sy += py[k]
      }
      let cnt = Float(hi - lo + 1)
      let cx = min(margin, max(-margin, sx / cnt - px[i]))
      let cy = min(margin, max(-margin, sy / cnt - py[i]))
      outX.append((Double(cx) * 10000).rounded() / 10000)
      outY.append((Double(cy) * 10000).rounded() / 10000)
    }
    progress(1)
    let json: [String: Any] = ["zoom": Double(zoom), "t": times, "x": outX, "y": outY]
    let data = try JSONSerialization.data(withJSONObject: json)
    return String(data: data, encoding: .utf8) ?? "{}"
  }

  /// Translation (pixels) of [cur] relative to [prev]: coarse search, then refine.
  private static func motion(_ prev: [Float], _ cur: [Float], _ w: Int, _ h: Int) -> (Float, Float) {
    func sad(_ dx: Int, _ dy: Int, _ step: Int) -> Float {
      var s: Float = 0
      var cnt = 0
      let m = 12
      var y = m
      while y < h - m {
        var x = m
        while x < w - m {
          let yy = y + dy, xx = x + dx
          if yy >= 0 && yy < h && xx >= 0 && xx < w {
            s += abs(cur[yy * w + xx] - prev[y * w + x])
            cnt += 1
          }
          x += step
        }
        y += step
      }
      return cnt == 0 ? .greatestFiniteMagnitude : s / Float(cnt)
    }
    var best = (0, 0)
    var bestS = Float.greatestFiniteMagnitude
    for dy in stride(from: -10, through: 10, by: 2) {
      for dx in stride(from: -10, through: 10, by: 2) {
        let s = sad(dx, dy, 4)
        if s < bestS { bestS = s; best = (dx, dy) }
      }
    }
    let (cx, cy) = best
    for dy in (cy - 1)...(cy + 1) {
      for dx in (cx - 1)...(cx + 1) {
        let s = sad(dx, dy, 2)
        if s < bestS { bestS = s; best = (dx, dy) }
      }
    }
    return (Float(best.0), Float(best.1))
  }
}
