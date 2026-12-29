import AppKit
import CryptoKit
import Foundation

/// Numeric dotted-version comparison ("1.10.0" > "1.9.0"). A leading "v" is
/// ignored and missing components count as zero.
enum VersionCompare {
    static func normalized(_ version: String) -> String {
        version.hasPrefix("v") ? String(version.dropFirst()) : version
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = components(candidate), b = components(current)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    private static func components(_ version: String) -> [Int] {
        normalized(version).split(separator: ".").map { Int($0) ?? 0 }
    }
}

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate
    case available(String)    // newer version found, not downloaded yet
    case downloading(String)
    case ready(String)        // downloaded and verified, install scheduled
    case installing
    case failed(String)

    var actionTitle: String {
        switch self {
        case .idle, .upToDate, .failed: return "检查更新…"
        case .available(let version): return "下载新版本 \(version)…"
        case .checking: return "正在检查更新…"
        case .downloading(let version): return "正在下载 \(version)…"
        case .ready(let version): return "新版本 \(version) 将自动安装"
        case .installing: return "正在安装…"
        }
    }

    var isActionEnabled: Bool {
        switch self {
        case .idle, .upToDate, .failed, .available: return true
        case .checking, .downloading, .ready, .installing: return false
        }
    }
}

enum UpdateError: LocalizedError {
    case missingAssets
    case checksumMismatch
    case invalidBundle
    case signatureInvalid
    case identityChanged
    case notWritable(String)
    case processFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingAssets: return "最新版本缺少安装包或校验文件。"
        case .checksumMismatch: return "下载的安装包校验不通过，已丢弃。"
        case .invalidBundle: return "下载的安装包内容不完整，已丢弃。"
        case .signatureInvalid: return "下载的应用签名验证失败，已丢弃。"
        case .identityChanged: return "下载的应用签名与当前应用不一致，已丢弃。"
        case .notWritable(let path): return "无法写入 \(path)，请把 SuperTools 移到个人应用文件夹后重试，或手动下载新版替换。"
        case .processFailed(let tool): return "\(tool) 执行失败。"
        }
    }
}

/// The update pipeline the settings page promises: check GitHub Releases on
/// launch and once a day, download a newer release in the background, verify
/// it (release sha256, bundle identity, code signature, signing-identity
/// continuity), stage it under the caches directory — and then install it
/// automatically (the user's call on 2026-11-26: no confirmation prompt).
/// The one exception: while a capture session is on screen the install
/// waits, so an update never kills an in-progress screenshot.
@MainActor
final class Updater {
    private(set) var state: UpdateState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((UpdateState) -> Void)?
    /// Consulted before an automatic install replaces the app. The delegate
    /// returns false while a capture session is on screen; the install then
    /// retries every 30 s until the gate passes. Nil means always ready.
    var installGate: (() -> Bool)?
    /// User-initiated checks report their quiet outcomes; automatic ones don't.
    var onUpToDate: (() -> Void)?
    var onCheckFailed: ((String) -> Void)?

    private nonisolated static let repository = "Kayphoon/SuperTools"
    private nonisolated static let zipName = "SuperTools-macos-arm64.zip"
    private nonisolated static let bundleIdentifier = "com.supertools.app"

    private struct PendingRelease {
        let version: String
        let zipURL: String
        let checksumURL: String
    }

    private struct StagingMarker: Codable {
        let version: String
    }

    private let session: URLSession
    private let stagingRoot: URL
    private let currentVersion: String
    private var autoCheck = true
    private var autoDownload = true
    private var pending: PendingRelease?
    private var timer: Timer?
    private var work: Task<Void, Never>?
    private var installTimer: Timer?
    private var pendingInstallVersion: String?

    init(currentVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0",
         stagingRoot: URL? = nil,
         session: URLSession = .shared) {
        self.currentVersion = VersionCompare.normalized(currentVersion)
        self.session = session
        if let stagingRoot {
            self.stagingRoot = stagingRoot
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            self.stagingRoot = caches.appendingPathComponent("com.supertools.app/updates", isDirectory: true)
        }
    }

    // MARK: - Lifecycle

