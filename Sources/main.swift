// DualCursor — gives each pointing device (trackpad, mouse, …) its own remembered cursor
// position. When you switch devices, the cursor jumps back to where that device left it.
//
// How it works:
//   * IOHIDManager watches raw HID input, so we know *which* device just produced activity
//     (normal CGEvents don't say which device moved the pointer).
//   * A CGEvent tap sees each pointer move / click. If the device that caused it isn't the
//     one we last saw, we save the cursor position for the old device and warp the cursor to
//     the new device's saved position.
//
// Two processes: the menu-bar app, and an engine it starts (this same executable with
// `--engine`) that does all of the above. While a game is in front, macOS puts menu-bar apps in
// a background role and throttles them, which showed up as cursor lag; no opt-out helped, but a
// plain child process isn't affected. The engine uses the permissions granted to the app.
//
// Needs: Input Monitoring (for IOHIDManager) and Accessibility (for the event tap).
// Run `DualCursor.app/Contents/MacOS/DualCursor --log` from a terminal to see what it detects.

import Cocoa
import IOKit.hid
import ServiceManagement

let verbose = CommandLine.arguments.contains("--log")
func log(_ s: @autoclosure () -> String) {
    if verbose { FileHandle.standardError.write(Data((s() + "\n").utf8)) }
}

/// App -> engine, one JSON object per line on the engine's stdin.
struct Command: Codable {
    var enabled = true
    var forget = false
}

/// Engine -> app, one JSON object per line on the engine's stdout.
struct Status: Codable {
    struct Entry: Codable { var name: String; var saved: Bool }
    var active: String?
    var devices: [Entry] = []
}

func jsonLine<T: Encodable>(_ value: T) -> Data { try! JSONEncoder().encode(value) + Data("\n".utf8) }

// MARK: Engine

final class Device {
    let key: String
    let name: String
    var lastMotion: TimeInterval = 0   // relative X/Y movement or a button press
    var lastTouch: TimeInterval = 0    // touch-surface activity (absolute X/Y, digitizer)
    init(key: String, name: String) { self.key = key; self.name = name }
}

final class DualCursor {
    var devices: [String: Device] = [:]
    var saved: [String: CGPoint] = [:]
    var activeKey: String?
    var enabled = true
    var tap: CFMachPort?
    var hid: IOHIDManager?
    var lastLocation: CGPoint?   // where the previous pointer event put the cursor

    // How recent HID activity must be to be attributed to a pointer event.
    let motionWindow: TimeInterval = 0.10
    let touchWindow: TimeInterval = 0.25

    var activeName: String? { activeKey.flatMap { devices[$0]?.name } }

    // MARK: Input thread

    // Every pointer event waits for our tap before any app sees it, so a late wake-up here is
    // cursor lag everywhere. All input work, and all state in this class, therefore lives on a
    // realtime thread of its own; other threads go through `perform`.
    private var inputLoop: CFRunLoop!

