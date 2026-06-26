import CoreBluetooth
import Foundation
import IOBluetooth
import UserNotifications

struct AccessoryBatteryDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let percent: Int
    let source: String

    var isLow: Bool {
        percent <= 20
    }

    var state: AccessoryBatteryState {
        if percent <= 20 {
            return .low
        }
        if percent <= 50 {
            return .warning
        }
        return .good
    }
}

enum AccessoryBatteryState: Sendable {
    case good
    case warning
    case low

    var label: String {
        switch self {
        case .good:
            return "OK"
        case .warning:
            return "LOW"
        case .low:
            return "CHARGE"
        }
    }
}

enum AccessoryBatteryClassifier {
    static func symbolName(for device: AccessoryBatteryDevice) -> String {
        let lower = device.name.lowercased()
        if lower.contains("akko") {
            return "keyboard"
        }
        if lower.contains("wh-1000") {
            return "headphones"
        }
        if lower.contains("keyboard") || lower.contains("键盘") {
            return "keyboard"
        }
        if lower.contains("trackpad") || lower.contains("触控板") || lower.contains("妙控板") {
            return "rectangle.and.hand.point.up.left"
        }
        if lower.contains("mouse") || lower.contains("鼠标") {
            return "computermouse"
        }
        if lower.contains("airpods") || lower.contains("headphone") || lower.contains("耳机") {
            return "headphones"
        }
        return "dot.radiowaves.left.and.right"
    }

    static func compactName(for device: AccessoryBatteryDevice) -> String {
        let lower = device.name.lowercased()
        if lower.contains("akko") {
            return "AKKO"
        }
        if lower.contains("wh-1000") {
            return "WH"
        }
        if lower.contains("trackpad") || lower.contains("触控板") || lower.contains("妙控板") {
            return "PAD"
        }
        if lower.contains("keyboard") || lower.contains("键盘") {
            return "KEY"
        }
        if lower.contains("mouse") || lower.contains("鼠标") {
            return "MSE"
        }
        if lower.contains("airpods") || lower.contains("headphone") || lower.contains("耳机") {
            return "HP"
        }
        return String(device.name.prefix(6)).uppercased()
    }

}

@MainActor
final class AccessoryBatteryViewModel: ObservableObject {
    @Published var devices: [AccessoryBatteryDevice] = []
    @Published var lastUpdated: Date?

    private let reader = AccessoryBatteryReader()
    private let bleReader = AccessoryBLEBatteryReader()
    private var notifiedBatteryLevelByDeviceID: [String: Int] = [:]
    private var systemDevices: [AccessoryBatteryDevice] = []
    private var bleDevices: [AccessoryBatteryDevice] = []

    var primaryDevice: AccessoryBatteryDevice? {
        devices.first
    }

    func start() {
        if canPostNotifications {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        bleReader.onDevicesChanged = { [weak self] devices in
            guard let self else {
                return
            }
            self.bleDevices = devices
            self.publishDevices()
        }
        bleReader.start()
        refresh()
    }

    func refresh() {
        bleReader.refresh()
        systemDevices = reader.readDevices()
        publishDevices()
    }

    private func publishDevices() {
        var byKey: [String: AccessoryBatteryDevice] = [:]
        for device in systemDevices + bleDevices {
            byKey[device.id] = device
        }
        devices = Array(byKey.values).sorted { lhs, rhs in
            if lhs.percent == rhs.percent {
                return lhs.name < rhs.name
            }
            return lhs.percent < rhs.percent
        }
        lastUpdated = Date()
        notifyIfNeeded(devices: devices)
    }

    private func notifyIfNeeded(devices: [AccessoryBatteryDevice]) {
        guard canPostNotifications else {
            return
        }

        for device in devices {
            guard let level = notificationLevel(for: device) else {
                notifiedBatteryLevelByDeviceID.removeValue(forKey: device.id)
                continue
            }
            guard (notifiedBatteryLevelByDeviceID[device.id] ?? Int.max) > level else {
                continue
            }
            notifiedBatteryLevelByDeviceID[device.id] = level

            let content = UNMutableNotificationContent()
            content.title = level == 5
                ? "\(AccessoryBatteryClassifier.compactName(for: device)) battery critical"
                : "\(AccessoryBatteryClassifier.compactName(for: device)) needs charging"
            content.body = "\(device.name) is at \(device.percent)%."
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: "notch-meter-low-battery-\(device.id)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request)
        }

        let lowIDs = Set(devices.filter { notificationLevel(for: $0) != nil }.map(\.id))
        notifiedBatteryLevelByDeviceID = notifiedBatteryLevelByDeviceID.filter { lowIDs.contains($0.key) }
    }

    private func notificationLevel(for device: AccessoryBatteryDevice) -> Int? {
        if device.percent < 5 {
            return 5
        }
        if device.percent <= 20 {
            return 20
        }
        return nil
    }

    private var canPostNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }
}

