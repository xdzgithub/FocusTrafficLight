import AppKit
import ApplicationServices
import CoreGraphics

/// A single user-initiated window close/minimize action.
struct FocusTriggerContext {
    enum Kind: String {
        case closeWindow = "Cmd+W"
        case minimizeWindow = "Cmd+M"
        /// `Cmd+H`: the frontmost app hides itself. macOS performs the hide but
        /// no longer moves focus to the next window, so it is handled like the
        /// other user actions. Decided from the app's window count, like the
        /// hide notification it also produces.
        case hideApp = "Cmd+H"
        case closeButton = "Close Button"
        case minimizeButton = "Minimize Button"
        /// `kAXApplicationHiddenNotification`: the app hid itself.
        case windowHidden = "Window Hidden"
        /// `kAXUIElementDestroyedNotification`: some element of the app was
        /// destroyed. It is not necessarily a *window* — apps also destroy child
        /// elements (Chrome and Tencent Meeting emit this for DOM/internal
        /// elements), and the delivered element is already invalid, so it cannot
        /// be inspected to tell the difference. Kept separate from `windowHidden`
        /// because that ambiguity makes it worth giving up on faster.
        case elementDestroyed = "Element Destroyed"

        /// Decided from the app's accessibility window count.
        var isAppHideLike: Bool {
            self == .hideApp || self == .windowHidden || self == .elementDestroyed
        }
    }

    let kind: Kind
    let sourcePID: pid_t
    let targetWindowID: Int?
}

/// V5 event source: keyboard shortcuts, traffic light clicks, and app-hide
/// notifications from apps with their own hide shortcuts (WeChat, QQ, Feishu...).
///
/// Explicit user actions can schedule focus recovery:
///   - Cmd+W closes a window
///   - Cmd+M minimizes a window
///   - Cmd+H hides the frontmost app
///   - a real mouse click on the red close / yellow minimize button
///   - a frontmost app hides itself or removes all of its traffic-light
///     windows through an app-specific shortcut
///
/// macOS 27 notes: the private `AXCGWindowID` attribute no longer exists, so an
/// accessibility element can no longer be mapped back to its `CGWindowID`. The
/// target window is now identified through `WindowOrderService` instead, and the
/// Finder desktop / Quick Look filter uses geometry rather than window titles
/// (titles require Screen Recording and read as empty without it).
final class FocusEventMonitor {

    /// System helper apps that open a transient progress window and quit.
    /// Their window destruction is not a user hide action and must be left to
    /// macOS, otherwise recovery can pull focus back to the previous app.
    private static let transientSystemBundleIdentifiers: Set<String> = [
        "com.apple.archiveutility",
        "com.apple.DiskImageMounter"
    ]

