import Foundation
import CoreBluetooth

enum TangoProtocol {
    static let tangoBleCid: UInt16 = 0x4954
    static let tangoProtoVer: UInt8 = 0x01
    static let tangoSeriesHenrichEnv: UInt16 = 0x0400

    static let mcuCh582: UInt16 = 0x0582
    static let mcuCh584: UInt16 = 0x0584
    static let mcuCh592: UInt16 = 0x0592

    static let tangoImageMagic: UInt32 = 0x38354754 // "TG58" LE
    static let tangoImageHeaderVer: UInt16 = 0x0001
    static let tangoImageHeaderOffset: Int = 0x10
    static let tangoImageHeaderSize: Int = 64
    static let imageAMinAddr: UInt32 = 0x00001000
    static let imageAMaxAddr: UInt32 = 0x0003C000

    static let tempInvalid: Int16 = -32767
    static let rhInvalid: UInt16 = 0xFFFF
    static let pressInvalid: UInt32 = 0xFFFFFF

    // Flags in Henrich 21B ADV_IND byte[2]
    static let flagPairingWin: UInt8 = 1 << 0
    static let flagBtnPush: UInt8 = 1 << 1
    static let flagLowBatt: UInt8 = 1 << 2
    static let flagPrivateBind: UInt8 = 1 << 3
    static let flagHeaterActive: UInt8 = 1 << 4

    // BLE Service & Characteristic UUIDs
    static let serviceFfe0 = CBUUID(string: "FFE0")
    static let charFfe1Cfg = CBUUID(string: "FFE1")
    static let charFfe2Build = CBUUID(string: "FFE2")
    static let charFfe3OtaTrig = CBUUID(string: "FFE3")
    static let charFfe4Telemetry = CBUUID(string: "FFE4")
    static let charFfe5VerStr = CBUUID(string: "FFE5")
    static let charFfe6Identity = CBUUID(string: "FFE6")

    static let serviceFee0Ota = CBUUID(string: "FEE0")
    static let charFee1Ota = CBUUID(string: "FEE1")

    static let serviceDis = CBUUID(string: "180A")
    static let charDisMfr = CBUUID(string: "2A29")
    static let charDisModel = CBUUID(string: "2A24")
    static let charDisHw = CBUUID(string: "2A27")
    static let charDisFw = CBUUID(string: "2A26")
    static let charDisSn = CBUUID(string: "2A25")

    static let serviceKestrel = CBUUID(string: "12630000-CC25-497D-9854-9B6C02C77054")
    static let charKestrelCmd = CBUUID(string: "12630102-CC25-497D-9854-9B6C02C77054")
    static let serviceAbbmDfu = CBUUID(string: "FE59")

    // WCH IAP Commands (0xFEE1)
    static let cmdIapProm: UInt8 = 0x80
    static let cmdIapErase: UInt8 = 0x81
    static let cmdIapVerify: UInt8 = 0x82
    static let cmdIapEnd: UInt8 = 0x83
    static let cmdIapInfo: UInt8 = 0x84

    static func mcuName(_ mcuArch: UInt16) -> String {
        switch mcuArch {
        case mcuCh592: return "CH592F (0x0592)"
        case mcuCh582: return "CH582M (0x0582)"
        case mcuCh584: return "CH584M (0x0584)"
        default: return String(format: "0x%04X", mcuArch)
        }
    }

    static func iapErrorDescription(_ code: UInt8) -> String {
        switch code {
        case 0x00: return "校验通过，设备即将重启运行新固件"
        case 0xE0: return "设备拒绝 (0xE0): 镜像头 Magic 非 TG58 或版本不支持"
        case 0xE1: return "设备拒绝 (0xE1): 芯片架构 MCU 不匹配，已拦截保护设备"
        case 0xE2: return "设备拒绝 (0xE2): 产品系列/硬件版次/SKU 不匹配，已拦截保护设备"
        case 0xE3: return "设备拒绝 (0xE3): 固件长度或全镜像 CRC32 校验失败，设备已安全保持救砖态"
        case 0xE4: return "设备拒绝 (0xE4): Flash 写入回读校验失败"
        case 0xFE: return "设备返回未知指令错误 (0xFE)"
        case 0xFF: return "设备返回地址越界错误 (0xFF)"
        default: return String(format: "设备返回状态码 0x%02X", code)
        }
    }

