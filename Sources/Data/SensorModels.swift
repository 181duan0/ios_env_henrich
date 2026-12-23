import Foundation

struct EnvHistoryPoint: Identifiable, Hashable {
    let id = UUID()
    let timestamp: Date
    let tempC: Double?
    let rhPct: Double?
    let pressHpa: Double?
    let vbatMv: Int?
    let fromDeviceLog: Bool
}

struct HenrichSensorDevice: Identifiable {
    let id: UUID // CoreBluetooth peripheral.identifier
    var advertisedName: String
    var customAlias: String?
    var rssi: Int
    var lastSeen: Date
    var isOtaRescueMode: Bool = false

    // 广播及实时遥测
    var tempC: Double?
    var rhPct: Double?
    var pressHpa: Double?
    var vbatMv: Int?
    var vbatPct: Int?
    var flags: UInt8 = 0
    var deviceShortId: UInt32 = 0
    var bindToken: UInt16 = 0
    var seq: Int = -1
    var uptimeS: UInt32 = 0

    // Tango 四元组与硬件身份
    var seriesId: UInt16 = TangoProtocol.tangoSeriesHenrichEnv
    var hwRev: UInt8 = 0x10
    var customerSku: UInt16 = 0x0000
    var mcuArch: UInt16 = TangoProtocol.mcuCh592
    var capsFlags: UInt32 = 0

    // GATT 详情信息
    var firmwareVersion: String?
    var buildInfo: String?
    var modelName: String?
    var manufacturer: String?
    var hwRevStr: String?
    var serialNumber: String?
    var configSnapshot: TangoProtocol.ConfigSnapshot?

    var displayName: String {
        if let alias = customAlias?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
            return alias
        }
        return advertisedName.isEmpty ? "HR-ENV-\(shortIdHex)" : advertisedName
    }

    var shortIdHex: String {
        if deviceShortId != 0 {
            return String(format: "%08X", deviceShortId)
        }
        return String(id.uuidString.suffix(8)).uppercased()
    }

    var isHeaterActive: Bool { (flags & TangoProtocol.flagHeaterActive) != 0 }
    var isLowBatt: Bool { (flags & TangoProtocol.flagLowBatt) != 0 }
    var isPairingWindow: Bool { (flags & TangoProtocol.flagPairingWin) != 0 }
    var isPrivateBound: Bool { (flags & TangoProtocol.flagPrivateBind) != 0 }
    var isButtonUrgent: Bool { (flags & TangoProtocol.flagBtnPush) != 0 }
}

enum GattConnectionState: Equatable {
    case disconnected
    case connecting
    case discovering
    case ready
    case failed(String)

    var label: String {
        switch self {
        case .disconnected: return "广播模式 (未连接)"
        case .connecting: return "正在连接…"
        case .discovering: return "正在同步 GATT 服务…"
        case .ready: return "已连接 · 实时双向同步"
        case .failed(let msg): return "连接失败: \(msg)"
        }
    }
}
