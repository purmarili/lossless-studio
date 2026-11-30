import Foundation

// The edit as sent by Dart (see lib/model.dart `Project.spec()`). Times in milliseconds.
// Must stay in sync with the Android parser (EditGraph.kt `ProjectSpec.parse`).

struct SegSpec {
  let uri: String
  let image: Bool
  let inMs: Int64
  let outMs: Int64
  let speed: Double
  let volume: Float
  let muted: Bool
  let brightness: Double
  let contrast: Double
  let saturation: Double
  let warmth: Double
  let rotate: Int
  let fill: Bool

  var hasLook: Bool { brightness != 0 || contrast != 0 || saturation != 0 || warmth != 0 }
}

struct TextSpec {
  let png: String
  let startMs: Int64
  let endMs: Int64
  let x: Double
  let y: Double
  let widthFrac: Double
}

struct MusicSpec {
  let uri: String
  let inMs: Int64
  let outMs: Int64
  let mediaMs: Int64
  let volume: Float
  let loop: Bool
}

struct ProjectSpec {
  let width: Int
  let height: Int
  let original: Bool
  let segments: [SegSpec]
  let texts: [TextSpec]
  let music: MusicSpec?

  static func parse(_ json: String) throws -> ProjectSpec {
    guard let data = json.data(using: .utf8),
      let o = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw EngineError("Bad project data") }

    func d(_ m: [String: Any], _ k: String, _ def: Double = 0) -> Double { (m[k] as? NSNumber)?.doubleValue ?? def }
    func i(_ m: [String: Any], _ k: String, _ def: Int64 = 0) -> Int64 { (m[k] as? NSNumber)?.int64Value ?? def }
    func b(_ m: [String: Any], _ k: String) -> Bool { (m[k] as? NSNumber)?.boolValue ?? false }

    let segs = (o["segments"] as? [[String: Any]] ?? []).map { s in
      SegSpec(
        uri: s["uri"] as? String ?? "", image: b(s, "image"), inMs: i(s, "in"), outMs: i(s, "out"),
        speed: d(s, "speed", 1), volume: Float(d(s, "volume", 1)), muted: b(s, "muted"),
        brightness: d(s, "brightness"), contrast: d(s, "contrast"), saturation: d(s, "saturation"),
        warmth: d(s, "warmth"), rotate: Int(i(s, "rotate")), fill: b(s, "fill"))
    }
    let texts = (o["texts"] as? [[String: Any]] ?? []).map { t in
      TextSpec(
        png: t["png"] as? String ?? "", startMs: i(t, "start"), endMs: i(t, "end"),
        x: d(t, "x"), y: d(t, "y"), widthFrac: d(t, "wf"))
    }
    var music: MusicSpec?
    if let m = o["music"] as? [String: Any] {
      music = MusicSpec(
        uri: m["uri"] as? String ?? "", inMs: i(m, "in"), outMs: i(m, "out"), mediaMs: i(m, "media"),
        volume: Float(d(m, "volume", 1)), loop: b(m, "loop"))
    }
    return ProjectSpec(
      width: Int(i(o, "w")), height: Int(i(o, "h")), original: b(o, "original"),
      segments: segs, texts: texts, music: music)
  }
}
