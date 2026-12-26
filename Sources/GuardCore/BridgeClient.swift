import Foundation
import Security

/// Пустой билет авторизации macOS. Прав он не содержит: пароль спрашивает система,
/// когда мост предъявит этот билет. Пока объект жив, билет действителен.
public final class AuthorizationTicket {
    private let reference: AuthorizationRef
    public let externalForm: Data

    public init() throws {
        var reference: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &reference) == errAuthorizationSuccess, let reference
        else { throw GuardError.rejected(.notAuthorized) }
        self.reference = reference
        var form = AuthorizationExternalForm()
        guard AuthorizationMakeExternalForm(reference, &form) == errAuthorizationSuccess else {
            AuthorizationFree(reference, [.destroyRights])
            throw GuardError.rejected(.notAuthorized)
        }
        externalForm = withUnsafeBytes(of: &form) { Data($0) }
    }

    deinit { AuthorizationFree(reference, [.destroyRights]) }
}

/// Клиент моста: одно соединение на одну команду.
public struct BridgeClient: GuardService {
    private let path: String
    private let trustedUID: uid_t
    private let timeout: TimeInterval?

    /// Параметры меняются только в тестах: настоящий мост всегда root и всегда по одному адресу.
    public init(path: String = BridgeProtocol.socketPath, trustedUID: uid_t = 0, timeout: TimeInterval? = nil) {
        self.path = path
        self.trustedUID = trustedUID
        self.timeout = timeout
    }

    public func send(_ command: GuardCommand, server: ServerName?, config: Data?, profileMode: ProfileMode?) async throws -> BridgeResponse {
        // Чтение блокирует поток, поэтому уходит с пула Swift Concurrency.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try exchange(command, server, config, profileMode) })
            }
        }
    }

    private func exchange(_ command: GuardCommand, _ server: ServerName?, _ config: Data?, _ profileMode: ProfileMode?) throws -> BridgeResponse {
        let deadline = MonotonicClock.uptime() + (timeout ?? command.timeout)
        do {
            let fd = try UnixSocket.open()
            defer { close(fd) }
            try UnixSocket.withAddress(path) { connect(fd, $0, $1) }
            // Сначала убедиться, что на том конце root, и только потом что-либо отправлять.
            guard UnixSocket.peerUID(fd) == trustedUID else { throw GuardError.untrustedBridge }
            let ticket = command.needsPassword ? try AuthorizationTicket() : nil
            guard let request = BridgeRequest(command: command, authorization: ticket?.externalForm, server: server, config: config, profileMode: profileMode)
            else { throw GuardError.rejected(.badRequest) }
            return try withExtendedLifetime(ticket) {
                let answer = try Self.converse(request.encoded(), fd, deadline)
                guard !answer.truncated else { throw GuardError.malformedResponse }
                return try BridgeResponse.decode(answer.data, for: command)
            }
        } catch let failure as UnixSocket.Failure {
            throw switch failure.code {
            case ENOENT, ECONNREFUSED: GuardError.bridgeNotInstalled
            case EACCES, EPERM: GuardError.accessDenied
            case ETIMEDOUT: GuardError.timedOut
            default: GuardError.io(failure.text)
            }
        }
    }

    /// Перегруженный мост отвечает «занято» и закрывает соединение, не читая запрос. Тогда запись не удаётся,
    /// но ответ уже лежит у нас, и показать нужно его, а не обрыв связи.
    package static func converse(_ request: Data, _ fd: Int32, _ deadline: TimeInterval) throws -> (data: Data, truncated: Bool) {
        var refused: UnixSocket.Failure?
        do { try UnixSocket.write(request, to: fd, deadline: deadline) }
        catch let failure as UnixSocket.Failure where [EPIPE, ECONNRESET, ENOTCONN].contains(failure.code) { refused = failure }
        let answer = try UnixSocket.readToEnd(fd, limit: BridgeProtocol.maxResponseBytes, deadline: deadline)
        if let refused, answer.data.isEmpty { throw refused }
        return answer
    }
}
