// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import ApplicationServices
import CoreGraphics

/// The text another app has selected, read through Accessibility.
///
/// Only Accessibility is asked. Nothing is copied to find the selection, so
/// text that is only highlighted never reaches the clipboard or its history.
/// An app that does not tell Accessibility what is selected gives no answer.
enum SelectedTextReader {
    struct Selection {
        /// The text as the app gives it, not trimmed.
        let text: String
        /// True when the text came from a text marker range: a web page
        /// where typed letters reach the page, not the selection.
        var fromTextMarkers = false
    }

    /// Reads the selection of the focused element in the app `processID`.
    /// Blocking, so callers run it off the main thread.
    static func read(processID: pid_t) -> Selection? {
        guard AXIsProcessTrusted() else { return nil }
        // Asked of the app, not of the system-wide element: a timeout set on
        // the system-wide element is the DEFAULT FOR THE WHOLE PROCESS, and
        // every other Accessibility call in the app would inherit this short
        // leash for the rest of the session. The app in front is the one
        // holding the selection anyway.
        let app = AXUIElementCreateApplication(processID)
        let bundleID = NSRunningApplication(processIdentifier: processID)?.bundleIdentifier
        let isTeams = bundleID == "com.microsoft.teams" || bundleID == "com.microsoft.teams2"
        // A hung app must not hold the caller.
        AXUIElementSetMessagingTimeout(app, 0.35)
        let focused = copyElement(app, kAXFocusedUIElementAttribute)
        if isTeams { return teamsSelection(in: focused ?? app, application: app) }
        guard let focused else { return nil }
        // The timeout applies only to the element that gets it. Give it to
        // the focused element too, which gets all the calls below.
        AXUIElementSetMessagingTimeout(focused, 0.35)
        // Some browsers give the selection on a page only as a text marker
        // range, not as selected text.
        if let text = copyString(focused, kAXSelectedTextAttribute), !text.isEmpty {
            return Selection(text: text)
        }
        if let selection = markerSelection(in: focused) { return selection }

        // Other apps are read only from their focused element; walking a
        // renderer tree can make a Chromium app enable accessibility broadly.
        return nil
    }

