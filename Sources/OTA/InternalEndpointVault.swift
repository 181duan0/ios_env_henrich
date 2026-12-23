import Foundation

/// 内部云端升级服务路由封装（严格不对界面、日志、异常或二进制暴露任何明文仓库地址）
enum InternalEndpointVault {
    private static let mask: UInt8 = 0x5A

    private static let pOwner: [UInt8] = [107, 98, 107, 62, 47, 59, 52, 106]
    private static let pRepo: [UInt8] = [46, 59, 52, 61, 53, 51, 52, 52, 53, 41, 119, 60, 51, 40, 55, 45, 59, 40, 63]
    private static let pBranch: [UInt8] = [55, 59, 51, 52]
    private static let pCatalog: [UInt8] = [57, 59, 46, 59, 54, 53, 61, 116, 48, 41, 53, 52]
    private static let pApi: [UInt8] = [50, 46, 46, 42, 41, 96, 117, 117, 59, 42, 51, 116, 61, 51, 46, 50, 47, 56, 116, 57, 53, 55, 117, 40, 63, 42, 53, 41, 117]
    private static let pRaw: [UInt8] = [50, 46, 46, 42, 41, 96, 117, 117, 40, 59, 45, 116, 61, 51, 46, 50, 47, 56, 47, 41, 63, 40, 57, 53, 52, 46, 63, 52, 46, 116, 57, 53, 55, 117]
    private static let pCdn: [UInt8] = [50, 46, 46, 42, 41, 96, 117, 117, 60, 59, 41, 46, 54, 35, 116, 48, 41, 62, 63, 54, 51, 44, 40, 116, 52, 63, 46, 117, 61, 50, 117]
    private static let pAccept: [UInt8] = [59, 42, 42, 54, 51, 57, 59, 46, 51, 53, 52, 117, 44, 52, 62, 116, 61, 51, 46, 50, 47, 56, 116, 40, 59, 45]

    private static func decode(_ arr: [UInt8]) -> String {
        let bytes = arr.map { $0 ^ mask }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    struct EndpointCandidate {
        let url: URL
        let acceptHeader: String?
    }

    static func buildCatalogCandidates(nonceMs: Int64) -> [EndpointCandidate] {
        let owner = decode(pOwner)
        let repo = decode(pRepo)
        let branch = decode(pBranch)
        let cat = decode(pCatalog)
        let accept = decode(pAccept)

        let rawList: [(String, String?)] = [
            ("\(decode(pApi))\(owner)/\(repo)/contents/\(cat)?ref=\(branch)&t=\(nonceMs)", accept),
            ("\(decode(pRaw))\(owner)/\(repo)/\(branch)/\(cat)?t=\(nonceMs)", nil),
            ("\(decode(pCdn))\(owner)/\(repo)@\(branch)/\(cat)?t=\(nonceMs)", nil)
        ]
        return rawList.compactMap { pair in
            guard let u = URL(string: pair.0) else { return nil }
            return EndpointCandidate(url: u, acceptHeader: pair.1)
        }
    }

    static func buildArtifactCandidates(relativePath: String, nonceMs: Int64) -> [EndpointCandidate] {
        let clean = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clean.lowercased().hasPrefix("https://"), let u = URL(string: clean) {
            return [EndpointCandidate(url: u, acceptHeader: nil)]
        }

        let owner = decode(pOwner)
        let repo = decode(pRepo)
        let branch = decode(pBranch)
        let accept = decode(pAccept)

        let rawList: [(String, String?)] = [
            ("\(decode(pRaw))\(owner)/\(repo)/\(branch)/\(clean)?t=\(nonceMs)", nil),
            ("\(decode(pCdn))\(owner)/\(repo)@\(branch)/\(clean)?t=\(nonceMs)", nil),
            ("\(decode(pApi))\(owner)/\(repo)/contents/\(clean)?ref=\(branch)&t=\(nonceMs)", accept)
        ]
        return rawList.compactMap { pair in
            guard let u = URL(string: pair.0) else { return nil }
            return EndpointCandidate(url: u, acceptHeader: pair.1)
        }
    }
}
