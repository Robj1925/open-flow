import Foundation
import ServiceManagement

/// UserDefaults-backed app settings, observable by SwiftUI.
@MainActor
public final class AppSettings: ObservableObject {
    public static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    private enum Key {
        static let modelPreset = "modelPreset"
        static let hotkey = "hotkey"
        static let middleClickEnabled = "middleClickEnabled"
        static let spokenPunctuationEnabled = "spokenPunctuationEnabled"
        static let activationMode = "activationMode"
        static let language = "language"
        static let soundsEnabled = "soundsEnabled"
        static let restoreClipboard = "restoreClipboard"
        static let injectionMethod = "injectionMethod"
        static let historyEnabled = "historyEnabled"
        static let onboardingCompleted = "onboardingCompleted"
        static let cleanupEnabled = "cleanupEnabled"
        static let readAloudSpeed = "readAloudSpeed"
        static let readAloudHotkey = "readAloudHotkey"
        static let livePreviewEnabled = "livePreviewEnabled"
        static let streamingPreviewEnabled = "streamingPreviewEnabled"
        static let streamingPreviewTier = "streamingPreviewTier"
    }

    private init() {
        // Retired preset ids (Parakeet v2, the English-only Whisper builds) fold
        // into the current default so the Models tab always has a valid selection.
        if ModelCatalog.preset(id: modelPresetID) == nil {
            modelPresetID = ModelCatalog.parakeetV3.id
            defaults.set(modelPresetID, forKey: Key.modelPreset)
        }
    }

    /// Selected model preset id from `ModelCatalog` (implies the engine).
    @Published public var modelPresetID: String = UserDefaults.standard.string(forKey: Key.modelPreset) ?? ModelCatalog.parakeetV3.id {
        didSet { defaults.set(modelPresetID, forKey: Key.modelPreset) }
    }

    public var modelPreset: ModelPreset {
        ModelCatalog.preset(id: modelPresetID) ?? ModelCatalog.parakeetV3
    }

    @Published public var hotkey: DictationHotkey = DictationHotkey(
        rawValue: UserDefaults.standard.string(forKey: Key.hotkey) ?? ""
    ) ?? .fn {
        didSet { defaults.set(hotkey.rawValue, forKey: Key.hotkey) }
    }

    /// Turn dictated "comma", "period", "slash" and so on into marks (English).
    @Published public var spokenPunctuationEnabled: Bool = UserDefaults.standard.object(forKey: Key.spokenPunctuationEnabled) as? Bool ?? true {
        didSet { defaults.set(spokenPunctuationEnabled, forKey: Key.spokenPunctuationEnabled) }
    }

    /// Also dictate with the middle mouse button (scroll wheel click).
    @Published public var middleClickEnabled: Bool = UserDefaults.standard.bool(forKey: Key.middleClickEnabled) {
        didSet { defaults.set(middleClickEnabled, forKey: Key.middleClickEnabled) }
    }

    /// Name of the dictation trigger(s) for UI text: "fn (Globe)" or "fn (Globe) or middle click".
    public var hotkeyDescription: String {
        middleClickEnabled ? "\(hotkey.displayName) or middle click" : hotkey.displayName
    }

    @Published public var activationMode: ActivationMode = ActivationMode(
        rawValue: UserDefaults.standard.string(forKey: Key.activationMode) ?? ""
    ) ?? .auto {
        didSet { defaults.set(activationMode.rawValue, forKey: Key.activationMode) }
    }

    /// ISO 639-1 dictation language. Parakeet v3 covers English plus 24 European
    /// languages; Whisper Large v3 Turbo covers everything else.
    @Published public var language: String = UserDefaults.standard.string(forKey: Key.language) ?? "en" {
        didSet { defaults.set(language, forKey: Key.language) }
    }

    @Published public var soundsEnabled: Bool = UserDefaults.standard.object(forKey: Key.soundsEnabled) as? Bool ?? true {
        didSet { defaults.set(soundsEnabled, forKey: Key.soundsEnabled) }
    }

    @Published public var restoreClipboard: Bool = UserDefaults.standard.object(forKey: Key.restoreClipboard) as? Bool ?? true {
        didSet { defaults.set(restoreClipboard, forKey: Key.restoreClipboard) }
    }

    @Published public var injectionMethod: TextInjector.Method = TextInjector.Method(
        rawValue: UserDefaults.standard.string(forKey: Key.injectionMethod) ?? ""
    ) ?? .paste {
        didSet { defaults.set(injectionMethod.rawValue, forKey: Key.injectionMethod) }
    }

    @Published public var historyEnabled: Bool = UserDefaults.standard.object(forKey: Key.historyEnabled) as? Bool ?? true {
        didSet { defaults.set(historyEnabled, forKey: Key.historyEnabled) }
    }

    /// Run the on-device LLM cleanup pass (filler-word removal, punctuation).
    /// On by default; silently no-ops when Apple Intelligence is unavailable.
    @Published public var cleanupEnabled: Bool = UserDefaults.standard.object(forKey: Key.cleanupEnabled) as? Bool ?? true {
        didSet { defaults.set(cleanupEnabled, forKey: Key.cleanupEnabled) }
    }

    /// Show words on screen as they are recognized while the hotkey is held.
    @Published public var livePreviewEnabled: Bool = UserDefaults.standard.object(forKey: Key.livePreviewEnabled) as? Bool ?? true {
        didSet { defaults.set(livePreviewEnabled, forKey: Key.livePreviewEnabled) }
    }

    /// Drive the live preview with the Parakeet Unified streaming model
    /// (English only, separate download) instead of re-running the dictation
    /// model on the audio so far. On by default: re-running Parakeet v3 on
    /// short windows is unreliable (empty or stray words), while the streaming
    /// model is built for live audio. Until the download finishes, the preview
    /// uses the re-running path.
    @Published public var streamingPreviewEnabled: Bool = UserDefaults.standard.object(forKey: Key.streamingPreviewEnabled) as? Bool ?? true {
        didSet { defaults.set(streamingPreviewEnabled, forKey: Key.streamingPreviewEnabled) }
    }

    /// `StreamingPreviewEngine.Tier` raw value; each tier is its own download.
    @Published public var streamingPreviewTier: String = UserDefaults.standard.string(forKey: Key.streamingPreviewTier) ?? "320" {
        didSet { defaults.set(streamingPreviewTier, forKey: Key.streamingPreviewTier) }
    }

    /// Read Aloud speech rate multiplier (1.0 = Kokoro's natural pace).
    @Published public var readAloudSpeed: Double = {
        let stored = UserDefaults.standard.double(forKey: Key.readAloudSpeed)
        return stored > 0 ? stored : 1.0
    }() {
        didSet { defaults.set(readAloudSpeed, forKey: Key.readAloudSpeed) }
    }

    @Published public var readAloudHotkey: ReadAloudHotkey = ReadAloudHotkey(
        rawValue: UserDefaults.standard.string(forKey: Key.readAloudHotkey) ?? ""
    ) ?? .controlOptionR {
        didSet { defaults.set(readAloudHotkey.rawValue, forKey: Key.readAloudHotkey) }
    }

    @Published public var onboardingCompleted: Bool = UserDefaults.standard.bool(forKey: Key.onboardingCompleted) {
        didSet { defaults.set(onboardingCompleted, forKey: Key.onboardingCompleted) }
    }

    // MARK: Launch at login (SMAppService)

    public var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // .requiresApproval and similar: send the user to Login Items.
                SMAppService.openSystemSettingsLoginItems()
            }
            objectWillChange.send()
        }
    }
}
