import AppKit
import Carbon.HIToolbox
import ClipCapture
import ClipCore
import Foundation
import QuartzCore

/// Supports native trackpad horizontal inertia AND translates standard vertical mouse-wheel scrolling to horizontal.
private final class HorizontalScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if !event.hasPreciseScrollingDeltas,
           abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
           let docView = documentView {
            let clipBounds = contentView.bounds
            let maxX = max(0, docView.bounds.width - clipBounds.width)
            let delta = -event.scrollingDeltaY * 28.0
            let nextX = min(max(0, clipBounds.origin.x + delta), maxX)
            contentView.scroll(to: NSPoint(x: nextX, y: clipBounds.origin.y))
            reflectScrolledClipView(contentView)
            return
        }
        super.scrollWheel(with: event)
    }
}

@MainActor
public final class ShelfWindowController: NSObject {
    private let storage: any ClipStorageProtocol
    private let pasteExecutor: PasteExecutor
    private let quickLookController: QuickLookController

    public var onOpenSettings: (() -> Void)?
    public var onTogglePause: (() -> Void)?
    public var isMonitoringPaused: (() -> Bool)?

    private let panel: ShelfPanel
    private let shelfGlass = GlassSurfaceView(variant: .shelfClear, cornerRadius: 24)
    private let toolbarGlassHost = GlassContainerHost(spacing: 8)
    private let topBarView = NSView()
    private let centerToolbarStack = NSStackView()

    private let searchButton = GlassIconButton(
        symbolName: "magnifyingglass",
        pointSize: 14,
        weight: .medium,
        diameter: 28,
        toolTip: "搜索剪贴板 (⌘F 或直接打字)"
    )
    private let searchPillGlass = GlassSurfaceView(variant: .interactiveControl, cornerRadius: 15)
    private let searchField = NSSearchField()
    private var searchWidthConstraint: NSLayoutConstraint?
    private var isSearchExpanded: Bool = false

    private let activeFilterGlass = GlassSurfaceView(variant: .interactiveControl, cornerRadius: 12)
    private let activeFilterChip = NSButton()
    private let pinboardTabBar = PinboardTabBarView()
    private let moreButton = GlassIconButton(
        symbolName: "ellipsis",
        pointSize: 14.5,
        weight: .medium,
        diameter: 28,
        toolTip: "筛选与更多选项"
    )

    private let emptyLabel = NSTextField(labelWithString: "暂无匹配的剪贴板内容")

    private let scrollView = HorizontalScrollView()
    private let collectionView = NSCollectionView()

    private var pinboards: [Pinboard] = []
    private var selectedPinboardID: String? = nil
    private var selectedContentType: ContentType? = nil
    private var searchQuery: String = ""

    private var items: [ClipItem] = []
    private var pinnedBoardByItemID: [String: Pinboard] = [:]
    private var selectedIndex: Int = 0
    private var isCommandHeld: Bool = false
    private var isAnimatingPaste: Bool = false
    private var previousFrontmostApp: NSRunningApplication?
    private var globalMouseMonitor: Any?
    private var localKeyMonitor: Any?

