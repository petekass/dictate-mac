import Foundation
import AVFoundation
import AppKit
import Combine
import UserNotifications
import os

/// Public log lines (readable in Console / `log show`). Never pass dictated text here.
let appLog = Logger(subsystem: "com.local.dictate", category: "app")

enum Language: String, CaseIterable {
    case auto = ""
    case de = "de"
    case en = "en"
}

enum DictationHotkey: String, CaseIterable {
    case leftOption = "left_option"
    case fn = "fn"

    var label: String {
        switch self {
        case .leftOption:
            return "Left Option"
        case .fn:
            return "Fn"
        }
    }

    /// Reads the hotkey from a key event's own flags, so a Space handled in the event tap
    /// never depends on a modifier update that has not been processed yet.
    func isHeld(in flags: CGEventFlags) -> Bool {
        switch self {
        case .leftOption:
            return flags.rawValue & 0x20 != 0 // NX_DEVICELALTKEYMASK
        case .fn:
            return flags.contains(.maskSecondaryFn)
        }
    }

    var holdLabel: String {
        switch self {
        case .leftOption:
            return "⌥"
        case .fn:
            return "Fn"
        }
    }
}

enum TranscriptionProvider: String, CaseIterable {
    case groq = "groq"
    case elevenLabs = "elevenlabs"
    case elevenLabsLive = "elevenlabs_live"

    var label: String {
        switch self {
        case .groq:
            return "Groq Whisper"
        case .elevenLabs:
            return "ElevenLabs Scribe"
        case .elevenLabsLive:
            return "ElevenLabs Live"
        }
    }

    var shortName: String {
        switch self {
        case .groq:
            return "Groq"
        case .elevenLabs:
            return "ElevenLabs"
        case .elevenLabsLive:
            return "ElevenLabs Live"
        }
    }

    /// The provider whose API key this engine uses; ElevenLabs Live shares the Scribe key.
    var keyProvider: TranscriptionProvider {
        self == .elevenLabsLive ? .elevenLabs : self
    }

    var keyFileName: String {
        switch self {
        case .groq:
            return ".groq-api-key"
        case .elevenLabs, .elevenLabsLive:
            return ".elevenlabs-api-key"
        }
    }

    var environmentKey: String {
        switch self {
        case .groq:
            return "GROQ_API_KEY"
        case .elevenLabs, .elevenLabsLive:
            return "ELEVENLABS_API_KEY"
        }
    }

    var keyHint: String {
        switch self {
        case .groq:
            return "Get a free key at console.groq.com/keys"
        case .elevenLabs, .elevenLabsLive:
            return "Create a key at elevenlabs.io/app/settings/api-keys (needs Speech to Text access)"
        }
    }
}

/// Last problem shown in the menu bar until the next clean dictation or dismissal.
struct DictateIssue: Equatable {
    let message: String
    let isWarning: Bool
    let date: Date
}

@MainActor
class DictateManager: ObservableObject {
    // MARK: - Published State
    @Published var isRecording = false
    @Published var isProcessing = false
    /// Recording continues after the hotkey is released; the next press stops it.
    @Published private(set) var isHandsFree = false
    @Published var history: [String] = []
    @Published var vocabulary: [String] = []
    @Published var autoCorrect: Bool = false {
        didSet { saveConfig() }
    }
    @Published var saveToClipboard: Bool = false {
        didSet { saveConfig() }
    }
    /// Learn vocabulary terms from the user's corrections of pasted dictations.
    @Published var learnFromCorrections: Bool = true {
        didSet {
            saveConfig()
            if !learnFromCorrections { discardCorrectionWatch() }
        }
    }
    /// Vocabulary terms that were added automatically (shown marked in the Vocabulary page).
    @Published private(set) var learnedTerms: [String] = []
    @Published var language: Language = .auto {
        didSet { saveConfig() }
    }
    @Published var hotkey: DictationHotkey = .leftOption {
        didSet { saveConfig() }
    }
    @Published var provider: TranscriptionProvider = .groq {
        didSet { saveConfig() }
    }
    @Published var microphone: MicrophoneChoice = .builtIn {
        didSet { saveConfig() }
    }
    @Published private(set) var lastIssue: DictateIssue?

    // MARK: - Computed Properties
    var statusIcon: String {
        if isRecording { return "waveform.circle.fill" }
        if isProcessing { return "ellipsis.circle" }
        if lastIssue != nil { return "exclamationmark.triangle.fill" }
        return "waveform"
    }

    var statusText: String {
        if isRecording { return "Recording…" }
        if isProcessing { return "Processing…" }
        return "Hold \(hotkey.holdLabel) to dictate"
    }

    var hasApiKey: Bool {
        hasApiKey(for: provider)
    }

