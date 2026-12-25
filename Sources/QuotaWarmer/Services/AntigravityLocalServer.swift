import Foundation

/// Talks to the language server of a running Google Antigravity app over its
/// local Connect HTTP+JSON API, and falls back to the Antigravity CLI
/// (`agy` / `antigravity usage --json`) when the desktop app is closed.
///
/// Discovery: the server writes `~/.gemini/antigravity/daemon/hub_<port>.json`
/// (`pid`, `httpPort`, `csrfToken`, `lsVersion`). Every request carries the
/// CSRF token; without it the server answers 401. The server only listens on
/// 127.0.0.1. Measured on Antigravity 2.38.0 (2026-12-07):
///
/// - Quota (live app): `exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary`
///   returns `response.groups[]` (e.g. "Gemini Models", "Claude and GPT
///   models"), each with a `5h` and a `weekly` bucket (`remainingFraction`,
///   `resetTime`). Parsed by `QuotaProvider.antigravitySnapshot`.
/// - Quota (app closed): `antigravity usage --json` (from `agy`/`antigravity`
///   on PATH or T3 Code's bundled `~/.t3/tools/antigravity-acp/.../antigravity`)
///   uses the macOS Keychain session (`gemini`/`antigravity`) and returns the
///   same groups under `command.data.groups[]` in snake_case.
/// - Warm-up: `product.v1.ConversationService/CreateConversation` with a model
///   id and a one-word prompt, wait for `RUN_STATE_IDLE`, then
///   `DeleteConversation` so nothing is left in the user's conversation list.
///
/// The CSRF token is a secret: it is never logged or put in events.
struct AntigravityEndpoint: Equatable {
    let pid: Int32
    let httpPort: Int
    let csrfToken: String
    let version: String?
}

enum AntigravityLocalServer {
    static let warmupTitle = "QuotaWarmer warm-up"
    static let warmupTag = "quotawarmer"
    static let quotaPath = "exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
    static let conversationService = "product.v1.ConversationService"

