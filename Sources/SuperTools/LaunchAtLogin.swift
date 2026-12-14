import AppKit
import CoreGraphics
import Foundation
import ServiceManagement
import SuperCapture

enum LaunchAtLoginStatus: Equatable {
    case enabled
    case disabled
    case requiresApproval
    case unavailable

    init(_ status: SMAppService.Status) {
        switch status {
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notRegistered: self = .disabled
        case .notFound: self = .unavailable
        @unknown default: self = .unavailable
        }
    }
}

enum LaunchAtLoginError: LocalizedError, Equatable {
    case appBundleRequired
    case requiresApproval
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .appBundleRequired:
            return "开机自启动仅支持已打包的 SuperTools.app。"
        case .requiresApproval:
            return "请在「系统设置 → 通用 → 登录项」中允许 SuperTools 开机启动。"
        case .operationFailed(let detail):
            return detail.isEmpty ? "无法更新开机自启动设置。" : "无法更新开机自启动设置：\(detail)"
        }
    }
}

/// Manages macOS Login Item registration through `SMAppService.mainApp`.
/// System Settings is the single source of truth so changes made outside the
/// app are reflected immediately instead of drifting from `settings.json`.
struct LaunchAtLoginController {
    let isAppBundle: () -> Bool
    let readStatus: () -> LaunchAtLoginStatus
    let register: () throws -> Void
    let unregister: () throws -> Void
    let openSettings: () -> Void

    static var live: LaunchAtLoginController {
        LaunchAtLoginController(
            isAppBundle: { Bundle.main.bundleURL.pathExtension == "app" },
            readStatus: { LaunchAtLoginStatus(SMAppService.mainApp.status) },
            register: { try SMAppService.mainApp.register() },
            unregister: { try SMAppService.mainApp.unregister() },
            openSettings: { SMAppService.openSystemSettingsLoginItems() }
        )
    }

    var status: LaunchAtLoginStatus {
        guard isAppBundle() else { return .unavailable }
        return readStatus()
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) throws -> LaunchAtLoginStatus {
        guard isAppBundle() else { throw LaunchAtLoginError.appBundleRequired }
        if enabled {
            let current = readStatus()
            if current == .enabled { return .enabled }
            if current == .requiresApproval {
                openSettings()
                throw LaunchAtLoginError.requiresApproval
            }
            do {
                try register()
            } catch {
                if readStatus() == .requiresApproval {
                    openSettings()
                    throw LaunchAtLoginError.requiresApproval
                }
                throw LaunchAtLoginError.operationFailed(error.localizedDescription)
            }
            let after = readStatus()
            if after == .requiresApproval {
                openSettings()
                throw LaunchAtLoginError.requiresApproval
            }
            guard after == .enabled else { throw LaunchAtLoginError.operationFailed("") }
            return .enabled
        } else {
            let current = readStatus()
            if current == .disabled { return .disabled }
            do {
                try unregister()
            } catch {
                if readStatus() == .disabled { return .disabled }
                throw LaunchAtLoginError.operationFailed(error.localizedDescription)
            }
            return readStatus()
        }
    }
}

/// Runs once on the first standalone launch of the packaged `.app` to register
/// Launch at Login and request Screen Recording & Accessibility permissions.
/// Subsequent launches, `--hosted` sessions, unit tests, and non-bundle runs
/// skip it so the user is never prompted repeatedly.
@MainActor
struct InitialPermissionsSetup {
    static let completedKey = "initialPermissionsRequested"

    struct Result: Equatable {
        let skipped: Bool
        let attemptedLaunchAtLogin: Bool
        let requestedScreenRecording: Bool
        let requestedAccessibility: Bool
    }

    let isHosted: () -> Bool
    let isRunningTests: () -> Bool
    let isAppBundle: () -> Bool
    let isCompleted: () -> Bool
    let markCompleted: () -> Void
    let activateApp: () -> Void
    let hasScreenRecordingAccess: () -> Bool
    let requestScreenRecordingAccess: () -> Bool
    let hasAccessibilityAccess: () -> Bool
    let requestAccessibilityAccess: () -> Void
    let enableLaunchAtLogin: () throws -> LaunchAtLoginStatus
    let onFinish: () -> Void

    static func detectTestEnvironment(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        processName: String = ProcessInfo.processInfo.processName,
        hasXCTestClass: Bool = NSClassFromString("XCTestCase") != nil
    ) -> Bool {
        if hasXCTestClass { return true }
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["SWIFT_TESTING_ENABLED"] != nil {
            return true
        }
        let lower = processName.lowercased()
        return lower.contains("xctest") || lower.contains("testing-helper")
    }

    static func live(
        isHosted: @escaping () -> Bool,
        launchAtLogin: LaunchAtLoginController,
        defaults: UserDefaults = .standard,
        onFinish: @escaping () -> Void = {}
    ) -> InitialPermissionsSetup {
        InitialPermissionsSetup(
            isHosted: isHosted,
            isRunningTests: { detectTestEnvironment() },
            isAppBundle: launchAtLogin.isAppBundle,
            isCompleted: { defaults.bool(forKey: completedKey) },
            markCompleted: { defaults.set(true, forKey: completedKey) },
            activateApp: { NSApp.activate(ignoringOtherApps: true) },
            hasScreenRecordingAccess: { CGPreflightScreenCaptureAccess() },
            requestScreenRecordingAccess: { CGRequestScreenCaptureAccess() },
            hasAccessibilityAccess: { PasteSynthesizer.isTrusted },
            requestAccessibilityAccess: { PasteSynthesizer.requestPermission() },
            enableLaunchAtLogin: { try launchAtLogin.setEnabled(true) },
            onFinish: onFinish
        )
    }

    @discardableResult
    func runIfNeeded() -> Result {
        guard !isHosted(), !isRunningTests(), isAppBundle(), !isCompleted() else {
            return Result(skipped: true, attemptedLaunchAtLogin: false,
                          requestedScreenRecording: false, requestedAccessibility: false)
        }
        // Persist completion before triggering TCC prompts: granting Screen Recording
        // can immediately quit & relaunch the app, and the relaunched instance must
        // not repeat the first-launch prompts or re-register Launch at Login.
        markCompleted()

        do {
            let status = try enableLaunchAtLogin()
            Diagnostics.log("onboarding: launchAtLogin status=\(status)")
        } catch {
            Diagnostics.log("onboarding: launchAtLogin skipped/deferred — \(error.localizedDescription)")
        }

        let needsScreenRecording = !hasScreenRecordingAccess()
        let needsAccessibility = !hasAccessibilityAccess()
        if needsScreenRecording || needsAccessibility {
            activateApp()
        }
        if needsScreenRecording {
            let granted = requestScreenRecordingAccess()
            Diagnostics.log("onboarding: screenRecording requested granted=\(granted)")
        }
        if needsAccessibility {
            requestAccessibilityAccess()
            Diagnostics.log("onboarding: accessibility requested")
        }
        onFinish()
        return Result(skipped: false,
                      attemptedLaunchAtLogin: true,
                      requestedScreenRecording: needsScreenRecording,
                      requestedAccessibility: needsAccessibility)
    }
}
