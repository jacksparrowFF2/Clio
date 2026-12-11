import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import ClipCore
import Foundation

public final class PasteExecutor: @unchecked Sendable {
    private let storage: any ClipStorageProtocol
    private weak var monitor: PasteboardMonitor?
    public var pasteDelayMilliseconds: Int
    public var moveToTopOnPaste: Bool

    public init(
        storage: any ClipStorageProtocol,
        monitor: PasteboardMonitor?,
        pasteDelayMilliseconds: Int = 70,
        moveToTopOnPaste: Bool = true
    ) {
        self.storage = storage
        self.monitor = monitor
        self.pasteDelayMilliseconds = pasteDelayMilliseconds
        self.moveToTopOnPaste = moveToTopOnPaste
    }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    public func execute(
        item: ClipItem,
        mode: PasteMode,
        simulatePaste: Bool,
        targetApplication: NSRunningApplication?,
        pasteboard: NSPasteboard = .general,
        completion: (@MainActor (PasteResult) -> Void)? = nil
    ) {
        let writtenChangeCount: Int
        do {
            try writeToPasteboard(item: item, mode: mode, pasteboard: pasteboard)
            writtenChangeCount = pasteboard.changeCount
            monitor?.markInternalChangeCount(writtenChangeCount)
            if moveToTopOnPaste {
                try? storage.touchItem(id: item.id, at: Date().timeIntervalSince1970)
            }
        } catch {
            completion?(.failed(error.localizedDescription))
            return
        }

        // Release Clio activation immediately so the target app regains keyboard focus cleanly
        if NSApplication.shared.isActive {
            NSApplication.shared.deactivate()
        }
        if let targetApplication,
           targetApplication.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetApplication.activate(options: [])
        }

        guard simulatePaste else {
            completion?(.copiedOnly)
            return
        }

        guard Self.isAccessibilityTrusted(prompt: false) else {
            completion?(.copiedOnlyAccessibilityDenied)
            return
        }

        let delayMs = max(30, min(pasteDelayMilliseconds, 250))
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
            guard pasteboard.changeCount == writtenChangeCount else {
                completion?(.failed("剪贴板已被其他应用更新，已取消直贴"))
                return
            }
            let success = Self.postCommandV()
            completion?(success ? .pasted : .failed("CGEvent 模拟粘贴失败"))
        }
    }

    private enum PasteboardError: LocalizedError {
        case unavailable
        case writeFailed

        var errorDescription: String? {
            switch self {
            case .unavailable: return "无法读取这条剪贴板历史的内容"
            case .writeFailed: return "无法写入系统剪贴板"
            }
        }
    }

    @MainActor
    private func writeToPasteboard(item: ClipItem, mode: PasteMode, pasteboard: NSPasteboard) throws {
        let payload = try preparePasteboardItems(for: item, mode: mode)
        pasteboard.clearContents()
        guard pasteboard.writeObjects(payload) else { throw PasteboardError.writeFailed }
    }

    @MainActor
    private func preparePasteboardItems(for item: ClipItem, mode: PasteMode) throws -> [NSPasteboardItem] {
        let internalType = NSPasteboard.PasteboardType(ClioConstants.internalSourceUTI)
        if mode == .originalFormat, item.contentType == .file,
           let paths = item.previewMeta.filePaths, !paths.isEmpty {
            return try paths.map { path in
                let file = NSPasteboardItem()
                let url = URL(fileURLWithPath: path)
                guard file.setString(url.absoluteString, forType: .fileURL),
                      file.setData(Data([1]), forType: internalType) else {
                    throw PasteboardError.unavailable
                }
                return file
            }
        }

        let prepared = NSPasteboardItem()
        if mode == .originalFormat {
            for representation in try storage.fetchRepresentations(forItemID: item.id) {
                if let data = try storage.loadRepresentationData(representation) {
                    let type = NSPasteboard.PasteboardType(representation.uti)
                    guard prepared.setData(data, forType: type) else { throw PasteboardError.unavailable }
                }
            }
        }

        if prepared.types.isEmpty {
            let text = mode == .plainText ? item.plainText ?? item.title : item.plainText
            guard let text, prepared.setString(text, forType: .string) else { throw PasteboardError.unavailable }
        }
        guard prepared.setData(Data([1]), forType: internalType) else { throw PasteboardError.unavailable }
        return [prepared]
    }

    /// Maccy-verified HID tap Cmd+V injection (reliable across browsers, Electron, terminals & native inputs).
    private static func postCommandV() -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return false
        }
        source.localEventsSuppressionInterval = 0.0

        let vKeyCode = CGKeyCode(kVK_ANSI_V)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false) else {
            return false
        }

        // Explicitly clean modifier flags to .maskCommand so Shift/Option from Shift+Enter never leak
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }
}
