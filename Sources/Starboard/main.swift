import AppKit
import Carbon.HIToolbox
import ServiceManagement

// Device-dependent right Command bit (IOKit NX_DEVICERCMDKEYMASK); `.command` alone can't tell left from right.
let rightCommandMask: UInt = 0x10
let rightShiftMask: UInt = 0x04 // NX_DEVICERSHIFTKEYMASK
let hotKeySignature: OSType = 0x7374_7262 // "strb"
let assignFlag: UInt32 = 1 << 31 // marks cmd+opt hotkey IDs, the rest of the ID is the key's unicode scalar
let windowFlag: UInt32 = 1 << 30 // marks cmd+digit window hotkey IDs

let debugEnabled = ProcessInfo.processInfo.environment["STARBOARD_DEBUG"] != nil

func debug(_ message: @autoclosure () -> String) {
    if debugEnabled { FileHandle.standardError.write(Data((message() + "\n").utf8)) }
}

/// Runs `body` and logs its duration in debug mode.
func timed<T>(_ label: String, _ body: () -> T) -> T {
    guard debugEnabled else { return body() }
    let start = DispatchTime.now()
    defer { debug(String(format: "%@ %.2f ms", label, Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)) }
    return body()
}

/// Lowercase first ASCII letter of an app name, accents folded (Übersicht -> u); digits are reserved for windows.
func letter(of name: String) -> Character? {
    let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
    guard let c = folded.first(where: \.isLetter), c.isASCII else { return nil }
    return c
}

struct Candidate {
    var bundleID: String
    var name: String
    var running: Bool
    var uses: Int
}

/// Ordered bundle IDs per key: the static assignment first, then running apps by use count.
/// A key with no app yet falls back to its most-used non-running app, so pressing it launches that app.
func targets(_ candidates: [Candidate], assignments: [Character: String]) -> [Character: [String]] {
    let assigned = Set(assignments.values)
    var result = assignments.mapValues { [$0] }
    let dynamic = candidates.filter { !assigned.contains($0.bundleID) }
        .sorted { $0.uses != $1.uses ? $0.uses > $1.uses : $0.name < $1.name }
    for c in dynamic where c.running {
        if let key = letter(of: c.name) { result[key, default: []].append(c.bundleID) }
    }
    // Only previously used apps are launchable.
    for c in dynamic where !c.running && c.uses > 0 {
        if let key = letter(of: c.name), result[key] == nil { result[key] = [c.bundleID] }
    }
    return result
}

/// Maps characters to virtual key codes for the current layout, so QWERTZ/AZERTY letters hit the right physical key.
func keyCodesByCharacter() -> [Character: UInt32] {
    guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
    let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
    var map: [Character: UInt32] = [:]
    data.withUnsafeBytes { bytes in
        guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
        for code in UInt16(0)..<128 {
            var deadKeys: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, 4, &length, &chars)
            guard status == noErr, length == 1,
                  let c = String(utf16CodeUnits: chars, count: 1).lowercased().first else { continue }
            if map[c] == nil { map[c] = UInt32(code) } // lower codes first: main row digits win over keypad
        }
    }
    return map
}

func axValue<T>(_ element: AXUIElement, _ attribute: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value as? T
}

/// Titled, non-minimized standard windows of an app on the current Space, front to back.
func cyclableWindows(pid: pid_t) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5) // a hung app must not freeze the switcher
    let windows: [AXUIElement] = axValue(app, kAXWindowsAttribute) ?? []
    return windows.filter {
        axValue($0, kAXSubroleAttribute) == kAXStandardWindowSubrole as String
            && !(axValue($0, kAXTitleAttribute) ?? "").isEmpty
            && axValue($0, kAXMinimizedAttribute) != true
    }
}

// Private but long-stable AX SPI (used by AltTab, Rectangle) mapping an AX window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: inout CGWindowID) -> AXError

