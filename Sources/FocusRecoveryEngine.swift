import AppKit
import CoreGraphics

/// Focus recovery for explicit user window actions.
///
/// The trigger is always something the user did — `Cmd+W`, `Cmd+M`, a traffic
/// light click, or an app hiding itself — and recovery waits for evidence that the
/// acted-on window actually went away before moving focus.
///
/// ## Why the wait is real but short
///
/// The window stays on screen until its animation finishes, so the evidence
/// cannot arrive immediately: measured on macOS 27, ~140ms for a Finder close,
/// ~225ms for Chrome, and ~660ms for a minimize (its genie animation). Two things
/// keep the latency at the signal's own speed rather than the bound's:
///
///   * a 15ms poll interval, so focus moves within one interval of the signal;
///   * the bound only governs how long a window that is *not* being dismissed is
///     waited on. A browser tab closing never produces the signal, so it waits out
///     the bound and is then correctly skipped — its own cost is invisible, since
///     no focus change was going to happen anyway.
///
/// ## Why the evidence differs by dismissal kind
///
/// | action            | what proves it happened                                |
/// |-------------------|--------------------------------------------------------|
/// | close             | the window leaves the app's accessibility window list   |
/// | minimize          | the window's `kAXMinimizedAttribute` flag flips         |
/// | hide              | the app's accessibility window count drops              |
/// | element destroyed | the app's count drops (it may not have been a window)   |
///
/// Each kind is read from the signal that actually reports it, and they are not
/// interchangeable: a minimize leaves the count unchanged, and a hide keeps the
/// window's own identity unavailable. The accessibility list is the earlier signal
/// for a close (~140–225ms versus ~570ms on-screen), which is why it drives that
/// case; a minimize keeps its accessibility entry, so its flag is read instead.
///
/// macOS 27 notes: the private `CGSSpaceCopyCurrent` / `CGSCopySpacesForWindow`
/// symbols are gone and `AXCGWindowID` no longer identifies a window, so Space
/// filtering and window ordering come from `WindowOrderService` (public API).
final class FocusRecoveryEngine {

    private let accessibilityHelper: AccessibilityHelper
    private let windowOrder: WindowOrderService
    private let activation: ActivationService

    private let checkInterval: TimeInterval = 0.015

    /// Upper bound on the wait. Sized to comfortably exceed the slowest signal a
    /// dismissal can produce, rather than to be tight: a genuine dismissal is
    /// detected as soon as its signal arrives, so this only decides how long a
    /// non-dismissal is polled before being dropped. Measured worst cases: a
    /// minimize flag flips by ~360ms and a close's accessibility entry clears by
    /// ~225ms, both well inside this.
    private let dismissalTimeout: TimeInterval = 1.2

    /// Shorter bound for a destroyed-element notification.
    ///
    /// That notification is not necessarily a window — apps destroy child elements
    /// routinely — and the delivered element is already invalid, so the only
    /// available test is whether the app's window count dropped. A genuine window
    /// destruction reflects itself in the count within ~230ms (measured median
    /// ~37ms), so waiting much past that only buys noise: logs from a 30-minute
    /// window showed 69 out of 208 of these triggers sitting out the full 1.2s
    /// before being correctly dropped, each one polling accessibility reads on the
    /// main thread.
    private let destroyedElementTimeout: TimeInterval = 0.4

    private func timeout(for kind: FocusTriggerContext.Kind) -> TimeInterval {
        kind == .elementDestroyed ? destroyedElementTimeout : dismissalTimeout
    }

    /// How long a `Cmd+M` is given to take effect before the app is assumed not to
    /// have handled it.
    ///
    /// The app is asked to minimize by the keystroke, and it may simply not
    /// implement that command (Parallels Desktop ignores it), so the keypress
    /// produces no observable change at all. Apps that do handle it have already
    /// flipped the flag by the first poll (measured 15ms on TextEdit, Chrome and
    /// Finder), so this delay leaves roughly an eightfold margin while keeping a
    /// window that will never minimize from sitting in the poll loop.
    private let minimizeFallbackDelay: TimeInterval = 0.12

