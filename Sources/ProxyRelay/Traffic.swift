/// Сколько байт прошло с начала счёта. Скорость считает тот, кто спрашивает дважды.
public struct Traffic: Equatable, Sendable {
    public var down: UInt64
    public var up: UInt64
    public init(down: UInt64 = 0, up: UInt64 = 0) { (self.down, self.up) = (down, up) }
}
