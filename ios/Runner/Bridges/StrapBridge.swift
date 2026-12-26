import CoreBluetooth
import Flutter
import UIKit

/// Reads any monitor that speaks the standard Bluetooth heart rate profile.
final class StrapBridge: NSObject {
  private static let shared = StrapBridge()
  fileprivate static let service = CBUUID(string: "180D")
  private static let measurement = CBUUID(string: "2A37")

  private var channel: FlutterMethodChannel?
  // Created on first use: making one is what shows the Bluetooth permission prompt.
  private var central: CBCentralManager?
  private var wanted: UUID?
  private var peripheral: CBPeripheral?
  private var pendingPermission: [FlutterResult] = []
  private var pendingPair: FlutterResult?
  private weak var picker: StrapPicker?

  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "gymmane/strap", binaryMessenger: messenger)
    shared.channel = channel
    channel.setMethodCallHandler { call, result in
      shared.handle(call, result)
    }
  }

  private var granted: Bool { CBCentralManager.authorization == .allowedAlways }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "canPair":
      #if targetEnvironment(simulator)
      result(false)
      #else
      result(true)
      #endif
    case "available":
      result(central?.state != .unsupported)
    case "granted":
      result(granted)
    case "permission":
      askPermission(result)
    case "pair":
      pair(result)
    case "forget":
      if let id = (call.arguments as? String).flatMap(UUID.init(uuidString:)), id == wanted { stop() }
      result(nil)
    case "start":
      result(start(call.arguments as? String))
    case "stop":
      stop()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  @discardableResult
  private func manager() -> CBCentralManager {
    if let central = central { return central }
    let made = CBCentralManager(delegate: self, queue: nil)
    central = made
    return made
  }

  private func askPermission(_ result: @escaping FlutterResult) {
    guard CBCentralManager.authorization == .notDetermined else {
      result(granted)
      return
    }
    pendingPermission.append(result)
    manager()
  }

  private func start(_ id: String?) -> Bool {
    guard granted, let uuid = id.flatMap(UUID.init(uuidString:)) else { return false }
    stop()
    wanted = uuid
    manager()
    connect()
    return true
  }

  /// Connection requests never time out on iOS, so this also covers a strap that is put on later.
  private func connect() {
    guard let central = central, central.state == .poweredOn, let id = wanted else { return }
    guard let found = central.retrievePeripherals(withIdentifiers: [id]).first else { return }
    peripheral = found
    found.delegate = self
    central.connect(found)
  }

  private func stop() {
    wanted = nil
    if let peripheral = peripheral { central?.cancelPeripheralConnection(peripheral) }
    peripheral = nil
  }

  private func pair(_ result: @escaping FlutterResult) {
    finishPairing(nil)
    guard granted, let presenter = Presenter.top else {
      result(nil)
      return
    }
    pendingPair = result
    let picker = StrapPicker { [weak self] picked in self?.finishPairing(picked) }
    self.picker = picker
    let sheet = UINavigationController(rootViewController: picker)
    sheet.presentationController?.delegate = picker
    presenter.present(sheet, animated: true)
    manager()
    scan()
  }

  private func scan() {
    guard let central = central, central.state == .poweredOn, let picker = picker else { return }
    // Straps already connected to the phone stop advertising, so a scan alone misses them.
    central.retrieveConnectedPeripherals(withServices: [Self.service]).forEach { picker.add($0, name: $0.name) }
    central.scanForPeripherals(withServices: [Self.service])
  }

  private func finishPairing(_ picked: (id: UUID, name: String)?) {
    if central?.state == .poweredOn { central?.stopScan() }
    picker = nil
    guard let result = pendingPair else { return }
    pendingPair = nil
    result(picked.map { ["id": $0.id.uuidString, "name": $0.name] })
  }

  private func lost() {
    channel?.invokeMethod("lost", arguments: nil)
  }

  private static func bpm(_ data: Data) -> Int? {
    let bytes = [UInt8](data)
    guard bytes.count >= 2 else { return nil }
    if bytes[0] & 1 == 0 { return Int(bytes[1]) }
    guard bytes.count >= 3 else { return nil }
    return Int(bytes[1]) | Int(bytes[2]) << 8
  }
}

extension StrapBridge: CBCentralManagerDelegate {
  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    if CBCentralManager.authorization != .notDetermined {
      let waiting = pendingPermission
      pendingPermission = []
      waiting.forEach { $0(granted) }
    }
    if central.state == .poweredOn {
      connect()
      scan()
    } else if peripheral != nil {
      peripheral = nil
      lost()
    }
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
    picker?.add(peripheral, name: name)
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    guard peripheral.identifier == wanted else {
      central.cancelPeripheralConnection(peripheral)
      return
    }
    peripheral.discoverServices([Self.service])
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    retry(peripheral)
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    guard peripheral.identifier == wanted else { return }
    lost()
    retry(peripheral)
  }

  private func retry(_ dropped: CBPeripheral) {
    let id = dropped.identifier
    guard id == wanted else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
      guard let self = self, self.wanted == id, self.peripheral?.state != .connected else { return }
      self.connect()
    }
  }
}

extension StrapBridge: CBPeripheralDelegate {
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    peripheral.services?.filter { $0.uuid == Self.service }.forEach {
      peripheral.discoverCharacteristics([Self.measurement], for: $0)
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    service.characteristics?.filter { $0.uuid == Self.measurement }.forEach {
      peripheral.setNotifyValue(true, for: $0)
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    guard peripheral.identifier == wanted, characteristic.uuid == Self.measurement,
          let bpm = characteristic.value.flatMap(Self.bpm), bpm > 0
    else { return }
    channel?.invokeMethod("bpm", arguments: bpm)
  }
}

private final class StrapPicker: UITableViewController, UIAdaptivePresentationControllerDelegate {
  private var found: [(id: UUID, name: String)] = []
  private var onDone: (((id: UUID, name: String)?) -> Void)?

  init(onDone: @escaping ((id: UUID, name: String)?) -> Void) {
    self.onDone = onDone
    super.init(style: .insetGrouped)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not used")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Bluetooth"
    let spinner = UIActivityIndicatorView(style: .medium)
    spinner.startAnimating()
    navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
    navigationItem.leftBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "strap")
  }

  func add(_ peripheral: CBPeripheral, name: String?) {
    let label = name ?? ""
    if let row = found.firstIndex(where: { $0.id == peripheral.identifier }) {
      guard !label.isEmpty, found[row].name != label else { return }
      found[row].name = label
    } else {
      found.append((id: peripheral.identifier, name: label))
    }
    tableView.reloadData()
  }

  @objc private func cancel() {
    finish(nil)
  }

  private func finish(_ picked: (id: UUID, name: String)?) {
    let done = onDone
    onDone = nil
    dismiss(animated: true) { done?(picked) }
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    onDone?(nil)
    onDone = nil
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    found.count
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "strap", for: indexPath)
    let strap = found[indexPath.row]
    var content = cell.defaultContentConfiguration()
    content.text = strap.name.isEmpty ? String(strap.id.uuidString.prefix(8)) : strap.name
    content.image = UIImage(systemName: "heart.fill")
    cell.contentConfiguration = content
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    finish(found[indexPath.row])
  }
}