    /// Increments on every trigger so a newer trigger supersedes an in-flight
    /// re-check instead of racing it.
    private var currentCheckToken = 0

    /// Consecutive polls that agreed the dismissal happened.
    ///
    /// A single read can transiently miss a window, which would move focus while
    /// it is still on screen. Confirming on the next interval costs 15ms.
    private var absentPolls = 0
    private let requiredAbsentPolls = 2

    /// Whether this trigger has already tried minimizing on the app's behalf.
    /// One attempt per trigger: a second write would fight an app that is merely
    /// slow, and the point is only to cover apps that do nothing at all.
    private var minimizeFallbackAttempted = false

    /// What the current trigger is waiting for.
    private struct Pending {
        let kind: FocusTriggerContext.Kind
        let sourcePID: pid_t
        let windowID: Int?
        /// Bounds captured at trigger time, used to recognise the window in the
        /// source app's accessibility list.
        let windowBounds: CGRect?
        /// The display the acted-on window was on, captured at trigger time before
        /// it leaves the screen. Recovery prefers a next window on the same
        /// display, so acting on one screen does not hand focus to another. nil for
        /// an app-hide trigger, which carries no window.
        let displayID: CGDirectDisplayID?
        /// The app's accessibility window count when the trigger fired, used by the
        /// decisions that compare against it (`dismissalOutcome`): an app hide, or
        /// a close whose window is unknown. nil when the trigger did not need it,
        /// or when it could not be read.
        let initialWindowCount: Int?

        // A minimize keeps its accessibility entry for the whole animation, so it
        // is decided from the minimized flag (see `dismissalOutcome`).
        var isMinimize: Bool {
            kind == .minimizeWindow || kind == .minimizeButton
        }

        /// Decided from the app's window count: a hide, or a destroyed element
        /// (which may or may not have been a window). A minimize whose window ID
        /// could not be resolved must not fall through to these: minimizing does
        /// not change the count, so it would always time out and skip recovery.
        var isAppHideLike: Bool {
            kind.isAppHideLike
        }
    }

    /// What the poll concluded.
    private enum DismissalOutcome {
        /// The window really went away: focus the next one. `signal` names what
        /// proved it, so the fast and slow paths can be told apart in the log — the
        /// reason strings alone were identical for several different situations,
        /// which is why the slow path went unnoticed for so long.
        case dismissed(signal: String)
        /// The app kept windows, so focus does not need to move. Decided, not an
        /// error — stop without waiting further.
        case hold(reason: String)
        /// Not yet known; keep polling until the bound.
        case pending(reason: String)
    }

    init(accessibilityHelper: AccessibilityHelper) {
        self.accessibilityHelper = accessibilityHelper
        self.windowOrder = WindowOrderService()
        self.activation = ActivationService(windowOrder: WindowOrderService())
    }

