// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import ApplicationServices
import AVFoundation
import Combine
import CoreAudio
import CoreAudioTapCompat
import CoreGraphics
import EventKit
import ScreenCaptureKit
import UserNotifications

/// Central place to check, request and watch the TCC permissions the app uses.
/// A privacy list only shows apps that have already asked, so every trip to
/// System Settings asks first and opens the page after that request is recorded.
final class Permissions: ObservableObject {
    static let shared = Permissions()

    @Published private(set) var accessibility = false
    @Published private(set) var screenRecording = false
    /// Optional — only used to make the uninstaller's scan more thorough by
    /// reaching protected locations. There is no API prompt for it; the user
    /// grants it in System Settings.
    @Published private(set) var fullDiskAccess = false
    /// Refreshed inside refresh() only (launch and activation); notifications
    /// have no cheap poll and the portal calls refresh() when it appears.
    @Published private(set) var notifications: NotificationPermissionState = .unknown
    /// Camera access for the preview mirror. The status read is free, so it
    /// rides the same refresh() moments as the rest.
    @Published private(set) var camera: CameraPermissionState = .unknown
    @Published private(set) var calendarAccess = EKEventStore.authorizationStatus(for: .event)
    @Published private(set) var requestingCalendar = false
    @Published private(set) var calendarRequestFailed = false
    private var calendarPermissionResolution: TimeInterval?

    var keepsCalendarPrompt: Bool {
        NotchSupport.keepsPermissionSurface(requesting: requestingCalendar,
                                            resolvedAt: calendarPermissionResolution,
                                            now: ProcessInfo.processInfo.systemUptime)
    }
    /// Optional microphone access, used only while a recording that asked for
    /// it is active.
    @Published private(set) var microphone: MicrophonePermissionState = .unknown

    enum NotificationPermissionState {
        case granted, denied, undetermined, unknown
    }

    enum CameraPermissionState {
        case granted, denied, undetermined, unknown
    }

    enum MicrophonePermissionState {
        case granted, denied, undetermined, unknown
    }

    private var revealGeneration = 0
    private var activePermissionTimer: Timer?
    private var activationObserver: NSObjectProtocol?
    private var defaultsObserver: NSObjectProtocol?
    private var permissionSurfaceDemands: Set<UUID> = []
    private var currentPollInterval: TimeInterval?

