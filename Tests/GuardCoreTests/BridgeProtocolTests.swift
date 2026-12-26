import Foundation
import Testing
@testable import GuardCore

@Suite struct BridgeProtocolTests {
    private let ticket = Data((0..<32).map { UInt8($0 * 7) })

    @Test(arguments: GuardCommand.allCases)
    func requestRoundTrip(command: GuardCommand) throws {
        let request = try #require(BridgeRequest(command: command, authorization: command.needsPassword ? ticket : nil,
                                                  server: command.needsServer ? ServerName("US-MA-301") : nil,
                                                  config: command.needsConfig ? Data(repeating: 0xFF, count: BridgeProtocol.maxConfigBytes) : nil,
                                                  profileMode: command.needsProfiles ? .second("family") : nil))
        let line = request.encoded()
        #expect(line.count <= (command.needsConfig ? BridgeProtocol.maxRequestBytes : BridgeProtocol.maxShortRequestBytes))
        #expect(BridgeRequest.decode(line) == request)
    }

    @Test func onlyWeakeningCommandsCarryTicket() {
        #expect(GuardCommand.allCases.count == 11)
        #expect(GuardCommand.allCases.filter(\.weakensProtection) == [.off, .profiles])
        #expect(GuardCommand.allCases.filter(\.needsPassword) == [.off, .addServer, .profiles])
        #expect(BridgeRequest(command: .off) == nil)
        #expect(BridgeRequest(command: .status, authorization: ticket) == nil)
        #expect(BridgeRequest(command: .off, authorization: ticket.dropLast()) == nil)
    }

    @Test func profilesHaveStrictArguments() throws {
        let hex = String(repeating: "a", count: 64), longest = String(repeating: "A", count: 32)
        func parse(_ suffix: String) -> BridgeRequest? {
            BridgeRequest.decode(Data("VPNALL/1 profiles \(suffix)\n".utf8))
        }
        for mode in [ProfileMode.one, .all, .second("_home-2.1"), .second(longest)] {
            let request = try #require(parse(hex + " " + mode.arguments.joined(separator: " ")))
            #expect(request.profileMode == mode && request.authorization?.count == 32)
            #expect(BridgeRequest.decode(request.encoded()) == request)
        }
        #expect(BridgeRequest(command: .profiles, profileMode: .all) == nil)
        #expect(BridgeRequest(command: .off, authorization: ticket, profileMode: .one) == nil)
        #expect(BridgeRequest(command: .profiles, authorization: ticket, config: Data([1]), profileMode: .one) == nil)
        #expect(BridgeRequest(command: .profiles, authorization: ticket, profileMode: .second("bad\nname")) == nil)
        for bad in ["one", "all", "second home", hex, "\(hex)  all", "\(hex) All", "\(hex) one ", "\(hex) one home", "\(hex) second",
                    "\(hex) second x y", "\(hex) all home", "\(hex.uppercased()) all", "\(hex.dropLast()) all"] {
            #expect(parse(bad) == nil)
        }
        for name in ["", "--none", "a b", "9", "a;", "x\nroot", ".x", "я", "a\0b", "a\rb", "x/y", longest + "x", "$(id)", "a\u{301}"] {
            #expect(!ProfileMode.second(name).isValid)
            #expect(parse("\(hex) second \(name)") == nil)
        }
    }

    @Test func onlyUseCarriesServer() throws {
        let server = try #require(ServerName("NL-FREE-12"))
        #expect(GuardCommand.allCases.filter(\.needsServer) == [.use, .removeServer])
        #expect(BridgeRequest(command: .use) == nil)
        #expect(BridgeRequest(command: .on, server: server) == nil)
        #expect(BridgeRequest(command: .off, authorization: ticket, server: server) == nil)
        #expect(BridgeRequest.decode(Data("VPNALL/1 use NL-FREE-12\n".utf8))?.server == server)
    }

    @Test(arguments: ["", "NL", "NL-", "-NL-1", "nl-1", "NLD-1", "N1-1", "NL--1", "NL-1-", "NL-1/..", "../NL-1", "NL-1.conf", "NL 1", "NL-1\n",
                      "NL-1;id", "NL-$(id)", "НЛ-1", "NL-１", "NL-1\u{301}", "NL-" + String(repeating: "A", count: 30)])
    func badServerNames(text: String) {
        #expect(ServerName(text) == nil)
        #expect(BridgeRequest.decode(Data("VPNALL/1 use \(text)\n".utf8)) == nil)
    }

    @Test func onlyAddServerCarriesConfig() throws {
        let config = Data("ключ".utf8), hex = String(repeating: "a", count: 64)
        #expect(GuardCommand.allCases.filter(\.needsConfig) == [.addServer])
        #expect(BridgeRequest(command: .addServer, authorization: ticket, config: config) != nil)
        #expect(BridgeRequest(command: .addServer, config: config) == nil && BridgeRequest(command: .addServer, authorization: ticket) == nil)
        #expect(BridgeRequest(command: .addServer, authorization: ticket, config: Data()) == nil)
        #expect(BridgeRequest(command: .addServer, authorization: ticket, config: Data(count: BridgeProtocol.maxConfigBytes + 1)) == nil)
        #expect(BridgeRequest(command: .off, authorization: ticket, config: config) == nil && BridgeRequest(command: .on, config: config) == nil)
        #expect(BridgeRequest.decode(Data("VPNALL/1 add-server \(hex) YQ==\n".utf8))?.config == Data("a".utf8))
        for bad in ["add-server", "add-server YQ==", "add-server \(hex)", "add-server \(hex) ", "add-server \(hex) YQ", "add-server \(hex) YR==", "add-server \(hex) YQ== x",
                    "add-server \(hex) ../wg", "off \(hex) YQ==", "use NL-1 YQ==", "on \(hex) YQ=="] {
            #expect(BridgeRequest.decode(Data("VPNALL/1 \(bad)\n".utf8)) == nil, "\(bad)")
        }
    }

    @Test func longestServerName() {
        #expect(ServerName("NL-" + String(repeating: "A", count: 29)) != nil)
        // Прежняя копия сервера с самым длинным именем. Другим хвостам запаса нет.
        for (tail, isGood) in [("-OLD", true), ("-OLD2", true), ("-OLD9", true), ("-OLD1", false), ("-OLD10", false), ("-ALD", false), ("-OLD-OLD", false)] {
            #expect((ServerName("NL-" + String(repeating: "A", count: 29) + tail) != nil) == isGood, "\(tail)")
        }
    }

    @Test(arguments: [
        "", "\n", "status\n", "VPNALL/1 status", "VPNALL/1  status\n", "VPNALL/1 status \n", " VPNALL/1 status\n",
        "VPNALL/2 status\n", "VPNALL/1 STATUS\n", "VPNALL/1 set-conf\n", "VPNALL/1 daemon\n", "VPNALL/1 off\n",
        "VPNALL/1 pause\n", "VPNALL/1 pause 600\n", "VPNALL/1 status;id\n", "VPNALL/1 $(id)\n", "VPNALL/1 `id`\n", "VPNALL/1 status\nVPNALL/1 on\n",
        "VPNALL/1 status\r\n", "VPNALL/1 status\0\n", "VPNALL/1 статус\n", "VPNALL/1 on /etc/passwd\n",
        "VPNALL/1 use\n", "VPNALL/1 use \n", "VPNALL/1 use NL-1 NL-2\n", "VPNALL/1 on NL-1\n", "VPNALL/1 status NL-1\n", "VPNALL/1 off NL-1\n",
    ])
    func rejects(line: String) { #expect(BridgeRequest.decode(Data(line.utf8)) == nil) }

    /// Испорченные запросы: принимается только то, что само кодируется байт в байт так же. Зерно постоянное, прогон повторяем.
    @Test func mutatedRequests() {
        var seed: UInt64 = 0x5EED
        func random(_ limit: Int) -> Int {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            return Int(seed % UInt64(limit))
        }
        let valid = ["VPNALL/1 status\n", "VPNALL/1 on\n", "VPNALL/1 use NL-825\n", "VPNALL/1 off \(String(repeating: "a", count: 64))\n",
                     "VPNALL/1 profiles \(String(repeating: "a", count: 64)) second home\n",
                     "VPNALL/1 remove-server NL-825\n", "VPNALL/1 add-server \(String(repeating: "a", count: 64)) YWJj\n"].map { Array($0.utf8) }
        let pieces = [";id", "$(id)", "`", "\0", "../", " ", "\r", "\n", "|", "-", "'", "É"].map { Array($0.utf8) }
        var accepted = 0
        for _ in 0..<50_000 {
            var bytes = valid[random(valid.count)]
            for _ in 0...random(3) {
                let at = random(bytes.count)
                switch random(3) {
                case 0: bytes.insert(contentsOf: pieces[random(pieces.count)], at: at)
                case 1: bytes[at] = UInt8(random(256))
                default: if bytes.count > 1 { bytes.remove(at: at) }
                }
            }
            guard let request = BridgeRequest.decode(Data(bytes)) else { continue }
            accepted += 1
            #expect(request.encoded() == Data(bytes))
        }
        // Иначе проверка ничего не проверяла бы.
        #expect(accepted > 100)
    }

    @Test func rejectsBadTickets() {
        for text in [String(repeating: "A", count: 64), String(repeating: "a", count: 63), String(repeating: "g", count: 64),
                     String(repeating: "a", count: 200)] {
            #expect(BridgeRequest.decode(Data("VPNALL/1 off \(text)\n".utf8)) == nil)
        }
        // Паузы нет и с верным билетом.
        #expect(BridgeRequest.decode(Data("VPNALL/1 pause \(String(repeating: "a", count: 64))\n".utf8)) == nil)
    }

    @Test func responseRoundTrip() throws {
        let response = BridgeResponse(command: .status, exitCode: 1, output: "ПЛОХО: x")
        #expect(try BridgeResponse.decode(JSONEncoder().encode(response), for: .status) == response)
    }

    @Test func responseErrors() throws {
        func decode(_ text: String, _ command: GuardCommand = .status) throws { _ = try BridgeResponse.decode(Data(text.utf8), for: command) }
        #expect(throws: GuardError.malformedResponse) { try decode("") }
        #expect(throws: GuardError.malformedResponse) { try decode("{\"version\":1,\"output\":\"об") }
        #expect(throws: GuardError.malformedResponse) { try decode("{\"version\":1,\"command\":\"on\",\"exitCode\":0,\"output\":\"\"}") }
        #expect(throws: GuardError.malformedResponse) { try decode("{\"version\":1,\"command\":\"status\",\"output\":\"\"}") }
        #expect(throws: GuardError.versionMismatch(2)) { try decode("{\"version\":2}") }
        for failure in BridgeFailure.allCases {
            let data = try JSONEncoder().encode(BridgeResponse(command: nil, failure: failure))
            #expect(throws: GuardError.rejected(failure)) { try BridgeResponse.decode(data, for: .off) }
        }
    }

    @Test func failedActionIsErrorButFailedStatusIsData() throws {
        #expect(throws: GuardError.commandFailed(.off, output: "плохо")) {
            try BridgeResponse(command: .off, exitCode: 1, output: "плохо").checked(for: .off)
        }
        #expect(try BridgeResponse(command: .status, exitCode: 1).checked(for: .status).exitCode == 1)
        #expect(try BridgeResponse(command: .diagnostics, exitCode: 1).checked(for: .diagnostics).exitCode == 1)
    }

    @Test func ticketHasNoRightsAndFitsProtocol() throws {
        #expect(try AuthorizationTicket().externalForm.count == BridgeProtocol.authorizationBytes)
    }
}

