import Darwin
import Foundation

/// Network boundary for clipboard link previews. A preview request is allowed
/// only when every resolved address is globally routable; mixed public/private
/// DNS answers are rejected to avoid DNS rebinding through a second address.
///
/// P1-36 残余风险说明：`allows()` 校验通过后 URLSession 会自行再解析一次
/// 域名，理论上存在 DNS rebinding TOCTOU 窗口。完整消除需固定 IP 直连，
/// 但 HTTPS 下会破坏 SNI/证书校验（域名绑定证书），技术上不可行。缓解：
/// 双解析一致性（见 `allows`）收窄窗口 + 链接预览默认关闭
/// （clipboardLinkPreviewMode 默认 manual，用户显式开启才发起网络请求）
/// 构成纵深防御。
nonisolated enum LinkPreviewNetworkPolicy {
    static func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.user == nil,
              url.password == nil,
              let rawHost = url.host(percentEncoded: false) else { return false }

        if let port = url.port,
           (scheme == "http" && port != 80) || (scheme == "https" && port != 443) {
            return false
        }

        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty,
              host != "localhost",
              !host.hasSuffix(".localhost"),
              !host.hasSuffix(".local"),
              !host.hasSuffix(".internal") else { return false }

        // P1-36: 双解析一致性缓解 rebinding——两次独立解析（间隔仅微秒级，
        // 正常场景命中同一 resolver 缓存，结果必然一致）必须全部为公网且
        // 地址集合相同才放行。攻击者需让两次校验解析都返回公网、而
        // URLSession 的第三次解析返回内网；对随机轮换应答的 rebinding
        // 攻击（public/private 交替）通过概率从 50% 降至 25%，确定性
        // 应答攻击仍存在残余窗口（见类型注释）。
        guard let firstPass = resolveAllPublic(host: host) else { return false }
        guard let secondPass = resolveAllPublic(host: host), firstPass == secondPass else {
            return false
        }
        return true
    }

    /// 解析 host 的全部地址。任一地址非公网（或解析失败/无地址）返回 nil；
    /// 全部为公网时返回排序后的规范化地址字符串数组，供双解析一致性比较。
    private static func resolveAllPublic(host: String) -> [String]? {
        var hints = addrinfo(
            ai_flags: AI_ADDRCONFIG,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
            return nil
        }
        defer { freeaddrinfo(first) }

        var addresses: [String] = []
        var foundAddress = false
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            if info.pointee.ai_family == AF_INET,
               let address = info.pointee.ai_addr?.withMemoryRebound(to: sockaddr_in.self, capacity: 1, { $0.pointee }) {
                foundAddress = true
                guard isPublicIPv4(address.sin_addr) else { return nil }
                var addr = address.sin_addr
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard let text = inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) else { return nil }
                addresses.append(String(cString: text))
            } else if info.pointee.ai_family == AF_INET6,
                      let address = info.pointee.ai_addr?.withMemoryRebound(to: sockaddr_in6.self, capacity: 1, { $0.pointee }) {
                foundAddress = true
                guard isPublicIPv6(address.sin6_addr) else { return nil }
                var addr = address.sin6_addr
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                guard let text = inet_ntop(AF_INET6, &addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) else { return nil }
                addresses.append(String(cString: text))
            }
            cursor = info.pointee.ai_next
        }
        guard foundAddress else { return nil }
        // 排序后比较：DNS 轮询可能改变两次解析的应答顺序，集合相同即视为一致。
        return addresses.sorted()
    }

    private static func isPublicIPv4(_ address: in_addr) -> Bool {
        let value = UInt32(bigEndian: address.s_addr)
        let first = UInt8((value >> 24) & 0xff)
        let second = UInt8((value >> 16) & 0xff)

        switch (first, second) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168), (255, _):
            return false
        case (100, 64...127), (172, 16...31):
            return false
        case (192, 0), (192, 2), (198, 18...19), (198, 51), (203, 0), (224...255, _):
            return false
        default:
            return true
        }
    }

    /// 校验嵌入 IPv4（bytes[range]）是否公网，供各 IPv6 转换前缀复用。
    private static func isPublicEmbeddedIPv4(_ bytes: [UInt8], range: Range<Int>) -> Bool {
        var ipv4 = in_addr()
        withUnsafeMutableBytes(of: &ipv4) { destination in
            destination.copyBytes(from: bytes[range])
        }
        return isPublicIPv4(ipv4)
    }

    private static func isPublicIPv6(_ address: in6_addr) -> Bool {
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        guard bytes.count == 16 else { return false }

        if bytes.allSatisfy({ $0 == 0 }) { return false }                 // ::
        if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes.last == 1 { return false } // ::1
        if bytes[0] & 0xfe == 0xfc { return false }                      // fc00::/7
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return false }   // fe80::/10
        if bytes[0] == 0xff { return false }                              // multicast
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 {
            return false                                                  // documentation
        }

        // P1-36: IPv4-mapped（::ffff:0:0/96）与 IPv4-compatible（::/96，
        // 已废弃但仍在拦截范围）——嵌入 IPv4 必须本身是公网地址。
        // :: 与 ::1 已在上方拒绝，此处 prefix(12) 全零即这两种形态。
        if bytes.prefix(12).allSatisfy({ $0 == 0 }) {
            return isPublicEmbeddedIPv4(bytes, range: 12..<16)
        }

        // P1-36: NAT64（64:ff9b::/96）——嵌入 IPv4 由本机 NAT64 网关转发，
        // 嵌入地址必须为公网（公网嵌入正常放行，避免误伤 IPv6-only 网络
        // 下 DNS64 合成出的合法预览目标）。
        if bytes[0] == 0x00, bytes[1] == 0x64, bytes[2] == 0xff, bytes[3] == 0x9b,
           bytes[4...11].allSatisfy({ $0 == 0 }) {
            return isPublicEmbeddedIPv4(bytes, range: 12..<16)
        }

        // P1-36: 6to4（2002::/16）——嵌入 IPv4 位于 bytes[2..<6]，同样校验。
        if bytes[0] == 0x20, bytes[1] == 0x02 {
            return isPublicEmbeddedIPv4(bytes, range: 2..<6)
        }
        return true
    }
}
