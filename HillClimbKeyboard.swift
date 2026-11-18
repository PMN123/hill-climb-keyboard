import AppKit
import ApplicationServices
import CoreGraphics
import Carbon

enum Pedal: Equatable { case gas, brake }

struct HeldKeys {
    var keys: Set<Int64> = []
    var pedal: Pedal? {
        if keys.contains(1) { return .brake }
        return keys.contains(13) ? .gas : nil
    }
    mutating func update(_ code: Int64, down: Bool) {
        if down { keys.insert(code) } else { keys.remove(code) }
    }
    mutating func clear() { keys.removeAll() }
}

func pedalPoint(_ pedal: Pedal, in bounds: CGRect, fullscreen: Bool) -> CGPoint {
    let titleHeight: CGFloat = fullscreen ? 0 : 28
    return CGPoint(x: bounds.minX + bounds.width * (pedal == .gas ? 0.875 : 0.125),
                   y: bounds.minY + titleHeight + (bounds.height - titleHeight) * 0.83)
}

final class KeyboardHelper: NSObject, NSApplicationDelegate {
    let gameID = "com.fingersoft.hillclimbracing"
    let eventMarker: Int64 = 0x48434B455953
    var held = HeldKeys()
    var activePedal: Pedal?
    var activePoint: CGPoint?
    var activePID: pid_t?
    var activeBounds: CGRect?
    var targetPID: pid_t?
    var targetBounds: CGRect?
    var targetFullscreen = false
    var tap: CFMachPort?
    var tapSource: CFRunLoopSource?
    var timer: Timer?
    var signalSources: [DispatchSourceSignal] = []
    var enabled = true
    var status: NSStatusItem!
    var stateItem: NSMenuItem!
    var pauseItem: NSMenuItem!
    var setupWindow: NSWindow?
    var setupLabel: NSTextField?
    var windowError = "Waiting for Hill Climb"
    var lastInput = "No W/S input received"
    var mappedPresses = 0
    var mouseDowns = 0
    var mouseUps = 0
    var lastDiagnosticData: Data?
    let diagnosticURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Hill Climb Keyboard/status.json")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.title = "W/S"
        status.button?.toolTip = "Hill Climb: hold W for gas, S for brake"
        let menu = NSMenu()
        stateItem = NSMenuItem(title: "Checking permission…", action: nil, keyEquivalent: "")
        menu.addItem(stateItem)
        menu.addItem(NSMenuItem(title: "W holds gas · S holds brake", action: nil, keyEquivalent: ""))
        menu.addItem(.separator())
        pauseItem = NSMenuItem(title: "Pause key controls", action: #selector(toggleEnabled), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)
        for (title, action) in [("Open Hill Climb", #selector(openGame)),
                                ("Accessibility setup…", #selector(showSetup)),
                                ("Quit Hill Climb Keyboard", #selector(quit))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        status.menu = menu
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(focusChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(releaseForNotification),
            name: NSWorkspace.screensDidSleepNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(releaseForNotification),
            name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in self?.quit() }
            source.resume()
            signalSources.append(source)
        }
        refresh()
        if tap == nil {
            showSetup()
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(prompt)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func game() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == gameID else { return nil }
        return app
    }

    func gameWindow(_ pid: pid_t) -> (CGRect, Bool)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var windowValue: CFTypeRef?
        let windowResult = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &windowValue)
        guard windowResult == .success,
              let value = windowValue, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            windowError = "Focused window unavailable: \(windowResult.rawValue)"
            return nil
        }
        let window = value as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.05)
        var titleValue: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleValue)
        guard (titleValue as? String) == "Hill Climb" else {
            windowError = "Other window: \((titleValue as? String) ?? "untitled")"
            return nil
        }
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
            windowError = "Window bounds unavailable"
            return nil
        }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size), size.width > 300, size.height > 250 else {
            windowError = "Window too small or bounds invalid"
            return nil
        }
        var fullscreenValue: CFTypeRef?
        AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fullscreenValue)
        windowError = "Window ready"
        return (CGRect(origin: position, size: size), (fullscreenValue as? Bool) ?? false)
    }

    func installTap() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
                 | (CGEventMask(1) << CGEventType.keyUp.rawValue)
                 | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let helper = Unmanaged<KeyboardHelper>.fromOpaque(context).takeUnretainedValue()
            return helper.handle(type, event: event)
        }
        guard let newTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        tap = newTap
        tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)
        setupWindow?.orderOut(nil)
    }

    func handle(_ type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            releaseAll()
            if let tap, AXIsProcessTrusted() { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let shortcut = !event.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
        if type == .flagsChanged {
            if shortcut { releaseAll() }
            return Unmanaged.passUnretained(event)
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if code == 53 { releaseAll(); return Unmanaged.passUnretained(event) }
        guard code == 13 || code == 1 else { return Unmanaged.passUnretained(event) }
        if game() != nil {
            lastInput = "\(code == 13 ? "W" : "S") \(type == .keyDown ? "down" : "up")"
        }
        guard enabled, !shortcut, let app = game(), app.processIdentifier == targetPID,
              let bounds = targetBounds else {
            releaseAll()
            return Unmanaged.passUnretained(event)
        }
        if type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return nil }
        held.update(code, down: type == .keyDown)
        if type == .keyDown { mappedPresses += 1 }
        applyPedal(pid: app.processIdentifier, bounds: bounds, fullscreen: targetFullscreen)
        return nil
    }

    func applyPedal(pid: pid_t, bounds: CGRect, fullscreen: Bool) {
        if held.pedal != activePedal {
            releaseMouse()
            if let desired = held.pedal {
                let point = pedalPoint(desired, in: bounds, fullscreen: fullscreen)
                activePedal = desired
                activePoint = point
                activePID = pid
                activeBounds = bounds
                mouseDowns += 1
                mouseEvent(.leftMouseDown, at: point)?.post(tap: .cghidEventTap)
            }
        }
    }

    func mouseEvent(_ type: CGEventType, at point: CGPoint) -> CGEvent? {
        let event = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState),
                            mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.setIntegerValueField(.mouseEventClickState, value: 1)
        event?.setIntegerValueField(.eventSourceUserData, value: eventMarker)
        return event
    }

    func releaseMouse() {
        if let point = activePoint, let pid = activePID {
            mouseUps += 1
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                mouseEvent(.leftMouseUp, at: point)?.post(tap: .cghidEventTap)
            } else {
                mouseEvent(.leftMouseUp, at: point)?.postToPid(pid)
                let cursor = CGEvent(source: nil)?.location ?? point
                mouseEvent(.leftMouseUp, at: cursor)?.post(tap: .cghidEventTap)
            }
        }
        activePedal = nil
        activePoint = nil
        activePID = nil
        activeBounds = nil
    }

    func releaseAll() { held.clear(); releaseMouse() }

    func refresh() {
        defer { writeDiagnostics() }
        if !AXIsProcessTrusted() {
            releaseAll()
            targetPID = nil
            targetBounds = nil
            if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
            stateItem.title = "Accessibility permission needed"
            status.button?.title = "W/S !"
            return
        }
        if tap == nil { installTap() }
        if let tap, !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
        if let app = game(), let (bounds, fullscreen) = gameWindow(app.processIdentifier) {
            targetPID = app.processIdentifier
            targetBounds = bounds
            targetFullscreen = fullscreen
            if activePedal != nil && (activePID != targetPID || activeBounds != bounds) { releaseAll() }
            // Only drop missed releases. Polling never starts a new key press.
            var missedRelease = false
            for code in Array(held.keys) {
                if !CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code)) {
                    held.update(code, down: false)
                    missedRelease = true
                }
            }
            if missedRelease { applyPedal(pid: app.processIdentifier, bounds: bounds, fullscreen: fullscreen) }
        } else {
            if game() == nil { windowError = "Hill Climb is not the active app" }
            targetPID = nil
            targetBounds = nil
            releaseAll()
        }
        status.button?.title = enabled && tap != nil ? "W/S" : "W/S ‖"
        stateItem.title = tap == nil ? "Input access needed — reopen helper" :
            (enabled ? "Ready — active only in Hill Climb" : "Key controls paused")
    }

    func writeDiagnostics() {
        var values: [String: Any] = [
            "accessibilityGranted": AXIsProcessTrusted(),
            "postEventsGranted": CGPreflightPostEventAccess(),
            "listenEventsGranted": CGPreflightListenEventAccess(),
            "secureInputEnabled": IsSecureEventInputEnabled(),
            "tapInstalled": tap != nil,
            "tapEnabled": tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false,
            "enabled": enabled,
            "gameFrontmost": game() != nil,
            "windowStatus": windowError,
            "lastMappedInput": lastInput,
            "mappedPresses": mappedPresses,
            "mouseDowns": mouseDowns,
            "mouseUps": mouseUps,
            "activePedal": activePedal == .gas ? "gas" : (activePedal == .brake ? "brake" : "none"),
            "pid": ProcessInfo.processInfo.processIdentifier
        ]
        if let targetBounds {
            values["windowBounds"] = [targetBounds.minX, targetBounds.minY, targetBounds.width, targetBounds.height]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys, .prettyPrinted]),
              data != lastDiagnosticData else { return }
        try? FileManager.default.createDirectory(at: diagnosticURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: diagnosticURL, options: .atomic)
        lastDiagnosticData = data
    }

    @objc func focusChanged() {
        targetPID = nil
        targetBounds = nil
        releaseAll()
    }
    @objc func releaseForNotification() { releaseAll() }
    @objc func toggleEnabled() {
        enabled.toggle()
        releaseAll()
        pauseItem.title = enabled ? "Pause key controls" : "Resume key controls"
        refresh()
    }
    @objc func openGame() {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/Applications/Hill Climb.app"),
            configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }
    @objc func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc func showSetup() {
        if setupWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 270),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Hill Climb Keyboard"
            window.isReleasedWhenClosed = false
            let title = NSTextField(labelWithString: "Hold W for gas. Hold S for brake.")
            title.font = .boldSystemFont(ofSize: 19)
            title.frame = NSRect(x: 24, y: 212, width: 440, height: 30)
            window.contentView?.addSubview(title)
            let label = NSTextField(wrappingLabelWithString: "Enable Hill Climb Keyboard in System Settings → Privacy & Security → Accessibility. If it is missing, use + and choose it from your Applications folder.\n\nThis lets the helper read W/S and press the pedals while Hill Climb is active. Releasing a key releases its pedal. Escape releases both; switching apps also releases them.")
            label.frame = NSRect(x: 24, y: 66, width: 432, height: 136)
            label.font = .systemFont(ofSize: 13)
            window.contentView?.addSubview(label)
            setupLabel = label
            let button = NSButton(title: "Open Accessibility Settings", target: self, action: #selector(openAccessibility))
            button.bezelStyle = .rounded
            button.frame = NSRect(x: 24, y: 20, width: 244, height: 32)
            window.contentView?.addSubview(button)
            let close = NSButton(title: "Close", target: self, action: #selector(closeSetup))
            close.bezelStyle = .rounded
            close.frame = NSRect(x: 348, y: 20, width: 108, height: 32)
            window.contentView?.addSubview(close)
            window.center()
            setupWindow = window
        }
        setupWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc func closeSetup() { setupWindow?.orderOut(nil) }
    @objc func quit() { releaseAll(); NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) {
        releaseAll()
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
    }
}

