import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import IOKit

/// Which microphone a dictation records from.
enum MicrophoneChoice: String, CaseIterable {
    /// The Mac's own microphone. Keeps Bluetooth headphones such as AirPods out of their
    /// low-quality headset mode (HFP), which is slow to switch into and often fails to start.
    case builtIn = "builtin"
    /// Whatever macOS has selected as the default input.
    case system = "system"

    var label: String {
        switch self {
        case .builtIn: return "Mac Microphone"
        case .system: return "System Default"
        }
    }
}

enum AudioRecorderError: LocalizedError {
    case noInputDevice
    case invalidFormat(String)
    case startFailed(String, Error)

    var errorDescription: String? {
        switch self {
        case .noInputDevice:
            return "No microphone available."
        case .invalidFormat(let device):
            return "\(device) reports no usable audio format."
        case .startFailed(let device, let error):
            return "\(device) could not be started (\(error.localizedDescription))."
        }
    }
}

/// CoreAudio helpers for finding input devices.
enum AudioInputDevices {
    struct Device: Equatable {
        let id: AudioDeviceID
        let name: String
        let isBuiltIn: Bool
    }

    /// The Mac's built-in microphone, if it exists and can currently hear anything.
    /// A MacBook disconnects its microphone in hardware while the lid is closed.
    static func builtIn() -> Device? {
        if isLidClosed() { return nil }
        return allInputs().first { $0.isBuiltIn }
    }

    static func defaultInput() -> Device? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }
        return device(id)
    }

    static func allInputs() -> [Device] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else {
            return []
        }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.filter(hasInput).compactMap(device)
    }

    private static func device(_ id: AudioDeviceID) -> Device? {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport)
        return Device(id: id, name: name(of: id) ?? "Microphone", isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn)
    }

    private static func name(of id: AudioDeviceID) -> String? {
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name) == noErr,
              let value = name?.takeRetainedValue() else { return nil }
        return value as String
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    static func isLidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (value as? Bool) ?? false
    }
}

/// Records 16 kHz mono Int16 audio. Call from the main thread.
class AudioRecorder {
    private var audioEngine: AVAudioEngine?
    private var audioBuffer: [Int16] = []
    private var lastChunkTime: TimeInterval = 0
    private let sampleRate: Double = 16000
    private let lock = NSLock()
    private var configObserver: NSObjectProtocol?
    private var choice: MicrophoneChoice = .builtIn
    /// Bumped on every start/stop so a late watchdog or notification ignores an old recording.
    private var generation = 0
    private var restarts = 0

    /// Receives each converted 16 kHz chunk on the audio thread (used for live streaming).
    /// Must only hand the samples off, never block.
    var onSamples: (([Int16]) -> Void)?
    /// Called on the main thread when the microphone stopped delivering buffers.
    var onStall: ((String) -> Void)?

    /// The device the current (or last) recording uses.
    private(set) var deviceName = ""

    func startRecording(microphone: MicrophoneChoice) throws {
        stopEngine()
        generation += 1
        choice = microphone
        restarts = 0
        lock.lock()
        audioBuffer = []
        lastChunkTime = ProcessInfo.processInfo.systemUptime
        lock.unlock()

        let engine = AVAudioEngine()
        try configure(engine)
        lock.lock()
        lastChunkTime = ProcessInfo.processInfo.systemUptime
        lock.unlock()
        audioEngine = engine
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
        watchForStall(generation: generation)
    }

    func stopRecording() -> [Int16]? {
        guard audioEngine != nil else { return nil }
        stopEngine()
        generation += 1

        lock.lock()
        let result = audioBuffer
        audioBuffer = []
        lock.unlock()

        return result.isEmpty ? nil : result
    }

    private func stopEngine() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        guard let engine = audioEngine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        audioEngine = nil
    }

    /// Picks the device, installs the converting tap and starts the engine.
    private func configure(_ engine: AVAudioEngine) throws {
        let inputNode = engine.inputNode

        let device: AudioInputDevices.Device?
        switch choice {
        case .builtIn:
            device = AudioInputDevices.builtIn() ?? AudioInputDevices.defaultInput()
        case .system:
            device = AudioInputDevices.defaultInput()
        }
        guard let device else { throw AudioRecorderError.noInputDevice }
        deviceName = device.name

        if device.id != AudioInputDevices.defaultInput()?.id {
            guard let unit = inputNode.audioUnit else { throw AudioRecorderError.noInputDevice }
            var id = device.id
            let status = AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                &id, UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                throw AudioRecorderError.startFailed(device.name, NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
            }
        }

        // Read the format only after the device is set: it is the device's own format.
        let nativeFormat = inputNode.outputFormat(forBus: 0)
        guard nativeFormat.sampleRate > 0, nativeFormat.channelCount > 0 else {
            throw AudioRecorderError.invalidFormat(device.name)
        }
        appLog.notice("recording from \(device.name, privacy: .public) (\(Int(nativeFormat.sampleRate)) Hz, \(nativeFormat.channelCount) ch)")

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: nativeFormat, to: targetFormat) else {
            throw AudioRecorderError.invalidFormat(device.name)
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nativeFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let ratio = self.sampleRate / nativeFormat.sampleRate
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

            // Hand each input buffer over exactly once; returning it again would duplicate audio.
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, let int16Data = converted.int16ChannelData, converted.frameLength > 0 else { return }

            let chunk = Array(UnsafeBufferPointer(start: int16Data[0], count: Int(converted.frameLength)))
            self.lock.lock()
            self.audioBuffer.append(contentsOf: chunk)
            self.lastChunkTime = ProcessInfo.processInfo.systemUptime
            self.lock.unlock()
            self.onSamples?(chunk)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw AudioRecorderError.startFailed(device.name, error)
        }
    }

    /// A device change (headphones connected, default input switched) stops the engine.
    /// Restart the same engine in place and keep the audio recorded so far.
    private func handleConfigurationChange() {
        guard let engine = audioEngine else { return }
        restarts += 1
        guard restarts <= 3 else {
            appLog.error("audio configuration keeps changing, giving up on the input")
            onStall?(deviceName)
            return
        }
        appLog.notice("audio configuration changed while recording, restarting input")
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        do {
            try configure(engine)
            lock.lock()
            lastChunkTime = ProcessInfo.processInfo.systemUptime
            lock.unlock()
        } catch {
            appLog.error("restarting input failed: \(error.localizedDescription, privacy: .public)")
            onStall?(deviceName)
        }
    }

    // Monitor buffer delivery throughout the recording. Quiet speech and pauses
    // still deliver buffers, so they never count as a device failure.
    private func watchForStall(generation: Int) {
        lock.lock()
        let deadline = lastChunkTime + 1.2
        lock.unlock()
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == generation, self.audioEngine != nil else { return }
            self.lock.lock()
            let stalled = ProcessInfo.processInfo.systemUptime - self.lastChunkTime >= 1.2
            self.lock.unlock()
            if stalled {
                appLog.error("microphone stopped delivering audio")
                self.onStall?(self.deviceName)
            } else {
                self.watchForStall(generation: generation)
            }
        }
    }
}
