import CryptoKit
import Foundation
import GuardCore
import Testing
@testable import BridgeCore

@Suite struct GuardScriptTests {
    let directory: TemporaryDirectory
    init() throws { directory = try TemporaryDirectory() }

    private func script(_ body: String, timeout: TimeInterval = 10, verdict: RootPath.Verdict = .trusted, logs: [String] = []) throws -> GuardScript {
        GuardScript(path: try directory.write(body, to: "guard $(id).sh"), lockPath: directory.file("lock"), scratch: directory.path, logs: logs, logOwner: getuid(), timeout: timeout, check: { _ in verdict })
    }

    /// Имя файла с $(id) доказывает, что путь не проходит через разбор shell.
    @Test(arguments: ScriptAction.allCases)
    func passesOnlyFixedArguments(action: ScriptAction) throws {
        let result = try script("echo \"$#:$*\"; echo ошибка >&2; exit 3").run(action)
        #expect(result == ScriptResult(exitCode: 3, output: (action.needsServer ? "2:\(action.rawValue) NL-FREE-12" : action == .addServer ? "2:add-server -" : action == .profiles ? "3:profiles second family" : "1:\(action.rawValue)") + "\nошибка\n"))
    }

    @Test func serverGoesOnlyWithUse() throws {
        let script = try script("echo x")
        #expect(throws: BridgeError(.badRequest)) { try script.run(.use, server: nil) }
        #expect(throws: BridgeError(.badRequest)) { try script.run(.on, server: server) }
        #expect(throws: BridgeError(.badRequest)) { try script.run(.removeServer) as ScriptResult }
        #expect(throws: BridgeError(.badRequest)) { try script.run(.addServer, config: nil) }
        #expect(throws: BridgeError(.badRequest)) { try script.run(.on, config: config) }
        #expect(throws: BridgeError(.badRequest)) { try script.run(.profiles, profileMode: nil) }
        #expect(throws: BridgeError(.badRequest)) { try script.run(.on, profileMode: .all) }
        #expect(throws: BridgeError(.badRequest)) { try script.run(.profiles, profileMode: .second("home;id")) }
    }

    /// Файлы идут только через stdin, целиком и без следа на диске. У остальных команд stdin пуст.
    @Test func configGoesThroughStdin() throws {
        let big = Data((0..<BridgeProtocol.maxConfigBytes).map { UInt8($0 % 251) })
        let script = try script("/usr/bin/shasum; ls -A '\(directory.path)'")
        let output = try script.run(.addServer, config: big).output
        #expect(output.hasPrefix(SHA1(big)) && !output.contains(".output"))
        #expect(try script.run(.status).output.hasPrefix(SHA1(Data())))
        #expect(try script.run(.on).output.hasPrefix(SHA1(Data())))
    }

    private func SHA1(_ data: Data) -> String { Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    @Test func environmentIsClean() throws {
        let output = try script("/usr/bin/env").run(.status).output
        let names = Set(output.split(separator: "\n").compactMap { $0.split(separator: "=").first.map(String.init) })
        #expect(names.subtracting(["PATH", "PWD", "SHLVL", "_", "__CF_USER_TEXT_ENCODING"]).isEmpty)
        #expect(output.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
    }

    @Test func hungScriptIsStopped() throws {
        let started = MonotonicClock.now()
        #expect(throws: BridgeError(.timedOut)) { try script("exec sleep 30", timeout: 0.3).run(.status) }
        #expect(throws: BridgeError(.timedOut)) { try script("exec >&- 2>&-; exec sleep 30", timeout: 0.3).run(.status) }
        #expect(MonotonicClock.now() - started < 10)
    }

    @Test func hugeOutputIsCut() throws {
        let result = try script("/usr/bin/head -c 1000000 /dev/zero | /usr/bin/tr '\\0' x; exit 0").run(.test)
        #expect(result.exitCode == 0)
        #expect(result.output.utf8.count == GuardScript.outputLimit)
    }

    @Test func signalIsNotSuccess() throws {
        #expect(try script("kill -KILL $$").run(.status).exitCode == 137)
    }

    @Test func untrustedFileIsNotStarted() throws {
        let witness = directory.file("witness")
        let body = "touch '\(witness)'"
        #expect(throws: BridgeError(.guardUnsafe)) { try script(body, verdict: .unsafe("/x")).run(.status) }
        #expect(throws: BridgeError(.guardMissing)) { try script(body, verdict: .missing).run(.status) }
        #expect(!FileManager.default.fileExists(atPath: witness))
    }

    @Test func journalReadsTailAndSkipsLinks() throws {
        let line = String(repeating: "я", count: 50) + "\n"
        let big = try directory.write(String(repeating: line, count: 2000) + "конец\n", to: "big.log")
        let secret = try directory.write("секрет", to: "secret")
        let link = directory.file("link.log")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: secret)
        let text = try script("", logs: [big, link, directory.file("none.log")]).journal()
        #expect(text.contains("конец"))
        #expect(!text.contains("секрет"))
        #expect(!text.contains("\u{FFFD}"))
        #expect(text.utf8.count < GuardScript.logTail + 500)
        #expect(text.components(separatedBy: "(нет файла или он недоступен)").count == 3)
    }
}

@Suite struct RootPathTests {
    private func check(_ overrides: [String: RootPath.Facts], file: String = "/a/b/c") -> RootPath.Verdict {
        RootPath.check(file) { overrides[$0] ?? (["/", "/a", "/a/b", "/a/b/c"].contains($0) ? RootPath.Facts() : nil) }
    }

    @Test func rules() {
        #expect(check([:]) == .trusted)
        #expect(check([:], file: "/a/b/none") == .missing)
        #expect(check(["/a/b/c": RootPath.Facts(owner: 502)]) == .unsafe("/a/b/c"))
        #expect(check(["/a/b": RootPath.Facts(mode: 0o775)]) == .unsafe("/a/b"))
        #expect(check(["/a": RootPath.Facts(mode: 0o757)]) == .unsafe("/a"))
        #expect(check(["/a": RootPath.Facts(isLink: true)]) == .unsafe("/a"))
        #expect(RootPath.check("a/b") == .unsafe("a/b"))
        #expect(RootPath.check("/usr/../tmp") == .unsafe("/usr/../tmp"))
    }

    @Test func realFiles() {
        #expect(RootPath.check("/usr/bin/true") == .trusted)
        #expect(RootPath.check("/tmp") == .unsafe("/tmp"))
    }
}

@Suite struct AuthorizationTests {
    private func rule() throws -> [String: Any] {
        let url = URL(filePath: #filePath).appending(path: "../../../Support/local.vpnall.weaken-protection.plist").standardized
        return try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
    }

    @Test func shippedRuleIsStrict() throws { #expect(SystemAuthorization.isStrict(try rule())) }

    /// Правило macOS по умолчанию помнит пароль 5 минут и делит его между программами: мост его не принимает.
    @Test func weakRulesAreRefused() throws {
        for (key, value) in [("timeout", 300), ("shared", true), ("allow-root", true), ("authenticate-user", false), ("class", "allow"), ("group", "staff"), ("session-owner", true)] as [(String, Any)] {
            var changed = try rule()
            changed[key] = value
            #expect(!SystemAuthorization.isStrict(changed))
        }
        #expect(!SystemAuthorization.isStrict([:]))
    }
}

@Suite struct PeerPolicyTests {
    @Test func onlyAdministrators() {
        #expect(PeerPolicy.isAdministrator(0))
        #expect(!PeerPolicy.isAdministrator(uid_t(bitPattern: -2)))
        #expect(!PeerPolicy.isAdministrator(3_999_999_999))
    }
}
