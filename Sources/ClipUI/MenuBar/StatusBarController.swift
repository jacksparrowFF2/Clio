import AppKit
import ClipCapture
import ClipCore
import Foundation

@MainActor
public final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let privacyGuard: PrivacyGuard
    private let storage: any ClipStorageProtocol
    private let onOpenShelf: () -> Void
    private let isScreenSharingModeEnabled: () -> Bool
    private let onToggleScreenSharingMode: () -> Void
    private let onOpenSettings: () -> Void
    private let onHistoryCleared: () -> Void

    public init(
        privacyGuard: PrivacyGuard,
        storage: any ClipStorageProtocol,
        onOpenShelf: @escaping () -> Void,
        isScreenSharingModeEnabled: @escaping () -> Bool,
        onToggleScreenSharingMode: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onHistoryCleared: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.privacyGuard = privacyGuard
        self.storage = storage
        self.onOpenShelf = onOpenShelf
        self.isScreenSharingModeEnabled = isScreenSharingModeEnabled
        self.onToggleScreenSharingMode = onToggleScreenSharingMode
        self.onOpenSettings = onOpenSettings
        self.onHistoryCleared = onHistoryCleared
        super.init()

        updateIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    public func updateIcon() {
        guard let button = statusItem.button else { return }
        if isScreenSharingModeEnabled() {
            button.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "屏幕共享模式已开启")
            button.alphaValue = 1
            return
        }
        let image = Self.makeClioMenuBarIcon(paused: privacyGuard.isPaused)
        image.isTemplate = true
        button.image = image
        button.alphaValue = privacyGuard.isPaused ? 0.50 : 1.0
    }

    /// Custom vector template icon matching Clio's layered-cards brand identity (18x18pt, crisp on Retina).
    private static func makeClioMenuBarIcon(paused: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            // Back-most card edge (top peek, layered stack silhouette)
            let backPath = NSBezierPath()
            backPath.lineWidth = 1.35
            backPath.lineCapStyle = .round
            backPath.move(to: NSPoint(x: 5.5, y: 15.2))
            backPath.line(to: NSPoint(x: 12.5, y: 15.2))
            backPath.stroke()

            // Middle card edge (slightly wider, creating Clio's signature stepped fan)
            let midPath = NSBezierPath()
            midPath.lineWidth = 1.4
            midPath.lineCapStyle = .round
            midPath.move(to: NSPoint(x: 4.0, y: 12.8))
            midPath.line(to: NSPoint(x: 14.0, y: 12.8))
            midPath.stroke()

            // Front main rounded card
            let frontRect = NSRect(x: 2.2, y: 2.2, width: 13.6, height: 8.6)
            let frontCard = NSBezierPath(roundedRect: frontRect, xRadius: 2.4, yRadius: 2.4)

            if paused {
                frontCard.lineWidth = 1.45
                frontCard.stroke()
            } else {
                frontCard.fill()

                // Cut out two clean minimal content lines inside the front card
                NSGraphicsContext.current?.cgContext.setBlendMode(.clear)
                let line1 = NSBezierPath(roundedRect: NSRect(x: 4.6, y: 7.3, width: 8.8, height: 1.35), xRadius: 0.65, yRadius: 0.65)
                line1.fill()
                let line2 = NSBezierPath(roundedRect: NSRect(x: 4.6, y: 4.5, width: 5.8, height: 1.35), xRadius: 0.65, yRadius: 0.65)
                line2.fill()
                NSGraphicsContext.current?.cgContext.setBlendMode(.normal)
            }

            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - NSMenuDelegate

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        updateIcon()

        let sharing = isScreenSharingModeEnabled()
        let openItem = NSMenuItem(
            title: sharing ? "历史面板已锁定" : "打开 Clio",
            action: sharing ? nil : #selector(handleOpenShelf),
            keyEquivalent: sharing ? "" : "V"
        )
        openItem.keyEquivalentModifierMask = [.command, .shift]
        openItem.target = self
        menu.addItem(openItem)

        let sharingItem = NSMenuItem(
            title: sharing ? "退出屏幕共享模式" : "开启屏幕共享模式",
            action: #selector(handleToggleScreenSharing),
            keyEquivalent: ""
        )
        sharingItem.target = self
        menu.addItem(sharingItem)

        menu.addItem(.separator())

        if privacyGuard.isPaused {
            let resumeItem = NSMenuItem(title: "恢复剪贴板监听", action: #selector(handleResume), keyEquivalent: "")
            resumeItem.target = self
            menu.addItem(resumeItem)
        } else {
            let pauseSubmenuItem = NSMenuItem(title: "暂停监听", action: nil, keyEquivalent: "")
            let pauseMenu = NSMenu()

            let p15 = NSMenuItem(title: "暂停 15 分钟", action: #selector(handlePause15m), keyEquivalent: "")
            p15.target = self
            pauseMenu.addItem(p15)

            let p60 = NSMenuItem(title: "暂停 1 小时", action: #selector(handlePause1h), keyEquivalent: "")
            p60.target = self
            pauseMenu.addItem(p60)

            let pManual = NSMenuItem(title: "暂停直到手动恢复", action: #selector(handlePauseManual), keyEquivalent: "")
            pManual.target = self
            pauseMenu.addItem(pManual)

            pauseSubmenuItem.submenu = pauseMenu
            menu.addItem(pauseSubmenuItem)
        }

        menu.addItem(.separator())

        let trusted = PasteExecutor.isAccessibilityTrusted(prompt: false)
        let axTitle = trusted ? "辅助功能权限：已授权 ✓" : "辅助功能权限：未授权（点击前往设置）"
        let axItem = NSMenuItem(title: axTitle, action: trusted ? nil : #selector(handleOpenAccessibility), keyEquivalent: "")
        axItem.target = self
        axItem.isEnabled = !trusted
        menu.addItem(axItem)

        let settingsItem = NSMenuItem(title: "偏好设置…", action: #selector(handleOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let clearItem = NSMenuItem(title: "清空未置顶历史…", action: #selector(handleClearHistory), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 Clio", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleOpenShelf() {
        // Present after AppKit finishes tracking the status menu.
        DispatchQueue.main.async { [weak self] in
            self?.onOpenShelf()
        }
    }

    @objc private func handleToggleScreenSharing() {
        onToggleScreenSharingMode()
        updateIcon()
    }

    @objc private func handleOpenSettings() {
        onOpenSettings()
    }

    @objc private func handleResume() {
        privacyGuard.resume()
        updateIcon()
        ToastHUD.shared.show(message: "已恢复剪贴板监听", duration: 1.5)
    }

    @objc private func handlePause15m() {
        privacyGuard.pause(for: .fifteenMinutes)
        updateIcon()
        ToastHUD.shared.show(message: "已暂停剪贴板监听 15 分钟", duration: 1.8)
    }

    @objc private func handlePause1h() {
        privacyGuard.pause(for: .oneHour)
        updateIcon()
        ToastHUD.shared.show(message: "已暂停剪贴板监听 1 小时", duration: 1.8)
    }

    @objc private func handlePauseManual() {
        privacyGuard.pause(for: .untilResumed)
        updateIcon()
        ToastHUD.shared.show(message: "已暂停剪贴板监听（需手动恢复）", duration: 1.8)
    }

    @objc private func handleOpenAccessibility() {
        PasteExecutor.openAccessibilitySettings()
    }

    @objc private func handleClearHistory() {
        let alert = NSAlert()
        alert.messageText = "清空未置顶的剪贴板历史？"
        alert.informativeText = "已归档到 Pinboard 的条目将受到保护，不会被删除。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            if let report = try? storage.clearUnpinnedHistory() {
                onHistoryCleared()
                ToastHUD.shared.show(message: "已清理 \(report.deletedItemCount) 条历史记录", duration: 1.8)
            }
        }
    }

    @objc private func handleQuit() {
        NSApplication.shared.terminate(nil)
    }
}