    init() {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [unowned self] in
            makeRealtime()
            inputLoop = CFRunLoopGetCurrent()
            RunLoop.current.add(Port(), forMode: .common)  // keeps the loop alive when idle
            ready.signal()
            while true { CFRunLoopRunInMode(.defaultMode, .greatestFiniteMagnitude, false) }
        }
        thread.name = "DualCursor input"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    private func makeRealtime() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        func ticks(ms: Double) -> UInt32 { UInt32(ms * 1e6 * Double(tb.denom) / Double(tb.numer)) }
        var policy = thread_time_constraint_policy(
            period: 0, computation: ticks(ms: 0.5), constraint: ticks(ms: 2), preemptible: 1)
        let count = mach_msg_type_number_t(
            MemoryLayout<thread_time_constraint_policy>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(pthread_mach_thread_np(pthread_self()),
                                  thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
            }
        }
        log("realtime input thread -> \(result == KERN_SUCCESS ? "ok" : "failed (\(result))")")
    }

    func perform(_ work: @escaping () -> Void) {
        CFRunLoopPerformBlock(inputLoop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(inputLoop)
    }

    // Written from a queue of its own, so a slow reader can't hold up input.
    private let statusQueue = DispatchQueue(label: "status")
    private func reportStatus() {
        let status = Status(active: activeName, devices: devices.values.map {
            Status.Entry(name: $0.name, saved: saved[$0.key] != nil)
        })
        statusQueue.async { FileHandle.standardOutput.write(jsonLine(status)) }
    }

    /// Input thread only. Keeps retrying the event tap until Accessibility is granted.
    func start() {
        startHID()
        if startTap() { return }
        log("event tap not available yet (grant Accessibility); retrying every 2s")
        let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 2, 2, 0, 0) { [unowned self] t in
            guard startTap() else { return }
            CFRunLoopTimerInvalidate(t)
            // HID access may also just have been granted; reopen to be safe.
            if let hid { IOHIDManagerClose(hid, IOOptionBits(kIOHIDOptionsTypeNone)) }
            startHID()
        }
        CFRunLoopAddTimer(inputLoop, timer, .commonModes)
    }

    // With --log: how old raw input and pointer events are when they reach us, and how long we
    // hold each pointer event. Old pointer events next to fresh raw input mean the delay
    // happened before our tap, not on this thread.
    private var hidAges: [Double] = [], ages: [Double] = [], holds: [Double] = []

    private func nowMs() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6 }

    private static let msPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e6
    }()

    private func recordStats(age: Double, hold: Double) {
        ages.append(age)
        holds.append(hold)
        guard ages.count == 500 else { return }
        func summary(_ v: [Double]) -> String {
            guard !v.isEmpty else { return "none" }
            let s = v.sorted()
            return String(format: "%.2f/%.2f/%.2f", s[s.count / 2], s[s.count * 99 / 100], s[s.count - 1])
        }
        log("\(Date().formatted(date: .omitted, time: .standard)) ms median/p99/max: "
            + "raw motion age \(summary(hidAges)), event age \(summary(ages)), held \(summary(holds))")
        hidAges.removeAll(keepingCapacity: true)
        ages.removeAll(keepingCapacity: true)
        holds.removeAll(keepingCapacity: true)
    }

    // MARK: HID

    func startHID() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Int]] = [
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Mouse],
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Pointer],
            [kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer, kIOHIDDeviceUsageKey: kHIDUsage_Dig_TouchPad],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(manager, { ctx, _, _, value in
            Unmanaged<DualCursor>.fromOpaque(ctx!).takeUnretainedValue().handleHID(value)
        }, ctx)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            let me = Unmanaged<DualCursor>.fromOpaque(ctx!).takeUnretainedValue()
            let d = me.device(for: device)
            log("device attached: \(d.name) [\(d.key)]")
            me.reportStatus()
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            Unmanaged<DualCursor>.fromOpaque(ctx!).takeUnretainedValue().known[device] = nil
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, inputLoop, CFRunLoopMode.commonModes.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        log("IOHIDManagerOpen -> \(result == kIOReturnSuccess ? "ok" : String(format: "0x%08x", result))")
        hid = manager
    }

    private func prop(_ d: IOHIDDevice, _ key: String) -> Any? {
        IOHIDDeviceGetProperty(d, key as CFString)
    }

    /// One logical device per vendor/product/name, so a trackpad's several HID interfaces
    /// (mouse-compatible + digitizer) count as the same device.
    func device(for d: IOHIDDevice) -> Device {
        if let hit = known[d] { return hit }
        let dev = lookUp(d)
        known[d] = dev
        return dev
    }

    // Reading the properties is slow and input values arrive by the thousand, so do it once.
    private var known: [IOHIDDevice: Device] = [:]

    private func lookUp(_ d: IOHIDDevice) -> Device {
        let vendor = prop(d, kIOHIDVendorIDKey) as? Int ?? 0
        let product = prop(d, kIOHIDProductIDKey) as? Int ?? 0
        let name = prop(d, kIOHIDProductKey) as? String ?? "Unknown device"
        let key = "\(vendor):\(product):\(name)"
        if let existing = devices[key] { return existing }
        let dev = Device(key: key, name: name)
        devices[key] = dev
        return dev
    }

    func handleHID(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let page = Int(IOHIDElementGetUsagePage(element))
        let usage = Int(IOHIDElementGetUsage(element))
        let v = IOHIDValueGetIntegerValue(value)
        let dev = device(for: IOHIDElementGetDevice(element))
        let now = ProcessInfo.processInfo.systemUptime

        switch page {
        case kHIDPage_GenericDesktop where usage == kHIDUsage_GD_X || usage == kHIDUsage_GD_Y:
            if IOHIDElementIsRelative(element) {
                if v != 0 {
                    dev.lastMotion = now
                    if verbose, hidAges.count < 100_000 {
                        hidAges.append(nowMs() - Double(IOHIDValueGetTimeStamp(value)) * Self.msPerTick)
                    }
                }
            } else {
                dev.lastTouch = now
            }
        case kHIDPage_Button:
            if v != 0 { dev.lastMotion = now }
        case kHIDPage_Digitizer:
            dev.lastTouch = now
        default:
            break
        }
    }

    /// The device most likely responsible for a pointer event happening now.
    /// Real relative motion / button presses win over mere touch-surface contact, so a palm
    /// resting on the trackpad doesn't steal the cursor while you use the mouse.
    func currentSource(now: TimeInterval) -> Device? {
        if let m = devices.values.filter({ now - $0.lastMotion < motionWindow })
            .max(by: { $0.lastMotion < $1.lastMotion }) {
            return m
        }
        return devices.values.filter({ now - $0.lastTouch < touchWindow })
            .max(by: { $0.lastTouch < $1.lastTouch })
    }

    // MARK: Event tap

    @discardableResult
    func startTap() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, ctx in
                let me = Unmanaged<DualCursor>.fromOpaque(ctx!).takeUnretainedValue()
                guard verbose else { return me.handleEvent(type, event) }
                let start = me.nowMs()
                let age = start - Double(event.timestamp) / 1e6
                defer { me.recordStats(age: age, hold: me.nowMs() - start) }
                return me.handleEvent(type, event)
            },
            userInfo: ctx)
        else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(inputLoop, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        tap = port
        log("event tap started")
        return true
    }

    func handleEvent(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard enabled else { return Unmanaged.passUnretained(event) }

        let isMove = type == .mouseMoved || type == .leftMouseDragged
            || type == .rightMouseDragged || type == .otherMouseDragged
        let dx = isMove ? event.getIntegerValueField(.mouseEventDeltaX) : 0
        let dy = isMove ? event.getIntegerValueField(.mouseEventDeltaY) : 0
        let location = event.location
        var seenAt = location
        defer { lastLocation = seenAt }

        // A game in mouselook detaches the cursor from the mouse: deltas keep coming while the
        // location stays put. Warping (and re-associating) then would break its camera control,
        // so leave the switch for later, once the cursor moves freely again.
        let locked = (dx != 0 || dy != 0) && lastLocation == location

        let now = ProcessInfo.processInfo.systemUptime
        guard !locked, let src = currentSource(now: now), src.key != activeKey else {
            return Unmanaged.passUnretained(event)
        }

        // Where the cursor was before this event's delta: the previous device's spot.
        let before = CGPoint(x: location.x - CGFloat(dx), y: location.y - CGFloat(dy))
        if let old = activeKey { saved[old] = before }

        let previous = activeName ?? "none"
        activeKey = src.key
        defer { reportStatus() }

        // Mid-drag, a jump would drag whatever is being held (or spin a game camera): just
        // hand the cursor over where it is.
        let dragging = type == .leftMouseDragged || type == .rightMouseDragged
            || type == .otherMouseDragged
        guard !dragging, let target = saved[src.key], isOnScreen(target) else {
            log("switch \(previous) -> \(src.name): keeping cursor where it is")
            return Unmanaged.passUnretained(event)
        }

        event.location = target
        // Games that draw their own cursor (World of Warcraft, …) move it by adding up deltas
        // and never see a warp, so make the jump part of this event's delta as well.
        if isMove {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64((target.x - before.x).rounded()))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64((target.y - before.y).rounded()))
        }
        CGWarpMouseCursorPosition(target)
        CGAssociateMouseAndMouseCursorPosition(1)  // no post-warp freeze
        seenAt = target
        log("switch \(previous) -> \(src.name): restored (\(Int(target.x)), \(Int(target.y)))")
        return Unmanaged.passUnretained(event)
    }

    func isOnScreen(_ p: CGPoint) -> Bool {
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(p, 0, nil, &count)
        return count > 0
    }

    func forgetPositions() {
        saved.removeAll()
        reportStatus()
    }
}

