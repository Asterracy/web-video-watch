import AVFoundation
import AppKit
import CoreImage
import Darwin
import Foundation
import ScreenCaptureKit
import VideoToolbox

func event(_ row: [String: Any]) {
  if let data = try? JSONSerialization.data(withJSONObject: row, options: [.withoutEscapingSlashes])
  {
    FileHandle.standardOutput.write(data + Data([10]))
  }
}
struct Failure: LocalizedError {
  let errorDescription: String?
  init(_ s: String) { errorDescription = s }
}
struct Mode {
  let width, fps, rate: Int
  let adaptive: Bool
}
let modes = [
  "auto": Mode(width: 960, fps: 15, rate: 560000, adaptive: true),
  "talk": Mode(width: 768, fps: 5, rate: 280000, adaptive: false),
  "detail": Mode(width: 1536, fps: 30, rate: 1_950_000, adaptive: false),
]

final class Part {
  let file: AVAssetWriter
  let video, audio: AVAssetWriterInput
  let origin: CMTime
  var frames = 0, packets = 0, dropped = 0, boosted = 0
  let offset: Double
  init(_ path: URL, _ start: CMTime, _ offset: Double, _ size: CGSize, _ mode: Mode, _ sound: Bool)
    throws
  {
    origin = start
    self.offset = offset
    file = try AVAssetWriter(outputURL: path, fileType: .mp4)
    video = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.hevc,
        AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
        AVVideoEncoderSpecificationKey: [
          kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
        ],
        AVVideoCompressionPropertiesKey: [
          AVVideoAverageBitRateKey: mode.rate,
          AVVideoExpectedSourceFrameRateKey: mode.fps, AVVideoAllowFrameReorderingKey: false,
          AVVideoMaxKeyFrameIntervalDurationKey: 2.0,
        ],
      ])
    audio = AVAssetWriterInput(
      mediaType: .audio,
      outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24000,
        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48000,
      ])
    for input in sound ? [video, audio] : [video] {
      input.expectsMediaDataInRealTime = true
      guard file.canAdd(input) else { throw Failure("Unsupported encoding settings") }
      file.add(input)
    }
    guard file.startWriting() else { throw file.error ?? Failure("startWriting failed") }
    file.startSession(atSourceTime: start)
  }
  func append(_ sample: CMSampleBuffer, video isVideo: Bool, fast: Bool = false) throws {
    let input = isVideo ? video : audio
    guard input.isReadyForMoreMediaData else {
      dropped += 1
      return
    }
    guard input.append(sample) else { throw file.error ?? Failure("append failed") }
    if isVideo {
      frames += 1
      if fast { boosted += 1 }
    } else {
      packets += 1
    }
  }
  func close(_ duration: Double, _ group: DispatchGroup, _ failure: @escaping (Error) -> Void) {
    guard frames > 0 else {
      file.cancelWriting()
      failure(Failure("No frames in segment"))
      return
    }
    file.endSession(atSourceTime: origin + CMTime(seconds: duration, preferredTimescale: 60000))
    for i in file.inputs { i.markAsFinished() }
    group.enter()
    file.finishWriting { [self] in
      defer { group.leave() }
      do {
        guard file.status == .completed else { throw file.error ?? Failure("finish failed") }
        let url = file.outputURL.deletingPathExtension().appendingPathExtension("mp4")
        try FileManager.default.moveItem(at: file.outputURL, to: url)
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        event([
          "event": "ready", "path": url.path, "start": offset, "duration": duration,
          "bytes": bytes, "frames": frames, "boosted": boosted, "audioPackets": packets,
          "dropped": dropped,
        ])
      } catch { failure(error) }
    }
  }
}

