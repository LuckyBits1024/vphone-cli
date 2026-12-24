import CryptoKit
import Foundation
import Observation
import Security
import ServiceManagement

/// Installs the privileged helper with SMJobBless and talks to it over XPC.
@MainActor
@Observable
final class VPhoneLaunchpadHelperClient {
    enum State: Equatable {
        case unknown
        case notInstalled
        case outdated(installed: String, bundled: String)
        case ready(String)
        /// This build has no team in its requirements, so SMJobBless and the
        /// XPC checks cannot succeed. See VPhoneLaunchpad.xcconfig.
        case unconfigured
    }

    private(set) var state: State = .unknown
    private var connection: NSXPCConnection?
    /// Machines with a CFW install or update running, by `firmwareKey`.
    private var firmwareMachines: Set<String> = []
    private let authorizationSession = VPhoneLaunchpadHelperAuthorizationSession()

    private nonisolated static let label = VPhoneLaunchpadHelperIdentity.label

    init() {
        state = installedState()
    }

    // MARK: - Status

    /// CFBundleVersion of the helper embedded in this app.
    var bundledVersion: String? {
        let info = CFBundleCopyInfoDictionaryForURL(bundledHelper as CFURL) as? [String: Any]
        return info?["CFBundleVersion"] as? String
    }

