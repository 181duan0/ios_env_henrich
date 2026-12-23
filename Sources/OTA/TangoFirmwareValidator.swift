import Foundation
import CryptoKit

struct TangoImageHeader {
    let magic: UInt32
    let headerVer: UInt16
    let mcuArch: UInt16
    let seriesId: UInt16
    let hwRevMin: UInt8
    let hwRevMax: UInt8
    let customerSku: UInt16
    let fwVersionRaw: UInt32
    let payloadSize: Int
    let payloadCrc32: UInt32

    var fwVersionString: String {
        let maj = (fwVersionRaw >> 24) & 0xFF
        let min = (fwVersionRaw >> 16) & 0xFF
        let pat = (fwVersionRaw >> 8) & 0xFF
        return "\(maj).\(min).\(pat)"
    }
}

struct ValidatedFirmwareImage {
    let baseAddr: UInt32
    let payload: [UInt8]
    let header: TangoImageHeader
    let calculatedCrc32: UInt32
    let sha256Hex: String
    let gateSummary: [String]
}

enum FirmwareValidationResult {
    case valid(ValidatedFirmwareImage)
    case rejected(gateName: String, reason: String)
}

struct DeviceIdentityTarget {
    let seriesId: UInt16
    let hwRev: UInt8
    let customerSku: UInt16
    let mcuArch: UInt16
}

enum TangoFirmwareValidator {

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 解析 Intel HEX (支持 00/01/02/04 记录) 或原始 BIN（纯内容识别，不依赖后缀名）
    static func parseHexOrBin(_ rawData: Data) throws -> (baseAddr: UInt32, payload: [UInt8]) {
        let probeLen = min(rawData.count, 256)
        let prefixBytes = [UInt8](rawData.prefix(probeLen))
        let probeStr = String(bytes: prefixBytes, encoding: .ascii)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let firstLine = probeStr.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""

        let looksLikeHex = firstLine.hasPrefix(":") &&
            firstLine.count >= 11 &&
            firstLine.dropFirst().allSatisfy { $0.isHexDigit }

        if looksLikeHex {
            guard let text = String(data: rawData, encoding: .ascii) ?? String(data: rawData, encoding: .utf8) else {
                throw NSError(domain: "HenrichHEX", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法以文本形式解析 HEX 固件"])
            }
            return try parseIntelHex(text)
        } else {
            return (TangoProtocol.imageAMinAddr, [UInt8](rawData))
        }
    }

    private static func parseIntelHex(_ content: String) throws -> (baseAddr: UInt32, payload: [UInt8]) {
        var extBase: UInt32 = 0
        var minAddr: UInt32 = UInt32.max
        var maxAddr: UInt32 = 0
        var segments: [(UInt32, [UInt8])] = []

        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix(":"), line.count >= 11 else { continue }

            let hexChars = Array(line.dropFirst())
            guard hexChars.count % 2 == 0 else {
                throw NSError(domain: "HenrichHEX", code: 2, userInfo: [NSLocalizedDescriptionKey: "Intel HEX 行长度异常"])
            }

            var rowBytes: [UInt8] = []
            rowBytes.reserveCapacity(hexChars.count / 2)
            var sum: UInt32 = 0
            var i = 0
            while i < hexChars.count {
                let pair = String([hexChars[i], hexChars[i + 1]])
                guard let byteVal = UInt8(pair, radix: 16) else {
                    throw NSError(domain: "HenrichHEX", code: 3, userInfo: [NSLocalizedDescriptionKey: "Intel HEX 包含非法十六进制字符"])
                }
                rowBytes.append(byteVal)
                sum += UInt32(byteVal)
                i += 2
            }
            guard (sum & 0xFF) == 0 else {
                throw NSError(domain: "HenrichHEX", code: 4, userInfo: [NSLocalizedDescriptionKey: "Intel HEX 校验和错误"])
            }

            let len = Int(rowBytes[0])
            let addr = (UInt32(rowBytes[1]) << 8) | UInt32(rowBytes[2])
            let recType = rowBytes[3]
            guard rowBytes.count >= 5 + len else { continue }

            switch recType {
            case 0x00:
                if len > 0 {
                    let payload = Array(rowBytes[4..<(4 + len)])
                    let fullAddr = extBase + addr
                    segments.append((fullAddr, payload))
                    if fullAddr < minAddr { minAddr = fullAddr }
                    let end = fullAddr + UInt32(len)
                    if end > maxAddr { maxAddr = end }
                }
            case 0x02:
                if len >= 2 {
                    let seg = (UInt32(rowBytes[4]) << 8) | UInt32(rowBytes[5])
                    extBase = seg << 4
                }
            case 0x04:
                if len >= 2 {
                    let ela = (UInt32(rowBytes[4]) << 8) | UInt32(rowBytes[5])
                    extBase = ela << 16
                }
            case 0x01:
                break
            default:
                break
            }
        }

        guard !segments.isEmpty, minAddr < maxAddr else {
            throw NSError(domain: "HenrichHEX", code: 5, userInfo: [NSLocalizedDescriptionKey: "HEX 文件为空或无有效数据记录"])
        }

        let totalLen = Int(maxAddr - minAddr)
        guard totalLen <= 512 * 1024 else {
            throw NSError(domain: "HenrichHEX", code: 6, userInfo: [NSLocalizedDescriptionKey: "镜像尺寸异常 (\(totalLen) bytes)"])
        }

        var image = [UInt8](repeating: 0xFF, count: totalLen)
        for (segAddr, bytes) in segments {
            let off = Int(segAddr - minAddr)
            image.replaceSubrange(off..<(off + bytes.count), with: bytes)
        }
        return (minAddr, image)
    }

