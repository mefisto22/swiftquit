//
//  WindowMonitor.swift
//  Swift Quit
//
//  Watches the Accessibility window lists of running apps and reports when an
//  app closes its last window. This replaces Swindler, whose window-destroyed
//  events are no longer delivered reliably on macOS 26 and later.
//

import AppKit
import ApplicationServices

final class WindowMonitor {

    static let shared = WindowMonitor()

    /// Called on the main queue when an app goes from having windows to having none.
    var onLastWindowClosed: ((pid_t) -> Void)?

    /// Called on the main queue when the user clicks a window's close button.
    /// Some apps (e.g. Discord) hide themselves instead of closing the window,
    /// so no window ever disappears from the window list.
    var onCloseButtonClicked: ((pid_t) -> Void)?

    // The frontmost app is polled on every tick, all other apps every few ticks.
    private static let pollInterval: TimeInterval = 0.5
    private static let backgroundPollEveryNthTick = 4
    // After a Space change or a pause the window lists need a moment to settle.
    private static let spaceChangeSettleTime: DispatchTimeInterval = .milliseconds(1500)
    private static let messagingTimeout: Float = 0.25

    private struct ApplicationSnapshot {
        let processIdentifier: pid_t
        let isHidden: Bool
    }

    /// Windows that the WindowServer currently shows on screen, by owner.
    private struct OnScreenWindows {
        var identifiers: [pid_t: Set<CGWindowID>] = [:]
        var frames: [pid_t: [CGRect]] = [:]
    }

    private struct KnownWindow {
        let element: AXUIElement
        // Space epoch in which the window was last seen in the AX window list.
        var lastSeenEpoch: Int
    }

    private final class TrackedApplication {
        let element: AXUIElement
        var windows: [KnownWindow] = []

        init(processIdentifier: pid_t) {
            element = AXUIElementCreateApplication(processIdentifier)
            AXUIElementSetMessagingTimeout(element, WindowMonitor.messagingTimeout)
        }
    }

    // Everything below is only touched on `queue`.
    private let queue = DispatchQueue(label: "Swift-Quit.window-monitor", qos: .utility)
    private var trackedApplications: [pid_t: TrackedApplication] = [:]
    // Incremented on every Space change. The AX window list only contains the
    // windows of the current Space, so a window that is missing from it is only
    // treated as closed if it was seen in the same Space before.
    private var spaceEpoch = 0
    private var settleDeadline = DispatchTime.now()
    private var pauseReasons: Set<PauseReason> = []

    // Only touched on the main queue.
    private var timer: Timer?
    private var tick = 0
    private var notificationObservers: [NSObjectProtocol] = []
    private var mouseMonitor: Any?

    /// While any of these hold, window lists are unreliable: locking or
    /// unlocking the screen briefly orders out every app's windows.
    private enum PauseReason: CaseIterable {
        case displaysAsleep, sessionInactive, screenLocked, screenSaverRunning

        /// The notifications that begin and end the pause.
        var notifications: (center: NotificationCenter, begin: Notification.Name, end: Notification.Name) {
            let workspace = NSWorkspace.shared.notificationCenter
            let distributed = DistributedNotificationCenter.default()
            switch self {
            case .displaysAsleep:
                return (workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification)
            case .sessionInactive:
                return (workspace, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
            case .screenLocked:
                return (distributed, Notification.Name("com.apple.screenIsLocked"), Notification.Name("com.apple.screenIsUnlocked"))
            case .screenSaverRunning:
                return (distributed, Notification.Name("com.apple.screensaver.didstart"), Notification.Name("com.apple.screensaver.didstop"))
            }
        }
    }

