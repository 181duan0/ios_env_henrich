import Foundation
import CoreBluetooth

struct OtaProgressUpdate {
    let phase: String
    let progressPct: Int
    let detail: String
    let isFinished: Bool
    let isSuccess: Bool

    init(phase: String, progressPct: Int, detail: String, isFinished: Bool = false, isSuccess: Bool = false) {
        self.phase = phase
        self.progressPct = progressPct
        self.detail = detail
        self.isFinished = isFinished
        self.isSuccess = isSuccess
    }
}

/// WCH CH592F / CH582M / CH584M 统一 BLE OTA 刷写引擎 (0xFFE3 -> 0xFEE0/0xFEE1, 0x80..0x84)
/// 严格遵循 6 道互斥校验闸门 + 设备端 0x83 TG58 硬门禁响应解析
@MainActor
final class WchBleOtaEngine {
    private let ble: HenrichBleManager

    init(ble: HenrichBleManager = .shared) {
        self.ble = ble
    }

    func performOtaUpgrade(
        targetDeviceId: UUID,
        alreadyInOtaMode: Bool,
        rawFirmwareData: Data,
        expectedCloudSha256: String?,
        knownTargetIdentity: DeviceIdentityTarget,
        onUpdate: @escaping (OtaProgressUpdate) -> Void
    ) async -> Result<String, Error> {
        defer {
            ble.disconnectActive()
        }

        do {
            var activeTarget = knownTargetIdentity

            // 1. 预检（如设备尚未进入 IAP，先读 0xFFE6 并完成 6 道闸门拦截，绝不无谓重启设备）
            if !alreadyInOtaMode {
                onUpdate(OtaProgressUpdate(phase: "连接设备读取身份", progressPct: 3, detail: "正在连接传感器核验产品四元组…"))
                if let ffe6 = await ble.readFfe6IdentityBeforeOta(deviceId: targetDeviceId), ffe6.crcOk {
                    activeTarget = DeviceIdentityTarget(
                        seriesId: ffe6.seriesId,
                        hwRev: ffe6.hwRev,
                        customerSku: ffe6.customerSku,
                        mcuArch: ffe6.mcuArch
                    )
                }

                onUpdate(OtaProgressUpdate(phase: "执行 6 道互斥闸门预检", progressPct: 8, detail: "正在校验 TG58 镜像头与全镜像 CRC32…"))
                switch TangoFirmwareValidator.validateSixGates(
                    rawFileData: rawFirmwareData,
                    target: activeTarget,
                    expectedSha256: expectedCloudSha256
                ) {
                case .rejected(let gate, let reason):
                    ble.disconnectActive()
                    return .failure(makeErr("[\(gate)] \(reason)"))
                case .valid:
                    break
                }

                onUpdate(OtaProgressUpdate(phase: "切换至 OTA 引导模式", progressPct: 12, detail: "正在下发软复位指令进入升级引导程序…"))
                try await ble.triggerOtaJumpOnConnectedOrConnect(deviceId: targetDeviceId)
                try await Task.sleep(nanoseconds: 750_000_000)
            }

            // 2. 扫描并连接 OTAOTA_OTAOTA_OTA (0xFEE0)
            let otaPeripheral: CBPeripheral
            if alreadyInOtaMode {
                onUpdate(OtaProgressUpdate(phase: "定位 OTA 引导设备", progressPct: 16, detail: "正在连接当前救砖引导态设备…"))
                otaPeripheral = try await ble.scanForOtaBootloader(preferredId: targetDeviceId, timeoutSeconds: 18)
            } else {
                onUpdate(OtaProgressUpdate(phase: "搜索 OTA 引导设备", progressPct: 16, detail: "等待设备重启进入升级模式…"))
                otaPeripheral = try await ble.scanForOtaBootloader(preferredId: targetDeviceId, timeoutSeconds: 20)
            }

            onUpdate(OtaProgressUpdate(phase: "连接 OTA 通道", progressPct: 20, detail: "正在建立 0xFEE0 升级链路并获取高速写入包长…"))
            let conn = try await ble.connectOtaBootloader(otaPeripheral)
            try await Task.sleep(nanoseconds: 160_000_000)

            // 3. CMD_IAP_INFO (0x84) 读取实时 Bootloader 身份并再次执行 6 道硬门禁核验
            onUpdate(OtaProgressUpdate(phase: "核验 Bootloader 身份", progressPct: 24, detail: "读取 IAP 分区参数与硬门禁四元组…"))
            let infoRaw = try await ble.sendOtaCommandAndWaitReply(
                peripheral: conn.peripheral,
                fee1: conn.fee1,
                command: Data([TangoProtocol.cmdIapInfo, 0x00]),
                timeoutSeconds: 5.0
            )
            guard let iapInfo = TangoProtocol.parseIapInfoReply(infoRaw) else {
                return .failure(makeErr("IAP 返回信息格式异常"))
            }

            if iapInfo.hasTangoExt && iapInfo.extCrcOk {
                activeTarget = DeviceIdentityTarget(
                    seriesId: iapInfo.seriesId,
                    hwRev: iapInfo.hwRev,
                    customerSku: iapInfo.customerSku,
                    mcuArch: iapInfo.mcuArch
                )
            }

            let validated: ValidatedFirmwareImage
            switch TangoFirmwareValidator.validateSixGates(
                rawFileData: rawFirmwareData,
                target: activeTarget,
                expectedSha256: expectedCloudSha256
            ) {
            case .rejected(let gate, let reason):
                return .failure(makeErr("[\(gate)] \(reason)"))
            case .valid(let img):
                validated = img
            }

            let blockSize = (iapInfo.flashBlockSize == 256 || iapInfo.flashBlockSize == 4096) ? iapInfo.flashBlockSize : 4096
            let eraseBlocks = max(1, Int(ceil(Double(validated.payload.count) / Double(blockSize))))

            // 4. CMD_IAP_ERASE (0x81)
            onUpdate(OtaProgressUpdate(phase: "擦除目标 Flash 分区", progressPct: 28, detail: "正在擦除 \(eraseBlocks) 个 4KB 扇区，请勿断开电池…"))
            let startAddr16 = validated.baseAddr >> 4
            let eraseCmd = Data([
                TangoProtocol.cmdIapErase,
                0x00,
                UInt8(startAddr16 & 0xFF),
                UInt8((startAddr16 >> 8) & 0xFF),
                UInt8(eraseBlocks & 0xFF),
                UInt8((eraseBlocks >> 8) & 0xFF)
            ])
            let eraseResp = try await ble.sendOtaCommandAndWaitReply(
                peripheral: conn.peripheral,
                fee1: conn.fee1,
                command: eraseCmd,
                timeoutSeconds: 20.0
            )
            let eraseCode = eraseResp.first ?? 0xFF
            if eraseCode != 0x00 {
                return .failure(makeErr("Flash 擦除失败：\(TangoProtocol.iapErrorDescription(eraseCode))"))
            }

            // 5. CMD_IAP_PROM (0x80) 16 字节对齐分包写入，自动适配 iOS ATT 写入包长
            let maxDataPerPkt = min(240, max(16, ((conn.maxWriteLen - 4) / 16) * 16))
            let totalLen = validated.payload.count
            let tStart = Date()
            var offset = 0
            while offset < totalLen {
                let chunkLen = min(maxDataPerPkt, totalLen - offset)
                let addr16 = (validated.baseAddr + UInt32(offset)) >> 4
                var pkt = [UInt8]()
                pkt.reserveCapacity(4 + chunkLen)
                pkt.append(TangoProtocol.cmdIapProm)
                pkt.append(UInt8(chunkLen))
                pkt.append(UInt8(addr16 & 0xFF))
                pkt.append(UInt8((addr16 >> 8) & 0xFF))
                pkt.append(contentsOf: validated.payload[offset..<(offset + chunkLen)])

                let resp = try await ble.sendOtaCommandAndWaitReply(
                    peripheral: conn.peripheral,
                    fee1: conn.fee1,
                    command: Data(pkt),
                    timeoutSeconds: 5.0
                )
                let st = resp.first ?? 0xFF
                if st != 0x00 {
                    return .failure(makeErr("Flash 编程失败：\(TangoProtocol.iapErrorDescription(st))"))
                }

                offset += chunkLen
                let pct = 30 + (offset * 50) / totalLen
                let elapsed = max(0.05, Date().timeIntervalSince(tStart))
                let kbps = (Double(offset) / 1024.0) / elapsed
                onUpdate(OtaProgressUpdate(
                    phase: "正在写入固件",
                    progressPct: min(80, max(30, pct)),
                    detail: String(format: "%d / %d B (%.1f KB/s · 单帧 %d B)", offset, totalLen, kbps, maxDataPerPkt)
                ))
            }

            // 6. CMD_IAP_VERIFY (0x82) 全量回读校验
            offset = 0
            while offset < totalLen {
                let chunkLen = min(maxDataPerPkt, totalLen - offset)
                let addr16 = (validated.baseAddr + UInt32(offset)) >> 4
                var pkt = [UInt8]()
                pkt.reserveCapacity(4 + chunkLen)
                pkt.append(TangoProtocol.cmdIapVerify)
                pkt.append(UInt8(chunkLen))
                pkt.append(UInt8(addr16 & 0xFF))
                pkt.append(UInt8((addr16 >> 8) & 0xFF))
                pkt.append(contentsOf: validated.payload[offset..<(offset + chunkLen)])

                let resp = try await ble.sendOtaCommandAndWaitReply(
                    peripheral: conn.peripheral,
                    fee1: conn.fee1,
                    command: Data(pkt),
                    timeoutSeconds: 5.0
                )
                let st = resp.first ?? 0xFF
                if st != 0x00 {
                    return .failure(makeErr("写入回读校验失败：\(TangoProtocol.iapErrorDescription(st))"))
                }

                offset += chunkLen
                let pct = 80 + (offset * 15) / totalLen
                onUpdate(OtaProgressUpdate(
                    phase: "正在逐帧校验 Flash",
                    progressPct: min(95, max(80, pct)),
                    detail: "\(offset) / \(totalLen) B"
                ))
            }

            // 7. CMD_IAP_END (0x83) 设备端 TG58 硬门禁终审并重启
            onUpdate(OtaProgressUpdate(phase: "设备端硬门禁终审", progressPct: 97, detail: "等待设备完成 TG58 四元组与全镜像 CRC32 校验…"))
            let endCmd = Data([TangoProtocol.cmdIapEnd, 0x00, 0x00, 0x00])
            let endResp = try await ble.sendOtaCommandAndWaitReply(
                peripheral: conn.peripheral,
                fee1: conn.fee1,
                command: endCmd,
                timeoutSeconds: 8.0
            )
            let endCode = endResp.first ?? 0xFF
            ble.disconnectActive()

            if endCode != 0x00 {
                return .failure(makeErr(TangoProtocol.iapErrorDescription(endCode)))
            }

            let okMsg = String(
                format: "升级成功！已刷入 v%@ (CRC32=0x%08X)，设备正在重启",
                validated.header.fwVersionString,
                validated.calculatedCrc32
            )
            onUpdate(OtaProgressUpdate(phase: "升级完成", progressPct: 100, detail: okMsg, isFinished: true, isSuccess: true))
            return .success(okMsg)
        } catch {
            return .failure(makeErr(error.localizedDescription))
        }
    }

    private func makeErr(_ msg: String) -> NSError {
        NSError(domain: "HenrichOTA", code: -1, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}
