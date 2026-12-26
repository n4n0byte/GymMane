import AVFoundation
import Accelerate
import Flutter
import Photos

enum VideoBridge {
  private static let worker = DispatchQueue(label: "com.gymmane.app.video", qos: .userInitiated)
  private static var writer: Mp4Writer?

  static func register(with messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "gymmane/video", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "start":
          guard let path = args["path"] as? String else {
            result(failure("path"))
            return
          }
          let width = args["width"] as? Int ?? 1080
          let height = args["height"] as? Int ?? 1920
          let fps = args["fps"] as? Int ?? 30
          run(result) {
            writer?.cancel()
            writer = nil
            writer = try Mp4Writer(path: path, width: width, height: height, fps: fps)
            return true
          }
        case "frame":
          guard let rgba = (args["rgba"] as? FlutterStandardTypedData)?.data else {
            result(failure("rgba"))
            return
          }
          let stride = args["stride"] as? Int ?? 0
          run(result) {
            guard let writer = writer else { throw VideoError.notStarted }
            try writer.frame(rgba, stride: stride)
            return true
          }
        case "finish":
          run(result) {
            guard let current = writer else { throw VideoError.notStarted }
            writer = nil
            return try current.finish()
          }
        case "cancel":
          run(result) {
            writer?.cancel()
            writer = nil
            return true
          }
        case "save":
          guard let path = args["path"] as? String else {
            result(failure("path"))
            return
          }
          save(URL(fileURLWithPath: path), name: args["name"] as? String ?? "gymmane.mp4", result)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
  }

  private static func failure(_ message: String) -> FlutterError {
    FlutterError(code: "video", message: message, details: nil)
  }

  private static func run(_ result: @escaping FlutterResult, _ job: @escaping () throws -> Any?) {
    worker.async {
      let reply: Any?
      do {
        reply = try job()
      } catch {
        reply = failure(String(describing: error))
      }
      DispatchQueue.main.async { result(reply) }
    }
  }

  private static func save(_ file: URL, name: String, _ result: @escaping FlutterResult) {
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      guard status == .authorized || status == .limited else {
        DispatchQueue.main.async { result(false) }
        return
      }
      PHPhotoLibrary.shared().performChanges({
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = name
        PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: file, options: options)
      }, completionHandler: { saved, error in
        DispatchQueue.main.async {
          if let error = error {
            result(failure(error.localizedDescription))
          } else {
            result(saved)
          }
        }
      })
    }
  }
}

private enum VideoError: Error {
  case notStarted
  case frameSize
  case encoder(Error?)
}

private final class Mp4Writer {
  private let url: URL
  private let width: Int
  private let height: Int
  private let fps: Int
  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let adaptor: AVAssetWriterInputPixelBufferAdaptor
  private var count = 0

  init(path: String, width: Int, height: Int, fps: Int) throws {
    url = URL(fileURLWithPath: path)
    self.width = width
    self.height = height
    self.fps = fps
    try? FileManager.default.removeItem(at: url)
    writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: width,
      AVVideoHeightKey: height,
      AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: 10_000_000,
        AVVideoExpectedSourceFrameRateKey: fps,
        AVVideoMaxKeyFrameIntervalKey: fps,
      ],
    ])
    input.expectsMediaDataInRealTime = false
    adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
    ])
    guard writer.canAdd(input) else { throw VideoError.encoder(nil) }
    writer.add(input)
    guard writer.startWriting() else { throw VideoError.encoder(writer.error) }
    writer.startSession(atSourceTime: .zero)
  }

  /// `stride` is the source width in pixels, which can be one more than the video's even width.
  func frame(_ rgba: Data, stride: Int) throws {
    let sourceWidth = stride > 0 ? stride : width
    guard sourceWidth >= width, rgba.count >= sourceWidth * height * 4 else { throw VideoError.frameSize }
    while !input.isReadyForMoreMediaData {
      guard writer.status == .writing else { throw VideoError.encoder(writer.error) }
      Thread.sleep(forTimeInterval: 0.005)
    }
    guard writer.status == .writing, let pool = adaptor.pixelBufferPool else {
      throw VideoError.encoder(writer.error)
    }
    var made: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
    guard let buffer = made else { throw VideoError.encoder(nil) }
    try fill(buffer, from: rgba, rowBytes: sourceWidth * 4)
    guard adaptor.append(buffer, withPresentationTime: time(count)) else {
      throw VideoError.encoder(writer.error)
    }
    count += 1
  }

  func finish() throws -> String {
    // Finishing a writer that already failed raises an Objective-C exception.
    guard writer.status == .writing else { throw VideoError.encoder(writer.error) }
    input.markAsFinished()
    writer.endSession(atSourceTime: time(count))
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    guard writer.status == .completed else { throw VideoError.encoder(writer.error) }
    return url.path
  }

  func cancel() {
    if writer.status == .writing { writer.cancelWriting() }
    try? FileManager.default.removeItem(at: url)
  }

  private func time(_ frame: Int) -> CMTime {
    CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))
  }

  private func fill(_ buffer: CVPixelBuffer, from rgba: Data, rowBytes: Int) throws {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let target = CVPixelBufferGetBaseAddress(buffer) else { throw VideoError.encoder(nil) }
    let status: vImage_Error = rgba.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return kvImageNullPointerArgument }
      var source = vImage_Buffer(
        data: UnsafeMutableRawPointer(mutating: base),
        height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
      var output = vImage_Buffer(
        data: target,
        height: vImagePixelCount(height), width: vImagePixelCount(width),
        rowBytes: CVPixelBufferGetBytesPerRow(buffer))
      let bgra: [UInt8] = [2, 1, 0, 3]
      return vImagePermuteChannels_ARGB8888(&source, &output, bgra, vImage_Flags(kvImageNoFlags))
    }
    guard status == kvImageNoError else { throw VideoError.frameSize }
  }
}
