import Foundation
import Openlistlib

// The framework owns all references to gomobile, including its callback protocols.
// A live Go runtime must remain loaded for the lifetime of the process.
public typealias DriveLog = @convention(c) (Int32, UnsafePointer<CChar>) -> Void

private final class Events: NSObject, OpenlistlibEventProtocol, OpenlistlibLogCallbackProtocol {
    let send: DriveLog
    init(_ send: @escaping DriveLog) { self.send = send }
    func onStartError(_ t: String?, err: String?) { send(2, err ?? "OpenList start failed") }
    func onShutdown(_ t: String?) { send(4, "OpenList stopped") }
    func onProcessExit(_ code: Int) { send(2, "OpenList exited \(code)") }
    func onLog(_ level: Int16, time: Int64, message: String?) {
        if let message, !message.isEmpty { send(Int32(level), message) }
    }
}

// Calls are serialized by Server.worker. Returned C strings are owned by the caller.
private var events: Events?
private var bootFailure: String?
@_cdecl("OLDCoreCommandV1")
public func driveCoreCommand(_ command: Int32, _ argument: UnsafePointer<CChar>, _ log: @escaping DriveLog) -> UnsafeMutablePointer<CChar>? {
    var error: NSError?
    var result: String?
    switch command {
    case 0:
        if events == nil {
            if let bootFailure { return strdup("!" + bootFailure) }
            log(-1, "创建本机回调")
            let listener = Events(log)
            log(-1, "首次进入 Go · 设置数据目录")
            OpenlistlibSetConfigData(String(cString: argument))
            log(-1, "设置内核日志")
            OpenlistlibSetConfigLogStd(false)
            log(-1, "调用 Go 初始化入口")
            #if LIVE_CONTAINER
            OpenlistlibDriveInit(listener, listener, &error)
            #else
            OpenlistlibInit(listener, listener, &error)
            #endif
            if let error {
                let message = error.localizedDescription + "。请导出诊断后重新打开应用。"
                // Upstream may have initialized global DB handles before failing.
                bootFailure = message
                return strdup("!" + message)
            }
            events = listener
            log(-1, "本机数据库与用户初始化完成")
        }
    case 1:
        if !OpenlistlibIsRunning("") {
            OpenlistlibStartWithOptions(#"{"mode":"local"}"#, &error)
        }
    case 2: result = OpenlistlibRuntimeStatus()
    case 3: result = OpenlistlibAdminToken(&error)
    case 4: OpenlistlibForceDBSync(&error)
    case 5: OpenlistlibShutdown(3000, &error)
    case 6:
        let parts = String(cString: argument).components(separatedBy: "\n")
        let dir = parts.count > 0 ? parts[0] : ""
        let tok = parts.count > 1 ? parts[1] : ""
        let dev = parts.count > 2 ? parts[2] : "ios"
        result = OpenlistlibStartGlassEngine(dir, tok, dev, &error)
    case 7:
        OpenlistlibStopGlassEngine()
    default: return strdup("!Unknown OpenList operation")
    }
    if let error { return strdup("!" + error.localizedDescription) }
    return strdup("+" + (result ?? ""))
}
