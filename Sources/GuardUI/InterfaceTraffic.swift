import Darwin
import ProxyRelay

/// Счётчики сети из ядра в один и тот же миг. Только чтение, права root не нужны.
struct InterfaceTraffic: Equatable, Sendable {
    /// Туннель VPN. Входящее macOS 27 считает здесь дважды: 40 МБ дают 83 (проверено 26.12.2026).
    var tunnel = Traffic()
    /// Wi-Fi и кабель вместе: здесь каждый байт один раз, но с обёрткой WireGuard, это около 5% сверху.
    var cards = Traffic()

    /// nil, если такого туннеля нет. У getifaddrs счётчик 32-битный и на быстром VPN обнулялся бы каждую минуту.
    static func read(_ tunnel: String) -> InterfaceTraffic? {
        var request = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], size = 0
        guard sysctl(&request, 6, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        // Запас: между двумя вызовами список мог подрасти.
        size += 4096
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&request, 6, &buffer, &size, nil, 0) == 0 else { return nil }
        return buffer.withUnsafeBytes { bytes in
            var offset = 0, found = false, result = InterfaceTraffic(), name = [CChar](repeating: 0, count: Int(IFNAMSIZ))
            // Начало у всех записей общее: длина (2 байта), версия, вид.
            while offset + 4 <= size {
                let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard length >= 4, offset + length <= size else { return nil }
                defer { offset += length }
                guard bytes[offset + 3] == UInt8(RTM_IFINFO2), length >= MemoryLayout<if_msghdr2>.size else { continue }
                let header = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                guard if_indextoname(UInt32(header.ifm_index), &name) != nil else { continue }
                let title = String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                if title == tunnel {
                    found = true
                    result.tunnel = Traffic(down: header.ifm_data.ifi_ibytes, up: header.ifm_data.ifi_obytes)
                } else if title.hasPrefix("en") {
                    result.cards.down &+= header.ifm_data.ifi_ibytes
                    result.cards.up &+= header.ifm_data.ifi_obytes
                }
            }
            return found ? result : nil
        }
    }
}
