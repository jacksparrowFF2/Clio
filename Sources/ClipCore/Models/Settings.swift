import Foundation

public struct RetentionPolicy: Codable, Sendable, Equatable {
    /// Maximum number of non-pinned history items to retain. `nil` means unlimited.
    public var maxItemCount: Int?
    /// Maximum age in days for non-pinned history items. `nil` means keep forever.
    public var maxAgeDays: Int?

    public init(maxItemCount: Int? = 1000, maxAgeDays: Int? = 30) {
        self.maxItemCount = maxItemCount
        self.maxAgeDays = maxAgeDays
    }

    public static let `default` = RetentionPolicy(maxItemCount: 1000, maxAgeDays: 30)
}

public enum PauseDuration: Sendable, Equatable {
    case fifteenMinutes
    case oneHour
    case untilResumed

    public var timeInterval: TimeInterval? {
        switch self {
        case .fifteenMinutes: return 15 * 60
        case .oneHour: return 60 * 60
        case .untilResumed: return nil
        }
    }
}

public struct HotKeyCombo: Codable, Sendable, Equatable {
    public var keyCode: UInt32
    /// Carbon modifier mask (cmdKey=0x0100, shiftKey=0x0200, optionKey=0x0800, controlKey=0x1000)
    public var carbonModifiers: UInt32

    public static let cmdMask: UInt32 = 0x0100
    public static let shiftMask: UInt32 = 0x0200
    public static let optionMask: UInt32 = 0x0800
    public static let controlMask: UInt32 = 0x1000

    /// Default: Shift + Command + V (kVK_ANSI_V = 9)
    public static let defaultToggleShelf = HotKeyCombo(
        keyCode: 9,
        carbonModifiers: cmdMask | shiftMask
    )

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    public var keyCapTokens: [String] {
        var tokens: [String] = []
        if carbonModifiers & Self.controlMask != 0 { tokens.append("⌃") }
        if carbonModifiers & Self.optionMask != 0 { tokens.append("⌥") }
        if carbonModifiers & Self.shiftMask != 0 { tokens.append("⇧") }
        if carbonModifiers & Self.cmdMask != 0 { tokens.append("⌘") }
        tokens.append(Self.keyLabel(for: keyCode))
        return tokens
    }

    public var displayString: String {
        keyCapTokens.joined()
    }

    public static func keyLabel(for keyCode: UInt32) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36: return "↩"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "⇥"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "⌫"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 109: return "F10"
        case 111: return "F12"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "#\(keyCode)"
        }
    }
}

public struct ClioSettings: Codable, Sendable, Equatable {
    public var ignoredBundleIDs: Set<String>
    public var retentionPolicy: RetentionPolicy
    public var deduplicationPolicy: DeduplicationPolicy
    public var moveToTopOnPaste: Bool
    public var pasteDelayMilliseconds: Int
    public var hideFromScreenCapture: Bool
    public var fetchLinkPreviews: Bool
    public var toggleShelfHotKey: HotKeyCombo

    public static let defaultIgnoredBundleIDs: Set<String> = [
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane",
        "org.keepassxc.keepassxc"
    ]

    public init(
        ignoredBundleIDs: Set<String> = ClioSettings.defaultIgnoredBundleIDs,
        retentionPolicy: RetentionPolicy = .default,
        deduplicationPolicy: DeduplicationPolicy = .default,
        moveToTopOnPaste: Bool = true,
        pasteDelayMilliseconds: Int = 70,
        hideFromScreenCapture: Bool = true,
        fetchLinkPreviews: Bool = false,
        toggleShelfHotKey: HotKeyCombo = .defaultToggleShelf
    ) {
        self.ignoredBundleIDs = ignoredBundleIDs
        self.retentionPolicy = retentionPolicy
        self.deduplicationPolicy = deduplicationPolicy
        self.moveToTopOnPaste = moveToTopOnPaste
        self.pasteDelayMilliseconds = pasteDelayMilliseconds
        self.hideFromScreenCapture = hideFromScreenCapture
        self.fetchLinkPreviews = fetchLinkPreviews
        self.toggleShelfHotKey = toggleShelfHotKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ignoredBundleIDs = try c.decodeIfPresent(Set<String>.self, forKey: .ignoredBundleIDs) ?? Self.defaultIgnoredBundleIDs
        self.retentionPolicy = try c.decodeIfPresent(RetentionPolicy.self, forKey: .retentionPolicy) ?? .default
        self.deduplicationPolicy = try c.decodeIfPresent(DeduplicationPolicy.self, forKey: .deduplicationPolicy) ?? .default
        self.moveToTopOnPaste = try c.decodeIfPresent(Bool.self, forKey: .moveToTopOnPaste) ?? true
        self.pasteDelayMilliseconds = try c.decodeIfPresent(Int.self, forKey: .pasteDelayMilliseconds) ?? 70
        self.hideFromScreenCapture = try c.decodeIfPresent(Bool.self, forKey: .hideFromScreenCapture) ?? true
        self.fetchLinkPreviews = try c.decodeIfPresent(Bool.self, forKey: .fetchLinkPreviews) ?? false
        self.toggleShelfHotKey = try c.decodeIfPresent(HotKeyCombo.self, forKey: .toggleShelfHotKey) ?? .defaultToggleShelf
    }
}

public enum ClioConstants {
    public static let internalSourceUTI = "com.clio.internal.source"
    public static let appName = "Clio"
    public static let bundleIdentifier = "com.clio.app"
    public static let inlineDataThresholdBytes = 64 * 1024 // 64 KB
    public static let maxSingleRepresentationBytes = 50 * 1024 * 1024 // 50 MB
    public static let thumbnailMaxPixelSize = 480
    public static let pollIntervalMilliseconds = 250
}
