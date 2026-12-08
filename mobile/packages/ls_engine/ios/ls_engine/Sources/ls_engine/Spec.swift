import Foundation

// The edit as sent by Dart (lib/spec.dart). Times are milliseconds on the output timeline unless
// named in/out (source times). Must stay in sync with the Android parser (Spec.kt).

/// Piecewise-linear curve of (timeMs, value) points; constant outside the ends.
struct Curve {
  let t: [Int64]
  let v: [Float]

  func at(_ ms: Double) -> Float {
    guard let first = t.first else { return 1 }
    if ms <= Double(first) { return v[0] }
    for i in 1..<t.count where ms <= Double(t[i]) {
      let span = Double(t[i] - t[i - 1])
      let k = span <= 0 ? 1 : (ms - Double(t[i - 1])) / span
      return v[i - 1] + (v[i] - v[i - 1]) * Float(k)
    }
    return v[v.count - 1]
  }

  static func parse(_ any: Any?) -> Curve {
    guard let arr = any as? [[NSNumber]] else { return Curve(t: [], v: []) }
    return Curve(t: arr.map { $0[0].int64Value }, v: arr.map { $0[1].floatValue })
  }
}

struct Window {
  let start: Int64
  let end: Int64
  func contains(_ ms: Double) -> Bool { ms >= Double(start) && ms < Double(end) }
  func progress(_ ms: Double) -> Double {
    end <= start ? 1 : min(1, max(0, (ms - Double(start)) / Double(end - start)))
  }
}

struct SegSpec {
  let uri: String
  let image: Bool
  let inMs: Int64
  let outMs: Int64
  let startMs: Int64
  let layer: Int
  let speed: Double
  let volume: Float
  let muted: Bool
  let gain: Curve
  let brightness: Double
  let contrast: Double
  let saturation: Double
  let warmth: Double
  let rotate: Int
  let flip: Bool
  let fill: Bool
  let blurBackground: Bool
  let blur: Double
  let sharpen: Double
  let vignette: Double
  let denoise: Float
  let stab: StabData?
  let view360: View360Spec?
  let pixCols: Int  // pixelate: the picture as a grid of this many columns and rows
  let pixRows: Int  // (worked out in lib/spec.dart), 0 = off
  let fx: String  // style: none, glitch, vhs, grain, poster, sketch, negative, mirror
  let fxAmount: Double

  /// Faster than 8x (as lib/model.dart): played without the clip's own sound.
  var timelapse: Bool { !image && speed > 8.0001 }
  var lengthMs: Int64 { image ? outMs - inMs : Int64((Double(outMs - inMs) / speed).rounded()) }  // rounded like lib/model.dart
  var endMs: Int64 { startMs + lengthMs }
  var hasLook: Bool { brightness != 0 || contrast != 0 || saturation != 0 || warmth != 0 }
  var pixelated: Bool { pixCols > 0 && pixRows > 0 }
  var hasEffects: Bool { flip || blur > 0 || sharpen > 0 || vignette > 0 || pixelated || fx != "none" || blurBackground || stab != nil || view360 != nil }

  /// Source time (ms) shown at output time [ms].
  func sourceMs(_ ms: Double) -> Double { Double(inMs) + (ms - Double(startMs)) * (image ? 1 : speed) }
}

/// A 360° clip shown as a normal picture (see Reframe360). Angles in degrees.
struct View360Spec {
  let mode: String
  let yaw, pitch, roll, fov: Double

  static func parse(_ any: Any?) -> View360Spec? {
    guard let m = any as? [String: Any] else { return nil }
    func d(_ k: String, _ def: Double = 0) -> Double { (m[k] as? NSNumber)?.doubleValue ?? def }
    return View360Spec(mode: m["mode"] as? String ?? "flat", yaw: d("yaw"), pitch: d("pitch"), roll: d("roll"), fov: d("fov", 100))
  }
}

/// Shake correction for a clip: fractions of the frame at source times (see Stabilizer).
struct StabData {
  let zoom: Double
  let t: [Int64]
  let x: [Double]
  let y: [Double]