    /// 完整执行 6 道互斥校验闸门（与 Android 及 CH592F 固件端硬门禁逐字节对齐）
    static func validateSixGates(
        rawFileData: Data,
        target: DeviceIdentityTarget,
        expectedSha256: String? = nil
    ) -> FirmwareValidationResult {
        var summary: [String] = []
        let rawBytes = [UInt8](rawFileData)

        // [闸门 1] 拒绝 ZIP / ABBM 包 (PK\x03\x04)
        if rawBytes.count >= 4 &&
            rawBytes[0] == 0x50 && rawBytes[1] == 0x4B &&
            rawBytes[2] == 0x03 && rawBytes[3] == 0x04 {
            return .rejected(
                gateName: "闸门 1 (格式拦截)",
                reason: "检测到 ZIP/ABBM 压缩包，本软件仅支持 Henrich 环境传感器主机固件"
            )
        }
        summary.append("闸门1 PASS: 非 ZIP/ABBM 包")

        // [闸门 4] 云端 SHA-256 核验
        let actualSha = sha256Hex(rawFileData)
        if let exp = expectedSha256?.trimmingCharacters(in: .whitespacesAndNewlines), !exp.isEmpty {
            if actualSha.lowercased() != exp.lowercased() {
                return .rejected(
                    gateName: "闸门 4 (SHA-256 校验)",
                    reason: "下载文件完整性校验失败，请重新获取云端固件"
                )
            }
            summary.append("闸门4 PASS: 云端 SHA-256 逐字节一致")
        } else {
            summary.append("闸门4 PASS: 本地镜像 SHA-256 已计算")
        }

        // 解析 HEX 或 BIN
        let baseAddr: UInt32
        let payload: [UInt8]
        do {
            let parsed = try parseHexOrBin(rawFileData)
            baseAddr = parsed.baseAddr
            payload = parsed.payload
        } catch {
            return .rejected(gateName: "格式解析失败", reason: error.localizedDescription)
        }

        if payload.count < TangoProtocol.tangoImageHeaderOffset + TangoProtocol.tangoImageHeaderSize {
            return .rejected(
                gateName: "闸门 3 (边界校验)",
                reason: "固件长度过短 (\(payload.count) 字节)，缺少 64B 镜像头"
            )
        }

        // [闸门 2] 拒绝 ARM Cortex-M4 (ABBM) 镜像
        let firstWord = TangoProtocol.u32Le(payload, 0)
        if baseAddr == 0x26000 || (firstWord >= 0x20000000 && firstWord <= 0x20040000) {
            return .rejected(
                gateName: "闸门 2 (架构拦截)",
                reason: "检测到 ARM Cortex-M4 栈顶向量，非 WCH RISC-V 主机固件"
            )
        }
        summary.append("闸门2 PASS: 非 ARM 异构镜像")

        // [闸门 3] 地址边界 [0x1000, 0x3C000)
        let endAddr = baseAddr + UInt32(payload.count)
        if baseAddr != TangoProtocol.imageAMinAddr || endAddr > TangoProtocol.imageAMaxAddr {
            return .rejected(
                gateName: "闸门 3 (分区边界)",
                reason: String(
                    format: "固件地址越界 [0x%08X..0x%08X)，允许分区为 [0x00001000..0x0003C000)（请勿选 4 合 1 出厂整片包进行无线 OTA）",
                    baseAddr, endAddr
                )
            )
        }
        summary.append(String(format: "闸门3 PASS: 分区有效 [0x%04X..0x%04X) (%d B)", baseAddr, endAddr, payload.count))

        // [闸门 5 & 6] 64B TG58 镜像头 + 四元组互斥 + IEEE CRC32
        let hOff = TangoProtocol.tangoImageHeaderOffset
        let magic = TangoProtocol.u32Le(payload, hOff + 0x00)
        if magic != TangoProtocol.tangoImageMagic {
            return .rejected(
                gateName: "闸门 5/6 (TG58 硬门禁)",
                reason: "固件在 0x1010 处未检测到有效 TG58 镜像头，已拒绝刷写以保护设备"
            )
        }

        let hdr = TangoImageHeader(
            magic: magic,
            headerVer: TangoProtocol.u16Le(payload, hOff + 0x04),
            mcuArch: TangoProtocol.u16Le(payload, hOff + 0x06),
            seriesId: TangoProtocol.u16Le(payload, hOff + 0x08),
            hwRevMin: payload[hOff + 0x0A],
            hwRevMax: payload[hOff + 0x0B],
            customerSku: TangoProtocol.u16Le(payload, hOff + 0x0C),
            fwVersionRaw: TangoProtocol.u32Le(payload, hOff + 0x10),
            payloadSize: Int(TangoProtocol.u32Le(payload, hOff + 0x14)),
            payloadCrc32: TangoProtocol.u32Le(payload, hOff + 0x18)
        )

        if hdr.headerVer != TangoProtocol.tangoImageHeaderVer {
            return .rejected(gateName: "闸门 5 (镜像头版本)", reason: "不支持的 TG58 头版本: \(hdr.headerVer)")
        }

        if hdr.seriesId != target.seriesId {
            return .rejected(
                gateName: "闸门 5 (系列互斥)",
                reason: String(format: "产品系列不匹配！固件=0x%04X，当前设备=0x%04X，已硬拦截防止刷砖", hdr.seriesId, target.seriesId)
            )
        }

        if target.mcuArch != 0 && hdr.mcuArch != target.mcuArch {
            return .rejected(
                gateName: "闸门 5 (MCU 架构互斥)",
                reason: "芯片型号不匹配！固件目标为 \(TangoProtocol.mcuName(hdr.mcuArch))，当前设备为 \(TangoProtocol.mcuName(target.mcuArch))"
            )
        }

        if target.hwRev < hdr.hwRevMin || (hdr.hwRevMax != 0xFF && target.hwRev > hdr.hwRevMax) {
            return .rejected(
                gateName: "闸门 5 (硬件版次互斥)",
                reason: String(format: "硬件版次不兼容！固件支持 [0x%02X..0x%02X]，设备为 0x%02X", hdr.hwRevMin, hdr.hwRevMax, target.hwRev)
            )
        }

        if hdr.customerSku != 0xFFFF && hdr.customerSku != target.customerSku {
            return .rejected(
                gateName: "闸门 5 (子系列 SKU 互斥)",
                reason: String(format: "子系列 SKU 不匹配！固件=0x%04X，设备=0x%04X", hdr.customerSku, target.customerSku)
            )
        }

        if hdr.payloadSize < (hOff + TangoProtocol.tangoImageHeaderSize) || hdr.payloadSize > payload.count {
            return .rejected(
                gateName: "闸门 5 (镜像长度)",
                reason: "镜像声明长度 (\(hdr.payloadSize) B) 与实际数据 (\(payload.count) B) 不符"
            )
        }

        let effectivePayload = (hdr.payloadSize == payload.count) ? payload : Array(payload.prefix(hdr.payloadSize))
        let calcCrc32 = TangoProtocol.crc32TangoImage(effectivePayload)
        if calcCrc32 != hdr.payloadCrc32 {
            return .rejected(
                gateName: "闸门 5 (IEEE CRC32)",
                reason: String(format: "镜像 CRC32 校验失败 (实算 0x%08X != 头记录 0x%08X)", calcCrc32, hdr.payloadCrc32)
            )
        }

        summary.append(
            String(
                format: "闸门5/6 PASS: TG58 v%@ · Series=0x%04X · MCU=%@ · CRC32=0x%08X",
                hdr.fwVersionString, hdr.seriesId, TangoProtocol.mcuName(hdr.mcuArch), calcCrc32
            )
        )

        return .valid(
            ValidatedFirmwareImage(
                baseAddr: baseAddr,
                payload: effectivePayload,
                header: hdr,
                calculatedCrc32: calcCrc32,
                sha256Hex: actualSha,
                gateSummary: summary
            )
        )
    }
}