    func performRecoveryCheck(context: FocusTriggerContext) {
        currentCheckToken += 1
        let token = currentCheckToken
        absentPolls = 0
        minimizeFallbackAttempted = false

        AppLogger.notice(
            "Focus check triggered by \(context.kind.rawValue) — source PID=\(context.sourcePID) window=\(context.targetWindowID.map(String.init) ?? "?")"
        )

        guard accessibilityHelper.checkAccessibilityPermission() else {
            AppLogger.notice("Focus check skipped — Accessibility permission not granted")
            return
        }

        // A full-screen window owns a Space of its own, and while it is up the
        // app may still destroy child elements (browsers do this continuously
        // during video playback, and local players do it too). That is not a
        // user close. The check is geometric and app-agnostic, so it covers any
        // player without naming bundle IDs. Explicit Cmd+W / Cmd+M / traffic-light
        // triggers are never dropped here.
        if context.kind == .elementDestroyed,
           windowOrder.hasFullScreenWindow(ownerPID: context.sourcePID) {
            AppLogger.notice(
                "Not recovering — \(context.kind.rawValue) from PID \(context.sourcePID) arrived while the app had a full-screen window"
            )
            return
        }

        let snapshot = windowOrder.takeSnapshot()
        if !snapshot.isSpaceFiltered {
            AppLogger.notice(
                "Window z-order is not Space-filtered — NSWindow.windowNumbers returned nothing, falling back to CGWindowList"
            )

            // A destroyed element is not proof that the user closed anything —
            // apps emit it for child elements, and a full-screen Space is exactly
            // where `windowNumbers` returns nothing. The CG fallback is not
            // Space-filtered, so its frontmost window may live on another Space;
            // activating it would leave the full-screen Space on the user's
            // behalf. An explicit Cmd+W / Cmd+M / traffic-light trigger still
            // recovers through the fallback, because there the user asked for
            // focus to move.
            if context.kind == .elementDestroyed {
                AppLogger.notice(
                    "Not recovering — \(context.kind.rawValue) from PID \(context.sourcePID) arrived while the window list was not Space-filtered (full-screen or Space transition)"
                )
                return
            }
        }

        // Which display the user is working on, taken while the acted-on window is
        // still on screen. An app-hide trigger carries no window ID, so the source
        // app's own frontmost window stands in for it; without this the display
        // would be unknown and focus could land on the other screen.
        let triggeredDisplay: CGDirectDisplayID? = {
            if let windowID = context.targetWindowID, let display = snapshot.info(forWindowID: windowID)?.displayID {
                return display
            }
            return snapshot.topmostWindow(ownerPID: context.sourcePID)?.displayID
        }()
        if let triggeredDisplay {
            AppLogger.notice("Triggered window is on display \(triggeredDisplay)")
        } else {
            AppLogger.notice("Triggered window's display unknown, using global z-order")
        }

        // Acting on one of several windows leaves the app present on that display,
        // so focus does not need to move. Instant decision, no waiting.
        if !context.kind.isAppHideLike, let myWindow = context.targetWindowID, myWindow > 0 {
            let stillHasWindowHere = triggeredDisplay.map {
                windowOrder.hasOtherVisibleLayer0Window(
                    ownerPID: context.sourcePID, onDisplay: $0, excluding: myWindow
                )
            } ?? (windowOrder.visibleLayer0WindowCount(ownerPID: context.sourcePID) >= 2)
            if stillHasWindowHere {
                AppLogger.notice("App still has another window on this display, focus stays put")
                return
            }
        } else if !context.kind.isAppHideLike,
                  windowOrder.visibleLayer0WindowCount(ownerPID: context.sourcePID) >= 2 {
            AppLogger.notice("App still has another visible window, focus stays put")
            return
        }

        // The count is read only for the kinds that compare against it — an app
        // hide and a close whose window is unknown. A minimize and a known-window
        // close decide from other signals, so reading it for them would be a
        // wasted accessibility query on every such trigger.
        let pending = Pending(
            kind: context.kind,
            sourcePID: context.sourcePID,
            windowID: context.targetWindowID,
            windowBounds: context.targetWindowID.flatMap { snapshot.bounds(ofWindowID: $0) },
            displayID: triggeredDisplay,
            initialWindowCount: needsWindowCountBaseline(context)
                ? windowOrder.accessibilityWindows(ownerPID: context.sourcePID)?.count
                : nil
        )

        wait(pending: pending, token: token, waited: 0)
    }

    /// Whether this trigger's decision compares the app's window count against its
    /// value at trigger time. The baseline has to be taken now, before the window
    /// starts going away.
    private func needsWindowCountBaseline(_ context: FocusTriggerContext) -> Bool {
        context.kind.isAppHideLike || (context.targetWindowID ?? 0) <= 0
    }

    // MARK: - Waiting for the Acted-On Window to Be Dismissed