    func start(autoCheck: Bool, autoDownload: Bool) {
        self.autoCheck = autoCheck
        self.autoDownload = autoDownload
        restoreStagedUpdate()
        scheduleTimerIfNeeded()
        if autoCheck, state != .checking {
            work = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.checkNow(userInitiated: false)
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        installTimer?.invalidate()
        installTimer = nil
        work?.cancel()
        work = nil
    }

    func preferencesChanged(check: Bool, download: Bool) {
        let wasChecking = autoCheck
        autoCheck = check
        autoDownload = download
        scheduleTimerIfNeeded()
        if check, !wasChecking, case .idle = state {
            checkNow(userInitiated: false)
        }
    }

    private func scheduleTimerIfNeeded() {
        timer?.invalidate()
        timer = nil
        guard autoCheck else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkNow(userInitiated: false) }
        }
    }

    // MARK: - Check

    func checkNow(userInitiated: Bool) {
        switch state {
        case .checking, .downloading, .installing: return
        default: break
        }
        work?.cancel()
        work = Task { [weak self] in
            guard let self else { return }
            await self.runCheck(userInitiated: userInitiated)
        }
    }

    private func runCheck(userInitiated: Bool) async {
        state = .checking
        do {
            let tag = try await fetchLatestTag()
            let remote = VersionCompare.normalized(tag)
            guard remote.range(of: #"^[0-9]+(\.[0-9]+)*$"#, options: .regularExpression) != nil else {
                throw UpdateError.invalidBundle
            }
            guard VersionCompare.isNewer(remote, than: currentVersion) else {
                clearStaging()
                state = .upToDate
                if userInitiated { onUpToDate?() }
                return
            }
            if let staged = stagedVersion(), staged == remote, let app = stagedAppURL(version: remote) {
                verifyStagedUpdate(app, version: remote)
                return
            }
            pending = PendingRelease(version: remote,
                                     zipURL: Self.assetURL(tag: tag, name: Self.zipName),
                                     checksumURL: Self.assetURL(tag: tag, name: Self.zipName + ".sha256"))
            if autoDownload {
                await downloadAndStage()
            } else {
                state = .available(remote)
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            state = .failed(message)
            if userInitiated { onCheckFailed?(message) }
        }
    }

    func downloadNow() {
        guard case .available = state, pending != nil else { return }
        work?.cancel()
        work = Task { [weak self] in await self?.downloadAndStage() }
    }

    // MARK: - Download & verify

    private func downloadAndStage() async {
        guard let pending else { return }
        state = .downloading(pending.version)
        let directory = stagingRoot.appendingPathComponent(pending.version, isDirectory: true)
        do {
            let fileManager = FileManager.default
            try? fileManager.removeItem(at: directory)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

            let zipFile = directory.appendingPathComponent(Self.zipName)
            try await download(pending.zipURL, to: zipFile)
            let expected = try await fetchChecksum(pending.checksumURL)
            let extractDirectory = directory.appendingPathComponent("extracted", isDirectory: true)
            let version = pending.version
            // Hashing the archive, unpacking it and `codesign --verify --deep`
            // take seconds; this class lives on the main actor, so they used to
            // freeze the menu bar, hotkeys and any open capture overlay while an
            // update was staged in the background. They run detached now.
            try await Task.detached(priority: .utility) {
                let actual = try Self.sha256(of: zipFile)
                guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                    throw UpdateError.checksumMismatch
                }
                try FileManager.default.createDirectory(at: extractDirectory, withIntermediateDirectories: true)
                guard Self.runProcess("/usr/bin/ditto", ["-x", "-k", zipFile.path, extractDirectory.path]).status == 0 else {
                    throw UpdateError.processFailed("解压")
                }
                try Self.verifyApp(extractDirectory.appendingPathComponent("SuperTools.app"), version: version)
            }.value
            try Task.checkCancellation()

            let marker = try JSONEncoder().encode(StagingMarker(version: pending.version))
            try marker.write(to: directory.appendingPathComponent("ready.json"), options: .atomic)
            pruneOtherVersions(keeping: pending.version)
            state = .ready(pending.version)
            scheduleInstall(for: pending.version)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            state = .failed(message)
        }
    }

    private nonisolated static func verifyApp(_ app: URL, version: String) throws {
        guard let bundle = Bundle(path: app.path),
              bundle.bundleIdentifier == Self.bundleIdentifier,
              VersionCompare.normalized(bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") == version else {
            throw UpdateError.invalidBundle
        }
        let verify = runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        guard verify.status == 0 else { throw UpdateError.signatureInvalid }
        // Continuity: when the running app carries a real (non ad-hoc) signing
        // identity, the update must carry the same one, so a swapped or
        // re-signed build never reaches the install step.
        let current = runProcess("/usr/bin/codesign", ["-dv", "--verbose=2", Bundle.main.bundlePath])
        let next = runProcess("/usr/bin/codesign", ["-dv", "--verbose=2", app.path])
        guard current.status == 0, next.status == 0 else { throw UpdateError.signatureInvalid }
        try verifyContinuity(current: current.output, next: next.output)
    }

    nonisolated static func verifyContinuity(current: String, next: String) throws {
        func authority(_ output: String) -> Substring? {
            output.split(separator: "\n").first { $0.hasPrefix("Authority=") }?.dropFirst("Authority=".count)
        }
        if current.split(separator: "\n").contains("Signature=adhoc") { return }
        guard let signer = authority(current), !signer.isEmpty,
              !next.split(separator: "\n").contains("Signature=adhoc"),
              authority(next) == signer else { throw UpdateError.identityChanged }
    }

    // MARK: - Install (automatic once a verified update is staged)

    /// Schedules the staged update for installation. Installs immediately
    /// unless the gate reports a capture session in progress, in which case
    /// it retries every 30 s — a version is only ever installed once, and a
    /// newer staged version supersedes a waiting one.
    private func scheduleInstall(for version: String) {
        pendingInstallVersion = version
        attemptInstall()
    }

    private func attemptInstall() {
        installTimer?.invalidate()
        installTimer = nil
        guard let version = pendingInstallVersion,
              case .ready(let ready) = state, ready == version else {
            pendingInstallVersion = nil
            return
        }
        if let installGate, !installGate() {
            installTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.attemptInstall() }
            }
            return
        }
        pendingInstallVersion = nil
        installReady()
    }

    private func installReady() {
        guard case .ready(let version) = state, let stagedApp = stagedAppURL(version: version) else { return }
        let target = Bundle.main.bundleURL
        let fileManager = FileManager.default
        guard fileManager.isWritableFile(atPath: target.deletingLastPathComponent().path),
              fileManager.isWritableFile(atPath: target.path) else {
            let message = UpdateError.notWritable(target.path).errorDescription ?? ""
            state = .failed(message)
            onCheckFailed?(message)
            return
        }
        do {
            let script = stagingRoot.appendingPathComponent("install-\(version).sh")
            try fileManager.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            let body = """
            #!/bin/bash
            # Wait for the running app to exit, swap the bundle, relaunch.
            pid="$1"; src="$2"; dst="$3"
            while /bin/kill -0 "$pid" 2>/dev/null; do /bin/sleep 0.3; done
            backup="${dst}.update-backup"
            /bin/rm -rf "$backup"
            /bin/mv "$dst" "$backup" || exit 1
            if ! /usr/bin/ditto "$src" "$dst"; then /bin/mv "$backup" "$dst"; exit 1; fi
            /usr/bin/xattr -dr com.apple.quarantine "$dst" 2>/dev/null
            /usr/bin/open "$dst"
            /bin/sleep 3
            /bin/rm -rf "$backup"
            """
            try body.write(to: script, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [script.path,
                                 String(ProcessInfo.processInfo.processIdentifier),
                                 stagedApp.path, target.path]
            state = .installing
            try process.run()
            NSApp.terminate(nil)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    // MARK: - Staging bookkeeping

    private func stagedAppURL(version: String) -> URL? {
        let app = stagingRoot.appendingPathComponent(version, isDirectory: true)
            .appendingPathComponent("extracted/SuperTools.app", isDirectory: true)
        return FileManager.default.fileExists(atPath: app.path) ? app : nil
    }

    private func stagedVersion() -> String? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path) else { return nil }
        return entries.filter { entry in
            let marker = stagingRoot.appendingPathComponent(entry).appendingPathComponent("ready.json")
            return FileManager.default.fileExists(atPath: marker.path)
        }.max { VersionCompare.isNewer($1, than: $0) }
    }

    /// A staged update from an earlier run survives restarts: if it is still
    /// newer than the running app, offer it again without re-downloading.
    private func restoreStagedUpdate() {
        guard let version = stagedVersion() else { return }
        guard VersionCompare.isNewer(version, than: currentVersion) else {
            clearStaging()
            return
        }
        if let app = stagedAppURL(version: version) { verifyStagedUpdate(app, version: version) }
    }

    // A ready marker may predate the signing continuity check.
    private func verifyStagedUpdate(_ app: URL, version: String) {
        state = .checking
        work = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                try Self.verifyApp(app, version: version)
            }.result
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .success:
                self.state = .ready(version)
                self.scheduleInstall(for: version)
            case .failure(let error):
                try? FileManager.default.removeItem(at: self.stagingRoot.appendingPathComponent(version))
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    private func pruneOtherVersions(keeping version: String) {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path) else { return }
        for entry in entries where entry != version && !entry.hasPrefix("install-") {
            try? FileManager.default.removeItem(at: stagingRoot.appendingPathComponent(entry))
        }
    }

    private func clearStaging() {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path) else { return }
        for entry in entries where !entry.hasPrefix("install-") {
            try? FileManager.default.removeItem(at: stagingRoot.appendingPathComponent(entry))
        }
    }

    // MARK: - Network & process plumbing

    /// Resolves the latest release tag via GitHub's `/releases/latest` web redirect
    /// instead of `api.github.com`, avoiding the unauthenticated 60 req/hr IP rate
    /// limit that frequently trips on shared proxy/NAT exit nodes.
    private func fetchLatestTag() async throws -> String {
        let latestURL = URL(string: "https://github.com/\(Self.repository)/releases/latest")!
        var request = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "HEAD"
        request.setValue("SuperTools-Updater", forHTTPHeaderField: "User-Agent")
        let (_, response) = try await session.data(for: request, delegate: NoRedirectDelegate())
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.processFailed("检查更新")
        }
        let targetURL: URL?
        if (300..<400).contains(http.statusCode),
           let location = http.value(forHTTPHeaderField: "Location") {
            targetURL = URL(string: location, relativeTo: latestURL)?.absoluteURL
        } else if http.statusCode == 200 {
            targetURL = http.url
        } else {
            throw UpdateError.processFailed("检查更新")
        }
        guard let targetURL, let tag = Self.releaseTag(from: targetURL) else {
            throw UpdateError.missingAssets
        }
        return tag
    }

    nonisolated static func releaseTag(from url: URL, repository: String = Updater.repository) -> String? {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else {
            return nil
        }
        let prefix = "/\(repository)/releases/tag/"
        let path = url.path
        guard path.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        let tag = String(path.dropFirst(prefix.count))
        guard !tag.isEmpty, !tag.contains("/") else { return nil }
        return tag
    }

    nonisolated static func assetURL(tag: String, name: String, repository: String = Updater.repository) -> String {
        "https://github.com/\(repository)/releases/download/\(tag)/\(name)"
    }

    private func fetchChecksum(_ urlString: String) async throws -> String {
        let (data, response) = try await session.data(from: URL(string: urlString)!)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 404 { throw UpdateError.missingAssets }
        guard status == 200 else { throw UpdateError.processFailed("下载校验文件") }
        let text = String(decoding: data, as: UTF8.self)
        guard let hash = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).first else {
            throw UpdateError.checksumMismatch
        }
        return String(hash)
    }

    private func download(_ urlString: String, to destination: URL) async throws {
        let (temporary, response) = try await session.download(from: URL(string: urlString)!)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 404 { throw UpdateError.missingAssets }
        guard status == 200 else {
            throw UpdateError.processFailed("下载更新")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    private nonisolated static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func runProcess(_ tool: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