final class AccessoryBatteryReader: @unchecked Sendable {
    private var cachedPercentByID: [String: Int] = [:]

    @MainActor
    func readDevices() -> [AccessoryBatteryDevice] {
        let nameByAddress = readBluetoothDeviceNamesByAddress()
        let connectedAddressStrings = readConnectedBluetoothAddressStrings()
        var byID: [String: AccessoryBatteryDevice] = [:]
        for device in readIOBluetoothDevices(connectedAddressStrings: connectedAddressStrings)
            + readIORegistryDevices(nameByAddress: nameByAddress)
            + readSystemProfilerDevices() {
            guard device.percent > 0, device.percent <= 100 else {
                continue
            }
            cachedPercentByID[device.id] = device.percent
            byID[device.id] = device
        }
        return Array(byID.values)
    }

    private func readIOBluetoothDevices(connectedAddressStrings: [String]) -> [AccessoryBatteryDevice] {
        var devicesByAddress: [String: IOBluetoothDevice] = [:]

        for device in (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? [] {
            devicesByAddress[normalizeBluetoothAddress(device.addressString ?? device.name ?? UUID().uuidString)] = device
        }
        for device in (IOBluetoothDevice.recentDevices(0) as? [IOBluetoothDevice]) ?? [] {
            devicesByAddress[normalizeBluetoothAddress(device.addressString ?? device.name ?? UUID().uuidString)] = device
        }
        for address in connectedAddressStrings {
            if let device = bluetoothDevice(addressString: address) {
                devicesByAddress[normalizeBluetoothAddress(address)] = device
            }
        }

        return devicesByAddress.values.compactMap { device in
            let rawPercent = readBatteryPercent(from: device)
            let address = normalizeBluetoothAddress(device.addressString ?? device.name ?? "unknown")
            let name = device.name ?? address
            let id = "bt-\(address)"
            guard device.isConnected() || rawPercent > 0 else {
                return nil
            }
            if rawPercent > 0, rawPercent <= 100 {
                cachedPercentByID[id] = rawPercent
                return AccessoryBatteryDevice(id: id, name: name, percent: rawPercent, source: "IOBluetooth")
            }
            if let cached = cachedPercentByID[id], cached > 0, cached <= 100 {
                return AccessoryBatteryDevice(id: id, name: name, percent: cached, source: "IOBluetooth")
            }
            return nil
        }
    }

    private func bluetoothDevice(addressString: String) -> IOBluetoothDevice? {
        let selector = NSSelectorFromString("deviceWithAddressString:")
        guard IOBluetoothDevice.responds(to: selector) else {
            return nil
        }
        return IOBluetoothDevice.perform(selector, with: addressString as NSString)?
            .takeUnretainedValue() as? IOBluetoothDevice
    }

    private func readBatteryPercent(from device: IOBluetoothDevice) -> Int {
        let selectorNames = [
            "headsetBatteryPercent",
            "batteryPercentCombined",
            "batteryPercentSingle",
            "batteryPercentLeft",
            "batteryPercentRight",
            "batteryPercentCase"
        ]

        for selectorName in selectorNames {
            let selector = NSSelectorFromString(selectorName)
            guard device.responds(to: selector) else {
                continue
            }
            typealias BatteryMessage = @convention(c) (AnyObject, Selector) -> Int32
            let implementation = device.method(for: selector)
            let method = unsafeBitCast(implementation, to: BatteryMessage.self)
            let value = Int(method(device, selector))
            if value > 0, value <= 100 {
                return value
            }
        }

        return 0
    }

    private func readIORegistryDevices(nameByAddress: [String: String]) -> [AccessoryBatteryDevice] {
        guard let data = run("/usr/sbin/ioreg", args: ["-a", "-r", "-c", "AppleDeviceManagementHIDEventService"]),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] else {
            return []
        }

        return plist.compactMap { item in
            guard let percent = intValue(item["BatteryPercent"]),
                  boolValue(item["Built-In"]) != true else {
                return nil
            }

            let address = stringValue(item["DeviceAddress"]) ?? stringValue(item["SerialNumber"]) ?? "unknown"
            let normalizedAddress = normalizeBluetoothAddress(address)
            let product = stringValue(item["Product"])
            let name = product ?? nameByAddress[normalizedAddress] ?? address
            return AccessoryBatteryDevice(id: "bt-\(normalizedAddress)", name: name, percent: percent, source: "ioreg")
        }
    }

