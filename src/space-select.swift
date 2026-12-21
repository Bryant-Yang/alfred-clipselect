import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

private let alfredBundleID = "com.runningwithcrayons.Alfred"
private let keyZFallback: Int64 = 6
private let keySpace: Int64 = 49
private let keyBackspace: Int64 = 51
private let keyForwardDelete: Int64 = 117
private let keyReturnInt: Int64 = 36
private let keyEnter: Int64 = 76
private let keyTab: Int64 = 48
private let keyEscape: Int64 = 53
private let keyUp: Int64 = 126
private let keyDown: Int64 = 125
private let keyPageUp: Int64 = 116
private let keyPageDown: Int64 = 121
private let keyHome: Int64 = 115
private let keyEnd: Int64 = 119

private func isZKeyEvent(_ event: CGEvent, keyCode: Int64) -> Bool {
    var chars = [UniChar](repeating: 0, count: 4)
    var length = 0
    event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
    if length > 0 {
        let str = String(utf16CodeUnits: chars, count: length).lowercased()
        if str == "z" { return true }
        // Non-empty non-Z character (e.g., AZERTY 'w' at keyCode 6) should NOT trigger Undo.
        if !str.trimmingCharacters(in: .controlCharacters).isEmpty { return false }
    }
    return keyCode == keyZFallback
}

private final class Watcher {
    let statePath: String
    let heartbeatPath: String
    let session: String
    let undoDir: String?
    let undoFlagPath: String?
    let intentPath: String?
    let alfredPID: pid_t
    let axApp: AXUIElement
    let startTime = Date()

    var tap: CFMachPort?
    var hasSeenWindow = false
    var typingMode = false
    var swallowedKeys: Set<Int64> = []
    var remappedKeys: [Int64: CGEventFlags] = [:]
    var exiting = false

    init(
        statePath: String,
        heartbeatPath: String,
        session: String,
        undoDir: String?,
        undoFlagPath: String?,
        intentPath: String?,
        alfredPID: pid_t
    ) {
        self.statePath = statePath
        self.heartbeatPath = heartbeatPath
        self.session = session
        self.undoDir = undoDir
        self.undoFlagPath = undoFlagPath
        self.intentPath = intentPath
        self.alfredPID = alfredPID
        self.axApp = AXUIElementCreateApplication(alfredPID)
    }