    private var bundledHelper: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchServices/\(Self.label)")
    }

    private var installedHelper: URL {
        URL(fileURLWithPath: "/Library/PrivilegedHelperTools/\(Self.label)")
    }

    private var installedHelperMatches: Bool {
        guard let bundled = try? Data(contentsOf: bundledHelper, options: .mappedIfSafe),
              let installed = try? Data(contentsOf: installedHelper, options: .mappedIfSafe)
        else { return false }
        return SHA256.hash(data: bundled) == SHA256.hash(data: installed)
    }

    /// The requirement the app holds the helper to, from SMPrivilegedExecutables.
    private var helperRequirement: String? {
        let executables = Bundle.main.object(forInfoDictionaryKey: "SMPrivilegedExecutables") as? [String: String]
        return executables?[Self.label]
    }

    var isConfigured: Bool {
        guard let helperRequirement else {
            return false
        }
        return !helperRequirement.contains("subject.OU] = \"\"")
    }

    /// What the files on disk say, without asking the helper. A helper
    /// identical to the embedded copy counts as ready until XPC says
    /// otherwise, so launch shows it installed straight away.
    private func installedState() -> State {
        guard isConfigured else {
            return .unconfigured
        }
        let hasJob = FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/\(Self.label).plist")
        let hasExecutable = FileManager.default.fileExists(atPath: installedHelper.path)
        guard hasJob || hasExecutable else {
            return .notInstalled
        }
        let bundled = bundledVersion ?? "?"
        guard hasJob, hasExecutable else {
            return .outdated(installed: "unknown", bundled: bundled)
        }
        return installedHelperMatches ? .ready(bundled) : .unknown
    }

    func refresh() async {
        let installed = installedState()
        switch installed {
        case .unconfigured, .notInstalled, .outdated:
            state = installed
            return
        case .unknown, .ready:
            break
        }
        let bundled = bundledVersion ?? "?"
        do {
            let installed = try await version()
            state = installed == bundled && installedHelperMatches
                ? .ready(installed)
                : .outdated(installed: installed, bundled: bundled)
        } catch {
            state = .outdated(installed: "unknown", bundled: bundled)
        }
    }

    // MARK: - Install

    /// Asks for an administrator and blesses the embedded helper.
    func install() async throws {
        guard isConfigured else {
            throw VPhoneLaunchpadError(
                String(localized: "Unable to Install Helper"),
                detail: String(localized: "This build has no signing team. Rebuild and sign the app with your team, then try again."),
            )
        }
        try await Task.detached { try Self.bless() }.value
        connection?.invalidate()
        connection = nil
        await refresh()
        guard case .ready = state else {
            throw VPhoneLaunchpadError(
                String(localized: "Unable to Install Helper"),
                detail: String(localized: "The installed helper did not match the copy in this app. Try again."),
            )
        }
    }

    func uninstall() async throws {
        let authorization = try await authorizationSession.externalForm()
        try await call { proxy, done in
            proxy.uninstallHelper(authorization: authorization) { message in
                done(message.map { VPhoneLaunchpadError(VPhoneLaunchpadReceivedText.translated($0)) })
            }
        }
        connection?.invalidate()
        connection = nil
        state = .notInstalled
    }

    private typealias JobBless = @convention(c) (
        CFString,
        CFString,
        AuthorizationRef,
        UnsafeMutablePointer<Unmanaged<CFError>?>?,
    ) -> DarwinBoolean

    /// `SMJobBless`, looked up in ServiceManagement at run time. macOS 13
    /// deprecated it in favour of `SMAppService`, but it still works, and the
    /// helper's install, update and client checks are built on it
    /// (SMPrivilegedExecutables and SMAuthorizedClients). Moving to
    /// `SMAppService.daemon` would change all three. The lookup keeps that
    /// choice here instead of as a standing deprecation warning.
    private nonisolated static let jobBless: JobBless? = dlopen(
        "/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement",
        RTLD_LAZY,
    )
    .flatMap { dlsym($0, "SMJobBless") }
    .map { unsafeBitCast($0, to: JobBless.self) }

    private nonisolated static func bless() throws {
        var authorization: AuthorizationRef?
        var status = AuthorizationCreate(nil, nil, [], &authorization)
        guard status == errAuthorizationSuccess, let authorization else {
            throw VPhoneLaunchpadError(String(localized: "Unable to Get Administrator Permission"), detail: String(localized: "Try again."))
        }
        defer { AuthorizationFree(authorization, []) }

        status = kSMRightBlessPrivilegedHelper.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                return AuthorizationCopyRights(
                    authorization,
                    &rights,
                    nil,
                    [.interactionAllowed, .extendRights, .preAuthorize],
                    nil,
                )
            }
        }
        guard status == errAuthorizationSuccess else {
            if status == errAuthorizationCanceled {
                throw CancellationError()
            }
            throw VPhoneLaunchpadError(String(localized: "Unable to Get Administrator Permission"), detail: String(localized: "Try again."))
        }

        var error: Unmanaged<CFError>?
        guard let jobBless = Self.jobBless,
              jobBless(kSMDomainSystemLaunchd, label as CFString, authorization, &error).boolValue
        else {
            let detail = error?.takeRetainedValue().localizedDescription ?? String(localized: "Try again.")
            throw VPhoneLaunchpadError(String(localized: "Unable to Install Helper"), detail: detail)
        }
    }

    // MARK: - Calls

    func version() async throws -> String {
        try await withTimeout(seconds: 5) { proxy, done in
            proxy.helperVersion { done(.success($0)) }
        }
    }

    func installBundle(version: String, archive: FileHandle, sha256: String) async throws {
        let authorization = try await authorizationSession.externalForm()
        try await call { proxy, done in
            proxy.installBundle(
                authorization: authorization,
                version: version,
                archive: archive,
                sha256: sha256,
            ) { message in
                done(message.map { VPhoneLaunchpadError(VPhoneLaunchpadReceivedText.translated($0)) })
            }
        }
    }

    func removeBundle(version: String) async throws {
        let authorization = try await authorizationSession.externalForm()
        try await call { proxy, done in
            proxy.removeBundle(authorization: authorization, version: version) { message in
                done(message.map { VPhoneLaunchpadError(VPhoneLaunchpadReceivedText.translated($0)) })
            }
        }
    }

    /// Runs `cfw install` as root. Output lines go to `onLine`, on the XPC
    /// connection's queue.
    func installCustomFirmware(
        bundleVersion: String,
        machineName: String,
        libraryRoot: String,
        keepArtifacts: Bool,
        onLine: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        if !isConfigured {
            var args = ["cfw", "install", machineName, "--library-root", libraryRoot, "--work-parent", "/private/var/tmp"]
            if keepArtifacts {
                args.append("--keep-artifacts")
            }
            return try await runLocalAdminFirmware(
                bundleVersion: bundleVersion,
                machineName: machineName,
                libraryRoot: libraryRoot,
                arguments: args,
                onLine: onLine,
            )
        }
        return try await runFirmware(machineName: machineName, libraryRoot: libraryRoot, onLine: onLine) { proxy, authorization, reply in
            proxy.installCustomFirmware(
                authorization: authorization,
                bundleVersion: bundleVersion,
                machineName: machineName,
                libraryRoot: libraryRoot,
                keepArtifacts: keepArtifacts,
                reply: reply,
            )
        }
    }

    /// Runs `fw patch` as root for a machine on the Minimal preset, which
    /// merges and reseals its system image. Output lines go to `onLine`.
    func patchRestoreImage(
        bundleVersion: String,
        machineName: String,
        libraryRoot: String,
        onLine: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        if !isConfigured {
            return try await runLocalAdminFirmware(
                bundleVersion: bundleVersion,
                machineName: machineName,
                libraryRoot: libraryRoot,
                arguments: ["fw", "patch", machineName, "--library-root", libraryRoot, "--restore-image-only", "--work-parent", "/private/var/tmp"],
                onLine: onLine,
            )
        }
        return try await runFirmware(machineName: machineName, libraryRoot: libraryRoot, onLine: onLine) { proxy, authorization, reply in
            proxy.patchRestoreImage(
                authorization: authorization,
                bundleVersion: bundleVersion,
                machineName: machineName,
                libraryRoot: libraryRoot,
                reply: reply,
            )
        }
    }

    /// Links the kernelcache mix a machine on a research board cloudOS staged,
    /// as root. Output lines go to `onLine`.
    func linkKernelcache(
        bundleVersion: String,
        machineName: String,
        libraryRoot: String,
        onLine: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        if !isConfigured {
            return try await runLocalAdminFirmware(
                bundleVersion: bundleVersion,
                machineName: machineName,
                libraryRoot: libraryRoot,
                arguments: ["fw", "kernelcache", machineName, "--library-root", libraryRoot, "--link-only", "--work-parent", "/private/var/tmp"],
                onLine: onLine,
            )
        }
        return try await runFirmware(machineName: machineName, libraryRoot: libraryRoot, onLine: onLine) { proxy, authorization, reply in
            proxy.linkKernelcache(
                authorization: authorization,
                bundleVersion: bundleVersion,
                machineName: machineName,
                libraryRoot: libraryRoot,
                reply: reply,
            )
        }
    }

    /// Runs `cfw update-environment` as root: redeploys the given bundle's
    /// guest resources into a stopped machine. Output lines go to `onLine`.
    func updateGuestEnvironment(
        bundleVersion: String,
        machineName: String,
        libraryRoot: String,
        onLine: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        if !isConfigured {
            return try await runLocalAdminFirmware(
                bundleVersion: bundleVersion,
                machineName: machineName,
                libraryRoot: libraryRoot,
                arguments: ["cfw", "update-environment", machineName, "--library-root", libraryRoot, "--work-parent", "/private/var/tmp"],
                onLine: onLine,
            )
        }
        return try await runFirmware(machineName: machineName, libraryRoot: libraryRoot, onLine: onLine) { proxy, authorization, reply in
            proxy.updateGuestEnvironment(
                authorization: authorization,
                bundleVersion: bundleVersion,
                machineName: machineName,
                libraryRoot: libraryRoot,
                reply: reply,
            )
        }
    }

    /// Runs `cfw update-kernel` as root: swaps the Preboot kernelcache for the
    /// re-patched one, keeping the guest's data. Output lines go to `onLine`.
    func updateKernel(
        bundleVersion: String,
        machineName: String,
        libraryRoot: String,
        onLine: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        if !isConfigured {
            return try await runLocalAdminFirmware(
                bundleVersion: bundleVersion,
                machineName: machineName,
                libraryRoot: libraryRoot,
                arguments: ["cfw", "update-kernel", machineName, "--library-root", libraryRoot, "--work-parent", "/private/var/tmp"],
                onLine: onLine,
            )
        }
        return try await runFirmware(machineName: machineName, libraryRoot: libraryRoot, onLine: onLine) { proxy, authorization, reply in
            proxy.updateKernel(
                authorization: authorization,
                bundleVersion: bundleVersion,
                machineName: machineName,
                libraryRoot: libraryRoot,
                reply: reply,
            )
        }
    }

    /// Runs `vm leases --release-orphans --json` as root against the machines
    /// of `libraryRoots`, and returns the command's JSON output.
    func releaseOrphanedLeases(bundleVersion: String, libraryRoots: [String]) async throws -> Data {
        await refresh()
        if case .outdated = state {
            try await install()
        }
        guard case .ready = state else {
            throw VPhoneLaunchpadError(String(localized: "Update the privileged helper in Host Setup, then try again."))
        }
        let authorization = try await authorizationSession.externalForm()
        return try await request { proxy, done in
            proxy.releaseOrphanedLeases(
                authorization: authorization,
                bundleVersion: bundleVersion,
                libraryRoots: libraryRoots,
            ) { output, message in
                if let message {
                    done(.failure(VPhoneLaunchpadError(VPhoneLaunchpadReceivedText.translated(message))))
                } else {
                    done(.success(Data((output ?? "").utf8)))
                }
            }
        }
    }

    /// Never prompts. The helper stops only an operation this user started on
    /// that machine.
    func cancelCustomFirmware(machineName: String, libraryRoot: String) {
        let proxy = currentConnection().remoteObjectProxy as? VPhoneLaunchpadHelperProtocol
        proxy?.cancelCustomFirmware(machineName: machineName, libraryRoot: libraryRoot) {}
    }

    /// Runs one CFW install or update on its own connection. The helper sends
    /// output lines only over the connection that made the request, so each
    /// operation's lines reach its own receiver, and operations on different
    /// machines run side by side. One machine runs one operation at a time.
    private func runFirmware(
        machineName: String,
        libraryRoot: String,
        onLine: @escaping @Sendable (String) -> Void,
        _ body: @escaping (VPhoneLaunchpadHelperProtocol, Data, @escaping @Sendable (Int32, String?) -> Void) -> Void,
    ) async throws -> Int32 {
        let key = URL(fileURLWithPath: libraryRoot, isDirectory: true)
            .appendingPathComponent(machineName)
            .standardizedFileURL.resolvingSymlinksInPath().path
        guard firmwareMachines.insert(key).inserted else {
            throw VPhoneLaunchpadError(String(localized: "A CFW install or environment update is already running on this machine. Wait for it to finish, then try again."))
        }
        defer { firmwareMachines.remove(key) }
        let authorization = try await authorizationSession.externalForm()
        let connection = makeConnection(receiver: VPhoneLaunchpadHelperReceiver(onLine))
        defer { connection.invalidate() }
        return try await withTaskCancellationHandler {
            try await request(on: connection) { proxy, done in
                body(proxy, authorization) { status, message in
                    if let message {
                        done(.failure(VPhoneLaunchpadError(VPhoneLaunchpadReceivedText.translated(message))))
                    } else {
                        done(.success(status))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelCustomFirmware(machineName: machineName, libraryRoot: libraryRoot) }
        }
    }

    /// Fallback for local ad-hoc / unsigned developer builds (`!isConfigured`)
    /// where `SMJobBless` XPC cannot connect to a team-signed helper. Prompts
    /// the user via macOS's standard administrator authorization dialog
    /// (`osascript ... with administrator privileges`) to run the installed
    /// bundle's `vphone-cli`, streaming output lines live into `onLine`.
    private func runLocalAdminFirmware(
        bundleVersion: String,
        machineName: String,
        libraryRoot: String,
        arguments: [String],
        onLine: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        guard VPhoneLaunchpadNames.isCompatibleBundleVersion(bundleVersion) else {
            throw VPhoneLaunchpadError("Core Bundle \(bundleVersion) 不受支持。")
        }
        guard VPhoneLaunchpadNames.isValidMachineName(machineName) else {
            throw VPhoneLaunchpadError("无效的虚拟机名称：\(machineName)")
        }
        let executable = VPhoneLaunchpadBundleStore.executable(version: bundleVersion, named: "vphone-cli")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw VPhoneLaunchpadError("未找到 Core Bundle \(bundleVersion) 中的 vphone-cli。")
        }

        let key = URL(fileURLWithPath: libraryRoot, isDirectory: true)
            .appendingPathComponent(machineName)
            .standardizedFileURL.resolvingSymlinksInPath().path
        guard firmwareMachines.insert(key).inserted else {
            throw VPhoneLaunchpadError(String(localized: "A CFW install or environment update is already running on this machine. Wait for it to finish, then try again."))
        }
        defer { firmwareMachines.remove(key) }

        let machineDir = URL(fileURLWithPath: libraryRoot, isDirectory: true)
            .appendingPathComponent(machineName, isDirectory: true).path
        let uid = getuid()
        let gid = getgid()
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let workDir = fm.temporaryDirectory.appendingPathComponent("vphone-cfw-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: workDir) }

            let logURL = workDir.appendingPathComponent("output.log")
            let rcURL = workDir.appendingPathComponent("exit.code")
            fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o644])
            fm.createFile(atPath: rcURL.path, contents: nil, attributes: [.posixPermissions: 0o644])

            func shQuote(_ value: String) -> String {
                "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
            }

            let argv = ([executable.path] + arguments).map(shQuote).joined(separator: " ")
            let shellCmd = "cd \(shQuote(machineDir)) && SUDO_UID=\(uid) SUDO_GID=\(gid) HOME=\(shQuote(home)) \(argv) > \(shQuote(logURL.path)) 2>&1; rc=$?; printf '%d' \"$rc\" > \(shQuote(rcURL.path)); exit 0"
            let escapedForAppleScript = shellCmd
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let script = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            let errPipe = Pipe()
            process.standardOutput = Pipe()
            process.standardError = errPipe

            let reader = try FileHandle(forReadingFrom: logURL)
            defer { try? reader.close() }

            try process.run()

            var splitter = VPhoneLaunchpadLineSplitter()
            while process.isRunning {
                if Task.isCancelled {
                    process.terminate()
                    break
                }
                if let chunk = try? reader.readToEnd(), !chunk.isEmpty {
                    splitter.feed(chunk, onLine)
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            process.waitUntilExit()
            if let tail = try? reader.readToEnd(), !tail.isEmpty {
                splitter.feed(tail, onLine)
            }
            splitter.flush(onLine)

            if Task.isCancelled {
                throw CancellationError()
            }

            if process.terminationStatus != 0 {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if errText.contains("-128") || errText.localizedCaseInsensitiveContains("cancel") {
                    throw VPhoneLaunchpadError("已取消管理员密码授权。")
                }
                throw VPhoneLaunchpadError("管理员授权执行失败。", detail: errText.isEmpty ? nil : errText)
            }

            let rcText = (try? String(contentsOf: rcURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let status = Int32(rcText) else {
                throw VPhoneLaunchpadError("未能读取自定义固件安装退出状态。")
            }
            return status
        }.value
    }

    // MARK: - XPC plumbing

    private func currentConnection() -> NSXPCConnection {
        if let connection {
            return connection
        }
        // XPC calls this and the error handlers below on its own queue. Without
        // @Sendable they would inherit the main actor, and Swift 6 traps when
        // they run there.
        let connection = makeConnection { @Sendable [weak self] in
            Task { @MainActor in self?.connection = nil }
        }
        self.connection = connection
        return connection
    }

    /// A resumed connection to the helper. Only a firmware operation's own
    /// connection takes a receiver, as only those requests stream output.
    private func makeConnection(
        receiver: VPhoneLaunchpadHelperReceiver? = nil,
        invalidationHandler: (@Sendable () -> Void)? = nil,
    ) -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: Self.label, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: VPhoneLaunchpadHelperProtocol.self)
        if let receiver {
            connection.exportedInterface = NSXPCInterface(with: VPhoneLaunchpadHelperClientProtocol.self)
            connection.exportedObject = receiver
        }
        if let helperRequirement {
            connection.setCodeSigningRequirement(helperRequirement)
        }
        connection.invalidationHandler = invalidationHandler
        connection.resume()
        return connection
    }

    /// One request whose reply carries a value, on `connection` or else the
    /// shared one.
    private func request<T: Sendable>(
        on connection: NSXPCConnection? = nil,
        _ body: (VPhoneLaunchpadHelperProtocol, @escaping @Sendable (Result<T, Error>) -> Void) -> Void,
    ) async throws -> T {
        let connection = connection ?? currentConnection()
        return try await withCheckedThrowingContinuation { continuation in
            let once = VPhoneLaunchpadResumeOnce(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                once.resume(.failure(error))
            }
            guard let helper = proxy as? VPhoneLaunchpadHelperProtocol else {
                once.resume(.failure(VPhoneLaunchpadError(String(localized: "Unable to connect to the helper. Quit and reopen the app, then try again."))))
                return
            }
            body(helper) { once.resume($0) }
        }
    }

    /// One request whose reply carries only an optional error.
    private func call(
        _ body: (VPhoneLaunchpadHelperProtocol, @escaping @Sendable (Error?) -> Void) -> Void,
    ) async throws {
        let _: Bool = try await request { proxy, done in
            body(proxy) { error in done(error.map { .failure($0) } ?? .success(true)) }
        }
    }

    private func withTimeout<T: Sendable>(
        seconds: Double,
        _ body: @escaping (VPhoneLaunchpadHelperProtocol, @escaping @Sendable (Result<T, Error>) -> Void) -> Void,
    ) async throws -> T {
        let connection = currentConnection()
        return try await withCheckedThrowingContinuation { continuation in
            let once = VPhoneLaunchpadResumeOnce(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                once.resume(.failure(error))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                once.resume(.failure(VPhoneLaunchpadError(String(localized: "The helper did not answer."))))
            }
            guard let helper = proxy as? VPhoneLaunchpadHelperProtocol else {
                once.resume(.failure(VPhoneLaunchpadError(String(localized: "Unable to connect to the helper. Quit and reopen the app, then try again."))))
                return
            }
            body(helper) { once.resume($0) }
        }
    }
}