/// Cyclable windows in creation order (ascending CGWindowID), so numbers don't shift as focus changes.
func numberedWindows(pid: pid_t) -> [AXUIElement] {
    func windowID(_ window: AXUIElement) -> CGWindowID {
        var id: CGWindowID = 0
        _ = _AXUIElementGetWindow(window, &id)
        return id
    }
    return Array(cyclableWindows(pid: pid).sorted { windowID($0) < windowID($1) }.prefix(9))
}

struct Usage: Codable {
    var name: String
    var uses: Int
}

final class Switcher: NSObject, NSMenuDelegate {
    private var hotKeys: [EventHotKeyRef] = []
    private var groups: [Character: [String]] = [:]
    private var candidates: [String: Candidate] = [:]
    private var rightCommandDown = false
    private let overlay = Overlay()
    private let defaults = UserDefaults.standard
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var keyCodes = keyCodesByCharacter()
    private var icons: [String: NSImage] = [:]

    // Settings live in memory and are written through, so the right Command path never decodes defaults.

    /// Static key assignments, key -> bundle ID.
    private var assignments: [Character: String] {
        didSet { defaults.set(Dictionary(uniqueKeysWithValues: assignments.map { (String($0.key), $0.value) }), forKey: "assignments") }
    }

    /// Activation counts per bundle ID, also the memory of which apps can be launched by letter.
    private var usage: [String: Usage] {
        didSet { defaults.set(try? PropertyListEncoder().encode(usage), forKey: "usage") }
    }

