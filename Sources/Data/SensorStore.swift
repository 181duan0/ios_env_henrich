import Foundation
import SwiftUI

@MainActor
final class SensorStore: ObservableObject {
    static let shared = SensorStore()

    @Published private(set) var devices: [HenrichSensorDevice] = []
    @Published private(set) var histories: [UUID: [EnvHistoryPoint]] = [:]
    @Published var tempUnit: TempUnit {
        didSet { UserDefaults.standard.set(tempUnit.rawValue, forKey: Self.keyTempUnit) }
    }
    @Published var pressureUnit: PressureUnit {
        didSet { UserDefaults.standard.set(pressureUnit.rawValue, forKey: Self.keyPressUnit) }
    }

    private var deviceMap: [UUID: HenrichSensorDevice] = [:]
    private let maxHistoryPoints = 2048

    private static let keyTempUnit = "henrich_temp_unit"
    private static let keyPressUnit = "henrich_press_unit"
    private static let keyAliasPrefix = "henrich_alias_"

    private init() {
        let savedT = UserDefaults.standard.string(forKey: Self.keyTempUnit) ?? TempUnit.celsius.rawValue
        let savedP = UserDefaults.standard.string(forKey: Self.keyPressUnit) ?? PressureUnit.hpa.rawValue
        self.tempUnit = TempUnit(rawValue: savedT) ?? .celsius
        self.pressureUnit = PressureUnit(rawValue: savedP) ?? .hpa
    }

    func toggleTempUnit() {
        tempUnit = (tempUnit == .celsius) ? .fahrenheit : .celsius
    }

    func cyclePressureUnit() {
        pressureUnit = pressureUnit.next
    }

    func device(for id: UUID) -> HenrichSensorDevice? {
        deviceMap[id]
    }

    func history(for id: UUID) -> [EnvHistoryPoint] {
        histories[id] ?? []
    }