    func alfredWindows() -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else {
            return []
        }
        return windows
    }

    func hasMarkedText(_ element: AXUIElement, utf16Length: Int) -> Bool {
        guard utf16Length > 0 else { return false }
        var range = CFRange(location: 0, length: utf16Length)
        guard let axRange = AXValueCreate(.cfRange, &range) else { return false }
        var attrRef: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXAttributedStringForRangeParameterizedAttribute as CFString,
            axRange,
            &attrRef
        )
        guard err == .success, let attrString = attrRef as? NSAttributedString else {
            return false
        }
        var foundUnderline = false
        let fullRange = NSRange(location: 0, length: attrString.length)
        attrString.enumerateAttribute(NSAttributedString.Key("AXUnderline"), in: fullRange, options: []) { value, _, stop in
            if let num = value as? NSNumber, num.intValue != 0 {
                foundUnderline = true
                stop.pointee = true
            }
        }
        return foundUnderline
    }

    func focusedSearchFieldState() -> (text: String, marked: Bool)? {
        let windows = alfredWindows()
        guard windows.count == 1 else { return nil }
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused else {
            return nil
        }
        let axElement = element as! AXUIElement
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axElement, kAXRoleAttribute as CFString, &roleRef) == .success,
              let role = roleRef as? String,
              role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) else {
            return nil
        }
        var valueRef: CFTypeRef?
        let text: String
        if AXUIElementCopyAttributeValue(axElement, kAXValueAttribute as CFString, &valueRef) == .success,
           let str = valueRef as? String {
            text = str
        } else {
            text = ""
        }
        let marked = text.isEmpty ? false : hasMarkedText(axElement, utf16Length: text.utf16.count)
        return (text, marked)
    }

    func currentSessionMatches() -> Bool {
        guard let data = FileManager.default.contents(atPath: statePath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let currentSession = obj["session"] as? String else {
            return false
        }
        return currentSession == session
    }

    func sessionStillValid() -> Bool {
        let now = Date()
        if now.timeIntervalSince(startTime) > 600 { return false }
        guard currentSessionMatches() else { return false }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: heartbeatPath),
           let modified = attrs[.modificationDate] as? Date {
            if now.timeIntervalSince(modified) > 2.5 {
                return false
            }
        } else if now.timeIntervalSince(startTime) > 2.5 {
            return false
        }

        let windowCount = alfredWindows().count
        if windowCount > 0 {
            hasSeenWindow = true
        } else if hasSeenWindow {
            return false
        } else if now.timeIntervalSince(startTime) > 5.0 {
            return false
        }

        return true
    }

    func cleanupSessionPrivacyData() {
        let fm = FileManager.default
        if let undoDir = undoDir, fm.fileExists(atPath: undoDir) {
            try? fm.removeItem(atPath: undoDir)
        }
        if currentSessionMatches() {
            try? fm.removeItem(atPath: statePath)
            try? fm.removeItem(atPath: heartbeatPath)
            if let intentPath = intentPath {
                try? fm.removeItem(atPath: intentPath)
            }
        }
    }

    func shutdown() {
        guard !exiting else { return }
        exiting = true
        if let tap = tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        cleanupSessionPrivacyData()
        CFRunLoopStop(CFRunLoopGetMain())
    }

    func hasUndoAvailable() -> Bool {
        guard let flag = undoFlagPath else { return false }
        return access(flag, F_OK) == 0
    }

    func writeIntent(_ action: String) {
        guard let intentPath = intentPath else { return }
        let payload: [String: Any] = [
            "session": session,
            "action": action,
            "ts": Date().timeIntervalSince1970
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
            try? data.write(to: URL(fileURLWithPath: intentPath), options: .atomic)
        }
    }

    func clearIntent() {
        guard let intentPath = intentPath else { return }
        unlink(intentPath)
    }

    func transformToReturn(_ event: CGEvent, flags: CGEventFlags) {
        event.setIntegerValueField(.keyboardEventKeycode, value: keyReturnInt)
        event.flags = flags
        var cr: UniChar = 13
        event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &cr)
    }

    func resetAlfredModifiers(for flags: CGEventFlags) {
        let modKey: CGKeyCode = flags.contains(.maskControl) ? 59 : 55
        if let reset = CGEvent(keyboardEventSource: nil, virtualKey: modKey, keyDown: false) {
            reset.type = .flagsChanged
            reset.flags = []
            reset.postToPid(alfredPID)
        }
    }

    func runUndoAction() {
        let clipselectPath = URL(fileURLWithPath: CommandLine.arguments[0])
            .standardizedFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("clipselect")
            .path
        guard FileManager.default.isExecutableFile(atPath: clipselectPath) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: clipselectPath)
            proc.arguments = ["action", "", "undo"]
            var env = ProcessInfo.processInfo.environment
            env["clipSession"] = self.session
            proc.environment = env
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            proc.waitUntilExit()
        }
    }

    func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = tap, !exiting {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .keyUp {
            if swallowedKeys.remove(keyCode) != nil {
                return nil
            }
            if let flags = remappedKeys.removeValue(forKey: keyCode) {
                transformToReturn(event, flags: [])
                DispatchQueue.main.async { self.resetAlfredModifiers(for: flags) }
                return Unmanaged.passUnretained(event)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        guard let field = focusedSearchFieldState() else {
            if hasSeenWindow && alfredWindows().isEmpty {
                DispatchQueue.main.async { self.shutdown() }
            }
            return Unmanaged.passUnretained(event)
        }
        hasSeenWindow = true

        let mods = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])

        switch keyCode {
        case keyReturnInt, keyEnter:
            clearIntent()
            if !field.marked {
                typingMode = false
            }
            return Unmanaged.passUnretained(event)

        case keyUp, keyDown, keyPageUp, keyPageDown, keyHome, keyEnd, keyTab:
            if !field.marked {
                typingMode = false
            }
            return Unmanaged.passUnretained(event)

        case keyEscape:
            clearIntent()
            return Unmanaged.passUnretained(event)

        case keySpace:
            guard mods.isEmpty, !field.marked, !typingMode else {
                return Unmanaged.passUnretained(event)
            }
            guard sessionStillValid() else {
                DispatchQueue.main.async { self.shutdown() }
                return Unmanaged.passUnretained(event)
            }
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                return nil
            }
            writeIntent("toggle")
            typingMode = false
            remappedKeys[keyCode] = .maskCommand
            transformToReturn(event, flags: .maskCommand)
            return Unmanaged.passUnretained(event)

        case keyBackspace:
            if mods == .maskCommand && !field.marked {
                if !typingMode {
                    guard sessionStillValid() else {
                        DispatchQueue.main.async { self.shutdown() }
                        return Unmanaged.passUnretained(event)
                    }
                    if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                        return nil
                    }
                    writeIntent("delete")
                    typingMode = false
                    remappedKeys[keyCode] = .maskControl
                    transformToReturn(event, flags: .maskControl)
                    return Unmanaged.passUnretained(event)
                } else if !field.text.isEmpty {
                    typingMode = false
                }
                return Unmanaged.passUnretained(event)
            }
            if !mods.contains(.maskCommand) && !mods.contains(.maskControl) && !mods.contains(.maskAlternate) {
                typingMode = true
            }
            return Unmanaged.passUnretained(event)

        case keyForwardDelete:
            if mods.isEmpty && !field.marked && !typingMode {
                guard sessionStillValid() else {
                    DispatchQueue.main.async { self.shutdown() }
                    return Unmanaged.passUnretained(event)
                }
                if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                    return nil
                }
                writeIntent("delete")
                typingMode = false
                remappedKeys[keyCode] = .maskControl
                transformToReturn(event, flags: .maskControl)
                return Unmanaged.passUnretained(event)
            }
            if !mods.contains(.maskCommand) && !mods.contains(.maskControl) && !mods.contains(.maskAlternate) {
                typingMode = true
            }
            return Unmanaged.passUnretained(event)

        default:
            if mods == .maskCommand && isZKeyEvent(event, keyCode: keyCode) && !field.marked && !typingMode && hasUndoAvailable() {
                guard sessionStillValid() else {
                    DispatchQueue.main.async { self.shutdown() }
                    return Unmanaged.passUnretained(event)
                }
                if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                    return nil
                }
                swallowedKeys.insert(keyCode)
                typingMode = false
                runUndoAction()
                return nil
            }
            if !mods.contains(.maskCommand) && !mods.contains(.maskControl) && !mods.contains(.maskAlternate) {
                typingMode = true
            }
            return Unmanaged.passUnretained(event)
        }
    }
}

