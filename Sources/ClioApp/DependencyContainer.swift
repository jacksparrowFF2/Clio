import AppKit
import ClipCapture
import ClipCore
import ClipEnrichment
import ClipStorage
import ClipUI
import Foundation

@MainActor
final class DependencyContainer {
    let settingsStore: SettingsStore
    let storage: DatabaseManager
    let privacyGuard: PrivacyGuard
    let ocrWorker: VisionOCRWorker
    let linkWorker: LinkMetadataWorker
    let monitor: PasteboardMonitor
    let pasteExecutor: PasteExecutor
    let shelfController: ShelfWindowController
    let settingsWindowController: SettingsWindowController
    let hotKeyManager: GlobalHotKeyManager
    let statusBarController: StatusBarController

    private var gcTimer: Timer?
    private var registeredHotKey: HotKeyCombo
    private var activeDeduplicationPolicy: DeduplicationPolicy

    init() throws {
        self.settingsStore = SettingsStore()
        let initialSettings = settingsStore.current
        self.registeredHotKey = initialSettings.toggleShelfHotKey
        self.activeDeduplicationPolicy = initialSettings.deduplicationPolicy

        self.storage = try DatabaseManager()
        self.privacyGuard = PrivacyGuard(ignoredBundleIDs: initialSettings.ignoredBundleIDs)
        self.ocrWorker = VisionOCRWorker(storage: storage)
        let storeRef = self.settingsStore
        self.linkWorker = LinkMetadataWorker(
            storage: storage,
            isEnabled: { storeRef.current.fetchLinkPreviews }
        )
        self.monitor = PasteboardMonitor(
            storage: storage,
            privacyGuard: privacyGuard,
            ocrService: ocrWorker,
            linkService: linkWorker,
            deduplicationPolicyProvider: {
                storeRef.current.deduplicationPolicy
            }
        )

        self.pasteExecutor = PasteExecutor(
            storage: storage,
            monitor: monitor,
            pasteDelayMilliseconds: initialSettings.pasteDelayMilliseconds,
            moveToTopOnPaste: initialSettings.moveToTopOnPaste
        )

        self.shelfController = ShelfWindowController(
            storage: storage,
            pasteExecutor: pasteExecutor
        )
        self.shelfController.setHideFromScreenCapture(initialSettings.hideFromScreenCapture)

        let shelf = self.shelfController
        self.settingsWindowController = SettingsWindowController(
            settingsStore: settingsStore,
            storage: storage,
            onDataChanged: { [weak shelf] in
                shelf?.reloadIfVisible()
            }
        )

        self.hotKeyManager = GlobalHotKeyManager()

        let settingsWin = self.settingsWindowController
        self.statusBarController = StatusBarController(
            privacyGuard: privacyGuard,
            storage: storage,
            onToggleShelf: { [weak shelf] in
                shelf?.toggle()
            },
            isScreenSharingModeEnabled: { [weak shelf] in
                shelf?.isScreenSharingModeEnabled ?? false
            },
            onToggleScreenSharingMode: { [weak shelf] in
                guard let shelf else { return }
                shelf.setScreenSharingModeEnabled(!shelf.isScreenSharingModeEnabled)
            },
            onOpenSettings: { [weak settingsWin] in
                settingsWin?.show()
            },
            onHistoryCleared: { [weak shelf] in
                shelf?.reloadIfVisible()
            }
        )

        let guardEngine = self.privacyGuard
        let statusBar = self.statusBarController
        self.shelfController.onOpenSettings = { [weak settingsWin] in
            settingsWin?.show()
        }
        self.shelfController.isMonitoringPaused = {
            guardEngine.isPaused
        }
        self.shelfController.onTogglePause = { [weak statusBar] in
            if guardEngine.isPaused {
                guardEngine.resume()
                ToastHUD.shared.show(message: "已恢复剪贴板监听", duration: 1.5)
            } else {
                guardEngine.pause(for: .untilResumed)
                ToastHUD.shared.show(message: "已暂停剪贴板监听（需手动恢复）", duration: 1.8)
            }
            statusBar?.updateIcon()
        }

        // Live refresh shelf when clipboard, OCR, or link metadata updates
        self.monitor.onClipCaptured = { [weak shelf] _ in
            Task { @MainActor in
                shelf?.reloadIfVisible()
            }
        }
        self.ocrWorker.onOCRCompleted = { [weak shelf] _, _ in
            Task { @MainActor in
                shelf?.reloadIfVisible()
            }
        }
        self.linkWorker.onMetadataUpdated = { [weak shelf] _ in
            Task { @MainActor in
                shelf?.reloadIfVisible()
            }
        }

        // Propagate live settings changes to services
        let executor = self.pasteExecutor
        let linkWorker = self.linkWorker
        let storageRef = self.storage
        self.settingsStore.onChange = { [weak self, weak shelf] updated in
            guardEngine.setIgnoredBundleIDs(updated.ignoredBundleIDs)
            if !updated.fetchLinkPreviews { linkWorker.cancelPendingRequests() }
            executor.pasteDelayMilliseconds = updated.pasteDelayMilliseconds
            executor.moveToTopOnPaste = updated.moveToTopOnPaste
            let newHotKey = updated.toggleShelfHotKey
            let newDedupPolicy = updated.deduplicationPolicy
            Task { @MainActor in
                shelf?.setHideFromScreenCapture(updated.hideFromScreenCapture)
                guard let self else { return }
                if self.activeDeduplicationPolicy != newDedupPolicy {
                    self.activeDeduplicationPolicy = newDedupPolicy
                    DispatchQueue.global(qos: .utility).async {
                        try? storageRef.rebuildDedupKeys(policy: newDedupPolicy)
                    }
                }
                guard self.registeredHotKey != newHotKey else { return }
                self.registeredHotKey = newHotKey
                _ = self.hotKeyManager.register(
                    keyCode: newHotKey.keyCode,
                    modifiers: newHotKey.carbonModifiers
                ) { [weak shelf] in
                    shelf?.toggle()
                }
            }
        }
    }

    func startServices() {
        monitor.start()

        let shelf = shelfController
        let initialHotKey = settingsStore.current.toggleShelfHotKey
        _ = hotKeyManager.register(
            keyCode: initialHotKey.keyCode,
            modifiers: initialHotKey.carbonModifiers
        ) { [weak shelf] in
            shelf?.toggle()
        }

        let storageRef = self.storage
        let initialDedupPolicy = settingsStore.current.deduplicationPolicy
        DispatchQueue.global(qos: .background).async {
            try? storageRef.rebuildDedupKeys(policy: initialDedupPolicy)
        }

        runRetentionGC()
        gcTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.runRetentionGC()
            }
        }
    }

    func stopServices() {
        gcTimer?.invalidate()
        gcTimer = nil
        monitor.stop()
        hotKeyManager.unregister()
    }

    private func runRetentionGC() {
        let storage = self.storage
        let policy = self.settingsStore.current.retentionPolicy
        DispatchQueue.global(qos: .background).async {
            _ = try? storage.runGarbageCollection(policy: policy, now: Date().timeIntervalSince1970)
        }
    }
}
