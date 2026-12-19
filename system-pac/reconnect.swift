import Foundation
import SystemConfiguration
import JavaScriptCore

// Check syntax without executing downloaded JavaScript.
if CommandLine.arguments.dropFirst().first == "--syntax" {
    let bytes = FileHandle.standardInput.readDataToEndOfFile()
    guard let source = String(data: bytes, encoding: .utf8),
          let script = JSStringCreateWithUTF8CString(source),
          let context = JSGlobalContextCreate(nil) else { exit(1) }
    exit(JSCheckScriptSyntax(context, script, nil, 1, nil) ? 0 : 1)
}

private final class Watcher {
    let queue = DispatchQueue(label: "local.system-proxy-pac.reconnect")
    private var pending: DispatchWorkItem?
    private let script = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/system-proxy-pac/manage.py")

    func schedule(_ remaining: Int = 15) {
        pending?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [self.script.path, "reconcile"]
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus == 2 && remaining > 0 {
                    self.schedule(remaining - 1)
                }
            } catch {
                NSLog("Could not run PAC reconciliation")
            }
        }
        pending = task
        queue.asyncAfter(deadline: .now() + 2, execute: task)
    }
}

private let watcher = Watcher()
private var context = SCDynamicStoreContext(version: 0,
    info: Unmanaged.passUnretained(watcher).toOpaque(), retain: nil, release: nil, copyDescription: nil)
guard let store = SCDynamicStoreCreate(nil, "PAC reconnect watcher" as CFString, { _, _, info in
    guard let info = info else { return }
    Unmanaged<Watcher>.fromOpaque(info).takeUnretainedValue().schedule()
}, &context) else { exit(1) }
let keys = ["State:/Network/Global/Proxies", "State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]
guard SCDynamicStoreSetNotificationKeys(store, keys as CFArray, nil),
      SCDynamicStoreSetDispatchQueue(store, watcher.queue) else { exit(1) }
watcher.queue.async { watcher.schedule() }
dispatchMain()