// Sample a small luma grid. A change keeps the high cadence active for 0.7 seconds.
struct Motion {
  var last = [Int](), until = -1.0
  mutating func active(_ buf: CVPixelBuffer, _ t: Double) -> Bool {
    guard CVPixelBufferLockBaseAddress(buf, .readOnly) == kCVReturnSuccess else { return true }
    defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
    guard let p = CVPixelBufferGetBaseAddressOfPlane(buf, 0)?.assumingMemoryBound(to: UInt8.self)
    else { return true }
    let pitch = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
    let w = CVPixelBufferGetWidth(buf)
    let h = CVPixelBufferGetHeight(buf)
    var grid = [Int]()
    var changed = 0
    for y in 0..<18 {
      for x in 0..<32 {
        let v = Int(p[((2 * y + 1) * h / 36) * pitch + (2 * x + 1) * w / 64])
        if !last.isEmpty && abs(v - last[grid.count]) > 14 { changed += 1 }
        grid.append(v)
      }
    }
    last = grid
    if changed >= 14 { until = t + 0.7 }
    return t < until
  }
}
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
  let queue = DispatchQueue(label: "watch.samples"), group = DispatchGroup()
  let lead: Double
  let folder: URL, mode: Mode, size: CGSize, length: Double, span: Double, sound: Bool
  var first: CMTime?, previous: CMSampleBuffer?, lastTime = -1.0, motion = Motion()
  var parts = [Int: Part](), next = 0, failure: Error?, ended = false
  init(
    _ folder: URL, _ mode: Mode, _ size: CGSize, _ length: Double, _ span: Double, _ sound: Bool,
    _ lead: Double
  ) {
    self.folder = folder
    self.mode = mode
    self.size = size
    self.length = length
    self.span = span
    self.lead = lead
    self.sound = sound
  }
  func drain() async {
    await withCheckedContinuation { continuation in
      group.notify(queue: queue) { continuation.resume() }
    }
  }
  func fail(_ e: Error) { queue.async { self.failure = e } }
  func stream(_ stream: SCStream, didStopWithError error: Error) { fail(error) }
  func boundary(_ i: Int) -> Double { i == 0 ? 0 : lead + Double(i - 1) * span }
  func part(_ i: Int) throws -> Part {
    if let part = parts[i] { return part }
    let offset = boundary(i)
    let start = first! + CMTime(seconds: offset, preferredTimescale: 60000)
    let part = try Part(
      folder.appendingPathComponent(String(format: "%04d.partial", i)), start, offset, size, mode,
      sound)
    parts[i] = part
    return part
  }
  // Keep static windows visible even when WindowServer sends no new frames.
  func seed(_ p: Part) throws {
    if p.frames == 0, let old = previous {
      var timing = CMSampleTimingInfo(
        duration: .invalid, presentationTimeStamp: p.origin, decodeTimeStamp: .invalid)
      var clone: CMSampleBuffer?
      let status = CMSampleBufferCreateCopyWithNewTiming(
        allocator: kCFAllocatorDefault, sampleBuffer: old, sampleTimingEntryCount: 1,
        sampleTimingArray: &timing, sampleBufferOut: &clone)
      guard status == noErr, let clone else { throw Failure("Could not retime held frame") }
      try p.append(clone, video: true)
    }
  }
  func tick(_ time: Double, final: Bool = false) throws {
    while boundary(next) < length && (final || time >= boundary(next + 1) + (sound ? 0.35 : 0.10)) {
      let p = try part(next)
      try seed(p)
      p.close(min(boundary(next + 1), length) - p.offset, group, fail)
      parts.removeValue(forKey: next)
      next += 1
    }
  }
  func stream(
    _ stream: SCStream, didOutputSampleBuffer s: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    consume(s, type, external: false)
  }
  func consume(_ s: CMSampleBuffer, _ type: SCStreamOutputType, external: Bool) {
    guard !ended, failure == nil, s.isValid, CMSampleBufferDataIsReady(s) else { return }
    let pts = s.presentationTimeStamp
    guard pts.isNumeric else { return }
    let video = type == .screen
    if video {
      if !external {
        guard
          let a = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
          let status = a.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue
        else { return }
      }
      guard let buf = s.imageBuffer
      else { return }
      guard CVPixelBufferGetWidth(buf) == Int(size.width),
        CVPixelBufferGetHeight(buf) == Int(size.height)
      else {
        failure = Failure("Unexpected output geometry")
        return
      }
      if first == nil {
        first = pts
        event(["event": "started", "width": Int(size.width), "height": Int(size.height)])
      }
    }
    guard let first else { return }
    let t = (pts - first).seconds
    guard t >= 0, t < length else { return }
    let i = t < lead ? 0 : 1 + Int((t - lead) / span)
    guard i >= next else { return }
    do {
      try tick(t)
      // Hold the preceding image across a whole static segment before replacing it.
      if video && i > next { try seed(try part(i - 1)) }
      let p = try part(i)
      if video {
        let fast = !external && mode.adaptive && motion.active(s.imageBuffer!, t)
        if p.frames == 0 && t - p.offset > 0.001 { try seed(p) }
        if !external && mode.adaptive && !fast && p.frames > 0 && t - lastTime < 0.24 { return }
        if t <= lastTime { return }
        try p.append(s, video: true, fast: fast)
        previous = s
        lastTime = t
      } else if type == .audio && sound {
        try p.append(s, video: false)
      }
    } catch { failure = error }
  }
}
// Viewport pixels live in memory only. Require exact 1:1 viewport coordinates.
struct Region {
  let viewport: CGSize
  let rect: CGRect
  init(_ value: String) throws {
    let v = value.split(separator: ",", omittingEmptySubsequences: false).compactMap { Int($0) }
    guard v.count == 6, v.allSatisfy({ (0...8192).contains($0) }),
      v[2] + v[4] <= v[0], v[3] + v[5] <= v[1],
      v[4] >= 32, v[5] >= 32, v[4] <= 4096, v[5] <= 4096,
      v[4] % 2 == 0, v[5] % 2 == 0
    else { throw Failure("Invalid player rectangle") }
    viewport = CGSize(width: v[0], height: v[1])
    rect = CGRect(x: v[2], y: v[1] - v[3] - v[5], width: v[4], height: v[5])
  }
  func crop(_ data: Data) throws -> CIImage {
    guard let source = CIImage(data: data), source.extent == CGRect(origin: .zero, size: viewport)
    else { throw Failure("Unexpected viewport scale or image size") }
    return source.cropped(to: rect).transformed(
      by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
  }
}

// Feed only the isolated tab's player pixels. ScreenCaptureKit is used exclusively
// for opt-in app audio here, never to read the desktop or render the tab.
func pipeCapture(_ args: [String]) async throws {
  let region = try Region(args[2])
  guard
    let length = Double(args[3]), (1...600).contains(length),
    let span = Double(args[4]), (2...60).contains(span),
    let lead = Double(args[5]), (1...60).contains(lead),
    let mode = modes[args[6]], let id = UInt32(args[8])
  else { throw Failure("Invalid frame pipe settings") }
  let size = region.rect.size
  let rec = Recorder(URL(fileURLWithPath: args[7]), mode, size, length, span, id != 0, lead)
  var audioStream: SCStream?
  if id != 0 {
    guard CGPreflightScreenCaptureAccess() else {
      throw Failure("System audio permission required")
    }
    let content = try await SCShareableContent.excludingDesktopWindows(
      true, onScreenWindowsOnly: true)
    guard let w = content.windows.first(where: { $0.windowID == id && $0.windowLayer == 0 }),
      w.owningApplication?.applicationName == "ChatGPT"
    else { throw Failure("Expected the verified ChatGPT browser window for audio") }
    let cfg = SCStreamConfiguration()
    cfg.capturesAudio = true
    cfg.sampleRate = 48000
    cfg.channelCount = 1
    cfg.width = 64
    cfg.height = 64
    let stream = SCStream(
      filter: SCContentFilter(desktopIndependentWindow: w),
      configuration: cfg, delegate: rec)
    try stream.addStreamOutput(rec, type: .audio, sampleHandlerQueue: rec.queue)
    try await stream.startCapture()
    audioStream = stream
  }
  let ctx = CIContext(options: [.cacheIntermediates: false])
  let clock = CMClockGetHostTimeClock()
  let epoch = CMClockGetTime(clock).seconds - Date().timeIntervalSince1970
  event(["event": "listening"])
  // Each line contains a wall-clock timestamp in ms and a base64 browser snapshot.
  // Browser and recorder must run on the same Mac. Never fill long browser stalls.
  var last = -1.0
  var complete = false
  while let line = readLine() {
    if line == "end" {
      complete = true
      break
    }
    try autoreleasepool {
      let pair = line.split(separator: " ", maxSplits: 1)
      guard pair.count == 2, let stamp = Double(pair[0]), stamp.isFinite,
        pair[1].count < 16_000_000,
        let data = Data(base64Encoded: String(pair[1]))
      else { throw Failure("Invalid frame") }
      let image = try region.crop(data)
      let pts = stamp / 1000 + epoch
      let age = CMClockGetTime(clock).seconds - pts
      guard (-0.1...2).contains(age), pts > last, last < 0 || pts - last < 2.0
      else { throw Failure("Stale frame or stalled browser") }
      last = pts
      var raw: CVPixelBuffer?
      guard
        CVPixelBufferCreate(
          nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
          [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &raw) == kCVReturnSuccess,
        let buf = raw
      else { throw Failure("Pixel buffer allocation failed") }
      ctx.render(image, to: buf)
      var fmt: CMVideoFormatDescription?
      var sample: CMSampleBuffer?
      var timing = CMSampleTimingInfo(
        duration: .invalid,
        presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 1_000_000),
        decodeTimeStamp: .invalid)
      guard
        CMVideoFormatDescriptionCreateForImageBuffer(
          allocator: nil, imageBuffer: buf,
          formatDescriptionOut: &fmt) == noErr, let fmt,
        CMSampleBufferCreateReadyWithImageBuffer(
          allocator: nil, imageBuffer: buf,
          formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
        let sample
      else { throw Failure("Frame conversion failed") }
      try rec.queue.sync {
        rec.consume(sample, .screen, external: true)
        if let e = rec.failure { throw e }
      }
    }
  }
  if let stream = audioStream { try await stream.stopCapture() }
  try rec.queue.sync {
    rec.ended = true
    if let e = rec.failure { throw e }
    guard complete, let first = rec.first, last - first.seconds >= length - 1.1,
      CMClockGetTime(clock).seconds - first.seconds >= length - 0.05
    else { throw Failure("Incomplete browser session") }
    try rec.tick(length, final: true)
  }
  await rec.drain()
  if let e = rec.queue.sync(execute: { rec.failure }) { throw e }
  event(["event": "done", "segments": rec.next])
}

@main struct Main {
  static func main() async {
    do { try await run() } catch {
      event(["event": "error", "message": error.localizedDescription])
      exit(1)
    }
  }
  static func run() async throws {
    _ = NSApplication.shared.setActivationPolicy(.prohibited)
    let args = CommandLine.arguments
    if args.count == 3 && args[1] == "preview" {
      let region = try Region(args[2])
      let image = try region.crop(FileHandle.standardInput.readDataToEndOfFile())
      guard
        let data = CIContext().jpegRepresentation(
          of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
      else { throw Failure("Preview failed") }
      FileHandle.standardOutput.write(data)
      return
    }
    if args.count == 9 && args[1] == "pipe" {
      try await pipeCapture(args)
      return
    }
    guard CGPreflightScreenCaptureAccess() else {
      throw Failure("Grant Screen & System Audio Recording to host app in System Settings")
    }
    let content = try await SCShareableContent.excludingDesktopWindows(
      true, onScreenWindowsOnly: true)
    let windows = content.windows.filter {
      $0.windowLayer == 0 && $0.owningApplication != nil && $0.frame.width >= 160
    }
    if args.count == 2 && args[1] == "windows" {
      for w in windows {
        event([
          "id": w.windowID, "app": w.owningApplication!.applicationName,
          "width": w.frame.width, "height": w.frame.height,
        ])
      }
      return
    }
    guard args.count == 10, let lead = Double(args[9]), let id = UInt32(args[1]),
      let w = windows.first(where: { $0.windowID == id }),
      let mode = modes[args[3]], let length = Double(args[4]), let span = Double(args[5]),
      (1...600).contains(length), (2...60).contains(span)
    else { throw Failure("Check window ID and options") }
    let fields = args[2].split(separator: ",", omittingEmptySubsequences: false)
    guard fields.count == 4 else { throw Failure("Crop requires x,y,width,height") }
    let r = fields.compactMap { Double($0) }
    guard r.count == 4, r.allSatisfy({ $0.isFinite && $0 >= 0 }), r[2] >= 64, r[3] >= 64,
      r[0] + r[2] <= w.frame.width, r[1] + r[3] <= w.frame.height
    else { throw Failure("Invalid window-local crop in points") }
    let crop = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
    let scale = min(1, CGFloat(mode.width) / max(crop.width, crop.height))
    let cfg = SCStreamConfiguration()
    cfg.sourceRect = crop
    cfg.ignoreShadowsSingleWindow = true
    cfg.showsCursor = false
    cfg.width = Int(crop.width * scale / 2) * 2
    cfg.height = Int(crop.height * scale / 2) * 2
    guard min(cfg.width, cfg.height) >= 32 else { throw Failure("Crop too narrow") }
    cfg.queueDepth = 5
    cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: Int32(mode.fps))
    cfg.capturesAudio = args[6] == "yes"
    cfg.sampleRate = 48000
    cfg.channelCount = 1
    let rec = Recorder(
      URL(fileURLWithPath: args[7]), mode, CGSize(width: cfg.width, height: cfg.height), length,
      span, cfg.capturesAudio, lead)
    guard args[8] == "\(Int(w.frame.width))x\(Int(w.frame.height))" else {
      throw Failure("Window size changed; recheck crop")
    }
    let stream = SCStream(
      filter: SCContentFilter(desktopIndependentWindow: w), configuration: cfg, delegate: rec)
    try stream.addStreamOutput(rec, type: .screen, sampleHandlerQueue: rec.queue)
    if cfg.capturesAudio {
      try stream.addStreamOutput(rec, type: .audio, sampleHandlerQueue: rec.queue)
    }
    try await stream.startCapture()
    let start = ProcessInfo.processInfo.systemUptime
    var checked = -1.0
    while true {
      try await Task.sleep(nanoseconds: 100_000_000)
      let elapsed = ProcessInfo.processInfo.systemUptime - start
      if elapsed - checked >= 0.35 {
        checked = elapsed
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]]
        guard let row = info?.first, let bounds = row[kCGWindowBounds as String] as? [String: Any],
          let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
          frame.size == w.frame.size, (row[kCGWindowIsOnscreen as String] as? Bool) == true,
          (row[kCGWindowOwnerPID as String] as? Int32) == w.owningApplication?.processID
        else {
          try? await stream.stopCapture()
          throw Failure("Target window changed or disappeared")
        }
      }
      let done = try rec.queue.sync { () throws -> Bool in
        if let e = rec.failure { throw e }
        guard let first = rec.first else {
          if elapsed > 4 { throw Failure("No complete screen frames") }
          return false
        }
        let t = (CMClockGetTime(CMClockGetHostTimeClock()) - first).seconds
        guard t >= -1, t < elapsed + 3 else { throw Failure("Screen clock mismatch") }
        try rec.tick(t)
        return t >= length + 0.18
      }
      if done { break }
      if elapsed > length + 6 { throw Failure("Capture timeout") }
    }
    try await stream.stopCapture()
    try rec.queue.sync {
      rec.ended = true
      try rec.tick(length, final: true)
    }
    await rec.drain()
    if let e = rec.queue.sync(execute: { rec.failure }) { throw e }
    event(["event": "done", "segments": rec.next])
  }
}
