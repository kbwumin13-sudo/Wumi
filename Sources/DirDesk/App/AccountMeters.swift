import DirDeskCore
import Foundation
import LocalAuthentication
import Security

/// Only queried after the corresponding service is explicitly enabled.
/// Never follow redirects with a bearer credential or persist responses.
private final class MeterTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

actor AccountMeters {
  static let shared = AccountMeters()
  private var previous: [UsageProvider: UsageReport] = [:]
  private var last: [UsageProvider: Date] = [:]
  private var blocked: Set<UsageProvider> = []
  private var codexLast: Date?
  private var codexCached: [Allowance]?
  private var version = 0
  private let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    config.urlCache = nil
    config.urlCredentialStorage = nil
    config.timeoutIntervalForRequest = 5
    config.timeoutIntervalForResource = 8
    return URLSession(configuration: config, delegate: MeterTransport(), delegateQueue: nil)
  }()
  func reset() {
    version += 1
    previous.removeAll()
    last.removeAll()
    blocked.removeAll()
    codexLast = nil
    codexCached = nil
    session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
  }
  private func stored(_ name: String) -> String? {
    let ctx = LAContext()
    ctx.interactionNotAllowed = true
    let request: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: name,
      kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
      kSecUseAuthenticationContext as String: ctx,
    ]
    var value: CFTypeRef?
    guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
      let bytes = value as? Data
    else { return nil }
    return String(data: bytes, encoding: .utf8)
  }
  private func local(_ relative: String) -> Data? {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relative)
    guard
      let info = try? url.resourceValues(forKeys: [
        .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey,
      ]), info.isRegularFile == true, info.isSymbolicLink != true,
      (info.fileSize ?? Int.max) < 65536
    else { return nil }
    return try? Data(contentsOf: url)
  }
  private func token(_ provider: UsageProvider) -> String? {
    let env = ProcessInfo.processInfo.environment
    switch provider {
    case .claude:
      if let value = env["CLAUDE_CODE_OAUTH_TOKEN"] { return value }
      let bytes =
        stored("Claude Code-credentials").map { Data($0.utf8) }
        ?? local(".claude/.credentials.json")
      guard let bytes, let obj = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
      else { return nil }
      return (obj["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String
    case .gemini:
      guard let data = local(".gemini/oauth_creds.json"),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return nil }
      return obj["access_token"] as? String
    case .deepseek:
      if let value = env["DEEPSEEK_API_KEY"] { return value }
      guard let data = local(".dsh/.env"), let text = String(data: data, encoding: .utf8) else {
        return nil
      }
      for line in text.split(separator: "\n") {
        let parts = line.split(separator: "=", maxSplits: 1)
        if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "DEEPSEEK_API_KEY" {
          let raw = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \"'\t\r"))
          if raw.hasPrefix("sk-")
            && raw.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
          {
            return raw
          }
        }
      }
      return nil
    default: return nil
    }
  }
  private func fetch(
    _ url: String, credential: String, body: [String: Any]? = nil, claude: Bool = false
  ) async throws -> Data {
    try Task.checkCancellation()
    var request = URLRequest(url: URL(string: url)!)
    request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization")
    if let body {
      request.httpMethod = "POST"
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    if claude { request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta") }
    let (bytes, response) = try await session.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200, bytes.count < 1 << 20 else {
      throw Delivery.Issue.unavailable
    }
    return bytes
  }
  /// Syrtis-compatible live Codex quota query (`https://chatgpt.com/backend-api/wham/usage`).
  /// Uses local `~/.codex/auth.json` OAuth token (read-only, ephemeral session, no redirects, never persisted).
  func codexLiveQuota(previous: [Allowance], force: Bool = false) async -> [Allowance]? {
    let now = Date()
    let attempt = version
    if !force, let lastDate = codexLast, now.timeIntervalSince(lastDate) < 60, let cached = codexCached {
      return cached
    }
    guard let authData = codexAuthData(),
      let root = try? JSONSerialization.jsonObject(with: authData) as? [String: Any],
      let tokens = root["tokens"] as? [String: Any],
      let access = (tokens["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !access.isEmpty, !access.contains(where: { $0.isWhitespace })
    else { return nil }
    let accountId = (tokens["account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

    var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
    request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("Wumi", forHTTPHeaderField: "User-Agent")
    if let accountId, !accountId.isEmpty {
      request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
    }
    do {
      let (bytes, response) = try await session.data(for: request)
      guard attempt == version, (response as? HTTPURLResponse)?.statusCode == 200,
        bytes.count < 1 << 20
      else { return nil }
      let parsed = Self.parseCodexUsage(bytes, now: now, previous: previous)
      guard !parsed.isEmpty else { return nil }
      codexLast = now
      codexCached = parsed
      return parsed
    } catch {
      return nil
    }
  }

  private func codexAuthData() -> Data? {
    let base =
      ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    let url = base.appendingPathComponent("auth.json")
    guard
      let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
      info.isRegularFile == true, info.isSymbolicLink != true,
      (info.fileSize ?? Int.max) < 131072
    else { return nil }
    return try? Data(contentsOf: url)
  }

  private static func parseCodexUsage(_ data: Data, now: Date, previous: [Allowance]) -> [Allowance] {
    struct Window: Decodable {
      let used_percent: Double?
      let reset_at: Double?
      let limit_window_seconds: Int?
    }
    struct Limit: Decodable {
      let primary_window: Window?
      let secondary_window: Window?
    }
    struct Response: Decodable {
      let rate_limit: Limit?
    }
    guard let decoded = try? JSONDecoder().decode(Response.self, from: data),
      let rateLimit = decoded.rate_limit
    else { return [] }
    var windows: [Allowance] = []
    for w in [rateLimit.primary_window, rateLimit.secondary_window].compactMap({ $0 }) {
      guard let used = w.used_percent, let resetAt = w.reset_at, let seconds = w.limit_window_seconds,
        seconds > 0
      else { continue }
      let minutes = seconds / 60
      let label =
        minutes == 10080 ? "每周" : (minutes % 60 == 0 ? "\(minutes / 60) 小时" : "\(minutes) 分钟")
      let reset = Date(timeIntervalSince1970: resetAt)
      let left = max(0, min(100, 100 - used))
      var points =
        previous.first(where: { $0.id == label && abs($0.reset.timeIntervalSince(reset)) < 180 })?.points
        ?? []
      points = Array(points.suffix(287))
      points.append(.init(time: now, left: left))
      if let allowance = Allowance(id: label, reset: reset, points: points) {
        windows.append(allowance)
      }
    }
    windows.sort { $0.reset < $1.reset }
    return windows
  }

  func reading(_ p: UsageProvider) async -> UsageReport? {
    let now = Date()
    let attempt = version
    if let date = last[p], now.timeIntervalSince(date) < 300 {
      return blocked.contains(p) ? nil : previous[p]
    }
    last[p] = now
    guard let credential = token(p), !credential.isEmpty,
      !credential.contains(where: { $0.isWhitespace })
    else {
      blocked.insert(p)
      return nil
    }
    do {
      let bytes: Data
      switch p {
      case .claude:
        bytes = try await fetch(
          "https://api.anthropic.com/api/oauth/usage", credential: credential, claude: true)
      case .deepseek:
        bytes = try await fetch("https://api.deepseek.com/user/balance", credential: credential)
      case .gemini:
        let endpoint = "https://cloudcode-pa.googleapis.com/v1internal:"
        var project = ProcessInfo.processInfo.environment["GOOGLE_CLOUD_PROJECT"]
        if project == nil {
          let config = try await fetch(
            endpoint + "loadCodeAssist", credential: credential,
            body: [
              "metadata": [
                "ideType": "IDE_UNSPECIFIED", "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI",
              ]
            ])
          project =
            (try JSONSerialization.jsonObject(with: config) as? [String: Any])?[
              "cloudaicompanionProject"] as? String
        }
        guard let project, attempt == version else { return nil }
        bytes = try await fetch(
          endpoint + "retrieveUserQuota", credential: credential, body: ["project": project])
      default: return nil
      }
      guard attempt == version else { return nil }
      let reading = try UsageReport.account(p, data: bytes, now: now, previous: previous[p])
      previous[p] = reading
      blocked.remove(p)
      return reading
    } catch {
      if attempt == version { blocked.insert(p) }
      return nil
    }
  }
}
