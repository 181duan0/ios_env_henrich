import Foundation
import CoreBluetooth

@MainActor
final class HenrichBleManager: NSObject, ObservableObject {
    static let shared = HenrichBleManager()

    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var connectionState: GattConnectionState = .disconnected
    @Published private(set) var connectedDeviceId: UUID?
    @Published private(set) var historySyncProgress: (current: Int, total: Int)?

    private var central: CBCentralManager!
    private var peripheralsById: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?

    // Cached GATT characteristics for active connected device
    private var charFfe1: CBCharacteristic?
    private var charFfe2: CBCharacteristic?
    private var charFfe3: CBCharacteristic?
    private var charFfe4: CBCharacteristic?
    private var charFfe5: CBCharacteristic?
    private var charFfe6: CBCharacteristic?
    private var charKestrelCmd: CBCharacteristic?
    private var charFee1: CBCharacteristic?
    private var disChars: [CBUUID: CBCharacteristic] = [:]

    // Continuations (always resumed at most once on @MainActor)
    private var connectCont: CheckedContinuation<CBPeripheral, Error>?
    private var servicesCont: CheckedContinuation<Void, Error>?
    private var charsCont: CheckedContinuation<Void, Error>?
    private var pendingServiceDiscoveries: Int = 0
    private var readConts: [CBUUID: CheckedContinuation<Data, Error>] = [:]
    private var writeConts: [CBUUID: CheckedContinuation<Void, Error>] = [:]
    private var notifyCont: CheckedContinuation<Void, Error>?

    // OTA scan waiter
    private var otaScanCont: CheckedContinuation<CBPeripheral, Error>?
    private var otaPreferredId: UUID?

    // History sync collector
    private var isCollectingHistory = false
    private var historyExpectedTotal = 0
    private var historyBuffer: [TangoProtocol.Ffe4HistoryRecord] = []
    private var historyLastPacketDate: Date = .distantPast

    private override init() {
        super.init()
        self.central = CBCentralManager(delegate: self, queue: .main)
    }

    var bluetoothStatusLabel: String {
        switch bluetoothState {
        case .poweredOn: return isScanning ? "蓝牙已开启 · 正在实时扫描" : "蓝牙已开启"
        case .poweredOff: return "系统蓝牙已关闭，请在设置中开启"
        case .unauthorized: return "未授予蓝牙权限，请在系统设置中允许"
        case .unsupported: return "当前设备不支持低功耗蓝牙 (BLE)"
        default: return "正在初始化蓝牙适配器…"
        }
    }

    func startScanning() {
        guard central.state == .poweredOn else { return }
        if isScanning { return }
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        isScanning = true
    }

    func stopScanning() {
        if isScanning {
            central.stopScan()
            isScanning = false
        }
    }

    func disconnectActive() {
        if let p = activePeripheral {
            central.cancelPeripheralConnection(p)
        }
        clearActiveGattState()
        connectionState = .disconnected
    }

    // MARK: - Normal Sensor GATT Connection

    func connectAndRefresh(deviceId: UUID) async -> Bool {
        guard central.state == .poweredOn else {
            connectionState = .failed("蓝牙未开启")
            return false
        }
        guard let peripheral = peripheralsById[deviceId]
            ?? central.retrievePeripherals(withIdentifiers: [deviceId]).first else {
            connectionState = .failed("未找到设备广播，请靠近后重试")
            return false
        }

        stopScanning()
        disconnectActive()
        connectionState = .connecting

        do {
            let connected = try await connectPeripheral(peripheral, timeoutSeconds: 12)
            activePeripheral = connected
            connectedDeviceId = connected.identifier
            connectionState = .discovering

            try await discoverAllServicesAndChars(connected, targetServices: [
                TangoProtocol.serviceFfe0,
                TangoProtocol.serviceDis,
                TangoProtocol.serviceKestrel,
                TangoProtocol.serviceFee0Ota
            ])

            // Enable 0xFFE4 real-time telemetry notifications
            if let ffe4 = charFfe4 {
                try? await setNotify(true, on: connected, characteristic: ffe4)
            }

            await refreshDeviceInfo(connected)
            connectionState = .ready
            return true
        } catch {
            connectionState = .failed(error.localizedDescription)
            disconnectActive()
            return false
        }
    }