    static var appURLs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            URL(fileURLWithPath: "/Applications/Antigravity.app"),
            home.appendingPathComponent("Applications/Antigravity.app"),
        ]
    }

    static var installedAppURL: URL? {
        appURLs.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static var isInstalled: Bool { installedAppURL != nil || resolveCLI() != nil }

    /// Checked once: `AppState.providers` is read on every UI tick. Installing
    /// Antigravity later shows it after a QuotaWarmer relaunch.
    static let wasInstalledAtLaunch = isInstalled

    static var appVersion: String? {
        guard let url = installedAppURL,
              let bundle = Bundle(url: url) else { return nil }
        return bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    static var daemonDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true)
    }

    // MARK: - Discovery

    /// Parses one `hub_<port>.json` discovery file. Nil unless it names a
    /// usable port and CSRF token.
    static func parseDiscovery(_ data: Data) -> AntigravityEndpoint? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let port = (object["httpPort"] as? NSNumber)?.intValue, (1...65535).contains(port),
              let csrf = object["csrfToken"] as? String, !csrf.isEmpty,
              csrf.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            return nil
        }
        let pid = (object["pid"] as? NSNumber)?.int32Value ?? 0
        return AntigravityEndpoint(pid: pid, httpPort: port, csrfToken: csrf, version: object["lsVersion"] as? String)
    }

    /// The live server's endpoint, newest discovery file first. A file whose
    /// process has exited is skipped (the app leaves it behind after a crash).
    static func discover(fileManager: FileManager = .default) -> AntigravityEndpoint? {
        guard let files = try? fileManager.contentsOfDirectory(
            at: daemonDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return nil }
        let candidates = files
            .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
            .sorted { modified($0) > modified($1) }
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let endpoint = parseDiscovery(data) else { continue }
            if endpoint.pid > 0, !processIsAlive(endpoint.pid) { continue }
            return endpoint
        }
        return nil
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private static func processIsAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    static let notRunningMessage = "Antigravity is not running. Open Antigravity to read its quota."

    // MARK: - Requests

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    /// POSTs a Connect JSON request. Errors are mapped to `QuotaProviderError`;
    /// the Connect error `code` and `message` are kept in the text (never the token).
    static func call(_ endpoint: AntigravityEndpoint, path: String, body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: "http://127.0.0.1:\(endpoint.httpPort)/\(path)") else {
            throw QuotaProviderError.appNotRunning(notRunningMessage)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(endpoint.csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")
        request.setValue(endpoint.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")

        let data: Data
        let status: Int
        do {
            let (responseData, response) = try await session.data(for: request)
            data = responseData
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            throw QuotaProviderError.appNotRunning(notRunningMessage)
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if (200..<300).contains(status) {
            guard let object else { throw QuotaProviderError.malformed("Antigravity returned a non-JSON response") }
            return object
        }
        let code = object?["code"] as? String ?? "http_\(status)"
        let message = (object?["message"] as? String).map { WarmupRunner.sanitizedFailureDetail($0, limit: 300) } ?? ""
        switch (status, code) {
        case (401, _), (_, "unauthenticated"):
            // A stale discovery file (app restarted) has an old CSRF token.
            throw QuotaProviderError.appNotRunning(notRunningMessage)
        case (403, _), (_, "permission_denied"):
            throw QuotaProviderError.authFailure("Antigravity refused the request (\(code)). Sign in to Antigravity, then Refresh.")
        case (429, _), (_, "resource_exhausted"):
            throw QuotaProviderError.rateLimited("Antigravity rate limited requests", retryAfter: nil)
        default:
            throw AntigravityRequestError(code: code, message: message)
        }
    }

    struct AntigravityRequestError: LocalizedError {
        let code: String
        let message: String
        var errorDescription: String? { message.isEmpty ? "Antigravity error (\(code))" : "Antigravity error (\(code)): \(message)" }
        var isUnknownModel: Bool { code == "invalid_argument" && message.lowercased().contains("unknown model") }
    }

    // MARK: - CLI Discovery

    /// Locates an Antigravity CLI binary (`agy` / `antigravity`) that supports
    /// `usage --json` when the desktop app is not running.
    ///
    /// Checks PATH + standard bin directories first, then T3 Code's bundled
    /// `~/.t3/tools/antigravity-acp/<arch>/active.json` (falling back to the
    /// newest `versions/*/antigravity`).
    static func resolveCLI(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        systemBinDirectories: [String] = ["/opt/homebrew/bin", "/usr/local/bin"],
        fileManager: FileManager = .default
    ) -> URL? {
        var searchDirs: [URL] = []
        if let pathEnv = environment["PATH"], !pathEnv.isEmpty {
            for entry in pathEnv.split(separator: ":") where !entry.isEmpty {
                searchDirs.append(URL(fileURLWithPath: String(entry), isDirectory: true))
            }
        }
        searchDirs.append(contentsOf: systemBinDirectories.map { URL(fileURLWithPath: $0, isDirectory: true) })
        searchDirs.append(contentsOf: [
            homeDirectory.appendingPathComponent(".local/bin", isDirectory: true),
            homeDirectory.appendingPathComponent(".antigravity/bin", isDirectory: true),
            homeDirectory.appendingPathComponent(".gemini/antigravity/bin", isDirectory: true),
        ])

        var seenPaths = Set<String>()
        for dir in searchDirs {
            for name in ["agy", "antigravity"] {
                let candidate = dir.appendingPathComponent(name)
                guard seenPaths.insert(candidate.path).inserted else { continue }
                if isExecutableRegularFile(candidate, fileManager: fileManager) {
                    return candidate
                }
            }
        }

        // T3 Code bundles the standalone Antigravity CLI under
        // `~/.t3/tools/antigravity-acp/<arch>/versions/<releaseId>/antigravity`.
        let t3Base = homeDirectory.appendingPathComponent(".t3/tools/antigravity-acp", isDirectory: true)
        #if arch(arm64)
        let archOrder = ["darwin-arm64", "darwin-x64"]
        #else
        let archOrder = ["darwin-x64", "darwin-arm64"]
        #endif
        for arch in archOrder {
            let archDir = t3Base.appendingPathComponent(arch, isDirectory: true)
            let activeURL = archDir.appendingPathComponent("active.json")
            if let data = try? Data(contentsOf: activeURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let releaseId = obj["releaseId"] as? String, !releaseId.isEmpty,
               !releaseId.contains("/"), !releaseId.contains("..") {
                let binary = archDir
                    .appendingPathComponent("versions", isDirectory: true)
                    .appendingPathComponent(releaseId, isDirectory: true)
                    .appendingPathComponent("antigravity")
                if isExecutableRegularFile(binary, fileManager: fileManager) {
                    return binary
                }
            }

            let versionsDir = archDir.appendingPathComponent("versions", isDirectory: true)
            if let entries = try? fileManager.contentsOfDirectory(
                at: versionsDir,
                includingPropertiesForKeys: [.contentModificationDateKey]
            ) {
                let sorted = entries.sorted { modified($0) > modified($1) }
                for entry in sorted {
                    let binary = entry.appendingPathComponent("antigravity")
                    if isExecutableRegularFile(binary, fileManager: fileManager) {
                        return binary
                    }
                }
            }
        }

        return nil
    }

    private static func isExecutableRegularFile(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir),
              !isDir.boolValue else { return false }
        return fileManager.isExecutableFile(atPath: url.path)
    }

    // MARK: - Quota

    /// Request body for `RetrieveUserQuotaSummary`. Without `forceRefresh: true`,
    /// Antigravity's local language server serves its in-memory cached summary,
    /// which can remain stale for hours while quota is being consumed.
    static let quotaRequestBody: [String: Any] = ["forceRefresh": true]

    static func fetchQuotaSummary(
        from endpoint: AntigravityEndpoint,
        call: (AntigravityEndpoint, String, [String: Any]) async throws -> [String: Any] = AntigravityLocalServer.call
    ) async throws -> [String: Any] {
        do {
            return try await call(endpoint, quotaPath, quotaRequestBody)
        } catch let error as AntigravityRequestError where error.code == "invalid_argument" {
            // Older language servers that don't recognize `forceRefresh`.
            return try await call(endpoint, quotaPath, [:])
        }
    }

    static func fetchQuotaSummary() async throws -> [String: Any] {
        if let endpoint = discover() {
            do {
                return try await fetchQuotaSummary(from: endpoint)
            } catch QuotaProviderError.appNotRunning {
                // Stale discovery file or app just closed; try CLI fallback below.
            } catch let error as AntigravityRequestError {
                throw QuotaProviderError.unavailable(error.localizedDescription)
            }
        }

        if let cliURL = resolveCLI() {
            return try await fetchQuotaViaCLI(at: cliURL)
        }

        throw QuotaProviderError.appNotRunning(notRunningMessage)
    }

    /// Runs `<cli> usage --json` without requiring the desktop app to be open.
    static func fetchQuotaViaCLI(at cliURL: URL, timeout: TimeInterval = 15) async throws -> [String: Any] {
        let (exitCode, stdoutData, stderrData) = try await runCLI(
            executableURL: cliURL,
            arguments: ["usage", "--json"],
            timeout: timeout
        )
        return try parseCLIQuotaOutput(exitCode: exitCode, stdout: stdoutData, stderr: stderrData)
    }

    /// Parses stdout/stderr from `<cli> usage --json` into a quota payload dict.
    static func parseCLIQuotaOutput(exitCode: Int32, stdout: Data, stderr: Data) throws -> [String: Any] {
        let stdoutText = String(data: stdout, encoding: .utf8) ?? ""
        let stderrText = String(data: stderr, encoding: .utf8) ?? ""

        if exitCode == 0 {
            if let object = decodeJSONObject(from: stdout) {
                if let status = (object["status"] as? String)?.uppercased(),
                   status != "SUCCESS" && status != "OK" {
                    let detail = WarmupRunner.sanitizedFailureDetail(
                        (object["error"] as? String) ?? (object["response"] as? String) ?? status,
                        limit: 240
                    )
                    throw classifyCLIError(detail)
                }
                return object
            }
            throw QuotaProviderError.malformed("Antigravity CLI returned a non-JSON quota response")
        }

        let rawDetail = [stderrText, stdoutText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "exit code \(exitCode)"
        let detail = WarmupRunner.sanitizedFailureDetail(rawDetail, limit: 240)
        throw classifyCLIError(detail)
    }

    private static func decodeJSONObject(from data: Data) -> [String: Any]? {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return object
        }
        // Tolerate any leading non-JSON output before the first `{`.
        guard let text = String(data: data, encoding: .utf8),
              let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start < end,
              let slice = text[start...end].data(using: .utf8) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any]
    }

    private static func classifyCLIError(_ detail: String) -> QuotaProviderError {
        let lower = detail.lowercased()
        if lower.contains("unauthenticated") || lower.contains("unauthorized")
            || lower.contains("not signed in") || lower.contains("not authenticated")
            || lower.contains("sign in") || lower.contains("login")
            || lower.contains("permission_denied") || lower.contains("oauth") {
            return .authFailure("Antigravity CLI needs sign-in. Open Antigravity or run `agy`, then Refresh.")
        }
        if lower.contains("429") || lower.contains("rate limit") || lower.contains("resource_exhausted") {
            return .rateLimited("Antigravity rate limited requests", retryAfter: nil)
        }
        return .unavailable("Antigravity CLI error: \(detail)")
    }

    private final class CLIRunState: @unchecked Sendable {
        private let lock = NSLock()
        private var outData = Data()
        private var errData = Data()
        private var resumed = false

        func appendStdout(_ chunk: Data) {
            lock.lock()
            outData.append(chunk)
            lock.unlock()
        }

        func appendStderr(_ chunk: Data) {
            lock.lock()
            errData.append(chunk)
            lock.unlock()
        }

        func claimCompletion() -> (stdout: Data, stderr: Data)? {
            lock.lock()
            defer { lock.unlock() }
            guard !resumed else { return nil }
            resumed = true
            return (outData, errData)
        }
    }

    private static func runCLI(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        timeout: TimeInterval
    ) async throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments
            if let currentDirectoryURL {
                process.currentDirectoryURL = currentDirectoryURL
            }
            process.standardInput = FileHandle.nullDevice

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let state = CLIRunState()

            outPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                state.appendStdout(chunk)
            }
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                state.appendStderr(chunk)
            }

            let finish: @Sendable (Result<Int32, Error>) -> Void = { result in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                guard let buffered = state.claimCompletion() else { return }

                switch result {
                case .success(let code):
                    let remOut = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let remErr = errPipe.fileHandleForReading.readDataToEndOfFile()
                    continuation.resume(returning: (code, buffered.stdout + remOut, buffered.stderr + remErr))
                case .failure(let error):
                    try? outPipe.fileHandleForReading.close()
                    try? errPipe.fileHandleForReading.close()
                    continuation.resume(throwing: error)
                }
            }

            let timeoutWork = DispatchWorkItem {
                if process.isRunning {
                    process.terminate()
                }
                finish(.failure(QuotaProviderError.unavailable("Antigravity CLI timed out while reading quota.")))
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

            process.terminationHandler = { p in
                timeoutWork.cancel()
                finish(.success(p.terminationStatus))
            }

            do {
                try process.run()
            } catch {
                timeoutWork.cancel()
                finish(.failure(QuotaProviderError.unavailable("Could not launch Antigravity CLI: \(error.localizedDescription)")))
            }
        }
    }

    // MARK: - Warm-up

    /// Sends one tiny prompt on `model` in a new conversation, waits until it
    /// finishes (≤ `timeout`), then deletes that conversation. Uses the running
    /// desktop app's local server when available and falls back to the
    /// Antigravity CLI (`--model <model> --output-format json -p hi` followed by
    /// `conversations clean -y <id>`) when the desktop app is closed.
    static func warmUp(model: String, timeout: TimeInterval = 60) async throws -> WarmupResult {
        if let endpoint = discover() {
            do {
                return try await warmUpViaLocalServer(endpoint, model: model, timeout: timeout)
            } catch QuotaProviderError.appNotRunning {
                // Stale discovery file or app just closed; try CLI fallback below.
            }
        }

        if let cliURL = resolveCLI() {
            return try await warmUpViaCLI(at: cliURL, model: model, timeout: timeout)
        }

        throw WarmupError.appNotRunning("Antigravity")
    }

    private static func warmUpViaLocalServer(_ endpoint: AntigravityEndpoint, model: String, timeout: TimeInterval) async throws -> WarmupResult {
        await deleteLeftoverWarmups(endpoint)
        let started = Date()
        let created: [String: Any]
        do {
            created = try await call(endpoint, path: "\(conversationService)/CreateConversation", body: [
                "title": warmupTitle,
                "tags": [warmupTag],
                "model": model,
                "prompt": [["text": "hi"]],
            ])
        } catch let error as AntigravityRequestError where error.isUnknownModel {
            throw WarmupError.invalidModel(model, error.message)
        } catch let error as AntigravityRequestError {
            throw WarmupError.exitCode(1, error.localizedDescription)
        } catch QuotaProviderError.appNotRunning {
            throw QuotaProviderError.appNotRunning(notRunningMessage)
        } catch let error as QuotaProviderError {
            throw WarmupError.exitCode(1, error.localizedDescription)
        }
        guard let id = (created["conversation"] as? [String: Any])?["id"] as? String, !id.isEmpty else {
            throw WarmupError.exitCode(1, "Antigravity did not return a conversation id")
        }

        var finished = false
        while Date().timeIntervalSince(started) < timeout {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let conversation = try? await call(endpoint, path: "\(conversationService)/GetConversation", body: ["conversationId": id])
            if Self.runState(conversation) == "RUN_STATE_IDLE" {
                finished = true
                break
            }
        }
        _ = try? await call(endpoint, path: "\(conversationService)/DeleteConversation", body: ["conversationId": id])
        guard finished else { throw WarmupError.timeout }
        let elapsed = Int(Date().timeIntervalSince(started).rounded())
        return WarmupResult(
            date: Date(),
            command: ToolID.antigravity.warmupCommand(model: model),
            output: "Antigravity conversation finished in \(elapsed)s and was deleted"
        )
    }

    /// Runs a single-turn print-mode prompt via the Antigravity CLI in an empty
    /// temp workspace, then deletes the created conversation with
    /// `conversations clean -y <conversation_id>`.
    static func warmUpViaCLI(at cliURL: URL, model: String, timeout: TimeInterval = 60) async throws -> WarmupResult {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaWarmerAntigravityWarmup", isDirectory: true)
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let started = Date()
        let result: (exitCode: Int32, stdout: Data, stderr: Data)
        do {
            result = try await runCLI(
                executableURL: cliURL,
                arguments: ["--model", model, "--disable-slash-commands", "--output-format", "json", "-p", "hi"],
                currentDirectoryURL: workspace,
                timeout: timeout
            )
        } catch QuotaProviderError.unavailable(let message) where message.lowercased().contains("timed out") {
            throw WarmupError.timeout
        } catch {
            throw WarmupError.exitCode(1, error.localizedDescription)
        }

        let conversationID = try parseCLIWarmupOutput(
            model: model,
            exitCode: result.exitCode,
            stdout: result.stdout,
            stderr: result.stderr
        )

        var deleted = false
        if let conversationID, !conversationID.isEmpty {
            if let clean = try? await runCLI(
                executableURL: cliURL,
                arguments: ["conversations", "clean", "-y", conversationID],
                currentDirectoryURL: workspace,
                timeout: 10
            ), clean.exitCode == 0 {
                deleted = true
            }
        }

        let elapsed = Int(Date().timeIntervalSince(started).rounded())
        let suffix = deleted ? " and was deleted" : ""
        return WarmupResult(
            date: Date(),
            command: "\(cliURL.lastPathComponent) --model \(model) --output-format json -p hi",
            output: "Antigravity CLI warm-up finished in \(elapsed)s\(suffix)"
        )
    }

    /// Parses stdout/stderr from `<cli> --model <model> --output-format json -p hi`.
    /// Returns the created `conversation_id` on success, or throws a classified `WarmupError`.
    static func parseCLIWarmupOutput(model: String, exitCode: Int32, stdout: Data, stderr: Data) throws -> String? {
        let object = decodeJSONObject(from: stdout)
        let status = (object?["status"] as? String)?.uppercased()
        let jsonError = (object?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        if exitCode == 0, (status == nil || status == "SUCCESS" || status == "OK") {
            let cid = (object?["conversation_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (cid?.isEmpty == false) ? cid : nil
        }

        let stdoutText = String(data: stdout, encoding: .utf8) ?? ""
        let stderrText = String(data: stderr, encoding: .utf8) ?? ""
        let rawDetail = [jsonError, stderrText, stdoutText]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "exit code \(exitCode)"
        let lower = rawDetail.lowercased()
        let sanitized = WarmupRunner.sanitizedFailureDetail(rawDetail, limit: 240)

        if lower.contains("invalid model") || lower.contains("unknown model")
            || lower.contains("not recognized as a known model") {
            throw WarmupError.invalidModel(model, sanitized)
        }
        if lower.contains("unauthenticated") || lower.contains("unauthorized")
            || lower.contains("not signed in") || lower.contains("not authenticated")
            || lower.contains("sign in") || lower.contains("login")
            || lower.contains("permission_denied") || lower.contains("oauth") {
            throw WarmupError.authenticationRequired("Antigravity CLI needs sign-in. Open Antigravity or run `agy`, then try again.")
        }
        throw WarmupError.exitCode(exitCode == 0 ? 1 : exitCode, sanitized)
    }

    /// `GetConversation` returns the conversation object itself; tolerate a
    /// `{"conversation": …}` wrapper too.
    static func runState(_ response: [String: Any]?) -> String? {
        guard let response else { return nil }
        let conversation = (response["conversation"] as? [String: Any]) ?? response
        return (conversation["state"] as? [String: Any])?["runState"] as? String
    }

    private static func deleteLeftoverWarmups(_ endpoint: AntigravityEndpoint) async {
        guard let list = try? await call(endpoint, path: "\(conversationService)/ListConversations", body: [
            "tags": [warmupTag], "includeArchived": true, "pageSize": 20,
        ]), let conversations = list["conversations"] as? [[String: Any]] else { return }
        for conversation in conversations {
            let title = (conversation["annotations"] as? [String: Any])?["title"] as? String
            guard title == warmupTitle, let id = conversation["id"] as? String else { continue }
            _ = try? await call(endpoint, path: "\(conversationService)/DeleteConversation", body: ["conversationId": id])
        }
    }
}