    override init() {
        let stored = defaults.dictionary(forKey: "assignments") as? [String: String] ?? [:]
        assignments = stored.reduce(into: [:]) { result, pair in if let key = pair.key.first { result[key] = pair.value } }
        usage = defaults.data(forKey: "usage").flatMap { try? PropertyListDecoder().decode([String: Usage].self, from: $0) } ?? [:]
        super.init()
        statusItem.button?.title = "⌘"
        statusItem.menu = NSMenu()
        statusItem.menu?.delegate = self
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in self?.keyCodes = keyCodesByCharacter() }
        // Pay the first-render and icon-loading cost now instead of on the first right Command hold.
        DispatchQueue.main.async { [self] in
            computeGroups()
            overlay.prewarm(content())
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            recordUse(app)
            overlay.refresh(content()) // move the frontmost highlight while right Command stays held
        }
    }

    /// Overlay content: letters in key order with apps in switching order, then the front app's numbered windows.
    private func content() -> SwitcherView {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let front = frontApp?.bundleIdentifier
        let assigned = assignments
        var windows: [SwitcherWindow] = []
        if let frontApp, AXIsProcessTrusted() {
            let focused: AXUIElement? = axValue(AXUIElementCreateApplication(frontApp.processIdentifier), kAXFocusedWindowAttribute)
            windows = numberedWindows(pid: frontApp.processIdentifier).enumerated().map { index, window in
                SwitcherWindow(number: index + 1, title: axValue(window, kAXTitleAttribute) ?? "",
                               focused: focused.map { CFEqual($0, window) } ?? false)
            }
        }
        var running: [String: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let id = app.bundleIdentifier, running[id] == nil { running[id] = app }
        }
        let rows = groups.sorted { $0.key < $1.key }.map { key, ids in
            SwitcherRow(key: key, apps: ids.map { id in
                SwitcherApp(bundleID: id, name: candidates[id]?.name ?? running[id]?.localizedName ?? id, icon: icon(for: id, running[id]),
                            running: running[id] != nil, assigned: assigned[key] == id, frontmost: id == front)
            })
        }
        return SwitcherView(rows: rows, windows: windows.count > 1 ? windows : [])
    }

    // Icons are cached for the app's lifetime; an app's icon change shows after relaunch.
    private func icon(for bundleID: String, _ running: NSRunningApplication?) -> NSImage {
        if let cached = icons[bundleID] { return cached }
        let icon = running?.icon
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil)!
        icons[bundleID] = icon
        return icon
    }

    private func recordUse(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular, let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier else { return }
        usage[id, default: Usage(name: "", uses: 0)].uses += 1
        usage[id]?.name = app.localizedName ?? id
    }

    func flagsChanged(_ event: NSEvent) {
        let down = event.modifierFlags.rawValue & rightCommandMask != 0
        guard down != rightCommandDown else { return }
        rightCommandDown = down
        debug("right command \(down ? "down" : "up")")
        if down {
            timed("register hotkeys") { registerHotKeys() }
            overlay.show(after: 0.15) { [weak self] in
                guard let self else { return SwitcherView(rows: [], windows: []) }
                return timed("overlay content") { self.content() }
            }
        } else {
            unregisterHotKeys()
            overlay.hide()
        }
    }

    private func computeGroups() {
        candidates = [:]
        for (id, use) in usage {
            candidates[id] = Candidate(bundleID: id, name: use.name, running: false, uses: use.uses)
        }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier else { continue }
            candidates[id] = Candidate(bundleID: id, name: app.localizedName ?? id, running: true, uses: usage[id]?.uses ?? 0)
        }
        groups = targets(Array(candidates.values), assignments: assignments)
    }

    private func registerHotKeys() {
        computeGroups()
        let keys = keyCodes.filter { $0.key.isASCII }
        // Plain switching hotkeys first: a letter typed right after right Command must already be caught,
        // otherwise it reaches the front app as an ordinary Command shortcut.
        for (c, code) in keys where c.isLetter && groups[c] != nil {
            if let scalar = c.unicodeScalars.first?.value { register(code, modifiers: cmdKey, id: scalar) }
        }
        for (c, code) in keys {
            guard let scalar = c.unicodeScalars.first?.value else { continue }
            if c.isLetter {
                if groups[c] != nil { register(code, modifiers: cmdKey | shiftKey, id: scalar) } // right Shift forces app cycling
                register(code, modifiers: cmdKey | optionKey, id: scalar | assignFlag)
            } else if let number = c.wholeNumberValue, (1...9).contains(number) {
                register(code, modifiers: cmdKey, id: UInt32(number) | windowFlag)
            }
        }
        debug("registered \(hotKeys.count) hotkeys, targets: \(groups.keys.sorted())")
    }

    private func register(_ code: UInt32, modifiers: Int, id: UInt32) {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: hotKeySignature, id: id)
        let status = RegisterEventHotKey(code, UInt32(modifiers), hotKeyID, GetEventDispatcherTarget(), 0, &ref)
        if status == noErr, let ref { hotKeys.append(ref) } else { debug("register \(id) failed: \(status)") }
    }

    private func unregisterHotKeys() {
        hotKeys.forEach { UnregisterEventHotKey($0) }
        hotKeys.removeAll()
    }

    func hotKeyPressed(_ id: UInt32) {
        if id & windowFlag != 0 { return focusWindow(Int(id & ~windowFlag)) }
        guard let scalar = Unicode.Scalar(id & ~assignFlag) else { return }
        let key = Character(scalar)
        timed("handle \(key)") { id & assignFlag != 0 ? toggleAssignment(key) : switchTo(key) }
    }

    private func switchTo(_ key: Character) {
        guard let ids = groups[key], !ids.isEmpty else { return }
        debug("pressed \(key): \(ids)")
        let front = NSWorkspace.shared.frontmostApplication
        guard let front, let current = ids.firstIndex(of: front.bundleIdentifier ?? "") else { return open(ids[0]) }
        let forceAppCycle = NSEvent.modifierFlags.rawValue & rightShiftMask != 0
        // Fixed "already focused" order: windows, then same-letter apps, then hide.
        if !forceAppCycle, cycleWindows(of: front) { return }
        if ids.count > 1 { open(ids[(current + 1) % ids.count]) } else if !forceAppCycle { front.hide() }
    }

    private var promptedForAccessibility = false

    /// Asks for Accessibility once per launch; window features silently fall back without it.
    private func accessibilityTrusted() -> Bool {
        let prompt = !promptedForAccessibility
        promptedForAccessibility = true
        return AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): prompt] as CFDictionary)
    }

    private func raise(_ window: AXUIElement) {
        debug("raising window \(axValue(window, kAXTitleAttribute) ?? "?")")
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    /// Raises the backmost window of a multi-window app, so repeated presses rotate through all of them.
    private func cycleWindows(of app: NSRunningApplication) -> Bool {
        guard accessibilityTrusted() else { return false }
        let windows = cyclableWindows(pid: app.processIdentifier)
        guard windows.count > 1, let target = windows.last else { return false }
        raise(target)
        return true
    }

    private func focusWindow(_ number: Int) {
        guard let front = NSWorkspace.shared.frontmostApplication, accessibilityTrusted() else { return }
        let windows = numberedWindows(pid: front.processIdentifier)
        guard windows.indices.contains(number - 1) else { return }
        raise(windows[number - 1])
        // Raising a window doesn't activate the app, so the overlay must be refreshed by hand.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            overlay.refresh(content())
        }
    }

    private func open(_ bundleID: String) {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            app.unhide()
            app.activate()
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func toggleAssignment(_ key: Character) {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return }
        let unassign = assignments[key] == id
        var updated = assignments.filter { $0.value != id } // one key per app
        if !unassign { updated[key] = id }
        assignments = updated // single assignment, single defaults write
        debug("\(unassign ? "unassigned" : "assigned") \(key) -> \(id)")
        flash(unassign ? "⌘ −\(key.uppercased())" : "⌘ \(key.uppercased())")
        DispatchQueue.main.async { [self] in // rebuild outside the hotkey callback that is still running
            unregisterHotKeys()
            if rightCommandDown { registerHotKeys() }
            overlay.refresh(content())
        }
    }

    private func flash(_ title: String) {
        statusItem.button?.title = title
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.statusItem.button?.title = "⌘" }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let names = usage
        for (key, id) in assignments.sorted(by: { $0.key < $1.key }) {
            menu.addItem(withTitle: "\(key.uppercased())   \(names[id]?.name ?? id)", action: nil, keyEquivalent: "")
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        let login = menu.addItem(withTitle: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        if Bundle.main.bundleIdentifier == nil { login.action = nil } // SMAppService needs the .app bundle
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Starboard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            debug("launch at login: \(error)")
            NSSound.beep()
        }
    }
}