    private func readBluetoothDeviceNamesByAddress() -> [String: String] {
        guard let data = run("/usr/sbin/system_profiler", args: ["SPBluetoothDataType", "-json"]),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return [:]
        }

        var names: [String: String] = [:]
        collectBluetoothNames(from: json, into: &names)
        return names
    }

    private func readConnectedBluetoothAddressStrings() -> [String] {
        guard let data = run("/usr/sbin/system_profiler", args: ["SPBluetoothDataType", "-json"]),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        var addresses: [String] = []
        collectConnectedBluetoothAddresses(from: json, isConnectedList: false, into: &addresses)
        return addresses
    }

    private func readSystemProfilerDevices() -> [AccessoryBatteryDevice] {
        guard let data = run("/usr/sbin/system_profiler", args: ["SPBluetoothDataType", "-json"]),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var devices: [AccessoryBatteryDevice] = []
        collectBatteryDevices(from: json, inheritedName: nil, into: &devices)
        return devices
    }

    private func collectBluetoothNames(from value: Any, into names: inout [String: String]) {
        if let dictionary = value as? [String: Any] {
            for (key, child) in dictionary {
                if let childDictionary = child as? [String: Any],
                   let address = stringValue(childDictionary["device_address"]) {
                    names[normalizeBluetoothAddress(address)] = key
                }
                collectBluetoothNames(from: child, into: &names)
            }
        } else if let array = value as? [Any] {
            for child in array {
                collectBluetoothNames(from: child, into: &names)
            }
        }
    }

    private func collectConnectedBluetoothAddresses(from value: Any, isConnectedList: Bool, into addresses: inout [String]) {
        if let dictionary = value as? [String: Any] {
            for (key, child) in dictionary {
                let childIsConnectedList = isConnectedList || key == "device_connected"
                if childIsConnectedList,
                   let childDictionary = child as? [String: Any],
                   let address = stringValue(childDictionary["device_address"]) {
                    addresses.append(address)
                }
                collectConnectedBluetoothAddresses(from: child, isConnectedList: childIsConnectedList, into: &addresses)
            }
        } else if let array = value as? [Any] {
            for child in array {
                collectConnectedBluetoothAddresses(from: child, isConnectedList: isConnectedList, into: &addresses)
            }
        }
    }

    private func collectBatteryDevices(from value: Any, inheritedName: String?, into devices: inout [AccessoryBatteryDevice]) {
        if let dictionary = value as? [String: Any] {
            let name = stringValue(dictionary["_name"]) ?? stringValue(dictionary["device_name"]) ?? inheritedName
            let percent = firstBatteryPercent(in: dictionary)
            if let percent, let name {
                devices.append(AccessoryBatteryDevice(id: "sp-\(name)", name: name, percent: percent, source: "system_profiler"))
            }

            for child in dictionary.values {
                collectBatteryDevices(from: child, inheritedName: name, into: &devices)
            }
        } else if let array = value as? [Any] {
            for child in array {
                collectBatteryDevices(from: child, inheritedName: inheritedName, into: &devices)
            }
        }
    }

    private func firstBatteryPercent(in dictionary: [String: Any]) -> Int? {
        for key in ["device_batteryPercent", "batteryPercent", "BatteryPercent", "device_batteryLevel"] {
            if let percent = intValue(dictionary[key]) {
                return percent
            }
            if let text = stringValue(dictionary[key]), let percent = parsePercent(text) {
                return percent
            }
        }

        for (key, value) in dictionary where key.lowercased().contains("battery") {
            if let percent = intValue(value) {
                return percent
            }
            if let text = stringValue(value), let percent = parsePercent(text) {
                return percent
            }
        }

        return nil
    }

    private func run(_ launchPath: String, args: [String]) -> Data? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = args
        process.standardOutput = pipe
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                return nil
            }
            return pipe.fileHandleForReading.readDataToEndOfFile()
        } catch {
            return nil
        }
    }

    private func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int {
            return int
        }
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let string = value as? String {
            return parsePercent(string) ?? Int(string)
        }
        return nil
    }

    private func stringValue(_ value: Any?) -> String? {
        if let string = value as? String, !string.isEmpty {
            return string
        }
        return nil
    }

    private func boolValue(_ value: Any?) -> Bool? {
        if let bool = value as? Bool {
            return bool
        }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        if let string = value as? String {
            if string.caseInsensitiveCompare("yes") == .orderedSame {
                return true
            }
            if string.caseInsensitiveCompare("true") == .orderedSame {
                return true
            }
            if string.caseInsensitiveCompare("no") == .orderedSame {
                return false
            }
            if string.caseInsensitiveCompare("false") == .orderedSame {
                return false
            }
        }
        return nil
    }

    private func parsePercent(_ text: String) -> Int? {
        let digits = text.compactMap { character -> Character? in
            character.isNumber ? character : nil
        }
        guard !digits.isEmpty else {
            return nil
        }
        return Int(String(digits))
    }

    private func normalizeBluetoothAddress(_ address: String) -> String {
        address
            .lowercased()
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
final class AccessoryBLEBatteryReader: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    var onDevicesChanged: (([AccessoryBatteryDevice]) -> Void)?

    private let batteryService = CBUUID(string: "180F")
    private let batteryLevel = CBUUID(string: "2A19")
    private var central: CBCentralManager?
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var devicesByID: [String: AccessoryBatteryDevice] = [:]

    func start() {
        guard central == nil else {
            return
        }
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func refresh() {
        guard central?.state == .poweredOn else {
            return
        }
        readConnectedBatteryPeripherals()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            return
        }
        readConnectedBatteryPeripherals()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([batteryService])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        peripheralsByID.removeValue(forKey: peripheral.identifier)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil else {
            return
        }
        for service in peripheral.services ?? [] where service.uuid == batteryService {
            peripheral.discoverCharacteristics([batteryLevel], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil else {
            return
        }
        for characteristic in service.characteristics ?? [] where characteristic.uuid == batteryLevel {
            peripheral.readValue(for: characteristic)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil,
              characteristic.uuid == batteryLevel,
              let percent = characteristic.value?.first,
              percent > 0,
              percent <= 100 else {
            return
        }

        let name = peripheral.name ?? "BLE Device"
        let id = "ble-\(peripheral.identifier.uuidString.lowercased())"
        devicesByID[id] = AccessoryBatteryDevice(id: id, name: name, percent: Int(percent), source: "CoreBluetooth")
        onDevicesChanged?(Array(devicesByID.values))
    }

    private func readConnectedBatteryPeripherals() {
        guard let central else {
            return
        }
        let peripherals = central.retrieveConnectedPeripherals(withServices: [batteryService])
        for peripheral in peripherals {
            peripheralsByID[peripheral.identifier] = peripheral
            peripheral.delegate = self
            if peripheral.state == .connected {
                peripheral.discoverServices([batteryService])
            } else {
                central.connect(peripheral)
            }
        }
    }
}
