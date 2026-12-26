import CoreMotion
import Flutter

enum ShakeBridge {
  private static let motion = CMMotionManager()
  private static var peaks = 0
  private static var firstPeak: TimeInterval = 0
  private static var lastPeak: TimeInterval = 0
  private static var lastShake: TimeInterval = 0
  private static var push = 0.0

  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "gymmane/shake", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "start":
        result(start(channel))
      case "stop":
        motion.stopAccelerometerUpdates()
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func start(_ channel: FlutterMethodChannel) -> Bool {
    guard motion.isAccelerometerAvailable else { return false }
    if motion.isAccelerometerActive { return true }
    motion.accelerometerUpdateInterval = 0.02
    motion.startAccelerometerUpdates(to: .main) { data, _ in
      guard let data = data else { return }
      if let direction = shake(data.acceleration, at: data.timestamp) {
        channel.invokeMethod("shake", arguments: direction)
      }
    }
    return true
  }

  /// Two peaks over 2.2 g within 0.9 s count as a shake, as on Android.
  /// Core Motion's axes have the opposite sign to Android's.
  private static func shake(_ a: CMAcceleration, at now: TimeInterval) -> Int? {
    let g = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
    guard g >= 2.2, now - lastPeak >= 0.09 else { return nil }
    if now - firstPeak > 0.9 {
      peaks = 0
      firstPeak = now
      push = 0
    }
    peaks += 1
    lastPeak = now
    if abs(a.x) > abs(push) { push = a.x }
    guard peaks >= 2, now - lastShake > 1.2 else { return nil }
    lastShake = now
    peaks = 0
    return push < 0 ? -1 : 1
  }
}