    private init() {
        refresh()
        // Watch Accessibility and Screen Recording only while a running
        // feature or visible permission surface can use the result. One-shot
        // tools refresh when invoked, so their mere availability must not keep
        // a timer alive in the background.
        // Full Disk Access is deliberately NOT polled here: it can only change
        // across a relaunch (a running process never gains or is meant to lose
        // it mid-session), and probing it touches protected paths, so polling it
        // would just be repeated denied accesses for no gain.
        scheduleActivePermissionPolling()
        // Re-check everything the instant the user returns from System Settings
        // (e.g. after relaunching for Full Disk Access), so the state reflects
        // immediately instead of waiting for the next poll.
        activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
            self?.scheduleActivePermissionPolling()
        }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in
            self?.scheduleActivePermissionPolling()
        }
    }

    deinit {
        activePermissionTimer?.invalidate()
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    private var desiredPollInterval: TimeInterval? {
        let accessibilityIsNeeded = AppFeature.activeFeatures(using: .accessibility)
            .contains { $0.monitorsPermissionChanges }
        let screenRecordingIsNeeded = AppFeature.activeFeatures(using: .screenRecording)
            .contains { $0.monitorsPermissionChanges }
        return PermissionPollingSupport.interval(
            visibleSurfaceCount: permissionSurfaceDemands.count,
            accessibilityIsNeeded: accessibilityIsNeeded,
            screenRecordingIsNeeded: screenRecordingIsNeeded,
            accessibilityIsGranted: accessibility,
            screenRecordingIsGranted: screenRecording)
    }

    private func scheduleActivePermissionPolling() {
        let interval = desiredPollInterval
        guard interval != currentPollInterval else { return }
        currentPollInterval = interval
        activePermissionTimer?.invalidate()
        activePermissionTimer = nil
        guard let interval else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.refreshActivePermissions()
        }
        timer.tolerance = interval * 0.4
        RunLoop.main.add(timer, forMode: .common)
        activePermissionTimer = timer
    }

    /// Visible permission UI owns a stable demand identifier so repeated
    /// SwiftUI appearances cannot accidentally leave an unbalanced timer.
    func setActivePermissionSurface(_ id: UUID, visible: Bool) {
        if visible {
            permissionSurfaceDemands.insert(id)
            refreshActivePermissions()
        } else {
            permissionSurfaceDemands.remove(id)
        }
        scheduleActivePermissionPolling()
    }

    /// Full refresh including Full Disk Access. Runs at launch and on activation.
    func refresh() {
        refreshActivePermissions()
        refreshNotificationPermission()
        refreshCameraPermission()
        calendarAccess = EKEventStore.authorizationStatus(for: .event)
        refreshMicrophonePermission()
        // Checking Full Disk Access means asking the system about protected
        // folders, and every refused answer costs time. Doing that where the
        // app is starting up holds back the menu bar icon, so it moves off
        // and reports back.
        DispatchQueue.global(qos: .utility).async {
            let granted = Self.probeFullDiskAccess()
            DispatchQueue.main.async {
                if self.fullDiskAccess != granted { self.fullDiskAccess = granted }
            }
        }
    }

    private func refreshCameraPermission() {
        let state: CameraPermissionState
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: state = .granted
        case .denied, .restricted: state = .denied
        case .notDetermined: state = .undetermined
        @unknown default: state = .unknown
        }
        DispatchQueue.main.async {
            if self.camera != state { self.camera = state }
        }
    }

    private func refreshMicrophonePermission() {
        let state: MicrophonePermissionState
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: state = .granted
        case .denied, .restricted: state = .denied
        case .notDetermined: state = .undetermined
        @unknown default: state = .unknown
        }
        DispatchQueue.main.async {
            if self.microphone != state { self.microphone = state }
        }
    }

    private func refreshNotificationPermission() {
        // Asking the system for the notification centre ends the process
        // outright when it cannot resolve this app, which is what happens
        // when the bundle is replaced or moved out from under a running copy.
        // An update does exactly that, so reporting nothing beats dying.
        guard Bundle.main.bundleIdentifier != nil,
              FileManager.default.fileExists(atPath: Bundle.main.bundlePath) else {
            if notifications != .unknown { notifications = .unknown }
            return
        }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let state: NotificationPermissionState
            switch settings.authorizationStatus {
            case .authorized, .provisional: state = .granted
            case .denied: state = .denied
            case .notDetermined: state = .undetermined
            @unknown default: state = .unknown
            }
            DispatchQueue.main.async {
                if self?.notifications != state { self?.notifications = state }
            }
        }
    }

    /// Accessibility and Screen Recording only — free, side-effect-free checks
    /// suitable for frequent polling.
    private func refreshActivePermissions() {
        let ax = AXIsProcessTrusted()
        let sr = CGPreflightScreenCaptureAccess()
        DispatchQueue.main.async {
            if self.accessibility != ax { self.accessibility = ax }
            if self.screenRecording != sr { self.screenRecording = sr }
            // A flip can change which cadence applies (e.g. the last grant
            // landed while the app was in the background).
            self.scheduleActivePermissionPolling()
        }
    }

    /// Protected directories safe to use both as access probes and as
    /// registration attempts. Request-only paths stay separate because every
    /// entry here must remain a reliable signal that access was granted.
    private static let fdaGatedDirectories = [
        "Library/Safari",
        "Library/Mail",
        "Library/Messages",
        "Library/Cookies",
        "Library/Suggestions",
        "Library/Application Support/MobileSync",
    ]

    /// Detects Full Disk Access without a prompt. Reading the TCC database is the
    /// classic signal, but that file is absent on some macOS versions (so a
    /// missing file would read as "no access" forever, even once granted). The
    /// dependable fallback is to list a protected directory that exists: that
    /// listing is denied without Full Disk Access and succeeds with it.
    private static func probeFullDiskAccess() -> Bool {
        let home = NSHomeDirectory()
        let fm = FileManager.default

        // Preferred when present: the TCC database is readable only with access.
        let tccDB = (home as NSString)
            .appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db")
        if let handle = FileHandle(forReadingAtPath: tccDB) {
            let ok = (try? handle.read(upToCount: 1)) != nil
            try? handle.close()
            if ok { return true }
        }

        // Works on every version: each of these is gated by Full Disk Access, so
        // a successful listing (even of an empty directory) means it is granted.
        let gatedDirs = fdaGatedDirectories.map { (home as NSString).appendingPathComponent($0) }
        return gatedDirs.contains { (try? fm.contentsOfDirectory(atPath: $0)) != nil }
    }

    /// Shows the system Accessibility prompt (once per TCC reset) and floats
    /// the little guide card for the System Settings round trip.
    func requestAccessibility() {
        registerAccessibility()
        refreshActivePermissions()
        if !AXIsProcessTrusted() {
            PermissionGuideOverlay.shared.show(for: .accessibility)
        }
    }

    /// Asks Screen Recording in the way the system list actually records, and
    /// floats the guide card. `CGRequestScreenCaptureAccess` alone does not
    /// put a new install on that list.
    func requestScreenRecording() {
        registerScreenRecording { [weak self] in
            self?.refreshActivePermissions()
        }
        if !CGPreflightScreenCaptureAccess() {
            PermissionGuideOverlay.shared.show(for: .screenRecording)
        }
    }

    /// Drops this app's entry from the list and asks again. The entry macOS
    /// keeps is bound to the app's code signature, so a copy signed
    /// differently (a local build, an update signed another way) finds the
    /// switch on and the permission gone; nothing short of removing the entry
    /// makes the system ask afresh. `tccutil` does that for the calling
    /// user's own entries with no privilege, and is the command Apple
    /// documents for the purpose.
    func startOver(_ kind: PermissionKind) {
        guard kind == .accessibility || kind == .screenRecording,
              let bundleID = Bundle.main.bundleIdentifier else { return }
        let service = kind == .accessibility ? "Accessibility" : "ScreenCapture"
        // Off the main thread through the bounded runner, like
        // `SelfUninstall.resetTCC`: a stuck tccutil must not hang the UI. The
        // hop back also lets the button's click finish before the card that
        // holds the button is rebuilt by the new request.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = Shell.run("/usr/bin/tccutil", ["reset", service, bundleID])
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshActivePermissions()
                if kind == .accessibility { self.requestAccessibility() } else { self.requestScreenRecording() }
            }
        }
    }

    func openAccessibilitySettings() {
        reveal(pane: "Privacy_Accessibility") { done in
            self.registerAccessibility()
            done()
        }
    }

    func openScreenRecordingSettings() {
        reveal(pane: "Privacy_ScreenCapture") { done in
            self.registerScreenRecording(done)
        }
    }

    func openFullDiskAccessSettings() {
        reveal(pane: "Privacy_AllFiles", register: registerFullDiskAccess)
    }

    func openFilesAndFoldersSettings() {
        reveal(pane: "Privacy_FilesAndFolders", register: registerFilesAndFolders)
    }

    /// Full Disk Access has no prompt. Touching a protected location is what
    /// makes this app show up, toggled off. If it still does not appear, the
    /// list's "+" button can add it.
    func requestFullDiskAccess() {
        openFullDiskAccessSettings()
    }

    /// Touching a protected location is what makes this app show up, toggled off.
    private func registerFullDiskAccess(_ done: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let home = NSHomeDirectory()
            let fm = FileManager.default
            let tccDB = (home as NSString)
                .appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db")
            _ = try? Data(contentsOf: URL(fileURLWithPath: tccDB), options: .mappedIfSafe)
            if let handle = FileHandle(forReadingAtPath: tccDB) {
                _ = try? handle.read(upToCount: 1)
                try? handle.close()
            }
            let dirs = (["Library/Application Support/com.apple.TCC"] + Self.fdaGatedDirectories)
                .map { (home as NSString).appendingPathComponent($0) }
            for path in dirs { _ = try? fm.contentsOfDirectory(atPath: path) }
            DispatchQueue.main.async(execute: done)
        }
    }

    /// Listing the protected home folders is the request the Files & Folders
    /// list records. The folders are not modified.
    private func registerFilesAndFolders(_ done: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let home = FileManager.default.homeDirectoryForCurrentUser
            for name in ["Desktop", "Documents", "Downloads"] {
                _ = try? FileManager.default.contentsOfDirectory(
                    at: home.appendingPathComponent(name),
                    includingPropertiesForKeys: nil)
            }
            DispatchQueue.main.async(execute: done)
        }
    }

    /// Reading calendar events requires full access even though the app never writes them.
    func requestCalendar() {
        requestCalendarAccess(then: nil)
    }

    private func requestCalendarAccess(then completion: (() -> Void)?) {
        guard !requestingCalendar else {
            completion?()
            return
        }
        requestingCalendar = true
        calendarRequestFailed = false
        let store = EKEventStore()
        store.requestFullAccessToEvents { [weak self, store] _, error in
            _ = store
            DispatchQueue.main.async {
                self?.calendarPermissionResolution = ProcessInfo.processInfo.systemUptime
                self?.requestingCalendar = false
                let status = EKEventStore.authorizationStatus(for: .event)
                self?.calendarRequestFailed = NotchCalendarSupport.requestFailed(status: status, hasError: error != nil)
                self?.calendarAccess = status
                completion?()
            }
        }
    }

    func openCalendarSettings() {
        reveal(pane: "Privacy_Calendars") { done in
            let status = EKEventStore.authorizationStatus(for: .event)
            guard status == .notDetermined || status == .writeOnly else {
                done()
                return
            }
            self.requestCalendarAccess(then: done)
        }
    }

    func requestCamera() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    func requestMicrophone(completion: ((Bool) -> Void)? = nil) {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                self?.microphone = granted ? .granted : .denied
                completion?(granted)
            }
        }
    }

    func openCameraSettings() {
        reveal(pane: "Privacy_Camera") { done in
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.refresh()
                    done()
                }
            }
        }
    }

    func openMicrophoneSettings() {
        reveal(pane: "Privacy_Microphone") { done in
            self.requestMicrophone { _ in done() }
        }
    }

    func openNotificationSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
        reveal(url: url) { done in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] _, _ in
                DispatchQueue.main.async {
                    self?.refresh()
                    done()
                }
            }
        }
    }

    func openAutomationSettings() {
        reveal(pane: "Privacy_Automation", register: registerAutomation)
    }

    func openAudioCaptureSettings() {
        reveal(pane: "Privacy_AudioCapture", register: registerAudioCapture)
    }

    func openAppManagementSettings() {
        let pane = URL(string:
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AppBundles")!
        let fallback = URL(string: "x-apple.systempreferences:com.apple.preference.security")!
        reveal(url: pane, fallback: fallback, register: registerAppManagement)
    }

    /// The system list only shows apps that have already asked. A second call
    /// while one is in flight replaces it, so a prompt followed by "Open
    /// System Settings" still opens the page once.
    private func reveal(pane: String, register: (@escaping () -> Void) -> Void) {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        reveal(url: url, register: register)
    }

    private func reveal(url: URL, fallback: URL? = nil, register: (@escaping () -> Void) -> Void) {
        revealGeneration += 1
        let generation = revealGeneration
        register { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                guard let self, self.revealGeneration == generation else { return }
                if NSWorkspace.shared.open(url) { return }
                if let fallback { NSWorkspace.shared.open(fallback) }
            }
        }
    }

    private func registerAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    /// Screen Capture Kit's content listing is what macOS records for the
    /// Screen Recording list. The older request call stays, because some
    /// systems still show its prompt, but it is not enough on its own.
    private func registerScreenRecording(_ done: @escaping () -> Void) {
        let finish = CompletionBox(done)
        CGRequestScreenCaptureAccess()
        Task {
            _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            finish.call()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { finish.call() }
    }

    /// Asking Finder is enough to place this app in the Automation list.
    /// Playback asks again for the player that is actually running.
    private func registerAutomation(_ done: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var descriptor = AEAddressDesc()
            let bundleID = AutomationTarget.finder.rawValue
            let created = bundleID.withCString { pointer in
                AECreateDesc(typeApplicationBundleID, pointer, bundleID.utf8.count, &descriptor)
            }
            if created == noErr {
                AEDeterminePermissionToAutomateTarget(&descriptor, typeWildCard, typeWildCard, true)
                AEDisposeDesc(&descriptor)
            }
            DispatchQueue.main.async(execute: done)
        }
    }

    /// Creating a private tap is the request the App Audio list records. The
    /// tap is removed immediately, granted or not.
    private func registerAudioCapture(_ done: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            if #available(macOS 14.4, *) {
                var tap = AudioObjectID(0)
                if createPrivateAudioTap(.stereoGlobalExcluding,
                                         processes: [],
                                         deviceUID: nil,
                                         name: "Krio",
                                         muteBehavior: .unmuted,
                                         id: &tap) != nil,
                   tap != 0 {
                    AudioHardwareDestroyProcessTap(tap)
                }
            }
            DispatchQueue.main.async(execute: done)
        }
    }

    /// Removing a file that is not there still counts as an attempt to change
    /// another app, which is what puts this app on the App Management list.
    private func registerAppManagement(_ done: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let applications = URL(fileURLWithPath: "/Applications")
            let apps = (try? FileManager.default.contentsOfDirectory(
                at: applications, includingPropertiesForKeys: nil)) ?? []
            if let other = apps.first(where: {
                $0.pathExtension == "app" && $0.lastPathComponent != "Krio.app"
            }) {
                let missing = other.appendingPathComponent("Contents/.krio-permission-probe")
                try? FileManager.default.removeItem(at: missing)
            }
            DispatchQueue.main.async(execute: done)
        }
    }

    // MARK: - Automation (Apple Events)

    enum AutomationTarget: String, CaseIterable {
        case finder = "com.apple.finder"
    }

    enum AutomationStatus {
        case granted, denied, undetermined, notDeterminable
    }

    /// Never prompts (askUserIfNeeded false). A target that is not running
    /// cannot be checked and reads as notDeterminable. Call off the main
    /// thread; the check can block briefly.
    static func automationStatus(for target: AutomationTarget) -> AutomationStatus {
        var descriptor = AEAddressDesc()
        let bundleID = target.rawValue
        let created = bundleID.withCString { pointer in
            AECreateDesc(typeApplicationBundleID, pointer, bundleID.utf8.count, &descriptor)
        }
        guard created == noErr else { return .notDeterminable }
        defer { AEDisposeDesc(&descriptor) }
        switch AEDeterminePermissionToAutomateTarget(&descriptor, typeWildCard, typeWildCard, false) {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .undetermined
        default: return .notDeterminable
        }
    }
}

/// Runs its body once, from whichever of the request callback and the timeout arrives first.
private final class CompletionBox {
    private var body: (() -> Void)?
    private let lock = NSLock()

    init(_ body: @escaping () -> Void) {
        self.body = body
    }

    func call() {
        lock.lock()
        let action = body
        body = nil
        lock.unlock()
        guard let action else { return }
        if Thread.isMainThread {
            action()
        } else {
            DispatchQueue.main.async(execute: action)
        }
    }
}