    /// Chromium browsers destroy accessibility elements for DOM and internal
    /// changes constantly — notably while a video is playing in full screen.
    /// `kAXUIElementDestroyedNotification` then arrives in bursts, and the
    /// element itself is already invalid, so the only remaining test is the
    /// app's accessibility window count. Chasing that count during playback
    /// sometimes catches a transient zero (measured on Edge and Chrome on
    /// macOS 27.2.1) and recovery focuses another app, which also leaves the
    /// video's full-screen Space. These apps do not hide themselves through an
    /// element-destroyed notification, so the notification is simply not
    /// observed for them. Real closes still come from Cmd+W, the close button,
    /// and `kAXApplicationHiddenNotification` (which is observed).
    private static let elementDestroyedNoiseBundleIdentifiers: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "com.google.Chrome.canary",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.Beta",
        "com.microsoft.edgemac.Dev",
        "com.microsoft.edgemac.Canary",
        "org.chromium.Chromium",
        "com.brave.Browser",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "company.thebrowser.Browser"
    ]

    private struct TrafficLightHit {
        let kind: FocusTriggerContext.Kind
        let pid: pid_t
        let windowID: Int?
    }

    private var globalEventMonitor: Any?
    private var mouseEventTap: CFMachPort?
    private var mouseTapRunLoop: CFRunLoop?
    private var mouseTapContext: UnsafeMutableRawPointer?
    private var mouseTapThread: Thread?
    private var isMonitoring = false

    private var observers: [pid_t: (observer: AXObserver, runLoopSource: CFRunLoopSource, retainedSelf: UnsafeMutableRawPointer)] = [:]
    private var lastCmdHAt: TimeInterval = 0

    private let debounceInterval: TimeInterval = 0.2
    private var lastTriggerAt: TimeInterval = 0

    private let windowOrder = WindowOrderService()

    /// Called shortly after the user closes/minimizes a window.
    var onFocusCheckNeeded: ((FocusTriggerContext) -> Void)?

    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            self?.handleKeyDown(event)
        }

        startMouseEventTap()
        observeRunningApplications()

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(applicationDidLaunch(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(applicationDidTerminate(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )

        AppLogger.notice("Focus event sources started (Cmd+W / Cmd+M / traffic lights / app hide)")
    }

    func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false

        NSWorkspace.shared.notificationCenter.removeObserver(self)
        removeAllObservers()
        stopMouseEventTap()

        if let monitor = globalEventMonitor {
            NSEvent.removeMonitor(monitor)
            globalEventMonitor = nil
        }
    }

    // MARK: - Keyboard Events

    private func handleKeyDown(_ event: NSEvent) {
        guard event.modifierFlags.contains(.command), !event.isARepeat else { return }

        // Cmd+H is remembered so the app-hide notification it also produces is
        // not treated as a second, separate trigger.
        if event.keyCode == 4 {
            lastCmdHAt = Date().timeIntervalSince1970
        }

        let kind: FocusTriggerContext.Kind
        switch event.keyCode {
        case 4: kind = .hideApp
        case 13: kind = .closeWindow
        case 46: kind = .minimizeWindow
        default: return
        }

        guard canTriggerNow() else { return }

        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let snapshot = windowOrder.takeSnapshot()
        // The key event's window number is the window being closed/minimized.
        // Synthetic and replayed events can carry a stale or foreign number, so
        // only trust it when it really belongs to the frontmost app; otherwise
        // fall back to that app's frontmost window. A hide has no single window —
        // the whole window set goes away — so it is left unknown and decided
        // from that app's window count instead.
        let windowID: Int?
        if kind.isAppHideLike {
            windowID = nil
        } else if event.windowNumber != 0, snapshot.ownerPID(ofWindowID: event.windowNumber) == pid {
            windowID = event.windowNumber
        } else {
            windowID = snapshot.topmostWindow(ownerPID: pid)?.windowID
        }

        schedule(
            FocusTriggerContext(
                kind: kind,
                sourcePID: pid,
                targetWindowID: windowID
            )
        )
    }

    // MARK: - Mouse Events (Traffic Light Clicks)

    private func startMouseEventTap() {
        guard mouseEventTap == nil else { return }

        AppLogger.notice(
            "Mouse tap setup: AX trusted=\(AXIsProcessTrusted()) tapExists=\(mouseEventTap != nil)"
        )

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard type == .leftMouseDown,
                  let refcon = refcon else {
                return Unmanaged.passUnretained(event)
            }

            let monitor = Unmanaged<FocusEventMonitor>.fromOpaque(refcon).takeUnretainedValue()
            monitor.handleMouseDown(at: event.location)
            return Unmanaged.passUnretained(event)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(1 << CGEventType.leftMouseDown.rawValue),
            callback: callback,
            userInfo: selfPtr
        ) else {
            AppLogger.notice("Traffic light mouse tap unavailable (Accessibility or Input Monitoring permission needed)")
            return
        }
        AppLogger.notice("Traffic light mouse tap created")

        let tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        mouseEventTap = tap
        mouseTapContext = selfPtr

        mouseTapThread = Thread { [weak self] in
            let runLoop = CFRunLoopGetCurrent()
            self?.mouseTapRunLoop = runLoop
            CFRunLoopAddSource(runLoop, tapSource, .defaultMode)
            CFRunLoopRun()
            CFRunLoopRemoveSource(runLoop, tapSource, .defaultMode)
            self?.mouseTapRunLoop = nil
        }
        mouseTapThread?.name = "FocusTrafficLight.MouseTap"
        mouseTapThread?.start()
        AppLogger.debug("Traffic light mouse tap thread starting")
    }

    private func stopMouseEventTap() {
        if let tap = mouseEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            mouseEventTap = nil
        }
        if let runLoop = mouseTapRunLoop {
            CFRunLoopStop(runLoop)
        }
        if let context = mouseTapContext {
            _ = Unmanaged<FocusEventMonitor>.fromOpaque(context)
            mouseTapContext = nil
        }
    }

    private func handleMouseDown(at point: CGPoint) {
        DispatchQueue.main.async { [weak self] in
            self?.handleMouseDownOnMain(at: point)
        }
    }

    private func handleMouseDownOnMain(at point: CGPoint) {
        guard let hit = trafficLightHit(at: point) else {
            AppLogger.debug("Mouse down at \(Int(point.x)),\(Int(point.y)) did not hit a traffic light")
            return
        }
        guard canTriggerNow() else { return }

        AppLogger.notice(
            "Traffic light clicked: \(hit.kind.rawValue) PID=\(hit.pid) (\(NSRunningApplication(processIdentifier: hit.pid)?.localizedName ?? "?"))"
        )

        schedule(
            FocusTriggerContext(
                kind: hit.kind,
                sourcePID: hit.pid,
                targetWindowID: hit.windowID
            )
        )
    }

    /// Returns the close/minimize button under the click point, if any.
    ///
    /// AX exposes traffic lights as `AXCloseButton` / `AXMinimizeButton`
    /// children of the window. Some apps wrap them one level deep, so walk up
    /// a few parents before giving up. This never falls back to generic
    /// `AXButton` hits, keeping clicks inside web content and custom UI inert.
    private func trafficLightHit(at point: CGPoint) -> TrafficLightHit? {
        let systemWide = AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success,
              let hitElement = hit else {
            return nil
        }

        var element = hitElement
        for _ in 0..<4 {
            if let kind = trafficLightKind(of: element) {
                var pid: pid_t = 0
                guard AXUIElementGetPid(element, &pid) == .success,
                      pid != 0,
                      pid != ProcessInfo.processInfo.processIdentifier else {
                    return nil
                }
                return TrafficLightHit(
                    kind: kind,
                    pid: pid,
                    windowID: enclosingWindowID(of: element)
                )
            }

            guard let parent = AXGeometry.parent(of: element) else { break }
            element = parent
        }

        return nil
    }

    /// Walks up from a traffic light button to its window and resolves that
    /// window's `CGWindowID` by frame.
    private func enclosingWindowID(of element: AXUIElement) -> Int? {
        var current: AXUIElement? = element
        for _ in 0..<8 {
            guard let candidate = current else { return nil }
            if (AXGeometry.attribute(of: candidate, key: kAXRoleAttribute as CFString) as? String) == kAXWindowRole as String {
                return windowID(of: candidate)
            }
            current = AXGeometry.parent(of: candidate)
        }
        return nil
    }

    private func trafficLightKind(of element: AXUIElement) -> FocusTriggerContext.Kind? {
        let subrole = AXGeometry.attribute(of: element, key: kAXSubroleAttribute as CFString) as? String
        let role = AXGeometry.attribute(of: element, key: kAXRoleAttribute as CFString) as? String

        if subrole == kAXCloseButtonSubrole as String || role == kAXCloseButtonAttribute as String {
            return .closeButton
        }
        if subrole == kAXMinimizeButtonSubrole as String || role == kAXMinimizeButtonAttribute as String {
            return .minimizeButton
        }
        return nil
    }

    private func windowID(of element: AXUIElement) -> Int? {
        guard let frame = AXGeometry.frame(of: element) else { return nil }
        return windowOrder.takeSnapshot().windowID(matchingFrame: frame)
    }

    /// Returns true when a Finder destroy/minimize notification should be
    /// suppressed as desktop / Quick Look noise.
    ///
    /// A destroyed element cannot be inspected — reading its subrole or frame
    /// fails — so the destroyed element itself is useless as evidence. The app
    /// element is still readable, and Finder reports the desktop as a window in
    /// that list, so the discriminator is whether any *standard* Finder window
    /// exists. If none does, only the desktop was involved and nothing real was
    /// closed.
    ///
    /// Genuine Finder close/minimize is still recovered through the Cmd+W /
    /// Cmd+M and traffic-light-click triggers, which do not depend on this path.
    private func isFinderDesktopNoise(pid: pid_t) -> Bool {
        guard let appElement = AXUIElementCreateApplication(pid) as AXUIElement?,
              let windows = AXGeometry.attribute(of: appElement, key: kAXWindowsAttribute as CFString) as? [AXUIElement] else {
            return true
        }
        let hasStandardWindow = windows.contains {
            (AXGeometry.attribute(of: $0, key: kAXSubroleAttribute as CFString) as? String) == kAXStandardWindowSubrole as String
        }
        if !hasStandardWindow {
            AppLogger.notice("Skip Finder AX event — no standard Finder window (desktop/Quick Look noise)")
        }
        return !hasStandardWindow
    }

    private func canTriggerNow() -> Bool {
        let now = Date().timeIntervalSince1970
        guard now - lastTriggerAt >= debounceInterval else { return false }
        lastTriggerAt = now
        return true
    }

    /// Hands a trigger to the recovery engine on the next run-loop turn.
    ///
    /// The async hop is deliberate — it keeps the engine's work out of an AX
    /// callback and out of the event monitors — but it carries no delay. An app
    /// hide used to wait 50ms here, on the theory that its notification could
    /// arrive before the app's accessibility window count had settled. That margin
    /// cost more than it bought: a count that has not settled yet reads as the
    /// older, higher value, which the poll loop already treats as "keep waiting"
    /// and re-checks 15ms later, so the delay saved at most a poll or two while
    /// always spending 50ms. It also worked against the baseline capture, which
    /// has to run as early as possible to record the pre-dismissal count; waiting
    /// first risked measuring a count that had already dropped, and then the
    /// "count went down" test could never match, leaving the trigger to time out
    /// instead of reporting that the app kept its other windows.
    private func schedule(_ context: FocusTriggerContext) {
        AppLogger.notice(
            "Focus trigger queued: \(context.kind.rawValue) PID=\(context.sourcePID) window=\(context.targetWindowID.map(String.init) ?? "?")"
        )

        DispatchQueue.main.async { [weak self] in
            self?.onFocusCheckNeeded?(context)
        }
    }

    // MARK: - App Hide Notifications (WeChat / QQ / Feishu style shortcuts)

    private func observeRunningApplications() {
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            observeApp(app)
        }
    }

    @objc private func applicationDidLaunch(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.activationPolicy == .regular else {
            return
        }
        observeApp(app)
    }

    @objc private func applicationDidTerminate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }
        removeObserver(for: app.processIdentifier)
    }

    private func observeApp(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard observers[pid] == nil else { return }
        guard !Self.transientSystemBundleIdentifiers.contains(app.bundleIdentifier ?? "") else {
            return
        }

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon = refcon else { return }
            let monitor = Unmanaged<FocusEventMonitor>.fromOpaque(refcon).takeUnretainedValue()
            monitor.handleAXNotification(element: element, name: notification as String)
        }

        guard AXObserverCreate(pid, callback, &observer) == .success,
              let observer = observer else {
            AppLogger.notice("AXObserver unavailable for PID=\(pid) (\(app.localizedName ?? "?"))")
            return
        }

        let retainedSelf = Unmanaged.passRetained(self).toOpaque()
        let appElement = AXUIElementCreateApplication(pid)

        // A minimize is deliberately not observed here. It is already covered by
        // the Cmd+M key trigger and the yellow-button click trigger, and the
        // notification is unreliable as a trigger: the element it carries belongs
        // to a window whose identity can no longer be read (AXCGWindowID is gone),
        // so it matched an unrelated window and the check then waited for that
        // window to disappear — which never happened, ending in a skipped
        // recovery.
        var notifications: [CFString] = [kAXApplicationHiddenNotification as CFString]
        if Self.elementDestroyedNoiseBundleIdentifiers.contains(app.bundleIdentifier ?? "") {
            AppLogger.notice(
                "AXUIElementDestroyed not observed for \(app.localizedName ?? "?") — browser DOM noise"
            )
        } else {
            notifications.insert(kAXUIElementDestroyedNotification as CFString, at: 0)
        }

        var registered = 0
        for name in notifications {
            if AXObserverAddNotification(observer, appElement, name, retainedSelf) == .success {
                registered += 1
            } else {
                AppLogger.notice("AXObserverAddNotification failed: \(name) PID=\(pid)")
            }
        }
        guard registered > 0 else {
            _ = Unmanaged<FocusEventMonitor>.fromOpaque(retainedSelf)
            AppLogger.notice("No AX notifications registered for PID=\(pid) (\(app.localizedName ?? "?"))")
            return
        }

        let runLoopSource = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .defaultMode)
        observers[pid] = (observer, runLoopSource, retainedSelf)
    }

    private func removeObserver(for pid: pid_t) {
        guard let entry = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), entry.runLoopSource, .defaultMode)
        _ = Unmanaged<FocusEventMonitor>.fromOpaque(entry.retainedSelf)
    }

    private func removeAllObservers() {
        for (pid, _) in observers {
            removeObserver(for: pid)
        }
        observers.removeAll()
    }

    private func handleAXNotification(element: AXUIElement, name: String) {
        guard name == kAXUIElementDestroyedNotification as String ||
              name == kAXApplicationHiddenNotification as String else {
            return
        }

        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              pid != 0,
              pid != ProcessInfo.processInfo.processIdentifier else {
            return
        }

        let now = Date().timeIntervalSince1970
        if now - lastCmdHAt < 0.5 {
            // Cmd+H already raised its own trigger, so the app-hide notification
            // it also produces must not schedule a second recovery.
            return
        }

        if name == kAXApplicationHiddenNotification as String {
            guard let hiddenApp = NSRunningApplication(processIdentifier: pid),
                  hiddenApp.isHidden else {
                AppLogger.notice(
                    "Skip AX \(name) — PID=\(pid) is not actually hidden"
                )
                return
            }
        }

        if name != kAXApplicationHiddenNotification as String {
            let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            guard pid == frontmostPID else {
                AppLogger.notice(
                    "Skip AX \(name) — PID=\(pid) not frontmost (\(frontmostPID))"
                )
                return
            }

            // Desktop Quick Look emits window destroy/minimize events from
            // Finder before the preview panel appears; they are not real
            // close/minimize actions.
            if let app = NSRunningApplication(processIdentifier: pid),
               app.bundleIdentifier == "com.apple.finder",
               isFinderDesktopNoise(pid: pid) {
                return
            }
        }

        // Finder's desktop element is destroyed and recreated in bursts (Quick
        // Look, desktop interactions), so collapse them like the other triggers.
        guard canTriggerNow() else { return }

        // A destroyed element may be a window or a child element, and it is already
        // invalid so it cannot be inspected to tell which. Apps emit it for child
        // elements routinely (Chrome, Tencent Meeting), so it is tagged as its own
        // kind and the engine gives up on it sooner than on a real hide.
        let isDestroyed = name == kAXUIElementDestroyedNotification as String
        let kind: FocusTriggerContext.Kind = isDestroyed ? .elementDestroyed : .windowHidden

        AppLogger.notice(
            "AX event: \(name) PID=\(pid) (\(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"))"
        )

        let context = FocusTriggerContext(
            kind: kind,
            sourcePID: pid,
            targetWindowID: windowID(of: element)
        )
        schedule(context)
    }
}