    private func wait(pending: Pending, token: Int, waited: TimeInterval) {
        // A newer trigger owns the decision now.
        guard token == currentCheckToken else { return }

        switch dismissalOutcome(pending) {
        case .hold(let reason):
            AppLogger.notice("Not recovering — \(reason)")
            return

        case .dismissed(let signal):
            absentPolls += 1
            if absentPolls >= requiredAbsentPolls {
                AppLogger.notice(
                    "Dismissal confirmed by \(signal) after \(Int(waited * 1000))ms"
                )
                focusNextWindow(
                    sourcePID: pending.sourcePID,
                    onDisplay: pending.displayID,
                    actedOnWindow: pending.windowID
                )
                return
            }

        case .pending(let reason):
            absentPolls = 0

            // A minimize the app never performed will never be reported by any
            // signal, so waiting out the bound only burns polls and then skips
            // recovery. Once the window has had `minimizeFallbackDelay` to react,
            // do the minimize ourselves and keep watching the same window — the
            // decision logic is unchanged, only the action is supplied.
            if pending.isMinimize, !minimizeFallbackAttempted, waited >= minimizeFallbackDelay {
                minimizeFallbackAttempted = true
                attemptMinimizeFallback(pending)
            }

            guard waited < timeout(for: pending.kind) else {
                AppLogger.notice("Still waiting for \(reason) after \(Int(waited * 1000))ms, skipping recovery")
                return
            }
        }

        let interval = checkInterval
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            self?.wait(pending: pending, token: token, waited: waited + interval)
        }
    }

    /// Minimizes the window on the app's behalf when `Cmd+M` did nothing.
    ///
    /// `Cmd+M` is an application command, not a window operation: the system asks
    /// the app to minimize, and an app that never wired the command up just ignores
    /// it. Parallels Desktop does exactly that — measured, its VM window stays put
    /// on `Cmd+M` while `kAXMinimizedAttribute` is settable and writing it works.
    ///
    /// This only runs after the app has had `minimizeFallbackDelay` and produced no
    /// signal, so an app that handles the key normally is never touched: its flag
    /// has already flipped by then and the caller never reaches this path. The
    /// write does not decide anything — the poll loop still requires the same
    /// evidence before focus moves.
    private func attemptMinimizeFallback(_ pending: Pending) {
        guard let bounds = pending.windowBounds, bounds.width > 0, bounds.height > 0 else {
            // A minimize whose window could not be named cannot be acted on; the
            // existing fallback (any window of the app minimized) still decides.
            AppLogger.notice("Minimize fallback skipped — PID \(pending.sourcePID)'s window is unknown")
            return
        }

        guard let accepted = windowOrder.minimizeWindow(ownerPID: pending.sourcePID, matching: bounds) else {
            AppLogger.notice("Minimize fallback skipped — PID \(pending.sourcePID)'s window not found")
            return
        }

        AppLogger.notice(
            "Minimize fallback: PID \(pending.sourcePID) did not handle Cmd+M, minimized it via accessibility (accepted=\(accepted))"
        )
    }

    /// Decides whether the acted-on window is gone.
    ///
    /// Kept cheap: this runs in a poll loop, so it does one narrow query per call.
    private func dismissalOutcome(_ pending: Pending) -> DismissalOutcome {
        // Each kind is decided from the signal that actually reports it. They are
        // not interchangeable: a minimize leaves the app's window count unchanged,
        // and a hide keeps the window's own identity unavailable.
        if pending.isMinimize {
            return minimizeOutcome(pending)
        }

        let windowID = pending.windowID ?? 0
        guard windowID > 0 else {
            return appHideOutcome(pending)
        }

        // A close removes the window from the app's accessibility window list well
        // before it leaves the on-screen list, so that list decides when it can be
        // read. An empty list and a failed read are treated differently: empty
        // means the app has no windows at all, so the acted-on window cannot be
        // among them; a failed read (nil) is not evidence of anything and falls
        // through to the slower on-screen list. Conflating the two is what pushed
        // every "closed the last window" case onto the ~569ms on-screen signal.
        if let windows = windowOrder.accessibilityWindows(ownerPID: pending.sourcePID) {
            if windows.isEmpty {
                return .dismissed(signal: "accessibility-list-empty")
            }
            if let bounds = pending.windowBounds, bounds.width > 0, bounds.height > 0 {
                var readableFrames = 0
                for window in windows {
                    guard let frame = AXGeometry.frame(of: window) else { continue }
                    readableFrames += 1
                    guard abs(frame.minX - bounds.minX) <= 2, abs(frame.minY - bounds.minY) <= 2,
                          abs(frame.width - bounds.width) <= 2, abs(frame.height - bounds.height) <= 2 else {
                        continue
                    }
                    if AXGeometry.isMinimized(window) { return .dismissed(signal: "minimized-flag") }
                    return .pending(reason: "window \(windowID) to be dismissed")
                }
                if readableFrames > 0 {
                    return .dismissed(signal: "window-absent-from-list")
                }
            }
        }
        return windowOrder.isWindowOnScreen(windowID: windowID)
            ? .pending(reason: "window \(windowID) to be dismissed")
            : .dismissed(signal: "on-screen-list")
    }

    /// Decides a minimize from the accessibility minimized flag.
    ///
    /// This is the earliest reliable signal: the flag flips at ~120–360ms
    /// (measured on Finder), whereas the window does not leave the on-screen list
    /// until ~725–940ms. Waiting for the on-screen list made recovery intermittent,
    /// because a slow minimize could overrun the timeout and the trigger was then
    /// dropped.
    private func minimizeOutcome(_ pending: Pending) -> DismissalOutcome {
        // The window is known: read its own flag.
        if let bounds = pending.windowBounds, bounds.width > 0, bounds.height > 0,
           let minimized = windowOrder.windowIsMinimized(ownerPID: pending.sourcePID, matching: bounds) {
            return minimized ? .dismissed(signal: "minimized-flag") : .pending(reason: "window to be minimized")
        }

        // The window is unknown (a keyboard minimize whose window ID could not be
        // resolved), so fall back to any minimized window of that app. The later
        // on-screen check is deliberately not used here — that is the slow signal
        // this path exists to avoid.
        if let anyMinimized = windowOrder.anyWindowIsMinimized(ownerPID: pending.sourcePID) {
            return anyMinimized
                ? .dismissed(signal: "any-minimized-flag")
                : .pending(reason: "PID \(pending.sourcePID) to minimize a window")
        }

        // The flag could not be read at all; the on-screen list is all that is left.
        if let windowID = pending.windowID, windowID > 0 {
            return windowOrder.isWindowOnScreen(windowID: windowID)
                ? .pending(reason: "window \(windowID) to minimize")
                : .dismissed(signal: "on-screen-list")
        }
        return .pending(reason: "PID \(pending.sourcePID) to minimize a window")
    }

    /// Decides an app-hide trigger from the app's window count alone.
    ///
    /// This deliberately ignores the on-screen list, which only clears once the
    /// hide/close animation finishes (~400ms for WeChat) even though the app has
    /// already given the window up. The accessibility window count drops as soon
    /// as the window is gone (~140ms), so waiting on it roughly triples the
    /// responsiveness.
    ///
    /// Reading the count rather than just "are there any windows left" also keeps
    /// the false positives out that this path used to need both signals for: a
    /// dismissed menu or panel leaves the app's window count unchanged, so it can
    /// never be mistaken for a window going away.
    private func appHideOutcome(_ pending: Pending) -> DismissalOutcome {
        let pid = pending.sourcePID

        // Cmd+H hides the whole window set at once. Some apps keep their windows
        // in the accessibility list while hidden (TextEdit does), so the count
        // test below would never fire and the recovery would time out. The app's
        // hidden flag is the signal that actually reports what happened, and it
        // flips within ~60ms (measured).
        if pending.kind == .hideApp,
           NSRunningApplication(processIdentifier: pid)?.isHidden == true {
            return .dismissed(signal: "app-hidden")
        }

        guard let windows = windowOrder.accessibilityWindows(ownerPID: pid) else {
            // The app's window list cannot be read; fall back to the slower
            // on-screen signal rather than guessing.
            return windowOrder.visibleLayer0WindowCount(ownerPID: pid) == 0
                ? .dismissed(signal: "on-screen-count")
                : .pending(reason: "PID \(pid) to lose its windows")
        }

        // The baseline is the count from trigger time. Without it a "count dropped"
        // test cannot be evaluated, so fall back to the on-screen list instead of
        // comparing against the current count — that would compare a value with
        // itself and could only ever time out.
        guard let initial = pending.initialWindowCount else {
            if windows.isEmpty { return .dismissed(signal: "accessibility-count-zero") }
            if windowOrder.visibleLayer0WindowCount(ownerPID: pid) == 0 {
                return .dismissed(signal: "on-screen-count")
            }
            return .pending(reason: "PID \(pid) to lose its window (baseline unavailable)")
        }

        if !pending.isAppHideLike {
            // A close whose window ID is unknown. Its own window cannot be named, so
            // a drop in the app's window count stands in for it: the list shrinking
            // proves some window went away. Waiting for the list to empty instead
            // would hang for any app that keeps other windows and then time out.
            if windows.count < initial {
                return .dismissed(signal: "accessibility-count-drop")
            }
            return .pending(reason: "PID \(pid) to lose a window (has \(windows.count))")
        }

        if windows.isEmpty {
            return .dismissed(signal: "accessibility-count-zero")
        }
        if windows.count < initial {
            // A window went away but the app kept others, so focus does not need
            // to move. Decided now instead of waiting out the bound.
            return .hold(reason: "PID \(pid) still has \(windows.count) window(s)")
        }
        return .pending(reason: "PID \(pid) to give up a window (has \(windows.count))")
    }

    private func focusNextWindow(
        sourcePID: pid_t,
        onDisplay displayID: CGDirectDisplayID?,
        actedOnWindow windowID: Int? = nil
    ) {
        // Ask once more whether the app still has a window, now that the dismissal
        // is confirmed and it is about to lose focus.
        //
        // The same question was asked at trigger time, but apps do not answer it
        // consistently: while one of their windows goes away some of them briefly
        // take the surviving window out of the on-screen list — the window is alive,
        // correctly framed, and simply not reported for a moment. Terminal does
        // this, and Finder was reported doing it earlier. The trigger-time read
        // lands inside that gap often enough to matter, and with only one window
        // left there is nothing else in the list to hide the gap, so the app is
        // taken to have run out of windows and focus is handed away.
        //
        // By now the dismissal has been confirmed (15–150ms later), so the app has
        // settled: the window is back in the list and this second read sees it.
        // Costs one window-list query on a path that already takes a snapshot, and
        // changes nothing when the app really did close its last window — both
        // reads agree that it has none.
        //
        // Without a display the app's whole on-screen set stands in, mirroring how
        // the trigger-time guard falls back when it cannot name a display.
        if let windowID, windowID > 0 {
            let stillHasWindow = displayID.map {
                windowOrder.hasOtherVisibleLayer0Window(
                    ownerPID: sourcePID, onDisplay: $0, excluding: windowID
                )
            } ?? (windowOrder.visibleLayer0WindowCount(ownerPID: sourcePID) >= 2)

            if stillHasWindow {
                AppLogger.notice(
                    "Not recovering — PID \(sourcePID) still has a visible window; the trigger-time read missed it"
                )
                return
            }
        }

        let snapshot = windowOrder.takeSnapshot()
        let myPID = ProcessInfo.processInfo.processIdentifier

        // The source app is never a candidate: the point of the trigger is to
        // move focus away from it, and its window may briefly outlive the trigger.
        var excluded: Set<pid_t> = [myPID]
        if sourcePID != 0 { excluded.insert(sourcePID) }

        guard let candidate = snapshot.topmostWindow(excluding: excluded, preferringDisplay: displayID),
              let app = NSRunningApplication(processIdentifier: candidate.ownerPID) else {
            AppLogger.notice("No visible app window to focus")
            return
        }

        let onRequestedDisplay = displayID != nil && candidate.displayID == displayID
        AppLogger.notice(
            "Focusing: \(app.localizedName ?? "?") window=\(candidate.windowID)\(displayID == nil ? "" : " onDisplay=\(onRequestedDisplay ? "same" : "other")")"
        )
        activation.activate(app, targetWindow: candidate.bounds)
    }
}
