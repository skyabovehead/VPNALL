import Foundation
import Testing
@testable import GuardCore

@Suite struct WireGuardFileTests {
    private let key = Data(repeating: 1, count: 32).base64EncodedString()
    private func text(_ changes: (inout [String]) -> Void = { _ in }) -> String {
        var lines = ["[Interface]", "# Key for test", "PrivateKey = \(key)", "Address = 10.2.0.2/32, 2001:db8::2/128", "DNS = 10.2.0.1", "[Peer]", "# US-MA#301",
                     "PublicKey = \(key)", "AllowedIPs = 0.0.0.0/0, ::/0", "Endpoint = 192.0.2.10:51820"]
        changes(&lines)
        return lines.joined(separator: "\r\n")
    }
    private func replacing(_ old: String, _ new: String) -> String { text { lines in lines = lines.map { $0.hasPrefix(old) ? new : $0 } } }

    @Test func protonFile() throws {
        let file = try WireGuardFile(text())
        #expect(file.name?.text == "US-MA-301" && !file.needsLookup)
        let config = try #require(file.config)
        #expect(config == "[Interface]\n# US-MA#301\nPrivateKey = \(key)\nAddress = 10.2.0.2/32\nDNS = 10.2.0.1\n[Peer]\nPublicKey = \(key)\nAllowedIPs = 0.0.0.0/0\nEndpoint = 192.0.2.10:51820\n")
        #expect(try WireGuardFile(config).config == config)
    }

    @Test func otherProviders() throws {
        var file = try WireGuardFile(text { $0.remove(at: 6); $0[2] = "Address = 10.8.0.5/24"; $0[1] = "privatekey=\(key)"; $0.insert("MTU = 1400", at: 4); $0.append("PresharedKey = \(key)"); $0.append("PersistentKeepalive = 25")
            $0[$0.firstIndex { $0.hasPrefix("Endpoint") }!] = "Endpoint = vpn.example.com:443" }
            .replacingOccurrences(of: "\r\n", with: "\n"))
        #expect(file.name == nil && file.needsLookup && file.host == "vpn.example.com" && file.config == nil)
        file.label = "DE#1"
        #expect(file.config == nil)
        file.host = "192.0.2.5"
        let config = try #require(file.config)
        #expect(config.contains("Address = 10.8.0.5/32\n") && config.contains("MTU = 1400\n[Peer]") && config.contains("PresharedKey = \(key)\n") && config.hasSuffix("Endpoint = 192.0.2.5:443\n"))
    }

    @Test func problems() {
        func problem(_ text: String) -> WireGuardFile.Problem? {
            do throws(WireGuardFile.Problem) { _ = try WireGuardFile(text); return nil } catch { return error }
        }
        #expect(problem(text()) == nil)
        for junk in ["", "привет", "<html>", "client\nremote vpn.example.com 1194", "[Interface]", "a = b"] { #expect(problem(junk) != nil) }
        #expect(problem("привет") == .notWireGuard)
        #expect(problem(replacing("PrivateKey", "PrivateKey = abc")) == .noKey)
        #expect(problem(replacing("PublicKey", "")) == .noKey)
        #expect(problem(replacing("Address", "Address = 2001:db8::2/128")) == .noAddress)
        #expect(problem(replacing("DNS", "")) == .noDNS)
        #expect(problem(replacing("AllowedIPs", "AllowedIPs = 10.0.0.0/8")) == .partial)
        for bad in ["", "Endpoint = 192.0.2.10", "Endpoint = 192.0.2.999:1", "Endpoint = 192.0.2.10:0", "Endpoint = [2001:db8::1]:51820", "Endpoint = a;id.com:1"] {
            #expect(problem(replacing("Endpoint", bad)) == .badEndpoint, "\(bad)")
        }
        // Правила те же, что у скрипта: иначе отказ пришёл бы уже после пароля.
        for bad in ["9000", "+1400", "1400x", "-1"] { #expect(problem(text { $0.insert("MTU = \(bad)", at: 2) }) == .badMTU) }
        for bad in ["10.2.0.2/abc", "10.2.0.2/", "10.2.0.2/33", "10.2.0.2/+8", "10.2.0.2/8/8"] { #expect(problem(replacing("Address", "Address = \(bad)")) == .noAddress) }
        #expect(problem(replacing("Endpoint", "Endpoint = 192.0.2.10:+51820")) == .badEndpoint)
        // Те же 32 байта, записанные не как положено: такой ключ wg отвергает и печатает.
        let odd = key.dropLast(2) + "F="
        #expect(Data(base64Encoded: String(odd)) == Data(base64Encoded: key) && odd != key)
        #expect(problem(replacing("PrivateKey", "PrivateKey = \(odd)")) == .noKey)
        #expect(problem(text { $0.insert("PostUp = touch /tmp/x", at: 2) }) == .commands)
        #expect(problem(text { $0.insert("Jc = 4", at: 2) }) == .unsupported("Jc"))
        #expect(problem(text() + "\n[Peer]\nPublicKey = \(key)") == .manyPeers)
        Language.$local.withValue(.en) {
            let all: [WireGuardFile.Problem] = [.unreadable, .notWireGuard, .manyPeers, .noKey, .noAddress, .noDNS, .partial, .badEndpoint, .badMTU, .commands, .unsupported("x"), .unknownHost("x")]
            for item in all { #expect(!item.text.contains(/[а-яА-Я]/)) }
        }
    }
}