func runEngine() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let dc = DualCursor()
    dc.perform { dc.start() }
    // The app's end of the pipe closes when it quits or dies, which ends this loop too.
    while let line = readLine() {
        guard let command = try? JSONDecoder().decode(Command.self, from: Data(line.utf8)) else { continue }
        dc.perform {
            dc.enabled = command.enabled
            if command.forget { dc.forgetPositions() }
        }
    }
    exit(0)
}

// MARK: Engine client

/// Runs the engine process and mirrors its state for the menu. Main thread only.
final class Engine {
    private(set) var status = Status()
    var enabled = true { didSet { send() } }
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()

    static let pausedAppsKey = "pausedBundleIDs"
    var pausedBundleIDs = Set(UserDefaults.standard.stringArray(forKey: pausedAppsKey) ?? []) {
        didSet {
            UserDefaults.standard.set(pausedBundleIDs.sorted(), forKey: Self.pausedAppsKey)
            send()
        }
    }
    private var frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

    init() {
        signal(SIGPIPE, SIG_IGN)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.frontmostBundleID = app?.bundleIdentifier
            self?.send()
        }
    }

    func start() {
        let p = Process(), toEngine = Pipe(), fromEngine = Pipe()
        p.executableURL = Bundle.main.executableURL
        p.arguments = ["--engine"] + (verbose ? ["--log"] : [])
        p.standardInput = toEngine
        p.standardOutput = fromEngine
        // --log output goes to our stdout. Duplicated, because Process sets up the child's fd 1
        // first and would then take fd 1 to mean the status pipe.
        p.standardError = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: true)
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                log("engine stopped; restarting it")
                self?.start()
            }
        }
        fromEngine.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil }
            DispatchQueue.main.async { self?.receive(data) }
        }
        buffer.removeAll()
        status = Status()
        do { try p.run() } catch { return log("could not start the engine: \(error)") }
        process = p
        input = toEngine.fileHandleForWriting
        send()
    }

    func forgetPositions() { send(forget: true) }

    private func send(forget: Bool = false) {
        let paused = frontmostBundleID.map(pausedBundleIDs.contains) ?? false
        try? input?.write(contentsOf: jsonLine(Command(enabled: enabled && !paused, forget: forget)))
    }

    private func receive(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            if let s = try? JSONDecoder().decode(Status.self, from: buffer[..<end]) { status = s }
            buffer.removeSubrange(...end)
        }
    }
}