guard CommandLine.arguments.count >= 4 else { exit(0) }
let statePath = CommandLine.arguments[1]
let heartbeatPath = CommandLine.arguments[2]
let session = CommandLine.arguments[3]
let undoDir = CommandLine.arguments.count >= 5 ? CommandLine.arguments[4] : nil
let undoFlagPath = CommandLine.arguments.count >= 6 ? CommandLine.arguments[5] : nil
let intentPath = CommandLine.arguments.count >= 7 ? CommandLine.arguments[6] : nil

guard let alfred = NSRunningApplication.runningApplications(withBundleIdentifier: alfredBundleID).first else {
    exit(0)
}

private let watcher = Watcher(
    statePath: statePath,
    heartbeatPath: heartbeatPath,
    session: session,
    undoDir: undoDir,
    undoFlagPath: undoFlagPath,
    intentPath: intentPath,
    alfredPID: alfred.processIdentifier
)

let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
let userInfo = Unmanaged.passUnretained(watcher).toOpaque()

guard let tap = CGEvent.tapCreate(
    tap: .cgSessionEventTap,
    place: .headInsertEventTap,
    options: .defaultTap,
    eventsOfInterest: mask,
    callback: { _, type, event, userInfo in
        guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
        let watcher = Unmanaged<Watcher>.fromOpaque(userInfo).takeUnretainedValue()
        return watcher.handleEvent(type: type, event: event)
    },
    userInfo: userInfo
) else {
    exit(0)
}

watcher.tap = tap
let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
    if !watcher.sessionStillValid() {
        watcher.shutdown()
    }
}
RunLoop.main.add(timer, forMode: .common)

CFRunLoopRun()
timer.invalidate()
exit(0)