    func setAlias(_ alias: String?, for id: UUID) {
        let clean = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.keyAliasPrefix + id.uuidString
        if let clean, !clean.isEmpty {
            UserDefaults.standard.set(clean, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
        if var dev = deviceMap[id] {
            dev.customAlias = (clean?.isEmpty == true) ? nil : clean
            deviceMap[id] = dev
            publishSorted()
        }
    }

    func upsertFromScan(
        id: UUID,
        name: String?,
        rssi: Int,
        telemetry: TangoProtocol.HenrichAdvTelemetry?,
        identity: TangoProtocol.TangoScanIdentity?,
        isOtaRescue: Bool
    ) {
        let now = Date()
        let savedAlias = UserDefaults.standard.string(forKey: Self.keyAliasPrefix + id.uuidString)
        var dev = deviceMap[id] ?? HenrichSensorDevice(
            id: id,
            advertisedName: name ?? (isOtaRescue ? "OTAOTA_OTAOTA_OTA" : "Henrich 传感器"),
            customAlias: savedAlias,
            rssi: rssi,
            lastSeen: now
        )

        if let name, !name.isEmpty {
            dev.advertisedName = name
        }
        dev.rssi = rssi
        dev.lastSeen = now
        dev.isOtaRescueMode = isOtaRescue

        if let idInfo = identity {
            dev.seriesId = idInfo.seriesId
            dev.hwRev = idInfo.hwRev
            dev.customerSku = idInfo.customerSku
        }

        var shouldAppendHistory = false
        if let t = telemetry, t.crcOk {
            let isNewSeq = (t.seq != dev.seq)
            dev.flags = t.flags
            dev.deviceShortId = t.deviceShortId
            dev.bindToken = t.bindToken
            dev.tempC = t.tempC
            dev.rhPct = t.rhPct
            dev.pressHpa = t.pressHpa
            dev.vbatMv = t.vbatMv
            dev.vbatPct = t.vbatPct
            dev.seq = t.seq
            if t.tempC != nil || t.rhPct != nil || t.pressHpa != nil {
                let lastTs = histories[id]?.last?.timestamp
                if isNewSeq || lastTs == nil || now.timeIntervalSince(lastTs!) >= 2.0 {
                    shouldAppendHistory = true
                }
            }
        }

        deviceMap[id] = dev
        if shouldAppendHistory, let t = telemetry {
            appendHistoryPoint(
                for: id,
                point: EnvHistoryPoint(
                    timestamp: now,
                    tempC: t.tempC,
                    rhPct: t.rhPct,
                    pressHpa: t.pressHpa,
                    vbatMv: t.vbatMv,
                    fromDeviceLog: false
                )
            )
        }
        publishSorted()
    }

    func updateFromFfe6(id: UUID, info: TangoProtocol.GattIdentityFfe6) {
        guard var dev = deviceMap[id] else { return }
        dev.seriesId = info.seriesId
        dev.hwRev = info.hwRev
        dev.customerSku = info.customerSku
        dev.mcuArch = info.mcuArch
        dev.capsFlags = UInt32(info.capsFlags)
        deviceMap[id] = dev
        publishSorted()
    }

    func updateDeviceMeta(
        id: UUID,
        firmwareVersion: String? = nil,
        buildInfo: String? = nil,
        modelName: String? = nil,
        manufacturer: String? = nil,
        hwRevStr: String? = nil,
        serialNumber: String? = nil,
        configSnapshot: TangoProtocol.ConfigSnapshot? = nil
    ) {
        guard var dev = deviceMap[id] else { return }
        if let firmwareVersion, !firmwareVersion.isEmpty { dev.firmwareVersion = firmwareVersion }
        if let buildInfo, !buildInfo.isEmpty { dev.buildInfo = buildInfo }
        if let modelName, !modelName.isEmpty { dev.modelName = modelName }
        if let manufacturer, !manufacturer.isEmpty { dev.manufacturer = manufacturer }
        if let hwRevStr, !hwRevStr.isEmpty { dev.hwRevStr = hwRevStr }
        if let serialNumber, !serialNumber.isEmpty { dev.serialNumber = serialNumber }
        if let configSnapshot {
            dev.configSnapshot = configSnapshot
            dev.bindToken = configSnapshot.bindToken
        }
        deviceMap[id] = dev
        publishSorted()
    }

    func updateFromLiveFfe4(id: UUID, live: TangoProtocol.Ffe4LiveTelemetry) {
        guard var dev = deviceMap[id] else { return }
        let now = Date()
        var mergedFlags = dev.flags
        if live.pairingActive { mergedFlags |= TangoProtocol.flagPairingWin } else { mergedFlags &= ~TangoProtocol.flagPairingWin }
        if live.heaterActive { mergedFlags |= TangoProtocol.flagHeaterActive } else { mergedFlags &= ~TangoProtocol.flagHeaterActive }
        if live.lowBatt { mergedFlags |= TangoProtocol.flagLowBatt } else { mergedFlags &= ~TangoProtocol.flagLowBatt }
        dev.flags = mergedFlags
        dev.tempC = live.tempC
        dev.rhPct = live.rhPct
        dev.pressHpa = live.pressHpa
        dev.vbatMv = live.vbatMv
        dev.vbatPct = live.vbatPct
        dev.uptimeS = live.timestampS
        dev.seq = live.seq
        dev.lastSeen = now
        deviceMap[id] = dev

        appendHistoryPoint(
            for: id,
            point: EnvHistoryPoint(
                timestamp: now,
                tempC: live.tempC,
                rhPct: live.rhPct,
                pressHpa: live.pressHpa,
                vbatMv: live.vbatMv,
                fromDeviceLog: false
            )
        )
        publishSorted()
    }

    func mergeDeviceHistoryLogs(id: UUID, records: [TangoProtocol.Ffe4HistoryRecord]) {
        guard !records.isEmpty else { return }
        let now = Date()
        var list = histories[id] ?? []
        let maxTs = records.map(\.timestampS).max() ?? 0
        let isUnixClock = maxTs > 1_600_000_000

        for r in records where r.crcOk {
            let ts: Date
            if isUnixClock && r.timestampS > 1_600_000_000 {
                ts = Date(timeIntervalSince1970: TimeInterval(r.timestampS))
            } else {
                let ageS = maxTs >= r.timestampS ? Double(maxTs - r.timestampS) : 0
                ts = now.addingTimeInterval(-ageS)
            }
            if !list.contains(where: { abs($0.timestamp.timeIntervalSince(ts)) < 5.0 }) {
                list.append(
                    EnvHistoryPoint(
                        timestamp: ts,
                        tempC: r.tempC,
                        rhPct: r.rhPct,
                        pressHpa: r.pressHpa,
                        vbatMv: r.vbatMv,
                        fromDeviceLog: true
                    )
                )
            }
        }
        list.sort { $0.timestamp < $1.timestamp }
        if list.count > maxHistoryPoints {
            list.removeFirst(list.count - maxHistoryPoints)
        }
        histories[id] = list
    }

    func clearLiveHistory(for id: UUID) {
        histories[id] = []
    }

    private func appendHistoryPoint(for id: UUID, point: EnvHistoryPoint) {
        var list = histories[id] ?? []
        list.append(point)
        if list.count > maxHistoryPoints {
            list.removeFirst(list.count - maxHistoryPoints)
        }
        histories[id] = list
    }

    private func publishSorted() {
        devices = deviceMap.values.sorted { a, b in
            if a.isOtaRescueMode != b.isOtaRescueMode {
                return a.isOtaRescueMode && !b.isOtaRescueMode
            }
            return a.rssi > b.rssi
        }
    }
}