if CommandLine.arguments.contains("--self-test") {
    var held = HeldKeys()
    precondition(held.pedal == nil)
    held.update(13, down: true); precondition(held.pedal == .gas)
    held.update(13, down: true); precondition(held.keys.count == 1)
    held.update(1, down: true); precondition(held.pedal == .brake)
    held.update(1, down: false); precondition(held.pedal == .gas)
    held.update(13, down: false); precondition(held.pedal == nil)
    held.update(1, down: true); held.update(13, down: true)
    precondition(held.pedal == .brake)
    held.update(13, down: false); precondition(held.pedal == .brake)
    held.clear(); precondition(held.pedal == nil)
    let bounds = CGRect(x: -800, y: 100, width: 800, height: 600)
    let gas = pedalPoint(.gas, in: bounds, fullscreen: false)
    let brake = pedalPoint(.brake, in: bounds, fullscreen: true)
    precondition(bounds.contains(gas) && bounds.contains(brake))
    precondition(gas.x > bounds.midX && brake.x < bounds.midX)
    precondition(gas.y > bounds.midY && brake.y > bounds.midY)
    print("Passed: held/released keys, repeats, brake priority, transition back to gas, reset, and window-relative positions.")
} else {
    let application = NSApplication.shared
    let helper = KeyboardHelper()
    application.delegate = helper
    application.run()
}
