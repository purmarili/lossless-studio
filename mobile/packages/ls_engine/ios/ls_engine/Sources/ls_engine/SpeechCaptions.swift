import AVFoundation
import Speech

/// Auto captions with Apple's speech recognizer (on the device when it supports the language).
/// Returns [{start, end, text}] on the output timeline, as JSON.
final class SpeechCaptions {
  private var task: SFSpeechRecognitionTask?
  private var cancelled = false

  static func authorize(_ done: @escaping (Bool) -> Void) {
    SFSpeechRecognizer.requestAuthorization { status in
      DispatchQueue.main.async { done(status == .authorized) }
    }
  }

  func cancel() {
    cancelled = true
    task?.cancel()
  }

  /// Runs on a background queue (blocks while each source is recognised).
  func run(sources: [[String: Any]], language: String, progress: @escaping (Double) -> Void) throws -> String {
    cancelled = false
    let locale = language == "auto" ? Locale.current : Locale(identifier: language)
    guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
      throw EngineError("Speech recognition isn't available for this language on this iPhone")
    }
    var cues: [[String: Any]] = []
    for (i, s) in sources.enumerated() {
      if cancelled { throw EngineError("Stopped") }
      let uri = s["uri"] as? String ?? ""
      let inMs = (s["in"] as? NSNumber)?.int64Value ?? 0
      let outMs = (s["out"] as? NSNumber)?.int64Value ?? 0
      let start = (s["start"] as? NSNumber)?.int64Value ?? 0
      let speed = (s["speed"] as? NSNumber)?.doubleValue ?? 1
      let audio = try extractAudio(uri: uri, inMs: inMs, outMs: outMs)
      defer { try? FileManager.default.removeItem(at: audio) }
      let words = try recognize(audio, with: recognizer)
      cues += lines(from: words).map { line -> [String: Any] in
        [
          "start": start + Int64(line.start * 1000 / speed),
          "end": start + Int64(line.end * 1000 / speed),
          "text": line.text,
        ]
      }
      progress(Double(i + 1) / Double(sources.count))
    }
    let data = try JSONSerialization.data(withJSONObject: cues)
    return String(data: data, encoding: .utf8) ?? "[]"
  }

  /// The sound of [inMs, outMs] as an .m4a file.
  private func extractAudio(uri: String, inMs: Int64, outMs: Int64) throws -> URL {
    let asset = AVURLAsset(url: Media.url(uri))
    guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
      throw EngineError("Could not read the sound")
    }
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
    session.outputURL = out
    session.outputFileType = .m4a
    session.timeRange = CMTimeRange(start: ms(inMs), end: ms(outMs))
    let done = DispatchSemaphore(value: 0)
    session.exportAsynchronously { done.signal() }
    done.wait()
    if session.status != .completed { throw session.error ?? EngineError("Could not read the sound") }
    return out
  }

  private func recognize(_ url: URL, with recognizer: SFSpeechRecognizer) throws -> [SFTranscriptionSegment] {
    let request = SFSpeechURLRecognitionRequest(url: url)
    request.shouldReportPartialResults = false
    // Never send the sound to Apple's servers: the app promises that nothing is uploaded.
    guard recognizer.supportsOnDeviceRecognition else {
      throw EngineError("This iPhone can't recognise this language on the device. Pick another language.")
    }
    request.requiresOnDeviceRecognition = true
    if #available(iOS 16.0, *) { request.addsPunctuation = true }
    let done = DispatchSemaphore(value: 0)
    let found = Box<[SFTranscriptionSegment]>([])
    let failed = Box<Error?>(nil)
    task = recognizer.recognitionTask(with: request) { result, error in
      if let result, result.isFinal {
        found.value = result.bestTranscription.segments
        done.signal()
      } else if let error {
        failed.value = error
        done.signal()
      }
    }
    done.wait()
    task = nil
    let words = found.value
    if let failure = failed.value, words.isEmpty {
      // "No speech detected" is not an error for captions.
      if (failure as NSError).code == 1110 { return [] }
      throw failure
    }
    return words
  }

  /// Groups recognised words into caption lines (about 42 characters, split at pauses).
  private func lines(from words: [SFTranscriptionSegment]) -> [(start: Double, end: Double, text: String)] {
    var out: [(start: Double, end: Double, text: String)] = []
    var text = ""
    var start = 0.0, end = 0.0
    for w in words {
      let gap = w.timestamp - end
      if !text.isEmpty && (text.count + w.substring.count > 42 || gap > 0.7) {
        out.append((start, end, text))
        text = ""
      }
      if text.isEmpty { start = w.timestamp }
      text += (text.isEmpty ? "" : " ") + w.substring
      end = w.timestamp + max(w.duration, 0.2)
    }
    if !text.isEmpty { out.append((start, end, text)) }
    return out
  }
}