  func at(_ srcMs: Double) -> (Double, Double) {
    guard !t.isEmpty else { return (0, 0) }
    var lo = 0, hi = t.count - 1
    while lo < hi {
      let mid = (lo + hi + 1) / 2
      if Double(t[mid]) <= srcMs { lo = mid } else { hi = mid - 1 }
    }
    if lo >= t.count - 1 || srcMs <= Double(t[0]) { return (x[lo], y[lo]) }
    let k = min(1, max(0, (srcMs - Double(t[lo])) / Double(max(1, t[lo + 1] - t[lo]))))
    return (x[lo] + (x[lo + 1] - x[lo]) * k, y[lo] + (y[lo + 1] - y[lo]) * k)
  }

  static func parse(_ any: Any?) -> StabData? {
    guard let m = any as? [String: Any], let t = m["t"] as? [NSNumber], let x = m["x"] as? [NSNumber],
      let y = m["y"] as? [NSNumber], t.count == x.count, t.count == y.count
    else { return nil }
    return StabData(
      zoom: (m["zoom"] as? NSNumber)?.doubleValue ?? 1.1, t: t.map { $0.int64Value },
      x: x.map { $0.doubleValue }, y: y.map { $0.doubleValue })
  }
}

struct TransitionSpec {
  let window: Window
  let type: String
  let fromLayer: Int
}

struct BlackSpec {
  let window: Window
  let from: Double
  let to: Double
  let white: Bool
}

struct ZoomSpec {
  let window: Window
  let s0, x0, y0, s1, x1, y1: Double
}

struct OverlaySpec {
  let uri: String
  let image: Bool
  let startMs: Int64
  let inMs: Int64
  let outMs: Int64
  let x: Double
  let y: Double
  let w: Int
  let h: Int
  let opacity: Double
  let volume: Float
  var endMs: Int64 { startMs + (outMs - inMs) }
}

struct AudioPiece {
  let startMs: Int64
  let inMs: Int64
  let outMs: Int64
  let gain: Curve
}

struct AudioSpec {
  let uri: String
  let pieces: [AudioPiece]
  let denoise: Float
}

struct TextSpec {
  let png: String
  let startMs: Int64
  let endMs: Int64
  let x: Double
  let y: Double
  let widthFrac: Double
  let animIn: String
  let animOut: String
  let animMs: Int64
}

struct ProjectSpec {
  let width: Int
  let height: Int
  let original: Bool
  let durationMs: Int64
  let segments: [SegSpec]
  let transitions: [TransitionSpec]
  let blacks: [BlackSpec]
  let zooms: [ZoomSpec]
  let overlays: [OverlaySpec]
  let audios: [AudioSpec]
  let texts: [TextSpec]
  let bitrate: Int  // video bits per second the export may use at most, 0 = no limit

  static func parse(_ json: String) throws -> ProjectSpec {
    guard let data = json.data(using: .utf8),
      let o = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw EngineError("Bad project data") }

    func d(_ m: [String: Any], _ k: String, _ def: Double = 0) -> Double { (m[k] as? NSNumber)?.doubleValue ?? def }
    func i(_ m: [String: Any], _ k: String, _ def: Int64 = 0) -> Int64 { (m[k] as? NSNumber)?.int64Value ?? def }
    func b(_ m: [String: Any], _ k: String) -> Bool { (m[k] as? NSNumber)?.boolValue ?? false }
    func s(_ m: [String: Any], _ k: String, _ def: String = "") -> String { m[k] as? String ?? def }
    func list(_ k: String) -> [[String: Any]] { o[k] as? [[String: Any]] ?? [] }
    func window(_ m: [String: Any]) -> Window { Window(start: i(m, "start"), end: i(m, "end")) }