func selfTest() {
    let candidates = [
        Candidate(bundleID: "com.apple.finder", name: "Finder", running: true, uses: 5),
        Candidate(bundleID: "org.mozilla.firefox", name: "Firefox", running: true, uses: 9),
        Candidate(bundleID: "net.kovidgoyal.kitty", name: "kitty", running: false, uses: 3),
        Candidate(bundleID: "com.apple.QuickTimePlayerX", name: "QuickTime Player", running: false, uses: 0),
        Candidate(bundleID: "com.apple.Terminal", name: "Terminal", running: true, uses: 1),
        Candidate(bundleID: "com.spotify.client", name: "Spotify", running: false, uses: 2),
        Candidate(bundleID: "com.apple.Safari", name: "Safari", running: true, uses: 0),
    ]
    let result = targets(candidates, assignments: ["x": "com.apple.Terminal"])
    let expected: [Character: [String]] = [
        "f": ["org.mozilla.firefox", "com.apple.finder"], // running, most used first
        "k": ["net.kovidgoyal.kitty"], // not running but used: launchable
        "s": ["com.apple.Safari"], // a running app beats a more used non-running one
        "x": ["com.apple.Terminal"], // static assignment replaces its dynamic letter
    ]
    assert(result == expected, "targets: \(result)")
    assert(letter(of: " 1Password") == "p" && letter(of: "Übersicht") == "u" && letter(of: "微信") == nil, "letter")
    assert(keyCodesByCharacter()["a"] == UInt32(kVK_ANSI_A), "layout map")
    print("selftest ok")
}

if CommandLine.arguments.contains("--selftest") {
    selfTest()
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let switcher = Switcher()
debug("started, accessibility trusted: \(AXIsProcessTrusted())")

NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { switcher.flagsChanged($0) }
NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { switcher.flagsChanged($0); return $0 }

var pressedSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ in
    var id = EventHotKeyID()
    GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                      nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
    if id.signature == hotKeySignature { switcher.hotKeyPressed(id.id) }
    return noErr
}, 1, &pressedSpec, nil, nil)

app.run()
