import Foundation

// MARK: - [P1-4 · T-container-network-dns] 容器 DNS 设置
//
// 容器里的 /etc/resolv.conf 写什么：跟随系统（auto，默认）还是用户自己填的
// 一组地址（custom）。
//
// 为什么两档都要：有些网络（只在局域网里的解析器、Tailscale、私有 DNS）发下来
// 的服务器解析不了公网名字，`apk add` / `pip` / `git` 就一路超时——这些人需要
// 自己能填。但给所有人强制公网 DNS 会打断 Fake-IP / TUN 模式的代理 App
// （Clash、Surge、sing-box），它们的系统 DNS 必须说了算。所以 auto 保持原样，
// custom 是显式选的：选了 custom 就只用用户验过的地址，网络怎么变都不再覆盖。
//
// 纯逻辑（只靠 Foundation 和 inet_pton/inet_ntop），并且暴露给 Objective-C，
// 内核的 configureDns 直接问它。
@objc(MinisContainerDns)
final class ContainerDnsSettings: NSObject {
    enum Mode: String, CaseIterable {
        case auto, custom
    }

    /// UserDefaults 的键，也是给 minis-config 看的名字。
    static let modeKey = "network.dnsMode"
    static let serversKey = "network.dnsCustomServers"

    struct Parsed: Equatable {
        /// 合法地址，规范形式，保持首次出现的顺序，去重。
        var servers: [String]
        /// 不是 IPv4/IPv6 地址的原始 token。
        var invalid: [String]
    }

    /// 按换行、逗号、分号、空白切开，逐个校验。IPv6 的 zone id（`fe80::1%en0`）、
    /// 方括号、端口都不是解析器能用的地址，一律判无效，不偷偷剥掉。
    static func parse(_ text: String) -> Parsed {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;"))
        var out = Parsed(servers: [], invalid: [])
        for token in text.components(separatedBy: separators) where !token.isEmpty {
            if let address = canonicalAddress(token) {
                if !out.servers.contains(address) { out.servers.append(address) }
            } else if !out.invalid.contains(token) {
                out.invalid.append(token)
            }
        }
        return out
    }

    /// 规范形式（`2001:4860:4860::8888`、`10.0.0.1`）；不是 IPv4/IPv6 字面量就返回 nil。
    static func canonicalAddress(_ token: String) -> String? {
        // Darwin 的 inet_pton 会接受 zone id 并把接口号折进地址里
        // （`fe80::1%en0` → `fe80:7::1`，一个不一样的错地址），所以先挡掉 `%`。
        guard !token.contains("%") else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, token, &v4) == 1 {
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &v4, &buf, socklen_t(buf.count)) != nil else { return nil }
            return String(cString: buf)
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, token, &v6) == 1 {
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &v6, &buf, socklen_t(buf.count)) != nil else { return nil }
            return String(cString: buf)
        }
        return nil
    }

    /// custom 模式的 resolv.conf：一个地址一行 nameserver，按用户填的顺序。
    /// 不写 search——custom 就是用户填了什么写什么。
    static func resolvConf(servers: [String]) -> String {
        var out = "# Custom DNS set in Minis (Rootfs > Container Network).\n"
            + "# Kept across network changes; set DNS Mode to Auto to follow the system.\n"
        for server in servers { out += "nameserver \(server)\n" }
        return out
    }

    static func mode(_ defaults: UserDefaults = .standard) -> Mode {
        Mode(rawValue: defaults.string(forKey: modeKey) ?? "") ?? .auto
    }

    /// 存下来的列表，读出来再验一遍：老版本写的、手改的值，永远进不了 resolv.conf。
    static func storedServers(_ defaults: UserDefaults = .standard) -> [String] {
        parse(defaults.string(forKey: serversKey) ?? "").servers
    }

    /// custom 模式下要写的 resolv.conf；该跟随系统时返回 nil。
    /// auto、或者选了 custom 但一个合法地址都没有时都返回 nil——空的
    /// resolv.conf 会让所有解析失败，custom 没地址就退回 auto。
    static func customResolvConf(_ defaults: UserDefaults = .standard) -> String? {
        guard mode(defaults) == .custom else { return nil }
        let servers = storedServers(defaults)
        guard !servers.isEmpty else { return nil }
        return resolvConf(servers: servers)
    }

    /// 给 `-[ISHKernel configureDns]` 用的 Objective-C 入口。
    @objc static func customResolvConfForKernel() -> String? {
        customResolvConf()
    }
}