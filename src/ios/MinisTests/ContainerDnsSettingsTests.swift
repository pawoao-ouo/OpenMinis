import XCTest
@testable import Minis

/// [P1-4 / P1-5] 容器 DNS 设置的测试。
/// 对照上游 ISHContainerNetworkDnsTests：合法地址归一、非法原样报出、
/// 去重保序、custom 没地址退回 auto、resolv.conf 一行一个 nameserver。
final class ContainerDnsSettingsTests: XCTestCase {

    // MARK: - 地址解析

    func testIPv4Accepted() {
        XCTAssertEqual(ContainerDnsSettings.canonicalAddress("1.1.1.1"), "1.1.1.1")
        XCTAssertEqual(ContainerDnsSettings.canonicalAddress("8.8.8.8"), "8.8.8.8")
    }

    func testIPv6Canonicalized() {
        // 同一地址的不同写法要归一到同一个规范形式
        XCTAssertEqual(ContainerDnsSettings.canonicalAddress("2001:4860:4860:0:0:0:0:8888"),
                       "2001:4860:4860::8888")
        XCTAssertEqual(ContainerDnsSettings.canonicalAddress("2606:4700:4700::1111"),
                       "2606:4700:4700::1111")
    }

    func testInvalidRejected() {
        XCTAssertNil(ContainerDnsSettings.canonicalAddress("dns.google"))
        XCTAssertNil(ContainerDnsSettings.canonicalAddress("1.1.1.1:53"))
        XCTAssertNil(ContainerDnsSettings.canonicalAddress("[2606:4700::1111]"))
        // zone id 会被 inet_pton 折成另一个地址，必须挡掉
        XCTAssertNil(ContainerDnsSettings.canonicalAddress("fe80::1%en0"))
        XCTAssertNil(ContainerDnsSettings.canonicalAddress(""))
        XCTAssertNil(ContainerDnsSettings.canonicalAddress("999.1.1.1"))
    }

    // MARK: - 整段文本

    func testParseSplitsAndDedupes() {
        let parsed = ContainerDnsSettings.parse("1.1.1.1, 8.8.8.8\n1.1.1.1; 9.9.9.9")
        XCTAssertEqual(parsed.servers, ["1.1.1.1", "8.8.8.8", "9.9.9.9"])
        XCTAssertTrue(parsed.invalid.isEmpty)
    }

    func testParseKeepsInvalidTokensVerbatim() {
        let parsed = ContainerDnsSettings.parse("1.1.1.1 dns.google 2001:db8::1")
        XCTAssertEqual(parsed.servers, ["1.1.1.1", "2001:db8::1"])
        XCTAssertEqual(parsed.invalid, ["dns.google"])
    }

    func testParseEmpty() {
        let parsed = ContainerDnsSettings.parse("   ")
        XCTAssertTrue(parsed.servers.isEmpty)
        XCTAssertTrue(parsed.invalid.isEmpty)
    }

    // MARK: - resolv.conf

    func testResolvConfOnePerLine() {
        let text = ContainerDnsSettings.resolvConf(servers: ["1.1.1.1", "2606:4700:4700::1111"])
        XCTAssertTrue(text.contains("nameserver 1.1.1.1\n"))
        XCTAssertTrue(text.contains("nameserver 2606:4700:4700::1111\n"))
    }

    // MARK: - 模式

    func testDefaultModeIsAuto() {
        let defaults = UserDefaults(suiteName: "ContainerDnsSettingsTests.\(UUID().uuidString)")!
        XCTAssertEqual(ContainerDnsSettings.mode(defaults), .auto)
        XCTAssertNil(ContainerDnsSettings.customResolvConf(defaults))
    }

    func testCustomWithoutServersFallsBackToAuto() {
        let defaults = UserDefaults(suiteName: "ContainerDnsSettingsTests.\(UUID().uuidString)")!
        defaults.set("custom", forKey: ContainerDnsSettings.modeKey)
        defaults.set("", forKey: ContainerDnsSettings.serversKey)
        XCTAssertNil(ContainerDnsSettings.customResolvConf(defaults))

        // 全是非法地址也一样退回 auto，不能写出一份空的 resolv.conf
        defaults.set("dns.google", forKey: ContainerDnsSettings.serversKey)
        XCTAssertNil(ContainerDnsSettings.customResolvConf(defaults))
    }

    func testCustomWithServersProducesConf() {
        let defaults = UserDefaults(suiteName: "ContainerDnsSettingsTests.\(UUID().uuidString)")!
        defaults.set("custom", forKey: ContainerDnsSettings.modeKey)
        defaults.set("1.1.1.1\n8.8.8.8", forKey: ContainerDnsSettings.serversKey)
        let conf = ContainerDnsSettings.customResolvConf(defaults)
        XCTAssertNotNil(conf)
        XCTAssertTrue(conf!.contains("nameserver 1.1.1.1"))
        XCTAssertTrue(conf!.contains("nameserver 8.8.8.8"))
    }

    func testAutoModeIgnoresStoredServers() {
        let defaults = UserDefaults(suiteName: "ContainerDnsSettingsTests.\(UUID().uuidString)")!
        defaults.set("auto", forKey: ContainerDnsSettings.modeKey)
        defaults.set("1.1.1.1", forKey: ContainerDnsSettings.serversKey)
        XCTAssertNil(ContainerDnsSettings.customResolvConf(defaults))
    }
}