    static func u16Le(_ b: [UInt8], _ off: Int) -> UInt16 {
        UInt16(b[off]) | (UInt16(b[off + 1]) << 8)
    }

    static func s16Le(_ b: [UInt8], _ off: Int) -> Int16 {
        Int16(bitPattern: u16Le(b, off))
    }

    static func u24Le(_ b: [UInt8], _ off: Int) -> UInt32 {
        UInt32(b[off]) | (UInt32(b[off + 1]) << 8) | (UInt32(b[off + 2]) << 16)
    }

    static func u32Le(_ b: [UInt8], _ off: Int) -> UInt32 {
        UInt32(b[off]) |
            (UInt32(b[off + 1]) << 8) |
            (UInt32(b[off + 2]) << 16) |
            (UInt32(b[off + 3]) << 24)
    }

    /// CRC16-CCITT-FALSE (init=0xFFFF, poly=0x1021) — 与固件 Tango_CRC16_CCITT 一致
    static func crc16CcittFalse(_ data: [UInt8], offset: Int = 0, length: Int? = nil) -> UInt16 {
        let len = length ?? (data.count - offset)
        var crc: UInt16 = 0xFFFF
        for i in offset..<(offset + len) {
            crc ^= UInt16(data[i]) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }

    /// 标准 IEEE 802.3 CRC32 (与固件 Tango_CalcImageCRC32 完全一致，自动将 0x28..0x2B 视为 0)
    static func crc32TangoImage(_ imageBytes: [UInt8]) -> UInt32 {
        let crcFieldOff = tangoImageHeaderOffset + 0x18 // 0x28
        var crc: UInt32 = 0xFFFFFFFF
        for i in 0..<imageBytes.count {
            let b: UInt32 = (i >= crcFieldOff && i < crcFieldOff + 4) ? 0 : UInt32(imageBytes[i])
            crc ^= b
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB88320
                } else {
                    crc >>= 1
                }
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    struct TangoScanIdentity {
        let protoVer: UInt8
        let seriesId: UInt16
        let hwRev: UInt8
        let customerSku: UInt16
    }

    struct HenrichAdvTelemetry {
        let flags: UInt8
        let deviceShortId: UInt32
        let bindToken: UInt16
        let tempC: Double?
        let rhPct: Double?
        let pressHpa: Double?
        let vbatMv: Int
        let vbatPct: Int
        let seq: Int
        let crcOk: Bool
    }

    struct ParsedManufacturerPayload {
        let telemetry: HenrichAdvTelemetry?
        let identity: TangoScanIdentity?
    }

    /// 解析 iOS CBAdvertisementDataManufacturerDataKey (含 2B LE Company ID 0x4954)
    /// - 21 字节总长: Henrich ADV_IND 传感器广播帧
    /// -  8 字节总长: Tango SCAN_RSP 四元组识别帧 ([0..1]CID, [2]ProtoVer, [3..4]Series, [5]HW, [6..7]SKU)
    static func parseManufacturerData(_ rawData: Data?) -> ParsedManufacturerPayload {
        guard let rawData, rawData.count >= 8 else {
            return ParsedManufacturerPayload(telemetry: nil, identity: nil)
        }
        let b = [UInt8](rawData)
        guard u16Le(b, 0) == tangoBleCid else {
            return ParsedManufacturerPayload(telemetry: nil, identity: nil)
        }

        if b.count == 21 {
            return ParsedManufacturerPayload(telemetry: parseHenrichAdv21(b), identity: nil)
        } else if b.count == 8 {
            return ParsedManufacturerPayload(telemetry: nil, identity: parseTangoScanRsp8(b))
        } else if b.count == 29 {
            // 若系统拼接了两段同 CID 数据，依次尝试拆解
            if let t = parseHenrichAdv21(Array(b[0..<21])), t.crcOk {
                return ParsedManufacturerPayload(telemetry: t, identity: parseTangoScanRsp8(Array(b[21..<29])))
            }
            if let id = parseTangoScanRsp8(Array(b[0..<8])) {
                return ParsedManufacturerPayload(telemetry: parseHenrichAdv21(Array(b[8..<29])), identity: id)
            }
        } else if b.count > 21 {
            if let t = parseHenrichAdv21(Array(b[0..<21])), t.crcOk {
                return ParsedManufacturerPayload(telemetry: t, identity: nil)
            }
        }
        return ParsedManufacturerPayload(telemetry: nil, identity: nil)
    }

    private static func parseTangoScanRsp8(_ b: [UInt8]) -> TangoScanIdentity? {
        guard b.count >= 8, u16Le(b, 0) == tangoBleCid else { return nil }
        let pv = b[2]
        guard pv == tangoProtoVer else { return nil }
        return TangoScanIdentity(
            protoVer: pv,
            seriesId: u16Le(b, 3),
            hwRev: b[5],
            customerSku: u16Le(b, 6)
        )
    }

    private static func parseHenrichAdv21(_ b: [UInt8]) -> HenrichAdvTelemetry? {
        guard b.count >= 21, u16Le(b, 0) == tangoBleCid else { return nil }
        let calcCrc = crc16CcittFalse(b, offset: 0, length: 19)
        let rxCrc = u16Le(b, 19)
        let crcOk = (calcCrc == rxCrc)

        let flags = b[2]
        let shortId = u32Le(b, 3)
        let bindToken = u16Le(b, 7)
        let rawTemp = s16Le(b, 9)
        let rawRh = u16Le(b, 11)
        let rawPress = u24Le(b, 13)
        let battPacked = u16Le(b, 16)
        let vbatMv = Int((battPacked >> 4) & 0x0FFF)
        let tier4 = Int(battPacked & 0x0F)
        let vbatPct = min(100, max(0, ((tier4 * 100) + 7) / 15))
        let seq = Int(b[18])

        return HenrichAdvTelemetry(
            flags: flags,
            deviceShortId: shortId,
            bindToken: bindToken,
            tempC: rawTemp == tempInvalid ? nil : Double(rawTemp) / 100.0,
            rhPct: rawRh == rhInvalid ? nil : Double(rawRh) / 100.0,
            pressHpa: rawPress == pressInvalid ? nil : Double(rawPress) / 100.0,
            vbatMv: vbatMv,
            vbatPct: vbatPct,
            seq: seq,
            crcOk: crcOk
        )
    }

    struct GattIdentityFfe6 {
        let protoVer: UInt8
        let seriesId: UInt16
        let hwRev: UInt8
        let customerSku: UInt16
        let mcuArch: UInt16
        let capsFlags: UInt16
        let deviceTag: String
        let crcOk: Bool

        var supportsHardGate: Bool { (capsFlags & (1 << 1)) != 0 }
    }

    static func parseFfe6Identity(_ data: Data) -> GattIdentityFfe6? {
        let b = [UInt8](data)
        guard b.count >= 20 else { return nil }
        let calcCrc = crc16CcittFalse(b, offset: 0, length: 18)
        let rxCrc = u16Le(b, 18)
        let tag = String(bytes: b[10..<18], encoding: .ascii)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0 ")) ?? ""
        return GattIdentityFfe6(
            protoVer: b[0],
            seriesId: u16Le(b, 1),
            hwRev: b[3],
            customerSku: u16Le(b, 4),
            mcuArch: u16Le(b, 6),
            capsFlags: u16Le(b, 8),
            deviceTag: tag,
            crcOk: calcCrc == rxCrc
        )
    }

    struct ConfigSnapshot {
        let sampleIntervalS: Int
        let bindToken: UInt16
        let tempOffsetC: Double
        let rhOffsetPct: Double
        let pressOffsetHpa: Double
        let silentMode: Bool
        let kestrelCompat: Bool
        let autoHeater: Bool
        let emergencyMode: Bool
        let hp203bOsrIdx: Int
        let txPowerIdx: Int
        let logCount: Int
        let vbatMv: Int
        let pairingActive: Bool
        let heaterActive: Bool
        let crcOk: Bool
    }

    static func parseFfe1ConfigSnapshot(_ data: Data) -> ConfigSnapshot? {
        let b = [UInt8](data)
        guard b.count >= 20 else { return nil }
        let calcCrc = crc16CcittFalse(b, offset: 0, length: 16)
        let rxCrc = u16Le(b, 16)
        let flags = b[11]
        return ConfigSnapshot(
            sampleIntervalS: Int(u16Le(b, 1)),
            bindToken: u16Le(b, 3),
            tempOffsetC: Double(s16Le(b, 5)) / 100.0,
            rhOffsetPct: Double(s16Le(b, 7)) / 100.0,
            pressOffsetHpa: Double(s16Le(b, 9)) / 100.0,
            silentMode: (flags & 0x01) != 0,
            kestrelCompat: (flags & 0x02) != 0,
            autoHeater: (flags & 0x04) != 0,
            emergencyMode: (flags & 0x08) != 0,
            hp203bOsrIdx: Int((flags >> 4) & 0x03),
            txPowerIdx: Int((flags >> 6) & 0x03),
            logCount: Int(u16Le(b, 12)),
            vbatMv: Int(u16Le(b, 14)),
            pairingActive: b[18] != 0,
            heaterActive: b[19] != 0,
            crcOk: calcCrc == rxCrc
        )
    }

    struct Ffe4LiveTelemetry {
        let sht40Ok: Bool
        let hp203bOk: Bool
        let pairingActive: Bool
        let heaterActive: Bool
        let emergencyMode: Bool
        let lowBatt: Bool
        let tempC: Double?
        let rhPct: Double?
        let pressHpa: Double?
        let baroTempC: Double?
        let vbatMv: Int
        let vbatPct: Int
        let timestampS: UInt32
        let seq: Int
    }

    struct Ffe4HistoryRecord {
        let index: Int
        let flags: UInt8
        let timestampS: UInt32
        let tempC: Double?
        let rhPct: Double?
        let pressHpa: Double?
        let vbatMv: Int
        let crcOk: Bool
    }

    enum Ffe4Packet {
        case live(Ffe4LiveTelemetry)
        case history(Ffe4HistoryRecord)
    }

    static func parseFfe4Notification(_ data: Data) -> Ffe4Packet? {
        let b = [UInt8](data)
        guard b.count >= 20 else { return nil }
        switch b[0] {
        case 0x10:
            var cs: UInt8 = 0x5A
            for i in 0..<19 { cs ^= b[i] }
            guard cs == b[19] else { return nil }
            let st = b[1]
            let rawT = s16Le(b, 2)
            let rawRh = u16Le(b, 4)
            let rawP = u24Le(b, 6)
            let rawBt = s16Le(b, 9)
            return .live(
                Ffe4LiveTelemetry(
                    sht40Ok: (st & 0x01) != 0,
                    hp203bOk: (st & 0x02) != 0,
                    pairingActive: (st & 0x04) != 0,
                    heaterActive: (st & 0x08) != 0,
                    emergencyMode: (st & 0x10) != 0,
                    lowBatt: (st & 0x20) != 0,
                    tempC: rawT == tempInvalid ? nil : Double(rawT) / 100.0,
                    rhPct: rawRh == rhInvalid ? nil : Double(rawRh) / 100.0,
                    pressHpa: rawP == pressInvalid ? nil : Double(rawP) / 100.0,
                    baroTempC: rawBt == tempInvalid ? nil : Double(rawBt) / 100.0,
                    vbatMv: Int(u16Le(b, 11)),
                    vbatPct: min(100, max(0, Int(b[13]))),
                    timestampS: u32Le(b, 14),
                    seq: Int(b[18])
                )
            )
        case 0x20:
            let calcCrc = crc16CcittFalse(b, offset: 0, length: 18)
            let rxCrc = u16Le(b, 18)
            let rawT = s16Le(b, 8)
            let rawRh = u16Le(b, 10)
            let rawP = u24Le(b, 12)
            return .history(
                Ffe4HistoryRecord(
                    index: Int(u16Le(b, 2)),
                    flags: b[1],
                    timestampS: u32Le(b, 4),
                    tempC: rawT == tempInvalid ? nil : Double(rawT) / 100.0,
                    rhPct: rawRh == rhInvalid ? nil : Double(rawRh) / 100.0,
                    pressHpa: rawP == pressInvalid ? nil : Double(rawP) / 100.0,
                    vbatMv: Int(u16Le(b, 15)),
                    crcOk: calcCrc == rxCrc
                )
            )
        default:
            return nil
        }
    }

    static func parseFfe5Version(_ data: Data) -> String {
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0 \r\n")) ?? ""
        if let range = text.range(of: "H:") {
            let after = text[range.upperBound...]
            if let semi = after.firstIndex(of: ";") {
                return String(after[..<semi]).trimmingCharacters(in: .whitespaces)
            }
            return String(after).trimmingCharacters(in: .whitespaces)
        }
        return text
    }

    static func parseFfe2BuildInfo(_ data: Data) -> String? {
        let b = [UInt8](data)
        guard b.count >= 8 else { return nil }
        return String(format: "v%d.%d.%d (20%02d-%02d-%02d %02d:%02d)", b[5], b[6], b[7], b[0], b[1], b[2], b[3], b[4])
    }

    struct IapInfoReply {
        let imageFlag: UInt8
        let imageBStartAddr: UInt32
        let flashBlockSize: Int
        let chipId: UInt16
        let hasTangoExt: Bool
        let protoVer: UInt8
        let seriesId: UInt16
        let hwRev: UInt8
        let customerSku: UInt16
        let mcuArch: UInt16
        let hardGateEnabled: Bool
        let extCrcOk: Bool
    }

    static func parseIapInfoReply(_ data: Data) -> IapInfoReply? {
        let b = [UInt8](data)
        guard b.count >= 9 else { return nil }
        let flag = b[0]
        let imgB = u32Le(b, 1)
        let blkSz = Int(u16Le(b, 5))
        let chipId = u16Le(b, 7)
        if b.count >= 20 && b[9] == tangoProtoVer {
            let calcCrc = crc16CcittFalse(b, offset: 9, length: 9)
            let rxCrc = u16Le(b, 18)
            return IapInfoReply(
                imageFlag: flag,
                imageBStartAddr: imgB,
                flashBlockSize: blkSz,
                chipId: chipId,
                hasTangoExt: true,
                protoVer: b[9],
                seriesId: u16Le(b, 10),
                hwRev: b[12],
                customerSku: u16Le(b, 13),
                mcuArch: u16Le(b, 15),
                hardGateEnabled: (b[17] & 0x01) != 0,
                extCrcOk: calcCrc == rxCrc
            )
        }
        return IapInfoReply(
            imageFlag: flag,
            imageBStartAddr: imgB,
            flashBlockSize: blkSz,
            chipId: chipId,
            hasTangoExt: false,
            protoVer: 0,
            seriesId: 0,
            hwRev: 0,
            customerSku: 0,
            mcuArch: 0,
            hardGateEnabled: false,
            extCrcOk: false
        )
    }

    // 0xFFE1 Control Command Builders (100% 匹配 CH592F Henrich_App 固件协议)
    static func buildCmdSampleInterval(_ seconds: Int) -> Data {
        let s = UInt16(min(3600, max(2, seconds)))
        return Data([0x01, UInt8(s & 0xFF), UInt8((s >> 8) & 0xFF)])
    }

    static func buildCmdBindToken(_ newToken: UInt16, oldToken: UInt16? = nil) -> Data {
        var bytes: [UInt8] = [0x02, UInt8(newToken & 0xFF), UInt8((newToken >> 8) & 0xFF)]
        if let oldToken {
            bytes.append(UInt8(oldToken & 0xFF))
            bytes.append(UInt8((oldToken >> 8) & 0xFF))
        }
        return Data(bytes)
    }

    static func buildCmdCalibrationOffsets(tempOffsetC: Double, rhOffsetPct: Double, pressOffsetHpa: Double) -> Data {
        let t = UInt16(bitPattern: Int16(min(1000, max(-1000, Int((tempOffsetC * 100.0).rounded())))))
        let rh = UInt16(bitPattern: Int16(min(2000, max(-2000, Int((rhOffsetPct * 100.0).rounded())))))
        let p = UInt16(bitPattern: Int16(min(5000, max(-5000, Int((pressOffsetHpa * 100.0).rounded())))))
        return Data([
            0x03,
            UInt8(t & 0xFF), UInt8((t >> 8) & 0xFF),
            UInt8(rh & 0xFF), UInt8((rh >> 8) & 0xFF),
            UInt8(p & 0xFF), UInt8((p >> 8) & 0xFF)
        ])
    }

    static func buildCmdSilentMode(_ enabled: Bool) -> Data { Data([0x04, enabled ? 1 : 0]) }

    static func buildCmdTriggerHeater(profile: Int = 1) -> Data {
        Data([0x05, UInt8(min(3, max(1, profile)))])
    }

    static func buildCmdSyncHistory(startIdx: UInt16 = 0, count: UInt16) -> Data {
        Data([
            0x06,
            UInt8(startIdx & 0xFF), UInt8((startIdx >> 8) & 0xFF),
            UInt8(count & 0xFF), UInt8((count >> 8) & 0xFF)
        ])
    }

    static func buildCmdForceMeasure() -> Data { Data([0x07]) }
    static func buildCmdClearHistory() -> Data { Data([0x08]) }

    static func buildCmdTxPower(_ idx: Int) -> Data {
        Data([0x09, UInt8(min(3, max(0, idx)))])
    }

    static func buildCmdSyncUnixTimeNow() -> Data {
        let ts = UInt32(Date().timeIntervalSince1970)
        return Data([
            0x0A,
            UInt8(ts & 0xFF),
            UInt8((ts >> 8) & 0xFF),
            UInt8((ts >> 16) & 0xFF),
            UInt8((ts >> 24) & 0xFF)
        ])
    }

    static func buildCmdAdvancedSwitches(kestrelEn: Bool, autoHeaterEn: Bool, osrIdx: Int) -> Data {
        Data([0x0B, kestrelEn ? 1 : 0, autoHeaterEn ? 1 : 0, UInt8(min(2, max(0, osrIdx)))])
    }

    static func buildCmdFactoryReset() -> Data { Data([0x0F, 0xA5]) }
    static func buildCmdKestrelIdentify() -> Data { Data([0x00, 0x01, 0x00]) }

    static func compareVersions(_ a: String, _ b: String) -> Int {
        func parse(_ s: String) -> [Int] {
            var cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.lowercased().hasPrefix("h:") { cleaned = String(cleaned.dropFirst(2)) }
            if cleaned.lowercased().hasPrefix("v") { cleaned = String(cleaned.dropFirst(1)) }
            return cleaned.split(separator: ".").map { Int($0.filter(\.isNumber)) ?? 0 }
        }
        let pa = parse(a)
        let pb = parse(b)
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va < vb ? -1 : 1 }
        }
        return 0
    }
}