    private init() {}

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard timer == nil else { return }

        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), WindowMonitor.messagingTimeout)

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        func observe(_ name: Notification.Name, _ handler: @escaping (Notification) -> Void) {
            notificationObservers.append(workspaceCenter.addObserver(forName: name, object: nil, queue: .main, using: handler))
        }
        observe(NSWorkspace.activeSpaceDidChangeNotification) { [weak self] _ in self?.spaceDidChange() }
        for reason in PauseReason.allCases {
            let (center, begin, end) = reason.notifications
            for (name, paused) in [(begin, true), (end, false)] {
                notificationObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.setPaused(paused, reason)
                })
            }
        }
        observe(NSWorkspace.didDeactivateApplicationNotification) { [weak self] notification in
            // An app that just lost focus may have closed its last window.
            if let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.poll(applications: [application])
            }
        }
        observe(NSWorkspace.didTerminateApplicationNotification) { [weak self] notification in
            if let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                let processIdentifier = application.processIdentifier
                self?.queue.async { self?.trackedApplications[processIdentifier] = nil }
            }
        }

        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.handleMouseDown(at: NSEvent.mouseLocation)
        }

        let timer = Timer(timeInterval: WindowMonitor.pollInterval, repeats: true) { [weak self] _ in self?.timerFired() }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        log.notice("Window monitoring started")
        poll(applications: NSWorkspace.shared.runningApplications)
    }

    /// Re-reads the window list of an app and reports on the main queue whether
    /// it still has any window, either in the AX window list (including other
    /// Spaces it was seen on) or visible on screen according to the WindowServer.
    /// While paused or settling it reports yes: a window counted as closed just
    /// before a pause or Space change was reported may not have been closed.
    func hasWindows(processIdentifier: pid_t, completion: @escaping (Bool) -> Void) {
        guard let application = NSRunningApplication(processIdentifier: processIdentifier) else {
            completion(false)
            return
        }
        let snapshot = ApplicationSnapshot(processIdentifier: processIdentifier, isHidden: application.isHidden)
        let orderedIn = WindowMonitor.orderedInWindowIdentifiers()
        queue.async {
            if self.isPaused || self.isSettling {
                DispatchQueue.main.async { completion(true) }
                return
            }
            let onScreen = WindowMonitor.onScreenWindows()
            let knownWindowCount = self.update(snapshot, orderedIn: orderedIn, onScreen: onScreen)
            // If the window list can't be read, assume the app still has windows.
            let hasWindows = (knownWindowCount ?? 1) > 0 || !(onScreen.frames[processIdentifier] ?? []).isEmpty
            DispatchQueue.main.async { completion(hasWindows) }
        }
    }

    /// A short description of the windows the app reports, for the log.
    func describeWindows(processIdentifier: pid_t, completion: @escaping (String) -> Void) {
        let orderedIn = WindowMonitor.orderedInWindowIdentifiers()
        queue.async {
            let onScreen = WindowMonitor.onScreenWindows()
            let element = self.trackedApplications[processIdentifier]?.element ?? AXUIElementCreateApplication(processIdentifier)
            guard let windows = WindowMonitor.windows(of: element) else {
                DispatchQueue.main.async { completion("window list unavailable") }
                return
            }
            let descriptions = windows.map { window -> String in
                var subrole: CFTypeRef?
                AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole)
                let frame = WindowMonitor.frame(of: window).map { "\(Int($0.width))x\(Int($0.height))" } ?? "?"
                let state = WindowMonitor.isMinimized(window) ? "minimized"
                    : WindowMonitor.isOpen(window, orderedIn: orderedIn).map { $0 ? "ordered in" : "ordered out" }
                    ?? (WindowMonitor.isOnScreen(window, processIdentifier: processIdentifier, onScreen) ? "on screen" : "not on screen")
                return "\(subrole as? String ?? "?") \(frame) \(state)"
            }
            let known = self.trackedApplications[processIdentifier]?.windows.count ?? 0
            let summary = "\(windows.count) listed (\(descriptions.joined(separator: ", "))), \(known) counted"
            DispatchQueue.main.async { completion(summary) }
        }
    }

    // MARK: - Polling

    private func timerFired() {
        tick += 1
        if tick % WindowMonitor.backgroundPollEveryNthTick == 0 {
            poll(applications: NSWorkspace.shared.runningApplications)
        } else if let frontmost = NSWorkspace.shared.frontmostApplication {
            poll(applications: [frontmost])
        }
    }

    private func poll(applications: [NSRunningApplication]) {
        // NSRunningApplication properties are updated on the main run loop,
        // so take the snapshot here and do the AX work in the background.
        let orderedIn = WindowMonitor.orderedInWindowIdentifiers()
        let snapshots = applications
            .filter(WindowMonitor.shouldMonitor)
            .map { ApplicationSnapshot(processIdentifier: $0.processIdentifier, isHidden: $0.isHidden) }

        queue.async {
            guard !self.isPaused, !snapshots.isEmpty else { return }
            let onScreen = WindowMonitor.onScreenWindows()
            for snapshot in snapshots {
                let previousCount = self.trackedApplications[snapshot.processIdentifier]?.windows.count
                guard let currentCount = self.update(snapshot, orderedIn: orderedIn, onScreen: onScreen) else { continue }
                if previousCount != currentCount {
                    log.debug("pid \(snapshot.processIdentifier, privacy: .public): \(previousCount ?? -1, privacy: .public) -> \(currentCount, privacy: .public) windows")
                }

                if let previousCount, previousCount > 0, currentCount == 0 {
                    let processIdentifier = snapshot.processIdentifier
                    DispatchQueue.main.async { self.onLastWindowClosed?(processIdentifier) }
                }
            }
        }
    }

    /// Updates the known windows of an app and returns how many it has, or nil
    /// if its window list couldn't be read (busy, still launching, no AX support).
    private func update(_ snapshot: ApplicationSnapshot, orderedIn: Set<CGWindowID>?, onScreen: OnScreenWindows) -> Int? {
        dispatchPrecondition(condition: .onQueue(queue))
        let processIdentifier = snapshot.processIdentifier

        let tracked: TrackedApplication
        if let existing = trackedApplications[processIdentifier] {
            tracked = existing
        } else {
            tracked = TrackedApplication(processIdentifier: processIdentifier)
            trackedApplications[processIdentifier] = tracked
        }

        guard let listedWindows = WindowMonitor.windows(of: tracked.element) else {
            log.debug("pid \(processIdentifier, privacy: .public): window list unavailable")
            return nil
        }

        let epoch = spaceEpoch
        let isSettling = self.isSettling
        // Hidden apps can report an empty window list; never treat that as closing.
        let keepMissingWindows = isSettling || snapshot.isHidden

        // Some apps keep a closed window in their window list (it is only
        // ordered out), so the app never seems to lose its last window. Only
        // open windows count; see isOpen(_:orderedIn:). Without a window
        // number, a listed window counts if it is on screen or minimized.
        // Stage Manager keeps inactive windows off screen, so don't filter there.
        let currentWindows: [AXUIElement]
        if keepMissingWindows || WindowMonitor.isStageManagerEnabled() {
            currentWindows = listedWindows
        } else {
            currentWindows = listedWindows.filter { window in
                WindowMonitor.isOpen(window, orderedIn: orderedIn)
                    ?? (WindowMonitor.isMinimized(window) || WindowMonitor.isOnScreen(window, processIdentifier: processIdentifier, onScreen))
            }
        }

        var updatedWindows: [KnownWindow] = []
        for known in tracked.windows {
            if let current = currentWindows.first(where: { CFEqual($0, known.element) }) {
                let lastSeenEpoch = isSettling ? known.lastSeenEpoch : epoch
                updatedWindows.append(KnownWindow(element: current, lastSeenEpoch: lastSeenEpoch))
                continue
            }
            if WindowMonitor.isDestroyed(known.element) {
                continue
            }
            // Without a window number, a window that is missing from the AX
            // list of the current Space is kept only if it may be on another
            // Space: not listed here, and last seen before a Space change.
            let isOpen = keepMissingWindows
                || (WindowMonitor.isOpen(known.element, orderedIn: orderedIn)
                    ?? (!listedWindows.contains(where: { CFEqual($0, known.element) }) && known.lastSeenEpoch != epoch))
            if isOpen {
                updatedWindows.append(known)
            }
        }
        for window in currentWindows where !updatedWindows.contains(where: { CFEqual($0.element, window) }) {
            updatedWindows.append(KnownWindow(element: window, lastSeenEpoch: isSettling ? -1 : epoch))
        }

        tracked.windows = updatedWindows
        return updatedWindows.count
    }

    private func spaceDidChange() {
        queue.async { self.beginSettling() }
    }

    private func setPaused(_ paused: Bool, _ reason: PauseReason) {
        queue.async {
            if paused {
                self.pauseReasons.insert(reason)
            } else {
                self.pauseReasons.remove(reason)
            }
            // The current Space may have changed meanwhile.
            self.beginSettling()
        }
    }

    /// Starts a new Space epoch and gives the window lists time to settle.
    private func beginSettling() {
        dispatchPrecondition(condition: .onQueue(queue))
        spaceEpoch += 1
        settleDeadline = DispatchTime.now() + WindowMonitor.spaceChangeSettleTime
    }

    private var isSettling: Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return DispatchTime.now() < settleDeadline
    }

    /// Also true once the screen is locked but before the notification arrives.
    private var isPaused: Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return !pauseReasons.isEmpty || WindowMonitor.isScreenLocked()
    }

    // MARK: - Close button clicks

    private func handleMouseDown(at cocoaLocation: NSPoint) {
        // AX uses top-left based screen coordinates.
        guard let mainScreenHeight = NSScreen.screens.first?.frame.height else { return }
        let location = CGPoint(x: cocoaLocation.x, y: mainScreenHeight - cocoaLocation.y)

        // The hit test asks another app over AX and can block while it is busy.
        DispatchQueue.global(qos: .userInitiated).async {
            guard let processIdentifier = WindowMonitor.closeButtonOwner(at: location) else { return }
            DispatchQueue.main.async { self.onCloseButtonClicked?(processIdentifier) }
        }
    }

    private static func closeButtonOwner(at location: CGPoint) -> pid_t? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(location.x), Float(location.y), &element) == .success,
              let element else {
            return nil
        }

        var subrole: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .success,
              subrole as? String == kAXCloseButtonSubrole else {
            return nil
        }

        var processIdentifier: pid_t = 0
        guard AXUIElementGetPid(element, &processIdentifier) == .success, processIdentifier != 0 else {
            return nil
        }
        return processIdentifier
    }

    // MARK: - Helpers

    private static func shouldMonitor(_ application: NSRunningApplication) -> Bool {
        // Menu bar apps and background agents are never quit (issue #58).
        return application.activationPolicy == .regular
            && application.isFinishedLaunching
            && !application.isTerminated
            && application.processIdentifier != ProcessInfo.processInfo.processIdentifier
    }

    /// The app's AX windows. Safari and ChatGPT sometimes list their own
    /// application element there; tracked as a window, it has no window number
    /// and is never destroyed, so it would keep the app from quitting.
    private static func windows(of applicationElement: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(applicationElement, kAXWindowsAttribute as CFString, &value)
        switch error {
        case .success:
            return (value as? [AXUIElement] ?? []).filter { !isApplication($0) }
        case .noValue:
            return []
        default:
            return nil
        }
    }

    /// Only a role read as application counts: reading the role of a real
    /// window can time out while its app is busy (e.g. during a Space switch),
    /// and dropping the window then would quit an app that still has windows.
    private static func isApplication(_ element: AXUIElement) -> Bool {
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success
            && role as? String == kAXApplicationRole
    }

    private static func isDestroyed(_ windowElement: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(windowElement, kAXRoleAttribute as CFString, &value) == .invalidUIElement
    }

    private static func isMinimized(_ windowElement: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(windowElement, kAXMinimizedAttribute as CFString, &value) == .success
            && (value as? Bool) == true
    }

    private static func frame(of windowElement: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(windowElement, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(windowElement, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
            return nil
        }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    private typealias GetWindowFunction = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    // Private but long-standing HIServices function that maps an AX window to
    // its WindowServer window number. Looked up at runtime so a missing symbol
    // only disables the exact match below.
    private static let getWindowIdentifier: GetWindowFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindowFunction.self)
    }()

    private static func windowIdentifier(of windowElement: AXUIElement) -> CGWindowID? {
        guard let getWindowIdentifier else { return nil }
        var identifier: CGWindowID = 0
        guard getWindowIdentifier(windowElement, &identifier) == .success, identifier != 0 else { return nil }
        return identifier
    }

    /// Windows ordered in on any Space, including covered ones. Minimized
    /// windows and windows an app hides on close are ordered out. Nil if
    /// unavailable.
    private static func orderedInWindowIdentifiers() -> Set<CGWindowID>? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let numbers = NSWindow.windowNumbers(options: [.allApplications, .allSpaces]), !numbers.isEmpty else {
            return nil
        }
        return Set(numbers.map { CGWindowID(truncatingIfNeeded: $0.intValue) })
    }

    /// Whether the window is open: ordered in on any Space, or minimized. Nil
    /// if the window has no window number or `orderedIn` is unavailable.
    ///
    /// The WindowServer decides because the AX window list only has the
    /// current Space's windows, and a window being moved by a Space switch is
    /// off screen for about a second before the Space change is reported.
    private static func isOpen(_ windowElement: AXUIElement, orderedIn: Set<CGWindowID>?) -> Bool? {
        guard let orderedIn, let identifier = windowIdentifier(of: windowElement) else { return nil }
        return orderedIn.contains(identifier) || isMinimized(windowElement)
    }

    /// Whether the WindowServer shows the window on screen. Errs on the side
    /// of yes when the window can't be matched.
    private static func isOnScreen(_ windowElement: AXUIElement, processIdentifier: pid_t, _ onScreen: OnScreenWindows) -> Bool {
        if let identifier = windowIdentifier(of: windowElement) {
            return onScreen.identifiers[processIdentifier]?.contains(identifier) == true
        }
        guard let frame = frame(of: windowElement) else { return true }
        return (onScreen.frames[processIdentifier] ?? []).contains { bounds in
            abs(bounds.minX - frame.minX) < 2 && abs(bounds.minY - frame.minY) < 2
                && abs(bounds.width - frame.width) < 2 && abs(bounds.height - frame.height) < 2
        }
    }

    /// Non-transparent windows currently on screen, including the windows of
    /// apps whose AX window list is incomplete.
    private static func onScreenWindows() -> OnScreenWindows {
        var result = OnScreenWindows()
        guard let windowInfo = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return result
        }
        for info in windowInfo {
            guard let processIdentifier = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let identifier = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0) > 0,
                  let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                  bounds.width > 1 && bounds.height > 1 else {
                continue
            }
            result.identifiers[processIdentifier, default: []].insert(identifier)
            if (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 {
                result.frames[processIdentifier, default: []].append(bounds)
            }
        }
        return result
    }

    private static func isScreenLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    private static func isStageManagerEnabled() -> Bool {
        return CFPreferencesCopyAppValue("GloballyEnabled" as CFString, "com.apple.WindowManager" as CFString) as? Bool == true
    }
}