@Suite struct GuardErrorTests {
    @Test func everyErrorIsExplained() {
        var errors: [GuardError] = [.guardNotInstalled, .bridgeNotInstalled, .accessDenied, .untrustedBridge, .timedOut,
                                    .malformedResponse, .versionMismatch(3), .io("сбой")]
        errors += BridgeFailure.allCases.map(GuardError.rejected)
        errors += GuardCommand.allCases.map { .commandFailed($0, output: "") }
        for error in errors { #expect(!error.message.isEmpty) }
        #expect(GuardError.guardNotInstalled.hint?.contains("«Помощь»") == true)
    }

    @Test func failedCommandShowsLastLine() {
        #expect(GuardError.commandFailed(.off, output: "раз\nОШИБКА: два\n \n").hint == "ОШИБКА: два")
        #expect(GuardError.commandFailed(.off, output: "").hint == nil)
    }
}

@Suite struct InstallationTests {
    @Test func states() {
        func state(_ paths: String...) -> InstallationState { InstallationProbe { paths.contains($0) }.state }
        #expect(state() == .notInstalled)
        #expect(state(BridgeProtocol.socketPath) == .notInstalled)
        #expect(state(InstallationProbe.guardDirectory) == .bridgeMissing)
        #expect(state(InstallationProbe.guardPlist) == .bridgeMissing)
        #expect(state(InstallationProbe.guardDirectory, BridgeProtocol.socketPath) == .ready)
    }
}