    let segs = list("segments").map { m in
      SegSpec(
        uri: s(m, "uri"), image: b(m, "image"), inMs: i(m, "in"), outMs: i(m, "out"),
        startMs: i(m, "start"), layer: Int(i(m, "layer")), speed: d(m, "speed", 1),
        volume: Float(d(m, "volume", 1)), muted: b(m, "muted"), gain: Curve.parse(m["gain"]),
        brightness: d(m, "brightness"), contrast: d(m, "contrast"), saturation: d(m, "saturation"),
        warmth: d(m, "warmth"), rotate: Int(i(m, "rotate")), flip: b(m, "flip"), fill: b(m, "fill"),
        blurBackground: s(m, "bg") == "blur", blur: d(m, "blur"), sharpen: d(m, "sharpen"),
        vignette: d(m, "vignette"), denoise: Float(d(m, "denoise")), stab: StabData.parse(m["stab"]),
        view360: View360Spec.parse(m["view360"]), pixCols: Int(i(m, "pixCols")), pixRows: Int(i(m, "pixRows")),
        fx: s(m, "fx", "none"), fxAmount: d(m, "fxAmount", 0.5))
    }
    return ProjectSpec(
      width: Int(i(o, "w")), height: Int(i(o, "h")), original: b(o, "original"), durationMs: i(o, "duration"),
      segments: segs,
      transitions: list("transitions").map {
        TransitionSpec(window: window($0), type: s($0, "type"), fromLayer: Int(i($0, "from")))
      },
      blacks: list("blacks").map {
        BlackSpec(window: window($0), from: d($0, "from"), to: d($0, "to"), white: b($0, "white"))
      },
      zooms: list("zooms").map {
        ZoomSpec(
          window: window($0), s0: d($0, "s0", 1), x0: d($0, "x0"), y0: d($0, "y0"),
          s1: d($0, "s1", 1), x1: d($0, "x1"), y1: d($0, "y1"))
      },
      overlays: list("overlays").map {
        OverlaySpec(
          uri: s($0, "uri"), image: b($0, "image"), startMs: i($0, "start"), inMs: i($0, "in"),
          outMs: i($0, "out"), x: d($0, "x", 0.5), y: d($0, "y", 0.5), w: Int(i($0, "w")),
          h: Int(i($0, "h")), opacity: d($0, "opacity", 1), volume: Float(d($0, "volume", 1)))
      },
      audios: list("audios").map { a in
        AudioSpec(
          uri: s(a, "uri"),
          pieces: (a["pieces"] as? [[String: Any]] ?? []).map {
            AudioPiece(startMs: i($0, "start"), inMs: i($0, "in"), outMs: i($0, "out"), gain: Curve.parse($0["gain"]))
          }, denoise: Float(d(a, "denoise")))
      },
      texts: list("texts").map {
        TextSpec(
          png: s($0, "png"), startMs: i($0, "start"), endMs: i($0, "end"), x: d($0, "x"), y: d($0, "y"),
          widthFrac: d($0, "wf"), animIn: s($0, "animIn", "none"), animOut: s($0, "animOut", "none"),
          animMs: i($0, "animMs", 400))
      }, bitrate: Int(i(o, "bitrate")))
  }
}

/// Text animation at [ms] (same maths as textAnimAt in lib/model.dart and Spec.kt).
func textAnimAt(_ t: TextSpec, _ ms: Double) -> (opacity: Double, scale: Double, dx: Double, dy: Double) {
  var opacity = 1.0, scale = 1.0, dx = 0.0, dy = 0.0
  let len = max(1, t.endMs - t.startMs)
  let d = Double(min(t.animMs, len / 2))
  func apply(_ kind: String, _ p: Double) {
    let pc = min(1, max(0, p))
    let e = 1 - pow(1 - pc, 3)
    switch kind {
    case "fade": opacity *= e
    case "pop":
      opacity *= min(1, p * 3)
      scale *= p >= 1 ? 1 : 0.4 + 0.6 * e + 0.12 * sin(.pi * e)
    case "zoom":
      opacity *= e
      scale *= 1.6 - 0.6 * e
    case "slideUp":
      opacity *= e
      dy += 0.12 * (1 - e)
    case "slideDown":
      opacity *= e
      dy -= 0.12 * (1 - e)
    case "slideLeft":
      opacity *= e
      dx += 0.15 * (1 - e)
    case "slideRight":
      opacity *= e
      dx -= 0.15 * (1 - e)
    default: break
    }
  }
  if d > 0 {
    if t.animIn != "none" { apply(t.animIn, (ms - Double(t.startMs)) / d) }
    if t.animOut != "none" { apply(t.animOut, (Double(t.endMs) - ms) / d) }
  }
  return (opacity, scale, dx, dy)
}
