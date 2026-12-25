import BridgeCore
import Foundation

// Мост между приложением VPNALL и vpn-guard.sh. Запускает его launchd от root, параметров нет.
func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data("vpnall-bridge: \(text)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 1 else { fail("параметры не поддерживаются") }
guard geteuid() == 0 else { fail("запускается только launchd от root, см. README") }

let handler = BridgeHandler(script: GuardScript(), authorization: SystemAuthorization())
let server = BridgeServer(handler: handler)

let termination = server.exitOnTermination()
do { try server.start() } catch { fail("сокет не создан: \(error)") }

dispatchMain()
