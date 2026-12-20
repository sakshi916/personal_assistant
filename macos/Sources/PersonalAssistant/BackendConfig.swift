import Foundation

/// Connection settings for the assistant daemon.
///
/// The app is a pure UI client: it knows nothing about Ollama, memory paths,
/// MCP servers, or subprocesses. It only needs to know *where* the daemon is
/// and *how to authenticate*. Those three values (`host`, `port`, `token`)
/// are loaded from a shared config file that the daemon / install step writes.
///
/// Resolution order (later wins):
///   1. Defaults: `127.0.0.1:8765`, no token.
///   2. `~/.config/personal-assistant/config.json` (mode 0600, daemon-written).
///   3. Environment variables (`PERSONAL_ASSISTANT_API_HOST`, `_PORT`, `_TOKEN`),
///      which override the file — handy for testing / CI.
struct BackendConfig {
    let host: String
    let port: Int
    let token: String?

    /// Where the daemon writes the shared config. The app only reads it.
    static let fileURL = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent(".config/personal-assistant/config.json")

    /// Load config, preferring env-var overrides over the on-disk file.
    /// Never throws: a missing or malformed file falls back to env / defaults,
    /// so the app always starts and surfaces a connection error instead.
    static func load() -> BackendConfig {
        var host = "127.0.0.1"
        var port = 8765
        var token: String?

        if let data = try? Data(contentsOf: fileURL),
           let file = try? JSONDecoder().decode(FileConfig.self, from: data) {
            host = file.host ?? host
            port = file.port ?? port
            token = file.token
        }

        let env = ProcessInfo.processInfo.environment
        if let envHost = env["PERSONAL_ASSISTANT_API_HOST"] { host = envHost }
        if let envPort = env["PERSONAL_ASSISTANT_API_PORT"], let parsed = Int(envPort) {
            port = parsed
        }
        if let envToken = env["PERSONAL_ASSISTANT_API_TOKEN"] { token = envToken }

        return BackendConfig(host: host, port: port, token: token)
    }

    var baseURL: URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        return components.url ?? URL(string: "http://\(host):\(port)")!
    }
}

/// On-disk shape of `config.json`. All fields optional so a partial file
/// (e.g. only a token) still loads cleanly.
private struct FileConfig: Decodable {
    let host: String?
    let port: Int?
    let token: String?
}
