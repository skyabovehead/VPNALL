import Foundation

/// Имя сервера из файла Proton: `US-MA#301` -> `US-MA-301`. Единственный параметр, который принимает мост.
/// Правила те же, что в `valid_server` из vpn-guard.sh: код страны, затем части из A-Z и 0-9 через дефис.
/// Путь, пробел, параметр командной строки и спецсимвол shell в них не укладываются.
public struct ServerName: Hashable, Sendable {
    public static let maxLength = 32
    public let text: String

    public init?(_ text: some StringProtocol) {
        let bytes = Array(text.utf8), parts = bytes.split(separator: 0x2D, omittingEmptySubsequences: false)
        func isLetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) }
        // Хвост прежней копии (-OLD, -OLD2…-OLD9) в предел не входит: иначе файл сервера с длинным именем было бы не сохранить.
        let isCopy = parts.last.map { $0.starts(with: "OLD".utf8) && ($0.count == 3 || $0.count == 4 && (0x32...0x39).contains($0.last!)) } ?? false
        guard bytes.count - (isCopy ? parts.last!.count + 1 : 0) <= Self.maxLength, parts.count >= 2, parts[0].count == 2, parts[0].allSatisfy(isLetter),
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0.allSatisfy { isLetter($0) || (0x30...0x39).contains($0) } })
        else { return nil }
        self.text = String(text)
    }
}
