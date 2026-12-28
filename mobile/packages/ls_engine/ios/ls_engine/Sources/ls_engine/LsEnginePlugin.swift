import AVKit
import Flutter
import PhotosUI
import QuickLook
import UIKit
import UniformTypeIdentifiers

/// iOS bridge between the Flutter UI and the AVFoundation engine.
/// Implements the same channels and methods as the Android engine (Engine.kt).
public class LsEnginePlugin: NSObject, FlutterPlugin, FlutterStreamHandler, PHPickerViewControllerDelegate,
  UIDocumentPickerDelegate
{
  private let registrar: FlutterPluginRegistrar
  private var sink: FlutterEventSink?
  private var preview: Preview?
  private var exporter: Exporter?
  private var pendingPick: FlutterResult?
  private let recorder = VoiceRecorder()
  private let frames = FrameReader()
  private var quickLook: FilePreview?
  private let captions = SpeechCaptions()
  private let work = DispatchQueue(label: "lossless-studio.engine", qos: .userInitiated, attributes: .concurrent)

  init(registrar: FlutterPluginRegistrar) {
    self.registrar = registrar
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = LsEnginePlugin(registrar: registrar)
    let channel = FlutterMethodChannel(name: "lossless_studio/engine", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: channel)
    FlutterEventChannel(name: "lossless_studio/events", binaryMessenger: registrar.messenger())
      .setStreamHandler(instance)
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  private func emit(_ event: [String: Any]) {
    if Thread.isMainThread {
      sink?(event)
    } else {
      DispatchQueue.main.async { self.sink?(event) }
    }
  }

  /// Runs [job] off the main thread and answers on the main thread.
  private func background(_ result: @escaping FlutterResult, _ job: @escaping () throws -> Any?) {
    work.async {
      do {
        let value = try job()
        DispatchQueue.main.async { result(value ?? NSNull()) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "engine", message: error.localizedDescription, details: nil))
        }
      }
    }
  }

  private func previewPlayer() -> Preview {
    if let p = preview { return p }
    let p = Preview(textures: registrar.textures()) { [weak self] in self?.emit($0) }
    preview = p
    return p
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    func str(_ k: String) -> String { args[k] as? String ?? "" }
    func int(_ k: String, _ def: Int64 = 0) -> Int64 { (args[k] as? NSNumber)?.int64Value ?? def }

    switch call.method {
    case "pickMedia":
      pendingPick?([])
      pendingPick = result
      var config = PHPickerConfiguration()
      config.selectionLimit = 0
      config.filter = .any(of: [.videos, .images])
      config.preferredAssetRepresentationMode = .current  // never transcode: keep the original file
      if #available(iOS 15.0, *) { config.selection = .ordered }
      let picker = PHPickerViewController(configuration: config)
      picker.delegate = self
      Self.topViewController()?.present(picker, animated: true)

    case "pickAudio":
      pendingPick?([])
      pendingPick = result
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.audio], asCopy: true)
      picker.delegate = self
      picker.allowsMultipleSelection = false
      Self.topViewController()?.present(picker, animated: true)

    case "importPath":
      // The same import the pickers do, for a file path (used by the automated tests).
      let path = str("path")
      let isImage = args["image"] as? Bool ?? false
      background(result) { try Media.importFile(URL(fileURLWithPath: path), isImage: isImage, name: nil) }

    case "probe":
      let uri = str("uri")
      background(result) {
        let file = Media.url(uri)
        var info = try Media.probe(uri: uri, name: file.lastPathComponent)
        // The size of the file, for the Info sheet.
        info["size"] = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
        return info
      }

    case "thumbnails":
      let uri = str("uri")
      let times = (args["timesMs"] as? [NSNumber] ?? []).map { $0.int64Value }
      let w = Int(int("maxWidth", 160)), h = Int(int("maxHeight", 160))
      let image = args["image"] as? Bool ?? false
      background(result) { Media.thumbnails(uri: uri, image: image, timesMs: times, maxW: w, maxH: h) }

    case "cleanupMedia":
      let keep = Set(args["keep"] as? [String] ?? [])
      background(result) {
        Media.cleanup(keep: keep)
        return nil
      }

    case "captions.hasModel", "captions.download":
      result(true)  // iPhone uses the built-in speech recognizer: nothing to download

    case "captions.run":
      let json = str("sources"), language = str("language")
      SpeechCaptions.authorize { [weak self] ok in
        guard let self else { return }
        guard ok else {
          result(FlutterError(code: "engine", message: "Allow speech recognition in Settings › Lossless Studio.", details: nil))
          return
        }
        self.background(result) {
          let data = json.data(using: .utf8) ?? Data()
          let sources = (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
          return try self.captions.run(sources: sources, language: language) { p in
            self.emit(["type": "captionProgress", "progress": p])
          }
        }
      }

    case "captions.cancel":
      captions.cancel()
      result(nil)

    case "freezeFrame":
      let uri = str("uri"), t = int("timeMs")
      background(result) { try FreezeFrame.capture(uri: uri, timeMs: t) }

    case "reverse":
      let uri = str("uri"), a = int("inMs"), b = int("outMs")
      background(result) { [weak self] in
        try Reverser.reverse(uri: uri, inMs: a, outMs: b) { p in self?.emit(["type": "reverseProgress", "progress": p]) }
      }

    case "stabilize":
      let uri = str("uri")
      background(result) { [weak self] in
        try Stabilizer.analyze(uri: uri) { p in self?.emit(["type": "stabProgress", "progress": p]) }
      }

    case "voice.permission":
      VoiceRecorder.requestPermission { result($0) }

    case "voice.start":
      do {
        try recorder.start()
        result(nil)
      } catch {
        result(FlutterError(code: "engine", message: error.localizedDescription, details: nil))
      }

    case "voice.stop":
      do {
        if let info = try recorder.stop() {
          result(info)
        } else {
          result(nil)
        }
      } catch {
        result(FlutterError(code: "engine", message: error.localizedDescription, details: nil))
      }

    case "voice.cancel":
      recorder.cancel()
      result(nil)

    case "preview.volume":
      previewPlayer().setVolume((args["volume"] as? NSNumber)?.floatValue ?? 1)
      result(nil)

    case "preview.texture":
      result(previewPlayer().textureId)

    case "preview.set":
      do {
        let spec = try ProjectSpec.parse(str("project"))
        previewPlayer().setProject(
          spec, width: Int(int("w", 1280)), height: Int(int("h", 720)),
          positionMs: int("positionMs"), play: args["play"] as? Bool ?? false)
        result(nil)
      } catch {
        result(FlutterError(code: "engine", message: error.localizedDescription, details: nil))
      }

    case "preview.play":
      previewPlayer().play()
      result(nil)

    case "preview.pause":
      previewPlayer().pause()
      result(nil)

    case "preview.seek":
      previewPlayer().seek(int("ms")) { result(nil) }

    case "preview.scrubbing":
      result(nil)

    case "plan":
      let json = str("project")
      background(result) {
        let (mode, reason) = Planner.plan(try ProjectSpec.parse(json))
        return ["mode": mode, "reason": reason]
      }

    case "export":
      do {
        let spec = try ProjectSpec.parse(str("project"))
        exporter?.cancel()
        preview?.pause()
        let name = str("name").isEmpty ? "LosslessStudio.mp4" : str("name")
        let title = (name as NSString).deletingPathExtension
        // toFile: the video is only a step on the way (a GIF is made from it). It is not saved
        // to Photos, and the export lasts until "exportEnd".
        let toFile = args["toFile"] as? Bool ?? false
        let e = Exporter(spec: spec, name: name, toFile: toFile) { [weak self] event in
          switch event["type"] as? String {
          case "exportProgress":
            if event["restarted"] as? Bool == true { BackgroundRun.shared.begin(title: title) }
            BackgroundRun.shared.progress((event["progress"] as? Double ?? 0) * (toFile ? 0.45 : 1))
          case "exportWaiting": BackgroundRun.shared.end(success: false)
          case "exportDone":
            if toFile { break }
            BackgroundRun.shared.end(success: true)
            UIApplication.shared.isIdleTimerDisabled = false
          case "exportError":
            BackgroundRun.shared.end(success: false)
            UIApplication.shared.isIdleTimerDisabled = false
          default: break
          }
          self?.emit(event)
        }
        exporter = e
        // The screen stays on: when the phone locks, iOS stops the export.
        UIApplication.shared.isIdleTimerDisabled = true
        // Lossless exports go on when the user leaves the app (see BackgroundRun).
        BackgroundRun.shared.begin(title: title)
        e.start()
        result(nil)
      } catch {
        result(FlutterError(code: "engine", message: error.localizedDescription, details: nil))
      }

    case "cancelExport":
      exporter?.cancel()
      exporter = nil
      BackgroundRun.shared.end(success: false)
      UIApplication.shared.isIdleTimerDisabled = false
      result(nil)

    case "frame":
      let uri = str("uri"), t = int("timeMs"), w = Int(int("w")), h = Int(int("h"))
      background(result) { [frames] in
        FlutterStandardTypedData(bytes: try frames.rgba(uri: uri, timeMs: t, width: w, height: h))
      }

    case "frameClose":
      frames.close()
      result(nil)

    case "saveImage":
      guard let url = URL(string: str("uri")) else {
        result(FlutterError(code: "engine", message: "No file", details: nil))
        return
      }
      Media.saveImageToPhotos(url) { error in
        DispatchQueue.main.async {
          if let error {
            let message = Exporter.outOfSpace(error as NSError)
              ? "Not enough free storage on this iPhone to save the GIF to Photos. Free up some space and export again."
              : error.localizedDescription
            result(FlutterError(code: "engine", message: message, details: nil))
          } else {
            result(url.absoluteString)
          }
        }
      }

    case "exportNote":
      BackgroundRun.shared.progress((args["progress"] as? NSNumber)?.doubleValue ?? 0)
      result(nil)

    case "exportEnd":
      // The end of an export that went on after its video step (see "toFile").
      frames.close()
      exporter = nil
      BackgroundRun.shared.end(success: args["finished"] as? Bool ?? false)
      UIApplication.shared.isIdleTimerDisabled = false
      for f in (try? FileManager.default.contentsOfDirectory(at: Media.exportDir, includingPropertiesForKeys: nil)) ?? [] {
        try? FileManager.default.removeItem(at: f)
      }
      result(nil)

    case "storage":
      // Free space as iOS counts it for things the user asked for (it can clear caches for these).
      let home = URL(fileURLWithPath: NSHomeDirectory())
      let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
      result(["free": values?.volumeAvailableCapacityForImportantUsage ?? Int64(-1)])

    case "share":
      guard let url = URL(string: str("uri")), let top = Self.topViewController() else {
        result(nil)
        return
      }
      let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
      sheet.popoverPresentationController?.sourceView = top.view
      sheet.popoverPresentationController?.sourceRect = CGRect(
        x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
      top.present(sheet, animated: true)
      result(nil)

    case "open":
      guard let url = URL(string: str("uri")), let top = Self.topViewController() else {
        result(nil)
        return
      }
      if str("mime").hasPrefix("image/") {
        // A picture (an animated GIF): Quick Look shows it moving.
        let preview = FilePreview(url)
        quickLook = preview
        let vc = QLPreviewController()
        vc.dataSource = preview
        top.present(vc, animated: true)
        result(nil)
        return
      }
      let vc = AVPlayerViewController()
      vc.player = AVPlayer(url: url)
      top.present(vc, animated: true) { vc.player?.play() }
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: Pickers

  public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let result = pendingPick else { return }
    pendingPick = nil
    if results.isEmpty {
      result([])
      return
    }
    let group = DispatchGroup()
    let lock = NSLock()
    let picked = Box<[Int: [String: Any]]>([:])
    let failed = Box<Int>(0)
    for (index, r) in results.enumerated() {
      let provider = r.itemProvider
      let isMovie = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
      // Asking for "an image" may hand out a still copy of a GIF: ask for the GIF itself.
      let isGif = provider.hasItemConformingToTypeIdentifier(UTType.gif.identifier)
      let type = isMovie ? UTType.movie.identifier : (isGif ? UTType.gif.identifier : UTType.image.identifier)
      group.enter()
      // The file only exists during this callback, so it is copied before returning.
      provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
        defer { group.leave() }
        guard let url, let info = try? Media.importFile(url, isImage: !isMovie, name: provider.suggestedName) else {
          lock.lock(); failed.value += 1; lock.unlock()
          return
        }
        lock.lock(); picked.value[index] = info; lock.unlock()
      }
    }
    group.notify(queue: .main) {
      let items = picked.value
      if items.isEmpty && failed.value > 0 {
        result(FlutterError(code: "engine", message: "The selected items could not be opened", details: nil))
      } else {
        result(items.keys.sorted().compactMap { items[$0] })
      }
    }
  }

  public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = pendingPick else { return }
    pendingPick = nil
    guard let url = urls.first else {
      result([])
      return
    }
    background(result) { [try Media.importAudio(url)] }
  }

  public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pendingPick?([])
    pendingPick = nil
  }

  static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let windows = scenes.flatMap { $0.windows }
    var vc = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
    while let presented = vc?.presentedViewController { vc = presented }
    return vc
  }
}

/// One file for Quick Look.
final class FilePreview: NSObject, QLPreviewControllerDataSource {
  private let url: URL
  init(_ url: URL) { self.url = url }
  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
    url as NSURL
  }
}