    private let panelHeight: CGFloat = 308
    private let floatingInset: CGFloat = 10
    private static let strongEaseOut = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)

    public var isVisible: Bool { panel.isVisible }

    public init(storage: any ClipStorageProtocol, pasteExecutor: PasteExecutor) {
        self.storage = storage
        self.pasteExecutor = pasteExecutor
        self.quickLookController = QuickLookController(storage: storage)
        self.panel = ShelfPanel(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 308))
        super.init()
        setupUI()
        setupPinboardCallbacks()
        setupKeyHandling()
    }

    public private(set) var isScreenSharingModeEnabled = false

    public func setScreenSharingModeEnabled(_ enabled: Bool) {
        isScreenSharingModeEnabled = enabled
        if enabled { hideImmediately() }
    }

    public func setHideFromScreenCapture(_ hide: Bool) {
        panel.sharingType = hide ? .none : .readOnly
    }

    private func setupUI() {
        let rootContent = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: panelHeight))
        rootContent.autoresizingMask = [.width, .height]
        panel.contentView = rootContent

        rootContent.addSubview(shelfGlass)
        NSLayoutConstraint.activate([
            shelfGlass.topAnchor.constraint(equalTo: rootContent.topAnchor),
            shelfGlass.bottomAnchor.constraint(equalTo: rootContent.bottomAnchor),
            shelfGlass.leadingAnchor.constraint(equalTo: rootContent.leadingAnchor),
            shelfGlass.trailingAnchor.constraint(equalTo: rootContent.trailingAnchor)
        ])

        let container = shelfGlass.contentContainer

        // MARK: Top Bar inside NSGlassEffectContainerView (unified Liquid Glass pass)
        topBarView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(toolbarGlassHost)
        toolbarGlassHost.contentContainer.addSubview(topBarView)

        centerToolbarStack.orientation = .horizontal
        centerToolbarStack.alignment = .centerY
        centerToolbarStack.spacing = 8
        centerToolbarStack.translatesAutoresizingMaskIntoConstraints = false
        topBarView.addSubview(centerToolbarStack)

        searchButton.onClick = { [weak self] in
            self?.handleSearchButtonClicked()
        }

        // Expandable Liquid Glass search pill
        searchField.placeholderString = "搜索正文 / OCR / App"
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.controlSize = .regular
        searchField.font = .systemFont(ofSize: 12.5)
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchPillGlass.contentContainer.addSubview(searchField)

        NSLayoutConstraint.activate([
            searchField.leadingAnchor.constraint(equalTo: searchPillGlass.contentContainer.leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: searchPillGlass.contentContainer.trailingAnchor, constant: -10),
            searchField.centerYAnchor.constraint(equalTo: searchPillGlass.contentContainer.centerYAnchor),
            searchPillGlass.heightAnchor.constraint(equalToConstant: 30)
        ])

        searchPillGlass.isHidden = true
        searchPillGlass.alphaValue = 0
        let wConstraint = searchPillGlass.widthAnchor.constraint(equalToConstant: 0)
        wConstraint.isActive = true
        searchWidthConstraint = wConstraint

        // Active filter chip inside Liquid Glass pill (hidden when "全部")
        activeFilterChip.bezelStyle = .inline
        activeFilterChip.isBordered = false
        activeFilterChip.font = .systemFont(ofSize: 11.5, weight: .semibold)
        activeFilterChip.contentTintColor = .controlAccentColor
        activeFilterChip.target = self
        activeFilterChip.action = #selector(handleClearFilterChip)
        activeFilterChip.translatesAutoresizingMaskIntoConstraints = false
        activeFilterGlass.contentContainer.addSubview(activeFilterChip)
        activeFilterGlass.isHidden = true

        NSLayoutConstraint.activate([
            activeFilterChip.leadingAnchor.constraint(equalTo: activeFilterGlass.contentContainer.leadingAnchor, constant: 10),
            activeFilterChip.trailingAnchor.constraint(equalTo: activeFilterGlass.contentContainer.trailingAnchor, constant: -10),
            activeFilterChip.centerYAnchor.constraint(equalTo: activeFilterGlass.contentContainer.centerYAnchor),
            activeFilterGlass.heightAnchor.constraint(equalToConstant: 24)
        ])

        centerToolbarStack.addArrangedSubview(searchButton)
        centerToolbarStack.addArrangedSubview(searchPillGlass)
        centerToolbarStack.addArrangedSubview(activeFilterGlass)
        centerToolbarStack.addArrangedSubview(pinboardTabBar)

        moreButton.onClick = { [weak self] in
            self?.handleMoreButtonClicked()
        }
        topBarView.addSubview(moreButton)

        // MARK: Horizontal Card CollectionView (compact Paste proportions: 232x230, 14pt spacing)
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = NSSize(width: 232, height: 230)
        layout.minimumLineSpacing = 14
        layout.minimumInteritemSpacing = 14
        layout.sectionInset = NSEdgeInsets(top: 6, left: 18, bottom: 14, right: 18)

        collectionView.collectionViewLayout = layout
        collectionView.backgroundColors = [.clear]
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = false
        collectionView.allowsEmptySelection = false
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: true)
        collectionView.register(ClipCardViewItem.self, forItemWithIdentifier: ClipCardViewItem.identifier)

        scrollView.documentView = collectionView
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scrollView)

        emptyLabel.font = .systemFont(ofSize: 14, weight: .medium)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            toolbarGlassHost.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            toolbarGlassHost.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            toolbarGlassHost.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            toolbarGlassHost.heightAnchor.constraint(equalToConstant: 42),

            topBarView.topAnchor.constraint(equalTo: toolbarGlassHost.contentContainer.topAnchor),
            topBarView.bottomAnchor.constraint(equalTo: toolbarGlassHost.contentContainer.bottomAnchor),
            topBarView.leadingAnchor.constraint(equalTo: toolbarGlassHost.contentContainer.leadingAnchor),
            topBarView.trailingAnchor.constraint(equalTo: toolbarGlassHost.contentContainer.trailingAnchor),

            centerToolbarStack.centerXAnchor.constraint(equalTo: topBarView.centerXAnchor),
            centerToolbarStack.centerYAnchor.constraint(equalTo: topBarView.centerYAnchor),
            centerToolbarStack.leadingAnchor.constraint(greaterThanOrEqualTo: topBarView.leadingAnchor, constant: 20),
            centerToolbarStack.trailingAnchor.constraint(lessThanOrEqualTo: moreButton.leadingAnchor, constant: -12),

            moreButton.trailingAnchor.constraint(equalTo: topBarView.trailingAnchor, constant: -18),
            moreButton.centerYAnchor.constraint(equalTo: topBarView.centerYAnchor),

            scrollView.topAnchor.constraint(equalTo: toolbarGlassHost.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor)
        ])
    }

    private func setupPinboardCallbacks() {
        pinboardTabBar.onSelectPinboard = { [weak self] boardID in
            guard let self, self.selectedPinboardID != boardID else { return }
            let allIDs: [String?] = [nil] + self.pinboards.map { Optional($0.id) }
            let oldIdx = allIDs.firstIndex(where: { $0 == self.selectedPinboardID }) ?? 0
            let newIdx = allIDs.firstIndex(where: { $0 == boardID }) ?? 0
            let direction = newIdx >= oldIdx ? 1 : -1

            self.selectedPinboardID = boardID
            self.selectedIndex = 0
            self.pinboardTabBar.updateSelection(selectedPinboardID: boardID)
            self.reloadItems()
            self.animateBoardTransition(direction: direction)
        }

        pinboardTabBar.onCreatePinboard = { [weak self] name, hex in
            guard let self else { return }
            if let created = try? self.storage.createPinboard(name: name, colorHex: hex) {
                self.selectedPinboardID = created.id
                self.selectedIndex = 0
                self.reloadPinboards()
                self.reloadItems()
                ToastHUD.shared.show(message: "已创建看板「\(created.name)」", duration: 1.4)
            }
        }

        pinboardTabBar.onUpdatePinboard = { [weak self] board, name, hex in
            guard let self else { return }
            try? self.storage.updatePinboard(id: board.id, name: name, colorHex: hex)
            self.reloadPinboards()
        }

        pinboardTabBar.onReorderPinboards = { [weak self] orderedIDs in
            guard let self else { return }
            try? self.storage.reorderPinboards(orderedIDs: orderedIDs)
            self.reloadPinboards()
        }

        pinboardTabBar.onDeletePinboard = { [weak self] board in
            guard let self else { return }
            try? self.storage.deletePinboard(id: board.id)
            if self.selectedPinboardID == board.id {
                self.selectedPinboardID = nil
            }
            self.reloadPinboards()
            self.reloadItems()
            ToastHUD.shared.show(message: "已删除看板「\(board.name)」", duration: 1.4)
        }

        pinboardTabBar.onDropItemToPinboard = { [weak self] itemID, targetBoardID, isCopyModifier in
            guard let self else { return }
            let boardName = self.pinboards.first(where: { $0.id == targetBoardID })?.name ?? "Pinboard"
            if let currentBoardID = self.selectedPinboardID,
               currentBoardID != targetBoardID,
               !isCopyModifier {
                // Dragging from one pinboard to another moves the card cleanly (hold Option to copy)
                try? self.storage.addItem(itemID, toPinboard: targetBoardID)
                try? self.storage.removeItem(itemID, fromPinboard: currentBoardID)
                ToastHUD.shared.show(message: "已移动到「\(boardName)」", duration: 1.5)
                self.reloadItems()
            } else {
                try? self.storage.addItem(itemID, toPinboard: targetBoardID)
                ToastHUD.shared.show(message: "已归档到「\(boardName)」", duration: 1.5)
                self.reloadItems()
            }
        }
    }

    private func setupKeyHandling() {
        panel.onKeyDown = { [weak self] event in
            guard let self else { return false }
            return self.handleKeyEvent(event)
        }
        panel.onFlagsChanged = { [weak self] flags in
            guard let self else { return }
            let cmdNow = flags.contains(.command)
            if cmdNow != self.isCommandHeld {
                self.isCommandHeld = cmdNow
                self.updateVisibleShortcutHints()
            }
        }
    }

    private func updateVisibleShortcutHints() {
        for case let card as ClipCardViewItem in collectionView.visibleItems() {
            card.setShortcutHintVisible(isCommandHeld)
        }
    }

    // MARK: - Search Expand / Collapse

    private func handleSearchButtonClicked() {
        if isSearchExpanded {
            collapseSearch(clearQuery: true)
        } else {
            expandAndFocusSearch(initialText: nil)
        }
    }

    private func expandAndFocusSearch(initialText: String?) {
        isSearchExpanded = true
        searchPillGlass.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = Self.strongEaseOut
            ctx.allowsImplicitAnimation = true
            searchWidthConstraint?.animator().constant = 204
            searchPillGlass.animator().alphaValue = 1
            topBarView.layoutSubtreeIfNeeded()
        }

        panel.makeKey()
        panel.makeFirstResponder(searchField)
        if let initialText, !initialText.isEmpty {
            searchField.stringValue += initialText
            searchQuery = searchField.stringValue
            if let editor = searchField.currentEditor() {
                editor.selectedRange = NSRange(location: searchField.stringValue.count, length: 0)
            }
            selectedIndex = 0
            reloadItems()
        }
    }

    private func collapseSearch(clearQuery: Bool) {
        if clearQuery {
            searchQuery = ""
            searchField.stringValue = ""
            reloadItems()
        }
        panel.makeFirstResponder(collectionView)
        guard isSearchExpanded else { return }
        isSearchExpanded = false

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = Self.strongEaseOut
            ctx.allowsImplicitAnimation = true
            searchWidthConstraint?.animator().constant = 0
            searchPillGlass.animator().alphaValue = 0
            topBarView.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isSearchExpanded else { return }
                self.searchPillGlass.isHidden = true
            }
        })
    }

    // MARK: - More Menu ("•••") & Active Filter Chip

    @objc private func handleClearFilterChip() {
        setContentTypeFilter(nil)
    }

    private func setContentTypeFilter(_ type: ContentType?) {
        selectedContentType = type
        if let type {
            activeFilterChip.title = "\(type.displayName) ×"
            activeFilterGlass.isHidden = false
        } else {
            activeFilterGlass.isHidden = true
        }
        selectedIndex = 0
        reloadItems()
    }

    private func handleMoreButtonClicked() {
        let menu = NSMenu()

        let header = NSMenuItem(title: "按类型筛选", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let filterOptions: [(title: String, type: ContentType?)] = [
            ("全部内容", nil),
            ("文本", .text),
            ("图片", .image),
            ("链接", .link),
            ("文件", .file),
            ("颜色", .color),
            ("代码", .code)
        ]

        for opt in filterOptions {
            let item = NSMenuItem(title: opt.title, action: #selector(handleMenuFilter(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.type?.rawValue ?? ""
            item.state = (selectedContentType == opt.type) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let paused = isMonitoringPaused?() ?? false
        let pauseItem = NSMenuItem(
            title: paused ? "恢复剪贴板监听" : "暂停剪贴板监听",
            action: #selector(handleMenuTogglePause),
            keyEquivalent: ""
        )
        pauseItem.target = self
        menu.addItem(pauseItem)

        let settingsItem = NSMenuItem(title: "偏好设置…", action: #selector(handleMenuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let clearItem = NSMenuItem(title: "清空未置顶历史…", action: #selector(handleMenuClearHistory), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        let loc = NSPoint(x: moreButton.bounds.maxX - 150, y: moreButton.bounds.minY - 6)
        menu.popUp(positioning: nil, at: loc, in: moreButton)
    }

    @objc private func handleMenuFilter(_ sender: NSMenuItem) {
        let raw = sender.representedObject as? String ?? ""
        setContentTypeFilter(raw.isEmpty ? nil : ContentType(rawValue: raw))
    }

    @objc private func handleMenuTogglePause() {
        onTogglePause?()
    }

    @objc private func handleMenuOpenSettings() {
        hide(restoreFocus: false)
        onOpenSettings?()
    }

    @objc private func handleMenuClearHistory() {
        let alert = NSAlert()
        alert.messageText = "清空未置顶的剪贴板历史？"
        alert.informativeText = "已归档到 Pinboard 的条目将受到保护，不会被删除。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            if let report = try? storage.clearUnpinnedHistory() {
                reloadItems()
                ToastHUD.shared.show(message: "已清理 \(report.deletedItemCount) 条历史记录", duration: 1.8)
            }
        }
    }

    // MARK: - Show / Hide / Toggle

    public func toggle() {
        if panel.isVisible {
            hide(restoreFocus: true)
        } else {
            show()
        }
    }

    public func show() {
        guard !isScreenSharingModeEnabled else { return }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousFrontmostApp = front
        }

        isCommandHeld = false
        reloadPinboards()
        // Default to the 2nd item (index 1) on every open, while keeping viewport anchored at the very start (1st card fully visible on left)
        selectedIndex = 1
        reloadItems()
        if !items.isEmpty {
            let targetIdx = items.count >= 2 ? 1 : 0
            selectItem(at: targetIdx, scrollToVisible: false, animated: false)
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        let screen = targetScreen()
        let finalFrame = NSRect(
            x: screen.frame.minX + floatingInset,
            y: screen.frame.minY + floatingInset,
            width: screen.frame.width - floatingInset * 2,
            height: panelHeight
        )
        let startFrame = NSRect(
            x: finalFrame.minX,
            y: finalFrame.minY - 24,
            width: finalFrame.width,
            height: finalFrame.height
        )

        panel.setFrame(startFrame, display: false)
        panel.alphaValue = 0

        // Activate accessory app + makeKeyAndOrderFront so Space / Enter / Cmd+F / IME are 100% received
        NSApplication.shared.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(collectionView)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = Self.strongEaseOut
            panel.animator().setFrame(finalFrame, display: true)
            panel.animator().alphaValue = 1
        }

        installMonitors()
    }

    public func hide(restoreFocus: Bool = true) {
        quickLookController.closeIfVisible()
        removeMonitors()
        isCommandHeld = false
        guard panel.isVisible else { return }

        let currentFrame = panel.frame
        let endFrame = NSRect(
            x: currentFrame.minX,
            y: currentFrame.minY - 18,
            width: currentFrame.width,
            height: currentFrame.height
        )

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            ctx.timingFunction = Self.strongEaseOut
            panel.animator().setFrame(endFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.panel.alphaValue < 0.05 else { return }
                self.panel.orderOut(nil)
                if restoreFocus {
                    self.previousFrontmostApp?.activate()
                }
            }
        })
    }

    public func reloadIfVisible() {
        if panel.isVisible {
            reloadPinboards()
            reloadItems()
        }
    }

    private func reloadPinboards() {
        pinboards = (try? storage.fetchPinboards()) ?? []
        pinboardTabBar.reload(pinboards: pinboards, selectedPinboardID: selectedPinboardID)
    }

    public func reloadItems() {
        do {
            items = try storage.searchClips(
                query: searchQuery,
                contentType: selectedContentType,
                pinboardID: selectedPinboardID,
                limit: 200
            )
        } catch {
            items = []
        }

        pinnedBoardByItemID.removeAll(keepingCapacity: true)
        if let activeID = selectedPinboardID,
           let activeBoard = pinboards.first(where: { $0.id == activeID }) {
            for item in items {
                pinnedBoardByItemID[item.id] = activeBoard
            }
        } else if !pinboards.isEmpty {
            for item in items {
                if let ids = try? storage.pinboardIDs(forItemID: item.id), !ids.isEmpty,
                   let board = pinboards.first(where: { ids.contains($0.id) }) {
                    pinnedBoardByItemID[item.id] = board
                }
            }
        }

        emptyLabel.isHidden = !items.isEmpty
        collectionView.reloadData()

        if !items.isEmpty {
            selectedIndex = min(max(selectedIndex, 0), items.count - 1)
            selectItem(at: selectedIndex, scrollToVisible: true, animated: false)
        }
    }

    // MARK: - Keyboard Routing via ShelfKeyRouter

    private var isSearchFieldFocused: Bool {
        if let editor = panel.firstResponder as? NSTextView,
           editor.delegate as? NSSearchField === searchField {
            return true
        }
        return panel.firstResponder === searchField
    }

    private var hasSearchMarkedText: Bool {
        if let editor = searchField.currentEditor() as? NSTextView {
            return editor.hasMarkedText()
        }
        return false
    }

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        if pinboardTabBar.isPopoverShown {
            return false
        }
        let rawFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: ShelfKeyModifiers = []
        if rawFlags.contains(.command) { mods.insert(.command) }
        if rawFlags.contains(.shift)   { mods.insert(.shift) }
        if rawFlags.contains(.option)  { mods.insert(.option) }
        if rawFlags.contains(.control) { mods.insert(.control) }

        let context = ShelfKeyContext(
            isQuickLookVisible: quickLookController.isVisible,
            isSearchExpanded: isSearchExpanded,
            isSearchFocused: isSearchFieldFocused,
            hasSearchQuery: !searchQuery.isEmpty,
            hasMarkedText: hasSearchMarkedText
        )

        let action = ShelfKeyRouter.route(
            keyCode: Int(event.keyCode),
            modifiers: mods,
            characters: event.characters,
            context: context
        )

        return dispatch(action)
    }

    private func dispatch(_ action: ShelfKeyAction) -> Bool {
        switch action {
        case .closeQuickLook:
            quickLookController.closeIfVisible()
            panel.makeKey()
            return true

        case .collapseAndClearSearch:
            collapseSearch(clearQuery: true)
            return true

        case .hidePanel:
            hide(restoreFocus: true)
            return true

        case .expandAndFocusSearch(let initialText):
            expandAndFocusSearch(initialText: initialText)
            return true

        case .unfocusSearchToCards:
            panel.makeFirstResponder(collectionView)
            return true

        case .toggleQuickLook:
            if selectedIndex >= 0, selectedIndex < items.count {
                quickLookController.togglePreview(for: items[selectedIndex])
            }
            return true

        case .moveSelection(let delta):
            moveSelection(by: delta)
            return true

        case .jumpToStart:
            if !items.isEmpty {
                selectItem(at: 0, scrollToVisible: true, animated: true, scrollPosition: .left)
            }
            return true

        case .jumpToEnd:
            if !items.isEmpty {
                selectItem(at: items.count - 1, scrollToVisible: true, animated: true, scrollPosition: .right)
            }
            return true

        case .pasteSelected(let mode, let simulatePaste):
            pasteItem(at: selectedIndex, mode: mode, simulatePaste: simulatePaste)
            return true

        case .pasteAtIndex(let index, let mode):
            pasteItem(at: index, mode: mode, simulatePaste: true)
            return true

        case .switchPinboard(let delta):
            switchPinboard(delta: delta)
            return true

        case .deleteSelected:
            deleteSelectedItem()
            return true

        case .passToResponder:
            return false
        }
    }

    private func switchPinboard(delta: Int) {
        let allIDs: [String?] = [nil] + pinboards.map { Optional($0.id) }
        guard let currentIdx = allIDs.firstIndex(where: { $0 == selectedPinboardID }) else { return }
        let nextIdx = (currentIdx + delta + allIDs.count) % allIDs.count
        selectedPinboardID = allIDs[nextIdx]
        selectedIndex = 0
        pinboardTabBar.updateSelection(selectedPinboardID: selectedPinboardID)
        reloadItems()
        animateBoardTransition(direction: delta >= 0 ? 1 : -1)
    }

    /// Subtle Apple-style directional slide + cross-fade when switching between History & Pinboards.
    private func animateBoardTransition(direction: Int) {
        scrollView.wantsLayer = true
        guard let layer = scrollView.layer else { return }
        layer.removeAnimation(forKey: "boardSlide")
        layer.removeAnimation(forKey: "boardFade")

        let offsetX: CGFloat = CGFloat(direction) * 22
        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.fromValue = offsetX
        slide.toValue = 0
        slide.duration = 0.20
        slide.timingFunction = Self.strongEaseOut

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.25
        fade.toValue = 1.0
        fade.duration = 0.18
        fade.timingFunction = Self.strongEaseOut

        layer.add(slide, forKey: "boardSlide")
        layer.add(fade, forKey: "boardFade")
    }

    private func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        let next = max(0, min(items.count - 1, selectedIndex + delta))
        selectItem(at: next, scrollToVisible: true, animated: true)
    }

    private func selectItem(
        at index: Int,
        scrollToVisible: Bool,
        animated: Bool,
        scrollPosition: NSCollectionView.ScrollPosition = .centeredHorizontally
    ) {
        guard index >= 0, index < items.count else { return }
        selectedIndex = index
        let indexPath = IndexPath(item: index, section: 0)
        collectionView.selectionIndexPaths = [indexPath]
        if scrollToVisible {
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = Self.strongEaseOut
                    ctx.allowsImplicitAnimation = true
                    collectionView.animator().scrollToItems(at: [indexPath], scrollPosition: scrollPosition)
                }
            } else {
                collectionView.scrollToItems(at: [indexPath], scrollPosition: scrollPosition)
            }
        }
    }

    private func hideImmediately() {
        quickLookController.closeIfVisible()
        removeMonitors()
        isCommandHeld = false
        panel.alphaValue = 0
        panel.orderOut(nil)
    }

    private func pasteItem(at index: Int, mode: PasteMode, simulatePaste: Bool) {
        guard !isAnimatingPaste, index >= 0, index < items.count else { return }
        let item = items[index]
        let targetApp = previousFrontmostApp

        let performPaste: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.isAnimatingPaste = false
            guard !self.isScreenSharingModeEnabled else { return }
            // Order out synchronously before handing focus back so CGEvent Cmd+V always lands in targetApp
            self.hideImmediately()
            for case let c as ClipCardViewItem in self.collectionView.visibleItems() {
                c.resetPasteAnimationState()
            }

            self.pasteExecutor.execute(
                item: item,
                mode: mode,
                simulatePaste: simulatePaste,
                targetApplication: targetApp
            ) { result in
                switch result {
                case .pasted:
                    break
                case .copiedOnly:
                    ToastHUD.shared.show(message: "已复制到剪贴板", duration: 1.4)
                case .copiedOnlyAccessibilityDenied:
                    ToastHUD.shared.show(
                        message: "已复制（辅助功能未生效：若刚更新过 App，请在系统设置辅助功能中移除并重新添加 Clio）",
                        duration: 3.6
                    )
                case .failed(let msg):
                    ToastHUD.shared.show(message: "粘贴失败：\(msg)", duration: 2.2)
                }
            }
        }

        if let card = collectionView.item(at: IndexPath(item: index, section: 0)) as? ClipCardViewItem {
            isAnimatingPaste = true
            card.playPasteLaunchAnimation(duration: 0.34)
            // Softly fade the shelf panel out during the final 90ms so transition into targetApp feels seamless
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                guard let self, self.isAnimatingPaste else { return }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.09
                    self.panel.animator().alphaValue = 0
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(340)) {
                performPaste()
            }
        } else {
            performPaste()
        }
    }

    private func deleteSelectedItem() {
        guard selectedIndex >= 0, selectedIndex < items.count else { return }
        let item = items[selectedIndex]
        if let boardID = selectedPinboardID {
            try? storage.removeItem(item.id, fromPinboard: boardID)
        } else {
            try? storage.deleteItem(id: item.id)
        }
        reloadItems()
    }

    // MARK: - Card Context Menu

    private func makeContextMenu(for index: Int) -> NSMenu? {
        guard index >= 0, index < items.count else { return nil }
        selectItem(at: index, scrollToVisible: false, animated: false)
        let item = items[index]
        let menu = NSMenu()

        let pasteOrig = NSMenuItem(title: "原格式粘贴", action: #selector(ctxPasteOriginal(_:)), keyEquivalent: "")
        pasteOrig.target = self
        pasteOrig.tag = index
        menu.addItem(pasteOrig)

        let pastePlain = NSMenuItem(title: "纯文本粘贴", action: #selector(ctxPastePlain(_:)), keyEquivalent: "")
        pastePlain.target = self
        pastePlain.tag = index
        menu.addItem(pastePlain)

        let copyOnly = NSMenuItem(title: "仅复制到剪贴板", action: #selector(ctxCopyOnly(_:)), keyEquivalent: "")
        copyOnly.target = self
        copyOnly.tag = index
        menu.addItem(copyOnly)

        if let ocr = item.ocrText, !ocr.isEmpty {
            let copyOCR = NSMenuItem(title: "复制图片中的文字 (OCR)", action: #selector(ctxCopyOCRText(_:)), keyEquivalent: "")
            copyOCR.target = self
            copyOCR.tag = index
            menu.addItem(copyOCR)
        }

        let qlItem = NSMenuItem(title: "Quick Look 预览", action: #selector(ctxQuickLook(_:)), keyEquivalent: "")
        qlItem.target = self
        qlItem.tag = index
        menu.addItem(qlItem)

        menu.addItem(.separator())

        let pinSubmenuItem = NSMenuItem(title: "归档到 Pinboard", action: nil, keyEquivalent: "")
        let pinSubmenu = NSMenu()
        let existingBoards = (try? storage.pinboardIDs(forItemID: item.id)) ?? []

        for board in pinboards {
            let mi = NSMenuItem(title: board.name, action: #selector(ctxTogglePinboard(_:)), keyEquivalent: "")
            mi.target = self
            mi.state = existingBoards.contains(board.id) ? .on : .off
            mi.representedObject = (item.id, board.id, board.name)
            pinSubmenu.addItem(mi)
        }
        if !pinboards.isEmpty {
            pinSubmenu.addItem(.separator())
        }
        let newBoardItem = NSMenuItem(title: "新建 Pinboard 并归档…", action: #selector(ctxNewPinboardForItem(_:)), keyEquivalent: "")
        newBoardItem.target = self
        newBoardItem.representedObject = item.id
        pinSubmenu.addItem(newBoardItem)
        pinSubmenuItem.submenu = pinSubmenu
        menu.addItem(pinSubmenuItem)

        if let boardID = selectedPinboardID {
            let otherBoards = pinboards.filter { $0.id != boardID }
            if !otherBoards.isEmpty {
                let moveSubmenuItem = NSMenuItem(title: "移动到其他看板", action: nil, keyEquivalent: "")
                let moveSubmenu = NSMenu()
                for targetBoard in otherBoards {
                    let mi = NSMenuItem(title: targetBoard.name, action: #selector(ctxMoveToPinboard(_:)), keyEquivalent: "")
                    mi.target = self
                    mi.representedObject = (item.id, boardID, targetBoard.id, targetBoard.name)
                    moveSubmenu.addItem(mi)
                }
                moveSubmenuItem.submenu = moveSubmenu
                menu.addItem(moveSubmenuItem)
            }

            let removeBoard = NSMenuItem(title: "从当前看板移出", action: #selector(ctxRemoveFromCurrentPinboard(_:)), keyEquivalent: "")
            removeBoard.target = self
            removeBoard.representedObject = (item.id, boardID)
            menu.addItem(removeBoard)
        }

        let renameItem = NSMenuItem(title: "重命名标题…", action: #selector(ctxRenameTitle(_:)), keyEquivalent: "")
        renameItem.target = self
        renameItem.tag = index
        menu.addItem(renameItem)

        if item.contentType != .image && item.contentType != .file {
            let editItem = NSMenuItem(title: "编辑纯文本…", action: #selector(ctxEditPlainText(_:)), keyEquivalent: "")
            editItem.target = self
            editItem.tag = index
            menu.addItem(editItem)
        }

        if item.contentType == .file, let paths = item.previewMeta.filePaths, !paths.isEmpty {
            let reveal = NSMenuItem(title: "在 Finder 中显示", action: #selector(ctxRevealInFinder(_:)), keyEquivalent: "")
            reveal.target = self
            reveal.representedObject = paths
            menu.addItem(reveal)
        }

        menu.addItem(.separator())

        let deleteItem = NSMenuItem(title: "永久删除", action: #selector(ctxDeleteItem(_:)), keyEquivalent: "")
        deleteItem.target = self
        deleteItem.representedObject = item.id
        menu.addItem(deleteItem)

        return menu
    }

    @objc private func ctxPasteOriginal(_ sender: NSMenuItem) {
        pasteItem(at: sender.tag, mode: .originalFormat, simulatePaste: true)
    }

    @objc private func ctxPastePlain(_ sender: NSMenuItem) {
        pasteItem(at: sender.tag, mode: .plainText, simulatePaste: true)
    }

    @objc private func ctxCopyOnly(_ sender: NSMenuItem) {
        pasteItem(at: sender.tag, mode: .originalFormat, simulatePaste: false)
    }

    @objc private func ctxMoveToPinboard(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? (String, String, String, String) else { return }
        let (itemID, fromBoardID, toBoardID, targetName) = payload
        try? storage.addItem(itemID, toPinboard: toBoardID)
        try? storage.removeItem(itemID, fromPinboard: fromBoardID)
        reloadItems()
        ToastHUD.shared.show(message: "已移动到「\(targetName)」", duration: 1.5)
    }

    @objc private func ctxCopyOCRText(_ sender: NSMenuItem) {
        guard sender.tag >= 0, sender.tag < items.count,
              let ocr = items[sender.tag].ocrText, !ocr.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(ocr, forType: .string)
        ToastHUD.shared.show(message: "已复制图片识别文字（\(ocr.count) 字符）", duration: 1.8)
    }

    @objc private func ctxQuickLook(_ sender: NSMenuItem) {
        guard sender.tag >= 0, sender.tag < items.count else { return }
        quickLookController.showPreview(for: items[sender.tag])
    }

    @objc private func ctxTogglePinboard(_ sender: NSMenuItem) {
        guard let tuple = sender.representedObject as? (String, String, String) else { return }
        let (itemID, boardID, boardName) = tuple
        if sender.state == .on {
            try? storage.removeItem(itemID, fromPinboard: boardID)
            ToastHUD.shared.show(message: "已从「\(boardName)」移出", duration: 1.4)
        } else {
            try? storage.addItem(itemID, toPinboard: boardID)
            ToastHUD.shared.show(message: "已归档到「\(boardName)」", duration: 1.4)
        }
        reloadItems()
    }

    @objc private func ctxNewPinboardForItem(_ sender: NSMenuItem) {
        guard let itemID = sender.representedObject as? String else { return }
        pinboardTabBar.promptCreatePinboard { [weak self] name, hex in
            guard let self else { return }
            if let board = try? self.storage.createPinboard(name: name, colorHex: hex) {
                try? self.storage.addItem(itemID, toPinboard: board.id)
                self.reloadPinboards()
                ToastHUD.shared.show(message: "已创建并归档到「\(board.name)」", duration: 1.6)
            }
        }
    }

    @objc private func ctxRemoveFromCurrentPinboard(_ sender: NSMenuItem) {
        guard let tuple = sender.representedObject as? (String, String) else { return }
        try? storage.removeItem(tuple.0, fromPinboard: tuple.1)
        reloadItems()
    }

    @objc private func ctxRenameTitle(_ sender: NSMenuItem) {
        let index = sender.tag
        guard index >= 0, index < items.count else { return }
        let item = items[index]

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "重命名卡片标题"
        alert.informativeText = "留空则恢复显示默认类型名："
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = item.contentType.displayName
        field.stringValue = item.previewMeta.customTitle ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        if alert.runModal() == .alertFirstButtonReturn {
            try? storage.updateCustomTitle(itemID: item.id, customTitle: field.stringValue)
            reloadItems()
        }
    }

    @objc private func ctxEditPlainText(_ sender: NSMenuItem) {
        guard sender.tag >= 0, sender.tag < items.count else { return }
        let item = items[sender.tag]

        let alert = NSAlert()
        alert.messageText = "编辑纯文本内容"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let textView = NSTextView(frame: scroll.bounds)
        textView.font = .systemFont(ofSize: 13)
        textView.string = item.plainText ?? item.title
        textView.isRichText = false
        scroll.documentView = textView

        alert.accessoryView = scroll
        alert.window.initialFirstResponder = textView

        if alert.runModal() == .alertFirstButtonReturn {
            try? storage.updatePlainText(itemID: item.id, newText: textView.string)
            reloadItems()
            ToastHUD.shared.show(message: "已更新文本内容", duration: 1.4)
        }
    }

    @objc private func ctxRevealInFinder(_ sender: NSMenuItem) {
        guard let paths = sender.representedObject as? [String] else { return }
        let urls = paths.map { URL(fileURLWithPath: $0) }
        hide(restoreFocus: false)
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @objc private func ctxDeleteItem(_ sender: NSMenuItem) {
        guard let itemID = sender.representedObject as? String else { return }
        try? storage.deleteItem(id: itemID)
        reloadItems()
    }

    // MARK: - Screen & Event Monitors

    private func targetScreen() -> NSScreen {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    private func installMonitors() {
        removeMonitors()
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.panel.isVisible else { return }
                if self.quickLookController.isVisible || self.pinboardTabBar.isPopoverShown || NSApp.modalWindow != nil { return }
                let mouseLoc = NSEvent.mouseLocation
                if !self.panel.frame.contains(mouseLoc) {
                    self.hide(restoreFocus: false)
                }
            }
        }
        // Local key monitor handles Space / Esc when QLPreviewPanel is frontmost
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            if self.quickLookController.isVisible {
                let code = Int(event.keyCode)
                if code == ShelfKeyRouter.kVK_Space || code == ShelfKeyRouter.kVK_Escape {
                    self.quickLookController.closeIfVisible()
                    self.panel.makeKey()
                    return nil
                }
            }
            return event
        }
    }

    private func removeMonitors() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }
}

extension ShelfWindowController: NSSearchFieldDelegate {
    public func controlTextDidChange(_ obj: Notification) {
        searchQuery = searchField.stringValue
        selectedIndex = 0
        reloadItems()
    }
}

extension ShelfWindowController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    public func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    public func collectionView(
        _ collectionView: NSCollectionView,
        itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(
            withIdentifier: ClipCardViewItem.identifier,
            for: indexPath
        ) as! ClipCardViewItem

        let idx = indexPath.item
        if idx < items.count {
            let item = items[idx]
            let itemPinboardColorHex = pinnedBoardByItemID[item.id]?.colorHex
            cell.configure(
                with: item,
                index: idx,
                storage: storage,
                boardColorHex: itemPinboardColorHex,
                showShortcutHint: isCommandHeld
            )
            cell.onDoubleClick = { [weak self] in
                self?.pasteItem(at: idx, mode: .originalFormat, simulatePaste: true)
            }
            cell.onContextMenu = { [weak self] _ in
                self?.makeContextMenu(for: idx)
            }
        }
        return cell
    }

    public func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        if let first = indexPaths.first {
            selectedIndex = first.item
        }
    }

    public func collectionView(
        _ collectionView: NSCollectionView,
        pasteboardWriterForItemAt indexPath: IndexPath
    ) -> (any NSPasteboardWriting)? {
        guard indexPath.item < items.count else { return nil }
        let pbItem = NSPasteboardItem()
        pbItem.setString(items[indexPath.item].id, forType: ClioDragType.itemID)
        return pbItem
    }
}