// MARK: - Support

/// Resumes a continuation exactly once, whichever of reply, error handler or
/// timeout arrives first.
final nonisolated class VPhoneLaunchpadResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<T, Error>) {
        let pending: CheckedContinuation<T, Error>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }
}

/// The app's AuthorizationRef for the helper's privileged right, created once
/// and kept for the app's lifetime, so an administrator's approval lasts for
/// the right's timeout instead of being asked for on every call.
final nonisolated class VPhoneLaunchpadHelperAuthorizationSession: @unchecked Sendable {
    private let lock = NSLock()
    private var reference: AuthorizationRef?
    /// Runs prompts one at a time, off the main actor and the cooperative pool.
    private let queue = DispatchQueue(label: "com.vphone.launchpad.authorization")

    /// Obtains the privileged right, asking for an administrator when needed,
    /// and returns the AuthorizationExternalForm to send to the helper.
    func externalForm() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.authorize() })
            }
        }
    }

    private func authorize() throws -> Data {
        let reference = try lock.withLock {
            if let reference = self.reference {
                return reference
            }
            var created: AuthorizationRef?
            guard AuthorizationCreate(nil, nil, [], &created) == errAuthorizationSuccess, let created else {
                throw Self.failure
            }
            self.reference = created
            return created
        }
        let status = VPhoneLaunchpadHelperIdentity.privilegedRight.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                return AuthorizationCopyRights(
                    reference,
                    &rights,
                    nil,
                    [.interactionAllowed, .extendRights, .preAuthorize],
                    nil,
                )
            }
        }
        guard status == errAuthorizationSuccess else {
            if status == errAuthorizationCanceled {
                throw CancellationError()
            }
            throw Self.failure
        }
        return try Self.externalForm(of: reference)
    }

    private static func externalForm(of reference: AuthorizationRef) throws -> Data {
        var form = AuthorizationExternalForm()
        guard AuthorizationMakeExternalForm(reference, &form) == errAuthorizationSuccess else {
            throw failure
        }
        return withUnsafeBytes(of: form.bytes) { Data($0) }
    }

    private static var failure: VPhoneLaunchpadError {
        VPhoneLaunchpadError(
            String(localized: "Unable to Get Administrator Permission"),
            detail: String(localized: "Try again."),
        )
    }
}

/// Receives the output lines the helper streams back during one CFW install
/// or update, on that operation's own connection.
final nonisolated class VPhoneLaunchpadHelperReceiver: NSObject, VPhoneLaunchpadHelperClientProtocol, Sendable {
    private let handler: @Sendable (String) -> Void

    init(_ handler: @escaping @Sendable (String) -> Void) {
        self.handler = handler
    }

    func helperDidEmit(line: String) {
        handler(line)
    }

    /// XPC hands this over after every line sent before it, so replying is
    /// how the helper learns they have all been written.
    func helperDidFinishOutput(reply: @escaping @Sendable () -> Void) {
        reply()
    }
}

#if DEBUG
    extension VPhoneLaunchpadHelperClient {
        func applyPreview(_ state: State) {
            self.state = state
        }
    }
#endif
