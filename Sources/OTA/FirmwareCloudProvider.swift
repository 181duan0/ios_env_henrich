import Foundation

/// 面向界面的云端固件元信息（严禁包含或打印任何底层仓库链接）
struct CloudFirmwareRelease: CustomStringConvertible {
    let channelKey: String
    let seriesName: String
    let subName: String
    let seriesId: UInt16
    let hwRev: UInt8
    let customerSku: UInt16
    let mcuArch: UInt16
    let version: String
    let releaseDate: String
    let releaseNotes: String
    let expectedSha256: String?
    let declaredSize: Int64
    let artifactPath: String

    var description: String {
        "CloudFirmwareRelease(channel=\(channelKey), version=\(version), date=\(releaseDate), size=\(declaredSize))"
    }
}

enum CloudCheckResult {
    case available(release: CloudFirmwareRelease, catalogUpdated: String)
    case noReleaseYet(channelKey: String, catalogUpdated: String)
    case failed(safeUserMessage: String)
}

/// 抽象云端固件升级接口：仅保留标准查询与下载能力，不暴露具体远程链接
protocol FirmwareCloudProvider {
    func checkLatestFirmware(
        seriesId: UInt16,
        hwRev: UInt8,
        customerSku: UInt16,
        mcuArch: UInt16
    ) async -> CloudCheckResult

    func downloadFirmware(
        release: CloudFirmwareRelease,
        onProgress: @escaping @Sendable (Int) -> Void
    ) async -> Result<Data, Error>
}

final class DefaultFirmwareCloudProvider: FirmwareCloudProvider {
    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 25
        self.session = URLSession(configuration: cfg)
    }

    func checkLatestFirmware(
        seriesId: UInt16 = TangoProtocol.tangoSeriesHenrichEnv,
        hwRev: UInt8 = 0x10,
        customerSku: UInt16 = 0x0000,
        mcuArch: UInt16 = TangoProtocol.mcuCh592
    ) async -> CloudCheckResult {
        let nonce = Int64(Date().timeIntervalSince1970 * 1000)
        let candidates = InternalEndpointVault.buildCatalogCandidates(nonceMs: nonce)

        var jsonData: Data?
        for ep in candidates {
            if let data = await fetchBytes(url: ep.url, acceptHeader: ep.acceptHeader),
               let txt = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               txt.hasPrefix("{") {
                jsonData = data
                break
            }
        }

        guard let jsonData else {
            return .failed(safeUserMessage: "无法连接官方云端固件服务，请检查手机网络后重试")
        }

        guard let root = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            return .failed(safeUserMessage: "云端固件目录格式异常，请稍后再试")
        }

        let updated = (root["updated"] as? String) ?? "--"
        guard let channels = root["channels"] as? [String: Any] else {
            return .failed(safeUserMessage: "云端固件目录缺少通道定义，请稍后再试")
        }

        let preferredKey = "henrich_env_sub\(customerSku)"
        var matchedKey: String?
        var matchedObj: [String: Any]?

        // 1. 优先精确匹配 Series_ID + Customer_SKU + MCU_Arch
        for (k, rawVal) in channels {
            guard let obj = rawVal as? [String: Any] else { continue }
            let cSeries = parseHexOrInt(obj["series_id"])
            let cSku = parseHexOrInt(obj["customer_sku"])
            let cMcu = parseHexOrInt(obj["mcu_arch"])
            if cSeries == Int(seriesId) && cSku == Int(customerSku) {
                if cMcu == Int(mcuArch) {
                    matchedKey = k
                    matchedObj = obj
                    break
                } else if matchedObj == nil {
                    // 兼容通道标注默认 MCU=0x0582 而实板为 CH592F 的情形（后续 6 道闸门核验真实 TG58 头）
                    matchedKey = k
                    matchedObj = obj
                }
            }
        }

        // 2. 兜底按预设通道名查找 henrich_env_sub0
        if matchedObj == nil, let obj = channels[preferredKey] as? [String: Any] {
            matchedKey = preferredKey
            matchedObj = obj
        }

        guard let finalKey = matchedKey, let finalObj = matchedObj else {
            return .noReleaseYet(channelKey: preferredKey, catalogUpdated: updated)
        }

        guard let hostObj = finalObj["host"] as? [String: Any],
              let version = (hostObj["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let relPath = (hostObj["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty, !relPath.isEmpty else {
            return .noReleaseYet(channelKey: finalKey, catalogUpdated: updated)
        }

        let parsedSeries = parseHexOrInt(finalObj["series_id"])
        let parsedHw = parseHexOrInt(finalObj["hw_rev"])
        let parsedSku = parseHexOrInt(finalObj["customer_sku"])
        let parsedMcu = parseHexOrInt(finalObj["mcu_arch"])
        let sha = (hostObj["sha256"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sizeNum = (hostObj["size"] as? NSNumber)?.int64Value ?? 0

        let release = CloudFirmwareRelease(
            channelKey: finalKey,
            seriesName: (finalObj["series_name"] as? String) ?? "Henrich 环境传感器",
            subName: (finalObj["sub_name"] as? String) ?? "标准主版 (sub0)",
            seriesId: parsedSeries > 0 ? UInt16(parsedSeries) : seriesId,
            hwRev: parsedHw > 0 ? UInt8(parsedHw & 0xFF) : hwRev,
            customerSku: UInt16(max(0, parsedSku)),
            mcuArch: parsedMcu > 0 ? UInt16(parsedMcu) : mcuArch,
            version: version,
            releaseDate: (hostObj["date"] as? String) ?? "--",
            releaseNotes: (hostObj["notes"] as? String) ?? "官方正式版本更新",
            expectedSha256: (sha?.isEmpty == false) ? sha : nil,
            declaredSize: sizeNum,
            artifactPath: relPath
        )

        return .available(release: release, catalogUpdated: updated)
    }

    func downloadFirmware(
        release: CloudFirmwareRelease,
        onProgress: @escaping @Sendable (Int) -> Void
    ) async -> Result<Data, Error> {
        let nonce = Int64(Date().timeIntervalSince1970 * 1000)
        let candidates = InternalEndpointVault.buildArtifactCandidates(
            relativePath: release.artifactPath,
            nonceMs: nonce
        )

        onProgress(15)
        for ep in candidates {
            if let data = await fetchBytes(url: ep.url, acceptHeader: ep.acceptHeader), !data.isEmpty {
                onProgress(100)
                return .success(data)
            }
        }
        return .failure(NSError(
            domain: "HenrichCloudOTA",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "云端固件下载失败，请检查手机网络连接后重试"]
        ))
    }

    private func fetchBytes(url: URL, acceptHeader: String?) async -> Data? {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 12)
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue("HenrichEnv-iOS/1.0", forHTTPHeaderField: "User-Agent")
        if let acceptHeader {
            req.setValue(acceptHeader, forHTTPHeaderField: "Accept")
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return data
        } catch {
            // 严禁把包含底层域名的 URLSession 错误原文抛出给上层
            return nil
        }
    }

    private func parseHexOrInt(_ raw: Any?) -> Int {
        if let n = raw as? NSNumber { return n.intValue }
        if let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if s.lowercased().hasPrefix("0x") {
                return Int(s.dropFirst(2), radix: 16) ?? 0
            }
            return Int(s) ?? 0
        }
        return 0
    }
}