// MARK: Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let engine = Engine()
    var item: NSStatusItem!

    func applicationDidFinishLaunching(_ note: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "DualCursor")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu

        // Ask for both permissions up front (each shows a system prompt the first time).
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)

        engine.start()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let hidOK = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        let axOK = AXIsProcessTrusted()
        if !hidOK || !axOK {
            let missing = [hidOK ? nil : "Input Monitoring", axOK ? nil : "Accessibility"].compactMap { $0 }
            menu.addItem(disabled("⚠︎ Needs: \(missing.joined(separator: ", "))"))
            menu.addItem(withTitle: "Open Privacy Settings…", action: #selector(openPrivacy), keyEquivalent: "")
                .target = self
            menu.addItem(.separator())
        }

        let (active, devices) = (engine.status.active, engine.status.devices)
        menu.addItem(disabled("Active: \(active ?? "—")"))
        if !devices.isEmpty {
            menu.addItem(disabled("Devices:"))
            for d in devices.sorted(by: { $0.name < $1.name }) {
                menu.addItem(disabled((d.saved ? "  • " : "    ") + d.name))
            }
        }
        menu.addItem(.separator())

        let toggle = menu.addItem(withTitle: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
        toggle.target = self
        toggle.state = engine.enabled ? .on : .off

        menu.addItem(pauseMenu())

        menu.addItem(withTitle: "Forget Saved Positions", action: #selector(forget), keyEquivalent: "").target = self

        let login = menu.addItem(withTitle: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off

        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit DualCursor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    /// "Pause In" submenu: running apps (plus any already paused) — DualCursor stays out of the
    /// way while a checked app is frontmost. For games that read the mouse in their own way.
    private func pauseMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "Pause In", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        var names: [String: String] = [:]
        let paused = engine.pausedBundleIDs
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier {
                names[id] = app.localizedName ?? id
            }
        }
        for id in paused where names[id] == nil {
            names[id] = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                .map { FileManager.default.displayName(atPath: $0.path) } ?? id
        }
        for (id, name) in names.sorted(by: { $0.value.localizedCaseInsensitiveCompare($1.value) == .orderedAscending }) {
            let i = sub.addItem(withTitle: name, action: #selector(togglePaused(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = id
            i.state = paused.contains(id) ? .on : .off
        }
        parent.submenu = sub
        if !paused.isEmpty { parent.title = "Pause In (\(paused.count))" }
        return parent
    }

    @objc func togglePaused(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if engine.pausedBundleIDs.remove(id) == nil { engine.pausedBundleIDs.insert(id) }
    }

    @objc func toggleEnabled() { engine.enabled.toggle() }
    @objc func forget() { engine.forgetPositions() }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    @objc func openPrivacy() {
        let pane = AXIsProcessTrusted() ? "Privacy_ListenEvent" : "Privacy_Accessibility"
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
}

if CommandLine.arguments.contains("--engine") { runEngine() }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
