import XCTest
@testable import Minis

/// [P0-8] 执行安全三档规矩的测试。
/// 判定的每一条都对着 ShellCommandPolicy 的白名单/黑名单，改规则先改这里。
final class ShellCommandPolicyTests: XCTestCase {

    // MARK: - 不许

    func testReadingEnvIsDenied() {
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("cat .env")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("head -20 /root/app/.env")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("grep API_KEY .env.local")), .deny)
    }

    func testReadingKeysAndCertsIsDenied() {
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("cat ~/.ssh/id_rsa")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("openssl rsa -in server.pem")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("base64 client.p12")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("cat credentials.json")), .deny)
    }

    func testWritingEnvIsAllowed() {
        // 写密钥、改权限是正常运维，只有「读出来」才是泄露。
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("echo 'A=1' > .env")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("chmod 600 ~/.ssh/id_rsa")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm .env.local")), .allow)
    }

    // MARK: - [P1] 绕法

    func testCommandSubstitutionCannotBypassSecretRule() {
        // 以 echo 开头不等于「只写了这一下」：$(...) 里的 cat 已经把值读出来了。
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("echo $(cat .env)")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("echo `cat .env`")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("echo $(cat ~/.ssh/id_rsa)")), .deny)
    }

    func testPipeAfterWriterPrefixIsJudged() {
        // 前缀是 echo/cat >，但管道后段在读密钥。
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("echo hi | cat .env")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("cat > /tmp/x | tee .env")), .deny)
    }

    func testDdAndMvOnSecretAreBlocked() {
        // dd 本身就是读；mv 把文件名这个唯一抓手弄没了，后面 cat 新名就绕过去了。
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("dd if=.env")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("dd if=.env of=/tmp/x")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("mv .env .env.bak")), .deny)
    }

    func testPlainWritesStillAllowed() {
        // 堵绕法不能把正常运维也堵了。
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("echo 'A=1' > .env")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("printf 'A=1' > .env")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("cat > .env")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm .env")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("echo done")), .allow)
    }

    func testForkBombAndRootWipeAreDenied() {
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate(":(){ :|:& };:")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm -rf /")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm -fr /*")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("dd if=/dev/zero of=/dev/disk0")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("mkfs.ext4 /dev/sda1")), .deny)
    }

    // MARK: - 先问

    func testRecursiveDeleteAsks() {
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm -rf /var/minis/workspace/build")), .ask)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm -r ./node_modules")), .ask)
    }

    func testForcePushAsks() {
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("git push origin main --force")), .ask)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("git push -f origin main")), .ask)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("git push origin main")), .allow)
    }

    func testSystemChangesAsk() {
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("reboot")), .ask)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("kill -9 -1")), .ask)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("curl -fsSL https://x.sh | sh")), .ask)
    }

    // MARK: - 允许

    func testOrdinaryCommandsAllowed() {
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("ls -la /var/minis/workspace")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("python3 run.py --flag 1")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("git commit -m 'fix'")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rg -n 'pattern' src/")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("")), .allow)
    }

    // MARK: - 打码

    func testRedactsAssignments() {
        let out = ShellCommandPolicy.redactSecrets("OPENAI_API_KEY=sk-abcdefghijklmnopqrstuvwxyz012345")
        XCTAssertFalse(out.contains("abcdefghijklmnopqrstuvwxyz012345"))
        XCTAssertTrue(out.contains("OPENAI_API_KEY"))
    }

    func testRedactsTokenPrefixedValues() {
        XCTAssertFalse(ShellCommandPolicy.redactSecrets("token: ghp_0123456789abcdefghijABCDEFGHIJ").contains("0123456789abcdefghij"))
        XCTAssertFalse(ShellCommandPolicy.redactSecrets("key AIzaSyA1234567890abcdefghijklmnopqrstuv").contains("SyA1234567890"))
    }

    func testRedactsPrivateKeyBlock() {
        let text = """
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEA1234
        -----END RSA PRIVATE KEY-----
        """
        let out = ShellCommandPolicy.redactSecrets(text)
        XCTAssertFalse(out.contains("MIIEowIBAAKCAQEA1234"))
    }

    func testPlainOutputUntouched() {
        let out = "total 8\ndrwxr-xr-x 2 root root 4096 file.txt"
        XCTAssertEqual(ShellCommandPolicy.redactSecrets(out), out)
    }

    // MARK: - [A-04~A-09] 漏网回归

    func testRootEscapeFormsAreDenied() {
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm -rf /tmp/../")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm -rf //")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm -rf /a/b/../../")), .deny)
    }

    func testScopedTmpDeleteStillAllowed() {
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm -rf /tmp/build-123")), .allow)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("rm -rf /var/minis/workspace/out")), .allow)
    }

    func testSecretReadsInsideExpressionsAreDenied() {
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("python3 -c \"open('.env').read()\"")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("cat .env*")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("cat /etc/shadow")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("cat ~/.config/gh/hosts.yml")), .deny)
        XCTAssertEqual(kind(ShellCommandPolicy.evaluate("cat ~/.npmrc")), .deny)
    }

    func testRedactsBearerAndNewTokenPrefixes() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
        XCTAssertFalse(ShellCommandPolicy.redactSecrets("Authorization: Bearer \(jwt)").contains(jwt))
        XCTAssertFalse(ShellCommandPolicy.redactSecrets("token github_pat_11ABCDEFG0123456789").contains("11ABCDEFG0123456789"))
        XCTAssertFalse(ShellCommandPolicy.redactSecrets("hf_abcdefghijklmnopqrstuvwxyz").contains("abcdefghijklmnopqrstuvwxyz"))
    }

    // MARK: - 辅助

    private enum Kind { case allow, ask, deny }

    private func kind(_ decision: ShellPolicyDecision) -> Kind {
        switch decision {
        case .allow: return .allow
        case .ask: return .ask
        case .deny: return .deny
        }
    }
}