    private func refreshDeviceInfo(_ p: CBPeripheral) async {
        let id = p.identifier
        let store = SensorStore.shared

        if let c = charFfe6, let data = try? await readValue(on: p, characteristic: c),
           let info = TangoProtocol.parseFfe6Identity(data), info.crcOk {
            store.updateFromFfe6(id: id, info: info)
        }

        var fwStr: String?
        if let c = charFfe5, let data = try? await readValue(on: p, characteristic: c) {
            let parsed = TangoProtocol.parseFfe5Version(data)
            if !parsed.isEmpty { fwStr = parsed }
        }

        var buildStr: String?
        if let c = charFfe2, let data = try? await readValue(on: p, characteristic: c) {
            buildStr = TangoProtocol.parseFfe2BuildInfo(data)
        }

        var mfr: String?
        var model: String?
        var hw: String?
        var disFw: String?
        var sn: String?

        if let c = disChars[TangoProtocol.charDisMfr], let d = try? await readValue(on: p, characteristic: c) {
            mfr = String(data: d, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0 \r\n"))
        }
        if let c = disChars[TangoProtocol.charDisModel], let d = try? await readValue(on: p, characteristic: c) {
            model = String(data: d, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0 \r\n"))
        }
        if let c = disChars[TangoProtocol.charDisHw], let d = try? await readValue(on: p, characteristic: c) {
            hw = String(data: d, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0 \r\n"))
        }
        if let c = disChars[TangoProtocol.charDisFw], let d = try? await readValue(on: p, characteristic: c) {
            disFw = String(data: d, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0 \r\n"))
        }
        if let c = disChars[TangoProtocol.charDisSn], let d = try? await readValue(on: p, characteristic: c) {
            sn = String(data: d, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0 \r\n"))
        }

        var snapshot: TangoProtocol.ConfigSnapshot?
        if let c = charFfe1, let d = try? await readValue(on: p, characteristic: c),
           let parsedSnap = TangoProtocol.parseFfe1ConfigSnapshot(d), parsedSnap.crcOk {
            snapshot = parsedSnap
        }

        if let c = charFfe4, let d = try? await readValue(on: p, characteristic: c),
           case .live(let live) = TangoProtocol.parseFfe4Notification(d) {
            store.updateFromLiveFfe4(id: id, live: live)
        }

        store.updateDeviceMeta(
            id: id,
            firmwareVersion: fwStr ?? disFw,
            buildInfo: buildStr,
            modelName: model,
            manufacturer: mfr,
            hwRevStr: hw,
            serialNumber: sn,
            configSnapshot: snapshot
        )
    }

    func sendConfigCommand(_ payload: Data) async -> Bool {
        guard let p = activePeripheral, let c = charFfe1 else { return false }
        do {
            try await writeValue(payload, on: p, characteristic: c, withResponse: c.properties.contains(.write))
            try? await Task.sleep(nanoseconds: 150_000_000)
            if let snapData = try? await readValue(on: p, characteristic: c),
               let snap = TangoProtocol.parseFfe1ConfigSnapshot(snapData), snap.crcOk {
                SensorStore.shared.updateDeviceMeta(id: p.identifier, configSnapshot: snap)
            }
            return true
        } catch {
            return false
        }
    }

    func triggerVisualIdentify() async -> Bool {
        guard let p = activePeripheral else { return false }
        if let kChar = charKestrelCmd {
            do {
                try await writeValue(
                    TangoProtocol.buildCmdKestrelIdentify(),
                    on: p,
                    characteristic: kChar,
                    withResponse: false
                )
                return true
            } catch {}
        }
        return await sendConfigCommand(TangoProtocol.buildCmdForceMeasure())
    }

    func syncDevice72hHistory() async -> Int {
        guard let p = activePeripheral, let c = charFfe1 else { return -1 }
        await refreshDeviceInfo(p)
        let total = SensorStore.shared.device(for: p.identifier)?.configSnapshot?.logCount ?? 0
        guard total > 0 else { return 0 }

        historyBuffer.removeAll()
        historyExpectedTotal = total
        isCollectingHistory = true
        historyLastPacketDate = Date()
        historySyncProgress = (0, total)

        defer {
            isCollectingHistory = false
            historySyncProgress = nil
        }

        do {
            try await writeValue(
                TangoProtocol.buildCmdSyncHistory(startIdx: 0, count: UInt16(min(65535, total))),
                on: p,
                characteristic: c,
                withResponse: c.properties.contains(.write)
            )
        } catch {
            return -1
        }

        let start = Date()
        while Date().timeIntervalSince(start) < 45.0 {
            try? await Task.sleep(nanoseconds: 140_000_000)
            let count = historyBuffer.count
            let idle = Date().timeIntervalSince(historyLastPacketDate)
            if count >= total || (count > 0 && idle > 1.4) || (count == 0 && idle > 3.2) {
                break
            }
        }

        SensorStore.shared.mergeDeviceHistoryLogs(id: p.identifier, records: historyBuffer)
        return historyBuffer.count
    }

    // MARK: - OTA Primitives (Shared CBCentralManager)

    func readFfe6IdentityBeforeOta(deviceId: UUID) async -> TangoProtocol.GattIdentityFfe6? {
        guard central.state == .poweredOn else { return nil }
        guard let peripheral = peripheralsById[deviceId]
            ?? central.retrievePeripherals(withIdentifiers: [deviceId]).first else { return nil }
        stopScanning()
        disconnectActive()
        do {
            let connected = try await connectPeripheral(peripheral, timeoutSeconds: 12)
            activePeripheral = connected
            try await discoverAllServicesAndChars(connected, targetServices: [TangoProtocol.serviceFfe0])
            guard let ffe6 = charFfe6, let data = try? await readValue(on: connected, characteristic: ffe6) else {
                return nil
            }
            return TangoProtocol.parseFfe6Identity(data)
        } catch {
            disconnectActive()
            return nil
        }
    }

    func triggerOtaJumpOnConnectedOrConnect(deviceId: UUID) async throws {
        if activePeripheral == nil {
            guard central.state == .poweredOn else {
                throw NSError(domain: "HenrichOTA", code: 1, userInfo: [NSLocalizedDescriptionKey: "请先打开手机蓝牙"])
            }
            guard let peripheral = peripheralsById[deviceId]
                ?? central.retrievePeripherals(withIdentifiers: [deviceId]).first else {
                throw NSError(domain: "HenrichOTA", code: 2, userInfo: [NSLocalizedDescriptionKey: "未找到目标传感器"])
            }
            stopScanning()
            let connected = try await connectPeripheral(peripheral, timeoutSeconds: 12)
            activePeripheral = connected
            try await discoverAllServicesAndChars(connected, targetServices: [TangoProtocol.serviceFfe0])
        }

        guard let p = activePeripheral, let ffe3 = charFfe3 else {
            disconnectActive()
            throw NSError(domain: "HenrichOTA", code: 3, userInfo: [NSLocalizedDescriptionKey: "目标设备未暴露 0xFFE3 OTA 触发特征，可长按设备按键 8 秒手动进入升级模式"])
        }

        let writeType: CBCharacteristicWriteType = ffe3.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.writeValue(Data([0x01]), for: ffe3, type: writeType)
        try? await Task.sleep(nanoseconds: 350_000_000)
        disconnectActive()
    }

    func scanForOtaBootloader(preferredId: UUID?, timeoutSeconds: Double = 22.0) async throws -> CBPeripheral {
        guard central.state == .poweredOn else {
            throw NSError(domain: "HenrichOTA", code: 10, userInfo: [NSLocalizedDescriptionKey: "蓝牙未开启"])
        }
        stopScanning()
        otaPreferredId = preferredId

        return try await withThrowingTaskGroup(of: CBPeripheral.self) { group in
            group.addTask { @MainActor in
                try await withCheckedThrowingContinuation { cont in
                    self.otaScanCont = cont
                    self.central.scanForPeripherals(
                        withServices: nil,
                        options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
                    )
                    self.isScanning = true
                }
            }
            group.addTask { @MainActor in
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                let timeoutErr = NSError(
                    domain: "HenrichOTA",
                    code: 11,
                    userInfo: [NSLocalizedDescriptionKey: "超时未发现 OTAOTA_OTAOTA_OTA 引导广播，请确认设备电量充足后重试"]
                )
                if let cont = self.otaScanCont {
                    self.otaScanCont = nil
                    self.stopScanning()
                    cont.resume(throwing: timeoutErr)
                }
                throw timeoutErr
            }
            let first = try await group.next()!
            group.cancelAll()
            self.stopScanning()
            return first
        }
    }

    func connectOtaBootloader(_ peripheral: CBPeripheral) async throws -> (peripheral: CBPeripheral, fee1: CBCharacteristic, maxWriteLen: Int) {
        stopScanning()
        disconnectActive()

        let connected = try await connectPeripheral(peripheral, timeoutSeconds: 12)
        activePeripheral = connected
        try await discoverAllServicesAndChars(connected, targetServices: [TangoProtocol.serviceFee0Ota])

        guard let fee1 = charFee1 else {
            disconnectActive()
            throw NSError(domain: "HenrichOTA", code: 12, userInfo: [NSLocalizedDescriptionKey: "OTA 引导程序未暴露 0xFEE0/0xFEE1 服务"])
        }

        let maxLen = connected.maximumWriteValueLength(for: .withoutResponse)
        return (connected, fee1, max(20, maxLen))
    }

    /// WCH OTAprofile.c 精确握手：向 0xFEE1 写入命令后，循环读取 0xFEE1 直到固件返回非空应答
    func sendOtaCommandAndWaitReply(
        peripheral: CBPeripheral,
        fee1: CBCharacteristic,
        command: Data,
        timeoutSeconds: Double = 6.0
    ) async throws -> Data {
        if fee1.properties.contains(.write) {
            try await writeValue(command, on: peripheral, characteristic: fee1, withResponse: true)
        } else {
            peripheral.writeValue(command, for: fee1, type: .withoutResponse)
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var pollDelayNs: UInt64 = 15_000_000 // 15ms
        while Date() < deadline {
            try await Task.sleep(nanoseconds: pollDelayNs)
            let reply = try await readValue(on: peripheral, characteristic: fee1, timeoutSeconds: 3.5)
            if !reply.isEmpty {
                return reply
            }
            pollDelayNs = min(40_000_000, pollDelayNs + 6_000_000)
        }
        throw NSError(domain: "HenrichOTA", code: 13, userInfo: [NSLocalizedDescriptionKey: "等待设备 OTA 应答超时"])
    }

    func writeOtaEndCommand(peripheral: CBPeripheral, fee1: CBCharacteristic, command: Data) {
        let type: CBCharacteristicWriteType = fee1.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(command, for: fee1, type: type)
    }

    // MARK: - Low-level Async CoreBluetooth Helpers

    private func connectPeripheral(_ peripheral: CBPeripheral, timeoutSeconds: Double) async throws -> CBPeripheral {
        peripheral.delegate = self
        return try await withThrowingTaskGroup(of: CBPeripheral.self) { group in
            group.addTask { @MainActor in
                try await withCheckedThrowingContinuation { cont in
                    self.connectCont = cont
                    self.central.connect(peripheral, options: nil)
                }
            }
            group.addTask { @MainActor in
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                let timeoutErr = NSError(domain: "HenrichBLE", code: 20, userInfo: [NSLocalizedDescriptionKey: "蓝牙连接超时"])
                if let cont = self.connectCont {
                    self.connectCont = nil
                    self.central.cancelPeripheralConnection(peripheral)
                    cont.resume(throwing: timeoutErr)
                }
                throw timeoutErr
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func discoverAllServicesAndChars(_ peripheral: CBPeripheral, targetServices: [CBUUID]) async throws {
        clearCachedCharacteristics()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.servicesCont = cont
            peripheral.discoverServices(targetServices)
        }

        let services = peripheral.services ?? []
        guard !services.isEmpty else {
            throw NSError(domain: "HenrichBLE", code: 21, userInfo: [NSLocalizedDescriptionKey: "未发现目标蓝牙服务"])
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.pendingServiceDiscoveries = services.count
            self.charsCont = cont
            for svc in services {
                peripheral.discoverCharacteristics(nil, for: svc)
            }
        }
    }

    private func readValue(on peripheral: CBPeripheral, characteristic: CBCharacteristic, timeoutSeconds: Double = 5.0) async throws -> Data {
        let uuid = characteristic.uuid
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { @MainActor in
                try await withCheckedThrowingContinuation { cont in
                    self.readConts[uuid] = cont
                    peripheral.readValue(for: characteristic)
                }
            }
            group.addTask { @MainActor in
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                let timeoutErr = NSError(domain: "HenrichBLE", code: 22, userInfo: [NSLocalizedDescriptionKey: "特征读取超时"])
                if let cont = self.readConts.removeValue(forKey: uuid) {
                    cont.resume(throwing: timeoutErr)
                }
                throw timeoutErr
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func writeValue(_ data: Data, on peripheral: CBPeripheral, characteristic: CBCharacteristic, withResponse: Bool) async throws {
        if !withResponse {
            peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
            return
        }
        let uuid = characteristic.uuid
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                try await withCheckedThrowingContinuation { cont in
                    self.writeConts[uuid] = cont
                    peripheral.writeValue(data, for: characteristic, type: .withResponse)
                }
            }
            group.addTask { @MainActor in
                try await Task.sleep(nanoseconds: 5_000_000_000)
                let timeoutErr = NSError(domain: "HenrichBLE", code: 23, userInfo: [NSLocalizedDescriptionKey: "特征写入超时"])
                if let cont = self.writeConts.removeValue(forKey: uuid) {
                    cont.resume(throwing: timeoutErr)
                }
                throw timeoutErr
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func setNotify(_ enabled: Bool, on peripheral: CBPeripheral, characteristic: CBCharacteristic) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.notifyCont = cont
            peripheral.setNotifyValue(enabled, for: characteristic)
        }
    }

    private func clearCachedCharacteristics() {
        charFfe1 = nil
        charFfe2 = nil
        charFfe3 = nil
        charFfe4 = nil
        charFfe5 = nil
        charFfe6 = nil
        charKestrelCmd = nil
        charFee1 = nil
        disChars.removeAll()
    }

    private func clearActiveGattState() {
        activePeripheral = nil
        connectedDeviceId = nil
        clearCachedCharacteristics()

        let disconnectErr = NSError(domain: "HenrichBLE", code: 24, userInfo: [NSLocalizedDescriptionKey: "蓝牙连接已断开"])
        if let c = connectCont { connectCont = nil; c.resume(throwing: disconnectErr) }
        if let c = servicesCont { servicesCont = nil; c.resume(throwing: disconnectErr) }
        if let c = charsCont { charsCont = nil; c.resume(throwing: disconnectErr) }
        if let c = notifyCont { notifyCont = nil; c.resume(throwing: disconnectErr) }
        for (_, cont) in readConts { cont.resume(throwing: disconnectErr) }
        readConts.removeAll()
        for (_, cont) in writeConts { cont.resume(throwing: disconnectErr) }
        writeConts.removeAll()
    }
}

// MARK: - CBCentralManagerDelegate & CBPeripheralDelegate

extension HenrichBleManager: CBCentralManagerDelegate, CBPeripheralDelegate {

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor in
            self.bluetoothState = state
            if state == .poweredOn {
                self.startScanning()
            } else {
                self.isScanning = false
                self.clearActiveGattState()
                self.connectionState = .disconnected
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let rssiVal = RSSI.intValue == 127 ? -99 : RSSI.intValue
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let mfrData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data

        Task { @MainActor in
            // 严格过滤非本系列产品 (如 ABBM / WMLRF / NVISTI / 0xFE59)
            let upper = localName.uppercased()
            if upper.hasPrefix("WMLRF") || upper.hasPrefix("NVISTI") || serviceUUIDs.contains(TangoProtocol.serviceAbbmDfu) {
                return
            }

            let isOtaBoot = upper == "OTAOTA_OTAOTA_OTA" || serviceUUIDs.contains(TangoProtocol.serviceFee0Ota)

            // 如果正在等待 OTA 引导模式重连
            if isOtaBoot, let cont = self.otaScanCont {
                self.peripheralsById[peripheral.identifier] = peripheral
                if self.otaPreferredId == nil || peripheral.identifier == self.otaPreferredId || upper == "OTAOTA_OTAOTA_OTA" {
                    self.otaScanCont = nil
                    self.stopScanning()
                    cont.resume(returning: peripheral)
                    return
                }
            }

            let parsed = TangoProtocol.parseManufacturerData(mfrData)
            let isHenrichSeries = (parsed.identity?.seriesId == TangoProtocol.tangoSeriesHenrichEnv)
            let isHenrichName = upper.hasPrefix("HR-ENV") || upper.hasPrefix("HENRICH")
            let hasValidTelemetry = (parsed.telemetry?.crcOk == true)

            guard isHenrichSeries || isHenrichName || hasValidTelemetry || isOtaBoot else {
                return
            }

            self.peripheralsById[peripheral.identifier] = peripheral
            SensorStore.shared.upsertFromScan(
                id: peripheral.identifier,
                name: localName.isEmpty ? nil : localName,
                rssi: rssiVal,
                telemetry: parsed.telemetry,
                identity: parsed.identity,
                isOtaRescue: isOtaBoot
            )
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            if let cont = self.connectCont {
                self.connectCont = nil
                cont.resume(returning: peripheral)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            if let cont = self.connectCont {
                self.connectCont = nil
                cont.resume(throwing: error ?? NSError(domain: "HenrichBLE", code: 30, userInfo: [NSLocalizedDescriptionKey: "连接设备失败"]))
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            if self.activePeripheral?.identifier == peripheral.identifier {
                self.clearActiveGattState()
                self.connectionState = .disconnected
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            if let cont = self.servicesCont {
                self.servicesCont = nil
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        Task { @MainActor in
            for c in chars {
                switch c.uuid {
                case TangoProtocol.charFfe1Cfg: self.charFfe1 = c
                case TangoProtocol.charFfe2Build: self.charFfe2 = c
                case TangoProtocol.charFfe3OtaTrig: self.charFfe3 = c
                case TangoProtocol.charFfe4Telemetry: self.charFfe4 = c
                case TangoProtocol.charFfe5VerStr: self.charFfe5 = c
                case TangoProtocol.charFfe6Identity: self.charFfe6 = c
                case TangoProtocol.charKestrelCmd: self.charKestrelCmd = c
                case TangoProtocol.charFee1Ota: self.charFee1 = c
                case TangoProtocol.charDisMfr, TangoProtocol.charDisModel, TangoProtocol.charDisHw,
                     TangoProtocol.charDisFw, TangoProtocol.charDisSn:
                    self.disChars[c.uuid] = c
                default: break
                }
            }
            self.pendingServiceDiscoveries = max(0, self.pendingServiceDiscoveries - 1)
            if self.pendingServiceDiscoveries == 0, let cont = self.charsCont {
                self.charsCont = nil
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let uuid = characteristic.uuid
        let value = characteristic.value ?? Data()
        let pId = peripheral.identifier

        Task { @MainActor in
            if let cont = self.readConts.removeValue(forKey: uuid) {
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: value)
                }
                return
            }

            if uuid == TangoProtocol.charFfe4Telemetry, error == nil {
                guard let pkt = TangoProtocol.parseFfe4Notification(value) else { return }
                switch pkt {
                case .live(let live):
                    SensorStore.shared.updateFromLiveFfe4(id: pId, live: live)
                case .history(let rec):
                    if self.isCollectingHistory && rec.crcOk {
                        self.historyBuffer.append(rec)
                        self.historyLastPacketDate = Date()
                        self.historySyncProgress = (self.historyBuffer.count, max(self.historyExpectedTotal, self.historyBuffer.count))
                    }
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let uuid = characteristic.uuid
        Task { @MainActor in
            if let cont = self.writeConts.removeValue(forKey: uuid) {
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if let cont = self.notifyCont {
                self.notifyCont = nil
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }
}
