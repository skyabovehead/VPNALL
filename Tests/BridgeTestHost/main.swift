import BridgeCore
import Foundation
import GuardCore

// bridge-test-host ПАПКА: мост на папке RealHelper. Пароль не спрашивает, поэтому работает только не от root.
guard geteuid() != 0, CommandLine.arguments.count == 2 else { exit(2) }
let folder = CommandLine.arguments[1]

struct Granted: AuthorizationChecking {
    func check(_ externalForm: Data) -> AuthorizationVerdict { .granted }
}
let script = GuardScript(path: folder + "/guard $(touch pwned); x.sh", lockPath: folder + "/operation.lock", scratch: folder,
                         logs: [], logOwner: getuid(), timeout: nil, check: { _ in .trusted })
let server = BridgeServer(path: folder + "/run/s", group: nil, handler: BridgeHandler(script: script, authorization: Granted()),
                          allowPeer: { $0 == getuid() })
let termination = server.exitOnTermination()
do { try server.start() } catch { exit(1) }
dispatchMain()