    func hasApiKey(for provider: TranscriptionProvider) -> Bool {
        apiKeys[provider.keyProvider] != nil
    }

    // MARK: - Private
    private let audioRecorder = AudioRecorder()
    private let livePreview = LivePreviewPanel()
    private var liveStarted = false
    private var liveTranscriber: RealtimeTranscriber?
    private let liveFinishTimeout: TimeInterval = 4
    private var dictationID = 0
    /// Smart spacing fallback when the focused field does not expose its text.
    private var lastPasteApp: String?
    private var lastPasteText = ""
    private var userInputSinceLastPaste = true
    /// Turns the Esc/Space key capture on only while a dictation runs.
    var setKeyCaptureActive: ((Bool) -> Void)?
    private var correctionWatch: Task<Void, Never>?
    private var watchState: CorrectionWatchState?
    private var processingTask: Task<Void, Never>?
    /// When Dictate itself last sent Cmd+V; a physical Cmd+V counts as user input.
    private(set) var lastSyntheticPaste = Date.distantPast
    private var cancelRequested = false
    /// A forgotten hands-free recording must not run (and bill) forever.
    private let handsFreeLimit: TimeInterval = 10 * 60
    private var apiKeys: [TranscriptionProvider: String] = [:]
    private let requestTimeout: TimeInterval = 30
    private let configPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".dictate-config.json")
    private let vocabPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".dictate-vocab.json")

    private let historyMax = 5
    private var recordingProvider: TranscriptionProvider = .groq
    private var failedAudio: (samples: [Int16], provider: TranscriptionProvider)?
    @Published private(set) var canRetry = false

    // MARK: - Init
    init() {
        loadApiKeys()
        loadConfig()
        loadVocabulary()
        requestNotificationPermission()
        audioRecorder.onStall = { [weak self] device in
            self?.handleMicrophoneStall(device)
        }
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                appLog.error("notification authorization failed: \(error.localizedDescription, privacy: .public)")
            } else if !granted {
                appLog.notice("notifications not allowed; errors are shown in the menu bar only")
            }
        }
    }

    // MARK: - API Keys
    private func apiKeyPath(for provider: TranscriptionProvider) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(provider.keyFileName)
    }

    private func loadApiKeys() {
        for provider in TranscriptionProvider.allCases where provider.keyProvider == provider {
            let path = apiKeyPath(for: provider).path
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               attrs[.type] as? FileAttributeType == .typeRegular,
               let mode = attrs[.posixPermissions] as? Int, mode & 0o077 != 0 {
                do {
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                } catch {
                    appLog.error("could not restrict API key file permissions")
                }
            }
            if let envKey = ProcessInfo.processInfo.environment[provider.environmentKey], !envKey.isEmpty {
                apiKeys[provider] = envKey
            } else if let key = try? String(contentsOf: apiKeyPath(for: provider), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !key.isEmpty {
                apiKeys[provider] = key
            }
        }
    }

    func setApiKey(_ key: String, for engine: TranscriptionProvider) {
        let provider = engine.keyProvider
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let path = apiKeyPath(for: provider)
        do {
            try trimmed.write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        } catch {
            reportIssue("Could not save \(provider.shortName) API key: \(error.localizedDescription)")
        }
        apiKeys[provider] = trimmed
        objectWillChange.send()
    }

    // MARK: - Config
    private func loadConfig() {
        guard let data = try? Data(contentsOf: configPath),
              let config = try? JSONDecoder().decode(Config.self, from: data) else {
            return
        }
        autoCorrect = config.correct
        saveToClipboard = config.saveToClipboard
        learnFromCorrections = config.learn ?? true
        language = Language(rawValue: config.language ?? "") ?? .auto
        hotkey = DictationHotkey(rawValue: config.hotkey ?? "") ?? .leftOption
        provider = TranscriptionProvider(rawValue: config.provider ?? "") ?? .groq
        microphone = MicrophoneChoice(rawValue: config.microphone ?? "") ?? .builtIn
    }

    private func saveConfig() {
        let config = Config(
            correct: autoCorrect,
            language: language.rawValue.isEmpty ? nil : language.rawValue,
            saveToClipboard: saveToClipboard,
            hotkey: hotkey.rawValue,
            provider: provider.rawValue,
            learn: learnFromCorrections,
            microphone: microphone.rawValue
        )
        do {
            let data = try JSONEncoder().encode(config)
            try data.write(to: configPath)
        } catch {
            appLog.error("saving config failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Vocabulary
    private func loadVocabulary() {
        guard let data = try? Data(contentsOf: vocabPath),
              let vocab = try? JSONDecoder().decode(Vocabulary.self, from: data) else {
            return
        }
        vocabulary = vocab.terms
        learnedTerms = (vocab.learned ?? []).filter { vocab.terms.contains($0) }
    }

    private func saveVocabulary() {
        learnedTerms = learnedTerms.filter { vocabulary.contains($0) }
        let vocab = Vocabulary(terms: vocabulary, learned: learnedTerms.isEmpty ? nil : learnedTerms)
        if let data = try? JSONEncoder().encode(vocab) {
            try? data.write(to: vocabPath)
        }
    }

    func addTerm(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !vocabulary.contains(trimmed) else { return }
        vocabulary.append(trimmed)
        saveVocabulary()
    }

    func removeTerm(_ term: String) {
        vocabulary.removeAll { $0 == term }
        saveVocabulary()
    }

    func setVocabulary(_ terms: [String]) {
        vocabulary = terms
        saveVocabulary()
    }

    /// Adds terms found in a correction. A learned term that only differs in case from an
    /// existing one replaces it ("ospivo" -> "Ospivo").
    private func learn(_ terms: [String]) {
        var changed: [String] = []
        for term in terms {
            if vocabulary.contains(term) { continue }
            if let index = vocabulary.firstIndex(where: { $0.lowercased() == term.lowercased() }) {
                vocabulary[index] = term
            } else {
                vocabulary.append(term)
            }
            learnedTerms.append(term)
            changed.append(term)
        }
        guard !changed.isEmpty else { return }
        saveVocabulary()
        appLog.notice("learned \(changed.count, privacy: .public) vocabulary term(s) from a correction")
    }

    // MARK: - Issues
    /// Makes a problem visible: menu bar icon, menu row, sound, notification (if allowed) and log.
    func reportIssue(_ message: String, warning: Bool = false) {
        appLog.error("\(warning ? "warning" : "error", privacy: .public): \(message, privacy: .private)")
        lastIssue = DictateIssue(message: message, isWarning: warning, date: Date())
        if warning {
            SoundGenerator.shared.playWarningSound()
        } else {
            SoundGenerator.shared.playErrorSound()
        }
        showNotification(title: warning ? "Dictate Warning" : "Dictate Error", body: message)
    }

    func dismissIssue() {
        lastIssue = nil
    }

    // MARK: - Recording
    func startRecording() {
        guard !isRecording, !isProcessing else { return }

        guard hasApiKey else {
            reportIssue("\(provider.shortName) API key missing. Open the menu and set it.")
            return
        }

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            reportIssue("Microphone permission requested. Try again once granted.", warning: true)
            return
        case .denied, .restricted:
            reportIssue("Microphone access denied. Enable Dictate in System Settings → Privacy & Security → Microphone.")
            return
        @unknown default:
            reportIssue("Unknown microphone permission state.")
            return
        }

        finishCorrectionWatch()
        dictationID += 1
        cancelRequested = false
        isHandsFree = false
        recordingProvider = provider
        isRecording = true
        setKeyCaptureActive?(true)
        playStartSound()
        if provider == .elevenLabsLive {
            startLiveTranscription()
        }
        do {
            try audioRecorder.startRecording(microphone: microphone)
        } catch {
            abortRecording()
            reportIssue("Microphone failed: \(error.localizedDescription)")
        }
    }

    /// Stop immediately and offer recovery of any captured speech.
    private func handleMicrophoneStall(_ device: String) {
        guard isRecording else { return }
        let samples = abortRecording()
        if let samples, samples.count >= 4800 {
            preserveForRetry(samples, provider: recordingProvider)
            reportIssue("Microphone interrupted. Retry the captured portion from the menu.")
            return
        }
        let hint = microphone == .system
            ? " Bluetooth headsets often fail here; choose Microphone → Mac Microphone."
            : ""
        reportIssue("\(device) delivers no audio. Try again.\(hint)")
    }

    func discardShortTap() {
        guard isRecording, !isHandsFree else { return }
        abortRecording()
    }

    private func preserveForRetry(_ samples: [Int16], provider: TranscriptionProvider) {
        failedAudio = (samples, provider)
        canRetry = true
    }

    func discardRetry() {
        failedAudio = nil
        canRetry = false
    }

    private func remember(_ text: String) {
        history.insert(text, at: 0)
        if history.count > historyMax { history.removeLast() }
    }

    func retryRecording() {
        guard !isProcessing, !isRecording, let failedAudio else { return }
        dictationID += 1
        let id = dictationID
        isProcessing = true
        cancelRequested = false
        setKeyCaptureActive?(true)
        processingTask = Task {
            defer {
                if id == dictationID {
                    setKeyCaptureActive?(false)
                    isProcessing = false
                    processingTask = nil
                }
            }
            do {
                let text = try await transcribeBatch(failedAudio.samples, with: failedAudio.provider)
                guard !aborted else { return }
                guard !text.isEmpty else {
                    reportIssue("No text returned. You can retry again.")
                    return
                }
                remember(text)
                discardRetry()
                lastIssue = nil
                showNotification(title: "Dictate", body: "Recovered text is in History.")
            } catch {
                if !aborted { reportIssue("Retry failed. Check your connection and try again.") }
            }
        }
    }

    @discardableResult
    private func abortRecording() -> [Int16]? {
        isRecording = false
        isHandsFree = false
        let samples = audioRecorder.stopRecording()
        endLiveTranscription()
        setKeyCaptureActive?(false)
        return samples
    }

    private func startLiveTranscription() {
        guard let apiKey = apiKeys[.elevenLabs] else { return }
        let transcriber = RealtimeTranscriber(options: .init(
            apiKey: apiKey,
            languageCode: language.rawValue.isEmpty ? nil : language.rawValue,
            keyterms: vocabulary
        ))
        transcriber.onUpdate = { [weak self, weak transcriber] committed, partial in
            guard let self, let transcriber, self.liveTranscriber === transcriber else { return }
            self.livePreview.update(committed: committed, partial: partial)
        }
        transcriber.onFailure = { [weak self, weak transcriber] _ in
            guard let self, let transcriber, self.liveTranscriber === transcriber else { return }
            appLog.error("live stream failed while recording")
            self.livePreview.setNote("Live preview lost, transcribing on release")
        }
        liveTranscriber = transcriber
        audioRecorder.onSamples = { [weak transcriber] samples in
            transcriber?.append(samples)
        }
        // append() buffers locally until the socket opens. A short Fn tap never
        // needs a network connection, and we keep the first syllable.
        if hotkey == .fn {
            let id = dictationID
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.dictationID == id, self.isRecording else { return }
                self.beginLiveStream()
            }
        } else {
            beginLiveStream()
        }
    }

    private func beginLiveStream() {
        guard let liveTranscriber, !liveStarted else { return }
        liveStarted = true
        liveTranscriber.start()
        livePreview.show()
    }

    /// Runs on every exit path of a dictation so no socket or panel outlives it.
    private func endLiveTranscription() {
        audioRecorder.onSamples = nil
        liveTranscriber?.cancel()
        liveTranscriber = nil
        liveStarted = false
        livePreview.hide()
    }

    /// Hold hotkey + Space: keep recording after release until the hotkey is pressed again.
    func enterHandsFree() {
        guard isRecording, !isHandsFree else { return }
        isHandsFree = true
        beginLiveStream()
        if liveTranscriber == nil {
            livePreview.show()
        }
        livePreview.setHandsFree(hint: "hands-free · \(hotkey.holdLabel)+Space to finish, Esc to cancel")
        let id = dictationID
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.handsFreeLimit ?? 600) * 1_000_000_000))
            guard let self, self.dictationID == id, self.isRecording, self.isHandsFree else { return }
            self.stopRecording()
            self.reportIssue("Hands-free recording stopped after \(Int(self.handsFreeLimit / 60)) minutes.", warning: true)
        }
    }

    /// Esc: drops the recording, or stops a running transcription before anything is pasted.
    func cancelDictation() {
        if isRecording {
            abortRecording()
            playStopSound()
            appLog.notice("dictation cancelled while recording")
        } else if isProcessing {
            cancelRequested = true
            processingTask?.cancel()
            processingTask = nil
            endLiveTranscription()
            setKeyCaptureActive?(false)
            isProcessing = false
            playStopSound()
            appLog.notice("dictation cancelled while transcribing")
        }
    }

    func stopRecording() {
        guard isRecording else { return }

        isRecording = false
        isHandsFree = false
        isProcessing = true
        playStopSound()

        let id = dictationID
        let audioData = audioRecorder.stopRecording()
        let target = PasteTarget()
        processingTask = Task {
            guard !aborted, id == dictationID else { return }
            await processRecording(id: id, samples: audioData, target: target)
        }
    }

    /// True once Esc cancelled this transcription (a newer dictation may already run).
    private var aborted: Bool {
        Task.isCancelled || cancelRequested
    }

    private func processRecording(id: Int, samples: [Int16]?, target: PasteTarget?) async {
        defer {
            // A cancelled run must not tear down a newer dictation.
            if dictationID == id {
                endLiveTranscription()
                setKeyCaptureActive?(false)
                isProcessing = false
                processingTask = nil
            }
        }

        guard let audioData = samples else {
            reportIssue("No audio recorded. Check the microphone input.")
            return
        }

        // Check minimum duration (0.3 seconds at 16kHz = 4800 samples)
        if audioData.count < 4800 {
            reportIssue("Recording too short. Hold \(hotkey.holdLabel) a bit longer.", warning: true)
            return
        }

        let provider = recordingProvider
        var text: String
        var warning: String?
        if let transcriber = liveTranscriber {
            beginLiveStream()
            livePreview.setFinishing()
            do {
                let result = try await transcriber.finish(timeout: liveFinishTimeout)
                text = result.text
                if result.hadIntermediateCommit {
                    // Long dictation: the stream may have lost everything after a commit.
                    appLog.notice("long live dictation, using batch transcription for the pasted text")
                    do {
                        text = try await transcribeBatch(audioData, with: .elevenLabs)
                    } catch {
                        if aborted { return }
                        preserveForRetry(audioData, provider: provider)
                        warning = "Batch check failed (\(Self.describe(error))). Pasted the live transcript, which may miss words."
                    }
                }
            } catch {
                if aborted { return }
                // The full recording is still here, so a failed stream costs only time.
                appLog.error("live transcription failed, falling back to batch")
                do {
                    text = try await transcribeBatch(audioData, with: .elevenLabs)
                    warning = "Live transcription failed (\(Self.describe(error))). Used the normal ElevenLabs transcription instead."
                } catch let batchError {
                    if aborted { return }
                    preserveForRetry(audioData, provider: provider)
                    reportIssue("Transcription failed (ElevenLabs): \(Self.describe(batchError))")
                    return
                }
            }
        } else {
            do {
                text = try await transcribeBatch(audioData, with: provider)
            } catch {
                if aborted { return }
                preserveForRetry(audioData, provider: provider)
                reportIssue("Transcription failed (\(provider.shortName)): \(Self.describe(error))")
                return
            }
        }

        if aborted { return }

        guard !text.isEmpty else {
            preserveForRetry(audioData, provider: provider)
            reportIssue("\(provider.shortName) returned no text. Nothing was pasted.", warning: true)
            return
        }

        if autoCorrect {
            if apiKeys[.groq] == nil {
                warning = Self.joinWarnings(warning, "Auto-Correct skipped: no Groq API key. Raw text was pasted.")
            } else {
                do {
                    text = try await correctText(text)
                } catch {
                    if aborted { return }
                    warning = Self.joinWarnings(warning, "Auto-Correct skipped (\(Self.describe(error))). Raw text was pasted.")
                }
            }
        }

        if aborted { return }

        remember(text)

        livePreview.hide()
        // Our own Cmd+V must not pass through the key capture, and Esc no longer applies.
        setKeyCaptureActive?(false)
        let pasted = (needsLeadingSpace(before: text) ? " " : "") + text
        if let pasteError = pasteText(pasted, target: target, keepInClipboard: saveToClipboard) {
            reportIssue(pasteError)
            return
        }
        lastPasteApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        lastPasteText = text
        userInputSinceLastPaste = false
        if learnFromCorrections {
            startCorrectionWatch(pasted: text)
        }

        if let warning {
            reportIssue(warning, warning: true)
        } else {
            lastIssue = nil
        }
    }

    // MARK: - Learning from corrections
    private struct CorrectionWatchState {
        let element: AXUIElement
        let pasted: String
        let caret: Int?
        let started = Date()
        var lastSnapshot: String?
        var lowOverlapSince: Date?
    }

    /// Polls the field the text went into. Chat fields are emptied on send, so the last
    /// snapshot that still holds the dictation is what gets compared. In memory only.
    private func startCorrectionWatch(pasted: String) {
        guard let element = FocusedText.element() else { return }
        // The caret sits at the end of the pasted text; only text around it is compared.
        watchState = CorrectionWatchState(element: element, pasted: pasted,
                                          caret: FocusedText.selectedRange(of: element)?.location)
        correctionWatch = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            let deadline = Date().addingTimeInterval(180)
            while !Task.isCancelled, Date() < deadline {
                guard let self, self.sampleCorrectionWatch() else { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard !Task.isCancelled else { return }
            self?.endCorrectionWatch()
        }
    }

    /// Takes one snapshot. Returns false when watching should stop: the field is gone or
    /// empty (sent), or no longer holds the dictation (rewritten, or reused for a new message).
    private func sampleCorrectionWatch() -> Bool {
        guard var state = watchState, let value = FocusedText.value(of: state.element),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let snapshot = Self.window(of: value, endingNear: state.caret, pastedLength: state.pasted.utf16.count)
        guard CorrectionLearner.overlap(pasted: state.pasted, edited: snapshot) >= 0.6 else {
            // The paste may not have landed yet; give the app a few seconds.
            if state.lastSnapshot == nil {
                return Date().timeIntervalSince(state.started) < 5
            }
            // A sample taken mid-edit can look rewritten; stop only if it stays that way.
            let since = state.lowOverlapSince ?? Date()
            state.lowOverlapSince = since
            watchState = state
            return Date().timeIntervalSince(since) < 2
        }
        state.lowOverlapSince = nil
        state.lastSnapshot = snapshot
        watchState = state
        return true
    }

    /// A new dictation starts: take a last sample, then evaluate.
    private func finishCorrectionWatch() {
        guard watchState != nil else { return }
        _ = sampleCorrectionWatch()
        endCorrectionWatch()
    }

    private func endCorrectionWatch() {
        correctionWatch?.cancel()
        correctionWatch = nil
        guard let state = watchState else { return }
        watchState = nil
        if learnFromCorrections, let snapshot = state.lastSnapshot {
            evaluateCorrection(pasted: state.pasted, edited: snapshot)
        }
    }

    /// Learning was switched off: stop without evaluating.
    private func discardCorrectionWatch() {
        correctionWatch?.cancel()
        correctionWatch = nil
        watchState = nil
    }

    private static func window(of value: String, endingNear caret: Int?, pastedLength: Int) -> String {
        let utf16 = Array(value.utf16)
        guard let caret, utf16.count > pastedLength + 600 else { return value }
        let start = max(0, min(caret, utf16.count) - pastedLength - 300)
        let end = min(utf16.count, caret + 300)
        guard start < end else { return value }
        return String(decoding: utf16[start..<end], as: UTF16.self)
    }

    private func evaluateCorrection(pasted: String, edited: String) {
        guard learnFromCorrections else { return }
        let terms = CorrectionLearner.learnedTerms(pasted: pasted, edited: edited, isKnownWord: Self.isKnownWord)
        learn(terms)
    }

    private static func isKnownWord(_ word: String) -> Bool {
        let checker = NSSpellChecker.shared
        for language in ["de", "en"] {
            let miss = checker.checkSpelling(of: word, startingAt: 0, language: language, wrap: false,
                                             inSpellDocumentWithTag: 0, wordCount: nil)
            if miss.location == NSNotFound { return true }
        }
        return false
    }

    // MARK: - Smart spacing
    /// Called by a passive global monitor for every real key press or click.
    func noteUserInput() {
        userInputSinceLastPaste = true
    }

    /// A space goes in front only on positive evidence: the focused field shows a
    /// non-space character before the caret, or (if the field hides its text) nothing was
    /// typed or clicked in the same app since Dictate's last paste.
    private func needsLeadingSpace(before text: String) -> Bool {
        guard let first = text.first, !",.;:!?)]}…".contains(first) else { return false }
        switch FocusedText.characterBeforeCaret() {
        case .character(let previous):
            return !previous.isWhitespace && !"([{\"'„“‚‘/-".contains(previous)
        case .startOfText:
            return false
        case .unknown:
            guard !userInputSinceLastPaste,
                  let lastPasteApp,
                  lastPasteApp == NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                  let last = lastPasteText.last else { return false }
            return !last.isWhitespace
        }
    }

    /// Pastes via Cmd+V. Returns an error message when pasting could not be triggered.
    private func pasteText(_ text: String, target: PasteTarget?, keepInClipboard: Bool) -> String? {
        let board = NSPasteboard.general
        guard AXIsProcessTrusted() else {
            return "Enable Accessibility for Dictate. Your text is in History."
        }
        let snapshot = keepInClipboard ? nil : ClipboardSnapshot(board)
        guard keepInClipboard || snapshot != nil else {
            return "Could not preserve the clipboard. Your text is in History."
        }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else {
            return "Paste unavailable. Your text is in History."
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        guard let target, target.isCurrent() else {
            return "Focus changed. Copy your text from History."
        }
        if let snapshot, snapshot.changeCount != board.changeCount {
            return "Clipboard changed. Your text is in History."
        }
        let cleared = board.clearContents()
        guard board.setString(text, forType: .string) else {
            snapshot?.restore(board, ifUnchangedSince: cleared)
            return "Clipboard unavailable. Your text is in History."
        }
        let written = board.changeCount
        lastSyntheticPaste = Date()
        down.postToPid(target.pid)
        up.postToPid(target.pid)
        if let snapshot {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                snapshot.restore(board, ifUnchangedSince: written)
            }
        }
        return nil
    }

    // MARK: - Transcription APIs
    private func transcribeBatch(_ audioData: [Int16], with provider: TranscriptionProvider) async throws -> String {
        let audio = wavData(audioData)
        switch provider {
        case .groq:
            return try await transcribeWithGroq(audio: audio)
        case .elevenLabs, .elevenLabsLive:
            return try await transcribeWithElevenLabs(audio: audio)
        }
    }

    private func transcribeWithGroq(audio: Data) async throws -> String {
        guard let apiKey = apiKeys[.groq] else {
            throw DictateError.noApiKey(.groq)
        }

        var form = MultipartForm()
        form.addField("model", "whisper-large-v3-turbo")
        form.addField("response_format", "text")
        if !language.rawValue.isEmpty {
            form.addField("language", language.rawValue)
        }
        if !vocabulary.isEmpty {
            form.addField("prompt", "Context terms: " + vocabulary.joined(separator: ", ") + ".")
        }
        form.addFile("file", filename: "audio.wav", contentType: "audio/wav", data: audio)

        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.finalized()

        let data = try await send(request, provider: .groq)
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func transcribeWithElevenLabs(audio: Data) async throws -> String {
        do {
            return try await elevenLabsRequest(audio: audio, includeKeyterms: true)
        } catch DictateError.apiError(_, let status, let body) where status == 400 && body.contains("keyword") {
            // A vocabulary term ElevenLabs rejects must not block the dictation.
            appLog.error("ElevenLabs rejected keyterms, retrying without them")
            return try await elevenLabsRequest(audio: audio, includeKeyterms: false)
        }
    }

    private func elevenLabsRequest(audio: Data, includeKeyterms: Bool) async throws -> String {
        guard let apiKey = apiKeys[.elevenLabs] else {
            throw DictateError.noApiKey(.elevenLabs)
        }

        var form = MultipartForm()
        form.addField("model_id", "scribe_v2")
        form.addField("tag_audio_events", "false")
        if !language.rawValue.isEmpty {
            form.addField("language_code", language.rawValue)
        }
        if includeKeyterms {
            for term in vocabulary {
                form.addField("keyterms", term)
            }
        }
        form.addFile("file", filename: "audio.wav", contentType: "audio/wav", data: audio)

        var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.finalized()

        let data = try await send(request, provider: .elevenLabs)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw DictateError.badResponse(.elevenLabs)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func send(_ request: URLRequest, provider: TranscriptionProvider) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DictateError.badResponse(provider)
        }
        guard http.statusCode == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw DictateError.apiError(provider, status: http.statusCode, body: body)
        }
        return data
    }

    private static func joinWarnings(_ first: String?, _ second: String) -> String {
        guard let first else { return second }
        return first + " " + second
    }

    private static func describe(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "request timed out. Check the network or VPN."
            case .notConnectedToInternet, .networkConnectionLost:
                return "no internet connection."
            default:
                return urlError.localizedDescription
            }
        }
        return error.localizedDescription
    }

    private func correctText(_ text: String) async throws -> String {
        guard let apiKey = apiKeys[.groq] else {
            throw DictateError.noApiKey(.groq)
        }

        let termsStr = vocabulary.isEmpty ? "(none)" : vocabulary.joined(separator: ", ")
        let systemPrompt = """
            You are a transcription corrector for casual, conversational dictation. \
            The user dictates text via Whisper, mostly for Slack messages and Claude Code prompts — not formal writing or emails. \
            Your tasks:
            1. Correct obvious mis-hearings of words from this glossary: \(termsStr)
            2. Remove filler words (um, uh, like, so, you know, ähm, äh, halt, also, sozusagen).
            3. Keep the tone casual and conversational. Use minimal punctuation — only what's needed for clarity. Avoid unnecessary commas, semicolons, or formal sentence structures.
            4. Do not add formatting like bullet points, headings, or quote marks unless the user dictated them.
            5. Preserve 100% of the meaning and the user's voice — do not rephrase, polish, or invent content.
            6. Match the dictation language (German stays German, English stays English).
            Reply with ONLY the corrected text, no commentary.
            """

        let requestBody: [String: Any] = [
            // llama-3.3-70b-versatile was retired by Groq; qwen3.8-27b was the fastest
            // and most accurate replacement in a Nov 2026 benchmark.
            "model": "qwen/qwen3.8-27b",
            "reasoning_effort": "none",
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text]
            ],
            "max_tokens": 2000,
            "temperature": 0.2
        ]

        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        let data = try await send(request, provider: .groq)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw DictateError.badResponse(.groq)
        }
        // A cut-off correction would silently drop the end of the dictation.
        if (choices.first?["finish_reason"] as? String) == "length" {
            throw DictateError.correctionTruncated
        }

        let corrected = content
            .replacingOccurrences(of: "(?s)<think>.*?</think>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return corrected.isEmpty ? text : corrected
    }

    // MARK: - Audio
    private func playStartSound() {
        SoundGenerator.shared.playStartSound()
    }

    private func playStopSound() {
        SoundGenerator.shared.playStopSound()
    }

    private func wavData(_ audioData: [Int16]) -> Data {
        var header = WAVHeader(
            chunkSize: UInt32(36 + audioData.count * 2),
            subchunk2Size: UInt32(audioData.count * 2)
        )

        var data = Data()
        data.append(Data(bytes: &header, count: MemoryLayout<WAVHeader>.size))
        audioData.withUnsafeBufferPointer { buffer in
            data.append(buffer)
        }

        return data
    }

    private func showNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                appLog.error("notification not delivered: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

// MARK: - Data Extension
private extension Data {
    mutating func append(_ string: String) {
        if let data = string.data(using: .utf8) {
            append(data)
        }
    }

    mutating func append<T>(_ buffer: UnsafeBufferPointer<T>) {
        append(contentsOf: UnsafeRawBufferPointer(buffer))
    }
}

struct MultipartForm {
    private let boundary = UUID().uuidString
    private var body = Data()

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func addField(_ name: String, _ value: String) {
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
        body.append("\(value)\r\n")
    }

    mutating func addFile(_ name: String, filename: String, contentType: String, data: Data) {
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n")
        body.append("Content-Type: \(contentType)\r\n\r\n")
        body.append(data)
        body.append("\r\n")
    }

    func finalized() -> Data {
        var result = body
        result.append("--\(boundary)--\r\n")
        return result
    }
}

// MARK: - Models
struct Config: Codable {
    var correct: Bool
    var language: String?
    var saveToClipboard: Bool
    var hotkey: String?
    var provider: String?
    var learn: Bool?
    var microphone: String?

    enum CodingKeys: String, CodingKey {
        case correct
        case language
        case saveToClipboard = "save_to_clipboard"
        case hotkey
        case provider
        case learn
        case microphone
    }

    init(correct: Bool, language: String?, saveToClipboard: Bool, hotkey: String?, provider: String?, learn: Bool?, microphone: String?) {
        self.correct = correct
        self.language = language
        self.saveToClipboard = saveToClipboard
        self.hotkey = hotkey
        self.provider = provider
        self.learn = learn
        self.microphone = microphone
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        correct = try c.decodeIfPresent(Bool.self, forKey: .correct) ?? false
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? nil
        saveToClipboard = try c.decodeIfPresent(Bool.self, forKey: .saveToClipboard) ?? false
        hotkey = try c.decodeIfPresent(String.self, forKey: .hotkey) ?? nil
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? nil
        learn = try c.decodeIfPresent(Bool.self, forKey: .learn)
        microphone = try c.decodeIfPresent(String.self, forKey: .microphone)
    }
}

struct Vocabulary: Codable {
    var terms: [String]
    /// Subset of `terms` learned from corrections.
    var learned: [String]?
}

struct WAVHeader {
    var riff: (UInt8, UInt8, UInt8, UInt8) = (0x52, 0x49, 0x46, 0x46) // "RIFF"
    var chunkSize: UInt32
    var wave: (UInt8, UInt8, UInt8, UInt8) = (0x57, 0x41, 0x56, 0x45) // "WAVE"
    var fmt: (UInt8, UInt8, UInt8, UInt8) = (0x66, 0x6D, 0x74, 0x20)  // "fmt "
    var subchunk1Size: UInt32 = 16
    var audioFormat: UInt16 = 1      // PCM
    var numChannels: UInt16 = 1      // Mono
    var sampleRate: UInt32 = 16000
    var byteRate: UInt32 = 32000     // sampleRate * numChannels * bitsPerSample/8
    var blockAlign: UInt16 = 2       // numChannels * bitsPerSample/8
    var bitsPerSample: UInt16 = 16
    var data: (UInt8, UInt8, UInt8, UInt8) = (0x64, 0x61, 0x74, 0x61) // "data"
    var subchunk2Size: UInt32
}

enum DictateError: LocalizedError {
    case noApiKey(TranscriptionProvider)
    case apiError(TranscriptionProvider, status: Int, body: String)
    case badResponse(TranscriptionProvider)
    case correctionTruncated

    var errorDescription: String? {
        switch self {
        case .correctionTruncated:
            return "the corrected text was cut off"

        case .noApiKey(let provider):
            return "\(provider.shortName) API key not set"
        case .apiError(let provider, let status, let body):
            var message = "HTTP \(status): \(Self.extractMessage(from: body))"
            if provider == .groq && status == 403 {
                message += " (Groq blocks VPN/datacenter IPs; pause the VPN or switch to ElevenLabs)"
            }
            if status == 401 {
                message += " (check the \(provider.shortName) API key)"
            }
            return message
        case .badResponse(let provider):
            return "Unexpected response from \(provider.shortName)"
        }
    }

    /// Pulls the human-readable message out of Groq ({"error":{"message"}}) or
    /// ElevenLabs ({"detail":{"message"}} or {"detail":"..."}) error bodies.
    private static func extractMessage(from body: String) -> String {
        if let data = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = json["error"] as? [String: Any], let message = error["message"] as? String {
                return message
            }
            if let detail = json["detail"] as? [String: Any], let message = detail["message"] as? String {
                return message
            }
            if let detail = json["detail"] as? String {
                return detail
            }
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "no details" : String(trimmed.prefix(200))
    }
}