    /// Teams does not consistently expose selected message text through
    /// Accessibility. As a last resort, briefly copy the selection while
    /// preserving and then restoring the user's complete clipboard.
    static func copySelectionFromTeams(processID: pid_t, completion: @escaping (String?) -> Void) {
        guard let app = NSRunningApplication(processIdentifier: processID),
              app.bundleIdentifier == "com.microsoft.teams" || app.bundleIdentifier == "com.microsoft.teams2"
        else { completion(nil); return }

        GeneralPasteboardAccess.shared.async({ () -> ([NSPasteboardItem], Int)? in
            let board = NSPasteboard.general
            let items = board.pasteboardItems ?? []
            var snapshot: [NSPasteboardItem] = []
            for item in items {
                let copy = NSPasteboardItem()
                for type in item.types {
                    guard let data = item.data(forType: type) else { return nil }
                    copy.setData(data, forType: type)
                }
                snapshot.append(copy)
            }
            return (snapshot, board.changeCount)
        }) { (saved: ([NSPasteboardItem], Int)?) in
            guard let (snapshot, originalCount) = saved,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: false) else {
                completion(nil)
                return
            }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.post(tap: .cghidEventTap)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                up.post(tap: .cghidEventTap)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    GeneralPasteboardAccess.shared.async({ () -> String? in
                        let board = NSPasteboard.general
                        guard board.changeCount != originalCount else { return nil }
                        let copied = board.string(forType: .string)
                            ?? board.string(forType: NSPasteboard.PasteboardType("public.utf8-plain-text"))
                        board.clearContents()
                        if !snapshot.isEmpty { board.writeObjects(snapshot) }
                        ClipboardHistoryService.shared.ignoreNextChange(upTo: board.changeCount)
                        return copied?.isEmpty == false ? copied : nil
                    }) { (result: String?) in
                        completion(result)
                    }
                }
            }
        }
    }

    /// Where a focused text is selected, with that text's length, both in the
    /// UTF-16 units Accessibility counts in.
    struct FocusedTextSelection {
        let range: NSRange
        let textLength: Int
        fileprivate let element: AXUIElement
        /// The uptime the questions that found the selection had to end by.
        fileprivate let deadline: TimeInterval

        /// The same element's text within `range`, asked as that range's
        /// string, else cut from the whole value for a field that only gives
        /// that when it is short. Nil when it answers neither, when it is too
        /// long to copy whole, or when the time the selection was asked with is
        /// spent. Asked the same way, never a role.
        func text(in range: NSRange) -> String? {
            var cfRange = CFRange(location: range.location, length: range.length)
            if let parameter = AXValueCreate(.cfRange, &cfRange),
               limit(element, to: deadline),
               let text = copyString(element, kAXStringForRangeParameterizedAttribute, parameter) {
                return text
            }
            // The whole value is copied only for a short field, such as an
            // address bar, never for a long document or a scrollback. NSString
            // counts in UTF-16 units, like the range.
            guard textLength <= wholeValueLimit,
                  limit(element, to: deadline),
                  let value = copyString(element, kAXValueAttribute).map({ $0 as NSString }),
                  range.location >= 0, NSMaxRange(range) <= value.length else { return nil }
            return value.substring(with: range)
        }
    }

    /// The longest text, in UTF-16 units, whose whole value is read when its
    /// range cannot be asked for directly.
    static let wholeValueLimit = 4096

    /// The selection of the focused text in the app `processID`. Nil when
    /// nothing is selected or the app does not say, and for this process: it
    /// answers from its main thread, so asking it from there would only wait
    /// out the timeout. Blocking, for at most `timeout` in all: each question,
    /// the selection's `text(in:)` included, gets what the ones before it
    /// left, so a slow app that answers each one just in time cannot stack
    /// them up.
    ///
    /// Only the selection, its length and its text are asked, never a role: a
    /// role query switches a Chromium app's renderers into full accessibility
    /// mode for the rest of its life (issue #953), and this is asked of
    /// whatever app is in front.
    static func focusedTextSelection(processID: pid_t, timeout: TimeInterval) -> FocusedTextSelection? {
        guard AXIsProcessTrusted(), processID != ProcessInfo.processInfo.processIdentifier
        else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let app = AXUIElementCreateApplication(processID)
        var range = CFRange()
        guard limit(app, to: deadline),
              let focused = copyElement(app, kAXFocusedUIElementAttribute),
              !CFEqual(focused, app),
              limit(focused, to: deadline),
              let rawRange = copyValue(focused, kAXSelectedTextRangeAttribute),
              CFGetTypeID(rawRange) == AXValueGetTypeID(),
              AXValueGetValue(rawRange as! AXValue, .cfRange, &range),
              range.length > 0,
              limit(focused, to: deadline),
              let length = copyValue(focused, kAXNumberOfCharactersAttribute) as? Int
        else { return nil }
        return FocusedTextSelection(range: NSRange(location: range.location, length: range.length),
                                    textLength: length,
                                    element: focused,
                                    deadline: deadline)
    }

    /// Gives `element` what is left until `deadline` to answer, set on each
    /// element asked since a timeout bounds only the element it is set on.
    /// False once nothing is left: a zero timeout means the system default,
    /// which is seconds.
    private static func limit(_ element: AXUIElement, to deadline: TimeInterval) -> Bool {
        let left = deadline - ProcessInfo.processInfo.systemUptime
        guard left > 0 else { return false }
        AXUIElementSetMessagingTimeout(element, Float(left))
        return true
    }

    // MARK: - Accessibility reading

    private static func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let raw = copyValue(element, attribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    private static func copyString(_ element: AXUIElement, _ attribute: String,
                                   _ parameter: CFTypeRef? = nil) -> String? {
        guard let raw = copyValue(element, attribute, parameter),
              CFGetTypeID(raw) == CFStringGetTypeID() else { return nil }
        return raw as? String
    }

    private static func markerSelection(in element: AXUIElement,
                                        before deadline: TimeInterval? = nil) -> Selection? {
        if let deadline, !limit(element, to: deadline) { return nil }
        guard let range = copyValue(element, "AXSelectedTextMarkerRange") else { return nil }
        if let deadline, !limit(element, to: deadline) { return nil }
        guard let text = copyString(element, "AXStringForTextMarkerRange", range), !text.isEmpty else { return nil }
        return Selection(text: text, fromTextMarkers: true)
    }

    /// Teams sometimes reports a message selection below the focused
    /// container, or only as a selected range on a text child. Search the
    /// focused subtree and window roots breadth-first under one deadline.
    private static func teamsSelection(in focused: AXUIElement, application: AXUIElement) -> Selection? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.8
        var roots = [focused]
        if !CFEqual(focused, application), limit(application, to: deadline),
           let windows = copyValue(application, kAXWindowsAttribute) as? [AXUIElement] {
            roots.append(contentsOf: windows)
        }
        var pending = roots.map { (element: $0, depth: 0) }
        var cursor = 0
        var visited = 0
        while cursor < pending.count && visited < 384 {
            let (element, depth) = pending[cursor]
            cursor += 1
            visited += 1
            guard limit(element, to: deadline) else { return nil }
            if let text = copyString(element, kAXSelectedTextAttribute), !text.isEmpty {
                return Selection(text: text)
            }
            if let selection = markerSelection(in: element, before: deadline) { return selection }
            if let selection = rangeSelection(in: element, before: deadline) { return selection }
            guard depth < 5, limit(element, to: deadline),
                  let children = copyValue(element, kAXChildrenAttribute) as? [AXUIElement]
            else { continue }
            let remaining = 384 - visited - (pending.count - cursor)
            guard remaining > 0 else { break }
            pending.append(contentsOf: children.prefix(remaining).map { ($0, depth + 1) })
        }
        return nil
    }

    /// Teams can expose a message selection as an AX range without supplying
    /// AXSelectedText. Ask that range first; copy a whole value only when it is
    /// short enough to be a text field rather than a conversation transcript.
    private static func rangeSelection(in element: AXUIElement,
                                       before deadline: TimeInterval) -> Selection? {
        guard limit(element, to: deadline),
              let rawRange = copyValue(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(rawRange) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rawRange as! AXValue, .cfRange, &range), range.location >= 0, range.length > 0,
              limit(element, to: deadline) else { return nil }
        if let parameter = AXValueCreate(.cfRange, &range),
           let text = copyString(element, kAXStringForRangeParameterizedAttribute, parameter), !text.isEmpty {
            return Selection(text: text)
        }
        guard limit(element, to: deadline),
              let length = copyValue(element, kAXNumberOfCharactersAttribute) as? Int,
              length <= wholeValueLimit, range.location + range.length <= length,
              limit(element, to: deadline),
              let value = copyString(element, kAXValueAttribute).map({ $0 as NSString }),
              NSMaxRange(NSRange(location: range.location, length: range.length)) <= value.length else {
            return nil
        }
        return Selection(text: value.substring(with: NSRange(location: range.location, length: range.length)))
    }

    /// With a parameter, asks the parameterized attribute of that name.
    private static func copyValue(_ element: AXUIElement, _ attribute: String,
                                  _ parameter: CFTypeRef? = nil) -> CFTypeRef? {
        var value: CFTypeRef?
        let result = parameter.map {
            AXUIElementCopyParameterizedAttributeValue(element, attribute as CFString, $0, &value)
        } ?? AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard result == .success else { return nil }
        return value
    }
}
