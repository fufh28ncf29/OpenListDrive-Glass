import CryptoKit
import Foundation

@main struct UnifiedShellBridgeTests {
    static func main() {
        // 1. Verify Entry ID & path resolution for CJK, spaces, root & nested cloud directories
        let rootItem = Entry(name: "2026 川西航拍.mp4", is_dir: false, size: 4096, modified: nil, sign: "s+1", thumb: nil, raw_url: nil, folder: "/", provider: nil)
        precondition(rootItem.id == "/2026 川西航拍.mp4", "Root entry id mismatch: \(rootItem.id)")

        let nested = Entry(name: "疑犯追踪 S01E01.mkv", is_dir: false, size: 8192, modified: nil, sign: "s2", thumb: nil, raw_url: nil, folder: "/夸克网盘/美剧", provider: nil)
        precondition(nested.id == "/夸克网盘/美剧/疑犯追踪 S01E01.mkv", "Nested entry id mismatch: \(nested.id)")

        // 2. Verify SHA-256 derived glass-app key format matches engine-go appKey()
        let token = "ios-livecontainer-token"
        let key = SHA256.hash(data: Data(("glass-app:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        precondition(key.count == 64 && key == key.lowercased(), "Invalid derived glass-app key")

        // 3. Verify MobileGlassEngineClient default disconnected state & live port binding
        let body = MobileGlassEngineClient.libraryImportPayload(
            ["sites": ["native-only"], "engine_data": ["scopes": [String]()]], site: "target")
        precondition(body["sites"] == nil && body["engine_data"] != nil)
        precondition((body["target_site_id"] as? String) == "target")
        let client = MobileGlassEngineClient.shared
        precondition(!client.isConnected)
        client.port = 18422
        client.token = token
        precondition(client.isConnected)
        client.port = 0
        client.token = ""

        print("iOS UnifiedShellBridgeTests PASSED")
    }
}
