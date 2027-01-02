import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import notify
import os
import Synchronization

// MARK: - Domain Models

struct AudioOutputDevice: Identifiable, Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transportType: UInt32
    let isDefault: Bool

    var symbolName: String {
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return name.localizedCaseInsensitiveContains("AirPods") ? "airpodspro" : "headphones"
        case kAudioDeviceTransportTypeAirPlay:
            return "airplayaudio"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI:
            return "display"
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypeThunderbolt:
            return "headphones"
        case kAudioDeviceTransportTypeBuiltIn:
            return "speaker.wave.2.fill"
        default:
            return "hifispeaker.fill"
        }
    }
}

struct AudioInputDevice: Identifiable, Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transportType: UInt32
    let isDefault: Bool
    let canBeDefault: Bool

    init(
        id: AudioDeviceID,
        uid: String,
        name: String,
        transportType: UInt32,
        isDefault: Bool,
        canBeDefault: Bool = true
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.transportType = transportType
        self.isDefault = isDefault
        self.canBeDefault = canBeDefault
    }

    var symbolName: String {
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return name.localizedCaseInsensitiveContains("AirPods") ? "airpodspro" : "headphones"
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate:
            return "waveform"
        default:
            if name.localizedCaseInsensitiveContains("iPhone") {
                return "iphone"
            }
            if name.localizedCaseInsensitiveContains("iPad") {
                return "ipad"
            }
            return "mic.fill"
        }
    }
}

struct InputDeviceCandidate: Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String?
    let name: String?
    let transportType: UInt32
    let inputChannelCount: Int
    let isAlive: Bool
    let isHidden: Bool
    let canBeDefaultInput: Bool
}

enum InputDeviceEnumerationResult: Equatable, Sendable {
    case success([InputDeviceCandidate])
    case failure(OSStatus)
}

struct AudioAppDescriptor: Identifiable, Equatable, Sendable {
    /// Stable key for grouping multi-process apps (bundle ID or "pid:<pid>").
    let id: String
    let name: String
    let bundleID: String?
    let primaryPID: pid_t
    let processObjectIDs: [AudioObjectID]
    let isPlayingAudio: Bool
}

struct AppliedAppAudioState: Equatable, Sendable {
    let volume: Float
    let muted: Bool
}

struct SystemAudioSnapshot: Equatable, Sendable {
    let outputDevices: [AudioOutputDevice]
    let defaultOutputDeviceID: AudioDeviceID?
    let outputVolume: Float
    let outputMuted: Bool
    let canControlOutputVolume: Bool

    let alertVolume: Float

    let hasInputDevice: Bool
    let inputDeviceName: String?
    let inputMuted: Bool
    let canMuteInput: Bool
    let inputMuteUsesSoftwareGain: Bool

    let activeApps: [AudioAppDescriptor]
    let appliedAppStates: [String: AppliedAppAudioState]
    let supportsPerAppVolume: Bool
    let lastTapReconcileError: AudioControlError?
    var inputDeviceKey: String? = nil
    var inputDevices: [AudioInputDevice] = []
    var defaultInputDeviceID: AudioDeviceID? = nil
    var defaultInputDeviceUID: String? = nil
    var inputDeviceEnumerationFailed: Bool = false
    var defaultInputMissingFromList: Bool = false

    static let empty = SystemAudioSnapshot(
        outputDevices: [],
        defaultOutputDeviceID: nil,
        outputVolume: 1.0,
        outputMuted: false,
        canControlOutputVolume: false,
        alertVolume: 1.0,
        hasInputDevice: false,
        inputDeviceName: nil,
        inputMuted: false,
        canMuteInput: false,
        inputMuteUsesSoftwareGain: false,
        activeApps: [],
        appliedAppStates: [:],
        supportsPerAppVolume: false,
        lastTapReconcileError: nil
    )
}

struct AudioControlError: Error, Equatable, Sendable {
    let message: String
    let needsAudioCapturePermission: Bool

    init(_ message: String, needsAudioCapturePermission: Bool = false) {
        self.message = message
        self.needsAudioCapturePermission = needsAudioCapturePermission
    }
}

protocol AudioControlling: AnyObject, Sendable {
    var onSystemAudioChanged: (@Sendable () -> Void)? { get set }

    func readSnapshot() -> SystemAudioSnapshot
    func setOutputVolume(_ volume: Float) -> AudioControlError?
    func setOutputMuted(_ muted: Bool) -> AudioControlError?
    func setDefaultOutputDevice(_ deviceID: AudioDeviceID) -> AudioControlError?
    func setDefaultOutputDevice(_ deviceID: AudioDeviceID, expectedUID: String?) -> AudioControlError?
    func setAlertVolume(_ volume: Float) -> AudioControlError?
    func setInputMuted(_ muted: Bool) -> AudioControlError?
    func setInputMuted(_ muted: Bool, expectedDevice: String?) -> AudioControlError?
    func setDefaultInputDevice(_ deviceID: AudioDeviceID, expectedUID: String) -> AudioControlError?

    func setAppVolume(_ volume: Float, muted: Bool, for app: AudioAppDescriptor) -> AudioControlError?
    func releaseAppTap(appID: String)
    func releaseAllAppTaps()
    func shutdownAudio()
}

extension AudioControlling {
    func setDefaultOutputDevice(_ deviceID: AudioDeviceID, expectedUID: String?) -> AudioControlError? {
        setDefaultOutputDevice(deviceID)
    }

    func setInputMuted(_ muted: Bool, expectedDevice: String?) -> AudioControlError? {
        setInputMuted(muted)
    }

    func shutdownAudio() { releaseAllAppTaps() }
}

// MARK: - Real-Time Lock-Free Atomic Gain Bridge

/// Thread-safe, real-time audio safe bridge between the control queue (stores target gain)
/// and the CoreAudio IOProc real-time thread (loads target gain and ramps `currentGain`).
/// On macOS 15+, uses hardware lock-free `Synchronization.Atomic<UInt32>`.
/// On macOS 14.x, falls back to non-blocking `os_unfair_lock_trylock` (never waits on RT thread).
final class AtomicGainBridge: @unchecked Sendable {
    private let atomicStorage: AnyObject?
    private var fallbackLock = os_unfair_lock()
    private var fallbackTargetBits: UInt32
    /// Touched exclusively by the single CoreAudio IOProc thread.
    var currentGain: Float

    init(initialGain: Float) {
        let clamped = AudioThresholds.clampUnit(initialGain, fallback: 0)
        let bits = clamped.bitPattern
        self.fallbackTargetBits = bits
        self.currentGain = clamped
        if #available(macOS 15.0, *) {
            self.atomicStorage = AtomicUInt32Box(bits)
        } else {
            self.atomicStorage = nil
        }
    }

    func storeTargetGain(_ gain: Float) {
        let clamped = AudioThresholds.clampUnit(gain, fallback: 0)
        let bits = clamped.bitPattern
        if #available(macOS 15.0, *), let box = atomicStorage as? AtomicUInt32Box {
            box.store(bits)
            return
        }
        os_unfair_lock_lock(&fallbackLock)
        fallbackTargetBits = bits
        os_unfair_lock_unlock(&fallbackLock)
    }

    /// Real-time thread safe load: never blocks or allocates.
    func loadTargetGainForRealtime() -> Float {
        if #available(macOS 15.0, *), let box = atomicStorage as? AtomicUInt32Box {
            return Float(bitPattern: box.load())
        }
        if os_unfair_lock_trylock(&fallbackLock) {
            let bits = fallbackTargetBits
            os_unfair_lock_unlock(&fallbackLock)
            return Float(bitPattern: bits)
        }
        return currentGain
    }
}

@available(macOS 15.0, *)
private final class AtomicUInt32Box: @unchecked Sendable {
    private let storage: Atomic<UInt32>

    init(_ initial: UInt32) {
        self.storage = Atomic<UInt32>(initial)
    }

    func store(_ value: UInt32) {
        storage.store(value, ordering: .relaxed)
    }

    func load() -> UInt32 {
        storage.load(ordering: .relaxed)
    }
}

// MARK: - Process Tap Pipeline Backend Abstraction (Supports Deterministic Fault-Injection Tests)

protocol ProcessTapPipelineBackend: Sendable {
    func createProcessTap(appID: String, processObjectIDs: [AudioObjectID]) -> (status: OSStatus, tapID: AudioObjectID, tapUUID: String?)
    func destroyProcessTap(_ tapID: AudioObjectID)
    func createAggregateDevice(appID: String, outputDeviceUID: String, tapUUID: String) -> (status: OSStatus, deviceID: AudioObjectID)
    func destroyAggregateDevice(_ deviceID: AudioObjectID)
    func createIOProc(deviceID: AudioObjectID, proc: AudioDeviceIOProc, clientData: UnsafeMutableRawPointer?) -> (status: OSStatus, procID: AudioDeviceIOProcID?)
    func destroyIOProc(deviceID: AudioObjectID, procID: AudioDeviceIOProcID)
    func startDevice(deviceID: AudioObjectID, procID: AudioDeviceIOProcID) -> OSStatus
    func stopDevice(deviceID: AudioObjectID, procID: AudioDeviceIOProcID)
    func isProcessObjectValid(_ objectID: AudioObjectID) -> Bool
}

@available(macOS 14.2, *)
struct LiveProcessTapBackend: ProcessTapPipelineBackend {
    func createProcessTap(appID: String, processObjectIDs: [AudioObjectID]) -> (status: OSStatus, tapID: AudioObjectID, tapUUID: String?) {
        let tapDesc = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        tapDesc.name = "YuBox-\(appID)"
        tapDesc.muteBehavior = .mutedWhenTapped
        tapDesc.isPrivate = true
        tapDesc.isExclusive = false

        var createdTap = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(tapDesc, &createdTap)
        return (status, createdTap, status == noErr ? tapDesc.uuid.uuidString : nil)
    }

    func destroyProcessTap(_ tapID: AudioObjectID) {
        _ = AudioHardwareDestroyProcessTap(tapID)
    }

    func createAggregateDevice(appID: String, outputDeviceUID: String, tapUUID: String) -> (status: OSStatus, deviceID: AudioObjectID) {
        let aggUID = "com.yubox.tap.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "YuBox-Tap-\(appID)",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputDeviceUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapUUID
                ]
            ]
        ]
        var createdAgg = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAgg)
        return (status, createdAgg)
    }

    func destroyAggregateDevice(_ deviceID: AudioObjectID) {
        _ = AudioHardwareDestroyAggregateDevice(deviceID)
    }

    func createIOProc(deviceID: AudioObjectID, proc: AudioDeviceIOProc, clientData: UnsafeMutableRawPointer?) -> (status: OSStatus, procID: AudioDeviceIOProcID?) {
        var createdIOProc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(deviceID, proc, clientData, &createdIOProc)
        return (status, createdIOProc)
    }

    func destroyIOProc(deviceID: AudioObjectID, procID: AudioDeviceIOProcID) {
        _ = AudioDeviceDestroyIOProcID(deviceID, procID)
    }

    func startDevice(deviceID: AudioObjectID, procID: AudioDeviceIOProcID) -> OSStatus {
        AudioDeviceStart(deviceID, procID)
    }

    func stopDevice(deviceID: AudioObjectID, procID: AudioDeviceIOProcID) {
        _ = AudioDeviceStop(deviceID, procID)
    }

    func isProcessObjectValid(_ objectID: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &pid) == noErr && pid > 0
    }
}

// MARK: - macOS 14.2+ CoreAudio Process Tap Session (Single-Owner Lifecycle, Zero Double-Free)

final class ProcessTapSession {
    let appID: String
    let processObjectIDs: [AudioObjectID]
    let outputDeviceUID: String

    private let backend: any ProcessTapPipelineBackend
    private let gainBridge: AtomicGainBridge
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false

    init(
        appID: String,
        processObjectIDs: [AudioObjectID],
        outputDeviceUID: String,
        initialGain: Float,
        backend: any ProcessTapPipelineBackend
    ) throws {
        self.appID = appID
        self.processObjectIDs = processObjectIDs
        self.outputDeviceUID = outputDeviceUID
        self.backend = backend
        self.gainBridge = AtomicGainBridge(initialGain: initialGain)

        // If `startPipeline()` throws, Swift automatically runs `deinit`, which is the
        // sole owner responsible for tearing down any partially created resources.
        try startPipeline()
    }

    deinit {
        stopAndCleanup()
    }

    func updateGain(_ gain: Float) {
        gainBridge.storeTargetGain(gain)
    }

    static func classifyProcessTapError(
        status: OSStatus,
        hasValidProcess: Bool
    ) -> AudioControlError {
        if !hasValidProcess {
            return AudioControlError("目标应用的音频进程已变化或退出，请重试。")
        }
        switch status {
        case OSStatus(kAudioHardwareBadObjectError),
             OSStatus(kAudioHardwareBadDeviceError),
             OSStatus(kAudioHardwareUnknownPropertyError):
            return AudioControlError("目标应用音频对象已失效，请重新触发播放后再试（错误码 \(status)）。")
        case OSStatus(kAudioHardwareBadStreamError),
             OSStatus(kAudioDeviceUnsupportedFormatError):
            return AudioControlError("当前音频流格式暂不支持分流（错误码 \(status)）。")
        case OSStatus(kAudioHardwareIllegalOperationError),
             OSStatus(kAudioHardwareUnspecifiedError):
            return AudioControlError(
                "未能开启应用音频分流，请确认已在“隐私与安全性 → 录屏与系统音频录制”中允许 YuBox（错误码 \(status)）。",
                needsAudioCapturePermission: true
            )
        default:
            return AudioControlError("未能创建应用音频分流（错误码 \(status)）。")
        }
    }

    private func startPipeline() throws {
        guard !processObjectIDs.isEmpty else {
            throw AudioControlError("未找到目标应用的音频进程。")
        }

        // 1. Create private stereo mixdown process tap (mutes original audio path while tapped).
        let tapResult = backend.createProcessTap(appID: appID, processObjectIDs: processObjectIDs)
        guard tapResult.status == noErr,
              tapResult.tapID != AudioObjectID(kAudioObjectUnknown),
              let tapUUID = tapResult.tapUUID else {
            let anyValid = processObjectIDs.contains { backend.isProcessObjectValid($0) }
            throw Self.classifyProcessTapError(status: tapResult.status, hasValidProcess: anyValid)
        }
        tapID = tapResult.tapID

        // 2. Create private Aggregate Device bridging process tap (input) to current output device.
        let aggResult = backend.createAggregateDevice(
            appID: appID,
            outputDeviceUID: outputDeviceUID,
            tapUUID: tapUUID
        )
        guard aggResult.status == noErr, aggResult.deviceID != AudioObjectID(kAudioObjectUnknown) else {
            throw AudioControlError("当前输出设备未能建立音频分流通道（错误码 \(aggResult.status)）。")
        }
        aggregateDeviceID = aggResult.deviceID

        // 3. Register real-time safe C IOProc passing unretained bridge pointer (guaranteed alive until IOProc is destroyed).
        let ioResult = backend.createIOProc(
            deviceID: aggregateDeviceID,
            proc: processTapIOProc,
            clientData: Unmanaged.passUnretained(gainBridge).toOpaque()
        )
        guard ioResult.status == noErr, let createdIOProc = ioResult.procID else {
            throw AudioControlError("未能注册应用音频处理回调（错误码 \(ioResult.status)）。")
        }
        ioProcID = createdIOProc

        // 4. Start Aggregate Device IO.
        let startStatus = backend.startDevice(deviceID: aggregateDeviceID, procID: createdIOProc)
        guard startStatus == noErr else {
            throw AudioControlError("未能启动应用音频分流设备（错误码 \(startStatus)）。")
        }
        isRunning = true
    }

    /// Idempotent teardown in strict reverse order: stop -> destroy IOProc -> destroy aggregate -> destroy tap.
    func stopAndCleanup() {
        if let proc = ioProcID {
            if isRunning {
                backend.stopDevice(deviceID: aggregateDeviceID, procID: proc)
                isRunning = false
            }
            backend.destroyIOProc(deviceID: aggregateDeviceID, procID: proc)
            ioProcID = nil
        }
        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            backend.destroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            backend.destroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }
}

/// Pure C-convention CoreAudio IOProc: lock-free atomic gain load, zero allocations, smooth 5ms linear ramp.
/// Handles all buffer layouts (interleaved <-> interleaved, interleaved -> non-interleaved,
/// non-interleaved -> interleaved, non-interleaved -> non-interleaved) so stereo never drops a channel.
let processTapIOProc: AudioDeviceIOProc = { _, _, inInputData, _, outOutputData, _, inClientData in
    guard let clientData = inClientData else { return noErr }
    let bridge = Unmanaged<AtomicGainBridge>.fromOpaque(clientData).takeUnretainedValue()
    let target = bridge.loadTargetGainForRealtime()
    let startGain = bridge.currentGain

    let inputBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    let outputBuffers = UnsafeMutableAudioBufferListPointer(outOutputData)
    guard !outputBuffers.isEmpty else { return noErr }

    // Fast path: completely muted and settled -> zero all output buffers.
    if target <= 0.0001 && startGain <= 0.0001 {
        for i in 0..<outputBuffers.count {
            if let dst = outputBuffers[i].mData {
                memset(dst, 0, Int(outputBuffers[i].mDataByteSize))
            }
        }
        bridge.currentGain = 0
        return noErr
    }

    // ~5ms linear de-zipper ramp at 48kHz (240 frames) to eliminate clicks during slider drags.
    let rampStep: Float = 1.0 / 240.0
    var endGain = startGain

    if inputBuffers.count == 1 && outputBuffers.count > 1 {
        // Case A: Interleaved tap input (1 buffer x 2ch) -> Non-interleaved output (2 buffers x 1ch).
        let inBuf = inputBuffers[0]
        if let srcRaw = inBuf.mData {
            let inChannels = max(1, Int(inBuf.mNumberChannels))
            let inFrames = (Int(inBuf.mDataByteSize) / MemoryLayout<Float32>.size) / inChannels
            let src = srcRaw.assumingMemoryBound(to: Float32.self)

            for outIdx in 0..<outputBuffers.count {
                let outBuf = outputBuffers[outIdx]
                guard let dstRaw = outBuf.mData else { continue }
                let outChannels = max(1, Int(outBuf.mNumberChannels))
                let outFrames = (Int(outBuf.mDataByteSize) / MemoryLayout<Float32>.size) / outChannels
                let frameCount = min(inFrames, outFrames)
                let dst = dstRaw.assumingMemoryBound(to: Float32.self)

                var gain = startGain
                for frame in 0..<frameCount {
                    if gain < target {
                        gain = min(target, gain + rampStep)
                    } else if gain > target {
                        gain = max(target, gain - rampStep)
                    }
                    let inBase = frame * inChannels
                    let outBase = frame * outChannels
                    for ch in 0..<outChannels {
                        let srcCh = min(outIdx + ch, inChannels - 1)
                        dst[outBase + ch] = src[inBase + srcCh] * gain
                    }
                }
                if frameCount < outFrames {
                    let tailStart = frameCount * outChannels
                    let tailBytes = (outFrames - frameCount) * outChannels * MemoryLayout<Float32>.size
                    memset(dst.advanced(by: tailStart), 0, tailBytes)
                }
                endGain = gain
            }
        }
    } else if inputBuffers.count > 1 && outputBuffers.count == 1 {
        // Case B: Non-interleaved tap input (2 buffers x 1ch) -> Interleaved output (1 buffer x 2ch).
        let outBuf = outputBuffers[0]
        if let dstRaw = outBuf.mData {
            let outChannels = max(1, Int(outBuf.mNumberChannels))
            let outFrames = (Int(outBuf.mDataByteSize) / MemoryLayout<Float32>.size) / outChannels
            let dst = dstRaw.assumingMemoryBound(to: Float32.self)

            var minInFrames = outFrames
            for i in 0..<inputBuffers.count {
                let inCh = max(1, Int(inputBuffers[i].mNumberChannels))
                let frames = (Int(inputBuffers[i].mDataByteSize) / MemoryLayout<Float32>.size) / inCh
                minInFrames = min(minInFrames, frames)
            }
            let frameCount = min(minInFrames, outFrames)

            var gain = startGain
            for frame in 0..<frameCount {
                if gain < target {
                    gain = min(target, gain + rampStep)
                } else if gain > target {
                    gain = max(target, gain - rampStep)
                }
                let outBase = frame * outChannels
                for ch in 0..<outChannels {
                    let srcBufIdx = min(ch, inputBuffers.count - 1)
                    if let srcRaw = inputBuffers[srcBufIdx].mData {
                        let src = srcRaw.assumingMemoryBound(to: Float32.self)
                        dst[outBase + ch] = src[frame] * gain
                    } else {
                        dst[outBase + ch] = 0
                    }
                }
            }
            if frameCount < outFrames {
                let tailStart = frameCount * outChannels
                let tailBytes = (outFrames - frameCount) * outChannels * MemoryLayout<Float32>.size
                memset(dst.advanced(by: tailStart), 0, tailBytes)
            }
            endGain = gain
        }
    } else {
        // Case C: Matching buffer counts (interleaved->interleaved or non-interleaved->non-interleaved).
        let pairCount = min(inputBuffers.count, outputBuffers.count)
        for bufIdx in 0..<pairCount {
            let inBuf = inputBuffers[bufIdx]
            let outBuf = outputBuffers[bufIdx]
            guard let srcRaw = inBuf.mData, let dstRaw = outBuf.mData else { continue }

            let inChannels = max(1, Int(inBuf.mNumberChannels))
            let outChannels = max(1, Int(outBuf.mNumberChannels))
            let inFrames = (Int(inBuf.mDataByteSize) / MemoryLayout<Float32>.size) / inChannels
            let outFrames = (Int(outBuf.mDataByteSize) / MemoryLayout<Float32>.size) / outChannels
            let frameCount = min(inFrames, outFrames)

            let src = srcRaw.assumingMemoryBound(to: Float32.self)
            let dst = dstRaw.assumingMemoryBound(to: Float32.self)

            var gain = startGain
            if inChannels == outChannels {
                for frame in 0..<frameCount {
                    if gain < target {
                        gain = min(target, gain + rampStep)
                    } else if gain > target {
                        gain = max(target, gain - rampStep)
                    }
                    let base = frame * outChannels
                    for ch in 0..<outChannels {
                        dst[base + ch] = src[base + ch] * gain
                    }
                }
            } else {
                for frame in 0..<frameCount {
                    if gain < target {
                        gain = min(target, gain + rampStep)
                    } else if gain > target {
                        gain = max(target, gain - rampStep)
                    }
                    let inBase = frame * inChannels
                    let outBase = frame * outChannels
                    for ch in 0..<outChannels {
                        let srcCh = min(ch, inChannels - 1)
                        dst[outBase + ch] = src[inBase + srcCh] * gain
                    }
                }
            }

            if frameCount < outFrames {
                let tailStart = frameCount * outChannels
                let tailBytes = (outFrames - frameCount) * outChannels * MemoryLayout<Float32>.size
                memset(dst.advanced(by: tailStart), 0, tailBytes)
            }
            endGain = gain
        }

        if pairCount < outputBuffers.count {
            for bufIdx in pairCount..<outputBuffers.count {
                if let dst = outputBuffers[bufIdx].mData {
                    memset(dst, 0, Int(outputBuffers[bufIdx].mDataByteSize))
                }
            }
        }
    }

    bridge.currentGain = endGain
    return noErr
}

// MARK: - Software Input Gain Verification Helper (Pure, Testable Multi-Channel Semantics)

enum AudioThresholds {
    /// Unified mute cutoff for system output & alert volumes (matches 0% vs 1% rounded display boundary).
    static let outputMuteCutoff: Float = 0.005
    static let outputMuteCutoffDouble: Double = 0.005

    /// NaN-safe unit interval clamp in [0, 1].
    static func clampUnit(_ value: Float, fallback: Float = 0) -> Float {
        guard !value.isNaN else { return fallback }
        return min(max(value, 0), 1)
    }

    /// NaN-safe unit interval clamp in [0, 1].
    static func clampUnit(_ value: Double, fallback: Double = 0) -> Double {
        guard !value.isNaN else { return fallback }
        return min(max(value, 0), 1)
    }
}

struct InputChannelReading: Equatable, Sendable {
    let element: UInt32
    let volume: Float
    let isSettable: Bool
}

enum InputSoftwareMuteEvaluator {
    static let muteEpsilon: Float = 0.001
    static let restoreMaxTolerance: Float = 0.05

    /// A device using software gain reduction is considered muted ONLY if at least one channel is readable
    /// AND every readable channel is currently <= muteEpsilon (never trusts stale historical flags).
    static func isSoftwareMuted(readings: [InputChannelReading]) -> Bool {
        guard !readings.isEmpty else { return false }
        return readings.allSatisfy { $0.volume <= muteEpsilon }
    }

    /// Resolves the canonical set of writable channels to control so that:
    /// 1) When all per-channel scalars (1...N) are settable, control them directly (ignoring a read-only
    ///    or auto-linked main element 0 that could otherwise block control or cause readback drift).
    /// 2) Otherwise, fall back to a settable main element 0 (post-write silence check still verifies all readable channels).
    static func controllableReadings(from readings: [InputChannelReading]) -> [InputChannelReading]? {
        guard !readings.isEmpty else { return nil }
        let sorted = readings.sorted { $0.element < $1.element }
        let individual = sorted.filter { $0.element != kAudioObjectPropertyElementMain }
        let main = sorted.first { $0.element == kAudioObjectPropertyElementMain }

        if !individual.isEmpty && individual.allSatisfy(\.isSettable) {
            return individual
        }
        if let main, main.isSettable {
            return [main]
        }
        return nil
    }

    /// A device can be software-muted only if a complete controllable channel set exists.
    static func canFullySoftwareMute(readings: [InputChannelReading]) -> Bool {
        controllableReadings(from: readings) != nil
    }

    /// Verifies a post-write channel readback:
    /// - Target zero channels must strictly settle <= muteEpsilon (never falsely report muted or open a closed channel).
    /// - Target non-zero channels allow realistic hardware dB quantization drift while proving gain actually restored.
    static func readbackMatches(actual: InputChannelReading, expected: InputChannelReading) -> Bool {
        guard actual.element == expected.element else { return false }
        if expected.volume <= muteEpsilon {
            return actual.volume <= muteEpsilon
        }
        guard actual.volume > muteEpsilon else { return false }
        let tolerance = min(restoreMaxTolerance, max(0.015, expected.volume * 0.5))
        return abs(actual.volume - expected.volume) <= tolerance
    }
}

// MARK: - Live CoreAudio Controller (System Audio + On-Demand Per-App Process Taps)

final class SystemAudioController: AudioControlling, @unchecked Sendable {
    private static let alertVolumePrefKey = "com.apple.sound.beep.volume"
    private let queue = DispatchQueue(label: "com.yubox.audio", qos: .userInitiated)
    private let ownPID = getpid()

    private let tapBackend: (any ProcessTapPipelineBackend)?
    private let installHardwareListeners: Bool

    // Optional testable overrides (nil in production -> live CoreAudio).
    private let customDefaultOutputUID: (@Sendable () -> String?)?
    private let customLiveApps: (@Sendable () -> [AudioAppDescriptor]?)?
    private let customInputDeviceID: (@Sendable () -> AudioDeviceID?)?
    private let customInputHardwareMute: (@Sendable (AudioDeviceID) -> (muted: Bool, settable: Bool)?)?
    private let customInputHardwareMuteWriter: (@Sendable (AudioDeviceID, Bool) -> Bool)?
    private let customInputExpectedChannelCount: (@Sendable (AudioDeviceID) -> Int?)?
    private let customInputChannelReader: (@Sendable (AudioDeviceID) -> [InputChannelReading])?
    private let customInputChannelWriter: (@Sendable (AudioDeviceID, UInt32, Float) -> Bool)?
    private let customInputDeviceEnumeration: (@Sendable () -> InputDeviceEnumerationResult)?
    private let customIsDefaultInputSettable: (@Sendable () -> (exists: Bool, settable: Bool, status: OSStatus))?
    private let customSetDefaultInputDevice: (@Sendable (AudioDeviceID) -> OSStatus)?
    private let customInputDeviceUID: (@Sendable (AudioDeviceID) -> String?)?
    private let customInputDeviceName: (@Sendable (AudioDeviceID) -> String?)?
    private let inputSwitchConfirmTimeout: TimeInterval

    private let inputSwitchWaitersLock = NSLock()
    private var inputSwitchWaiters: [UUID: DispatchSemaphore] = [:]

    private var savedOutputVolumes: [String: Float] = [:]
    private var savedInputLevels: [String: [InputChannelReading]] = [:]
    private var knownInputElements: [String: Set<UInt32>] = [:]
    private var audioStopped = false

    private struct DesiredAppAudio {
        var volume: Float
        var muted: Bool
        var processObjectIDs: [AudioObjectID]
    }

    private var desiredAppStates: [String: DesiredAppAudio] = [:]
    private var activeTapSessions: [String: ProcessTapSession] = [:]
    private var lastLiveApps: [AudioAppDescriptor] = []
    private var pendingReconcileError: AudioControlError?

    private func reportReconcileError(_ error: AudioControlError) {
        guard let previous = pendingReconcileError else {
            pendingReconcileError = error
            return
        }
        pendingReconcileError = AudioControlError(
            previous.message + "\n" + error.message,
            needsAudioCapturePermission: previous.needsAudioCapturePermission || error.needsAudioCapturePermission
        )
    }

    private var listenerBlocksInstalled = false
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var monitoredOutputDeviceID: AudioDeviceID?
    private var monitoredOutputDeviceUID: String?
    private var monitoredInputDeviceID: AudioDeviceID?
    private var monitoredInputDeviceUID: String?
    private var onChangedCallback: (@Sendable () -> Void)?

    /// Perceptual loudness curve: converts linear slider [0, 1] into natural ear-linear gain [0, 1].
    static func perceptualGain(for sliderValue: Float) -> Float {
        let clamped = AudioThresholds.clampUnit(sliderValue, fallback: 0)
        if clamped <= 0.001 { return 0 }
        if clamped >= 0.995 { return 1 }
        return pow(clamped, 1.8)
    }

    var onSystemAudioChanged: (@Sendable () -> Void)? {
        get { queue.sync { onChangedCallback } }
        set { queue.sync { onChangedCallback = newValue } }
    }

    convenience init() {
        let liveBackend: (any ProcessTapPipelineBackend)?
        if #available(macOS 14.2, *) {
            liveBackend = LiveProcessTapBackend()
        } else {
            liveBackend = nil
        }
        self.init(
            tapBackend: liveBackend,
            installHardwareListeners: true
        )
    }

    init(
        tapBackend: (any ProcessTapPipelineBackend)?,
        installHardwareListeners: Bool = false,
        customDefaultOutputUID: (@Sendable () -> String?)? = nil,
        customLiveApps: (@Sendable () -> [AudioAppDescriptor]?)? = nil,
        customInputDeviceID: (@Sendable () -> AudioDeviceID?)? = nil,
        customInputHardwareMute: (@Sendable (AudioDeviceID) -> (muted: Bool, settable: Bool)?)? = nil,
        customInputHardwareMuteWriter: (@Sendable (AudioDeviceID, Bool) -> Bool)? = nil,
        customInputExpectedChannelCount: (@Sendable (AudioDeviceID) -> Int?)? = nil,
        customInputChannelReader: (@Sendable (AudioDeviceID) -> [InputChannelReading])? = nil,
        customInputChannelWriter: (@Sendable (AudioDeviceID, UInt32, Float) -> Bool)? = nil,
        customInputDeviceEnumeration: (@Sendable () -> InputDeviceEnumerationResult)? = nil,
        customIsDefaultInputSettable: (@Sendable () -> (exists: Bool, settable: Bool, status: OSStatus))? = nil,
        customSetDefaultInputDevice: (@Sendable (AudioDeviceID) -> OSStatus)? = nil,
        customInputDeviceUID: (@Sendable (AudioDeviceID) -> String?)? = nil,
        customInputDeviceName: (@Sendable (AudioDeviceID) -> String?)? = nil,
        inputSwitchConfirmTimeout: TimeInterval = 1.5
    ) {
        self.tapBackend = tapBackend
        self.installHardwareListeners = installHardwareListeners
        self.customDefaultOutputUID = customDefaultOutputUID
        self.customLiveApps = customLiveApps
        self.customInputDeviceID = customInputDeviceID
        self.customInputHardwareMute = customInputHardwareMute
        self.customInputHardwareMuteWriter = customInputHardwareMuteWriter
        self.customInputExpectedChannelCount = customInputExpectedChannelCount
        self.customInputChannelReader = customInputChannelReader
        self.customInputChannelWriter = customInputChannelWriter
        self.customInputDeviceEnumeration = customInputDeviceEnumeration
        self.customIsDefaultInputSettable = customIsDefaultInputSettable
        self.customSetDefaultInputDevice = customSetDefaultInputDevice
        self.customInputDeviceUID = customInputDeviceUID
        self.customInputDeviceName = customInputDeviceName
        self.inputSwitchConfirmTimeout = max(0.05, inputSwitchConfirmTimeout)
        if installHardwareListeners {
            installCoreAudioListeners()
        }
    }

    deinit {
        signalInputSwitchWaiters()
        queue.sync {
            audioStopped = true
            onChangedCallback = nil
            removeCoreAudioListenersLocked()
            releaseAllLocked()
        }
    }

    func notifyHardwarePropertyChangedForTesting() {
        signalInputSwitchWaiters()
        queue.sync {
            handleSystemAudioPropertyChanged()
        }
    }

    private func registerInputSwitchWaiter() -> (UUID, DispatchSemaphore) {
        let id = UUID()
        let sem = DispatchSemaphore(value: 0)
        inputSwitchWaitersLock.lock()
        inputSwitchWaiters[id] = sem
        inputSwitchWaitersLock.unlock()
        return (id, sem)
    }

    private func unregisterInputSwitchWaiter(_ id: UUID) {
        inputSwitchWaitersLock.lock()
        inputSwitchWaiters.removeValue(forKey: id)
        inputSwitchWaitersLock.unlock()
    }

    private func signalInputSwitchWaiters() {
        inputSwitchWaitersLock.lock()
        let waiters = Array(inputSwitchWaiters.values)
        inputSwitchWaitersLock.unlock()
        for sem in waiters {
            sem.signal()
        }
    }

    // MARK: - CoreAudio System Listeners

    private func installCoreAudioListeners() {
        queue.sync {
            guard !listenerBlocksInstalled else { return }
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleSystemAudioPropertyChanged()
            }
            listenerBlock = block

            var selectors: [AudioObjectPropertySelector] = [
                kAudioHardwarePropertyDefaultOutputDevice,
                kAudioHardwarePropertyDefaultInputDevice,
                kAudioHardwarePropertyDevices
            ]
            if #available(macOS 14.2, *) {
                selectors.append(kAudioHardwarePropertyProcessObjectList)
            }

            for selector in selectors {
                var addr = AudioObjectPropertyAddress(
                    mSelector: selector,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                _ = AudioObjectAddPropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject),
                    &addr,
                    queue,
                    block
                )
            }
            listenerBlocksInstalled = true
            refreshDevicePropertyListenersLocked()
        }
    }

    private func refreshDevicePropertyListenersLocked() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let block = listenerBlock else { return }

        let nextOut = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
        let nextOutUID = nextOut.flatMap { readValidDeviceUIDLocked($0) }
        if monitoredOutputDeviceID != nextOut || monitoredOutputDeviceUID != nextOutUID {
            if let oldOut = monitoredOutputDeviceID {
                removeDeviceListeners(deviceID: oldOut, scope: kAudioDevicePropertyScopeOutput, block: block)
            }
            monitoredOutputDeviceID = nextOut
            monitoredOutputDeviceUID = nextOutUID
            if let newOut = nextOut {
                addDeviceListeners(deviceID: newOut, scope: kAudioDevicePropertyScopeOutput, block: block)
            }
        }

        let nextIn = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        let nextInUID = nextIn.flatMap { readValidDeviceUIDLocked($0) }
        if monitoredInputDeviceID != nextIn || monitoredInputDeviceUID != nextInUID {
            if let oldIn = monitoredInputDeviceID {
                removeDeviceListeners(deviceID: oldIn, scope: kAudioDevicePropertyScopeInput, block: block)
            }
            monitoredInputDeviceID = nextIn
            monitoredInputDeviceUID = nextInUID
            if let newIn = nextIn {
                addDeviceListeners(deviceID: newIn, scope: kAudioDevicePropertyScopeInput, block: block)
            }
        }
    }

    private func addDeviceListeners(
        deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope,
        block: @escaping AudioObjectPropertyListenerBlock
    ) {
        let selectors: [AudioObjectPropertySelector] = scope == kAudioDevicePropertyScopeOutput
            ? [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute]
            : [kAudioDevicePropertyMute, kAudioDevicePropertyVolumeScalar]
        let elements: [UInt32] = scope == kAudioDevicePropertyScopeInput
            ? [kAudioObjectPropertyElementWildcard]
            : [kAudioObjectPropertyElementMain]
        for selector in selectors {
            for element in elements {
                var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
                if element == kAudioObjectPropertyElementWildcard || AudioObjectHasProperty(deviceID, &addr) {
                    _ = AudioObjectAddPropertyListenerBlock(deviceID, &addr, queue, block)
                }
            }
        }
    }

    private func removeDeviceListeners(
        deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope,
        block: @escaping AudioObjectPropertyListenerBlock
    ) {
        let selectors: [AudioObjectPropertySelector] = scope == kAudioDevicePropertyScopeOutput
            ? [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute]
            : [kAudioDevicePropertyMute, kAudioDevicePropertyVolumeScalar]
        let elements: [UInt32] = scope == kAudioDevicePropertyScopeInput
            ? [kAudioObjectPropertyElementWildcard]
            : [kAudioObjectPropertyElementMain]
        for selector in selectors {
            for element in elements {
                var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
                if element == kAudioObjectPropertyElementWildcard || AudioObjectHasProperty(deviceID, &addr) {
                    _ = AudioObjectRemovePropertyListenerBlock(deviceID, &addr, queue, block)
                }
            }
        }
    }

    private func removeCoreAudioListenersLocked() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard listenerBlocksInstalled, let block = listenerBlock else { return }
        if let oldOut = monitoredOutputDeviceID {
            removeDeviceListeners(deviceID: oldOut, scope: kAudioDevicePropertyScopeOutput, block: block)
            monitoredOutputDeviceID = nil
            monitoredOutputDeviceUID = nil
        }
        if let oldIn = monitoredInputDeviceID {
            removeDeviceListeners(deviceID: oldIn, scope: kAudioDevicePropertyScopeInput, block: block)
            monitoredInputDeviceID = nil
            monitoredInputDeviceUID = nil
        }
        var selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDefaultInputDevice,
            kAudioHardwarePropertyDevices
        ]
        if #available(macOS 14.2, *) {
            selectors.append(kAudioHardwarePropertyProcessObjectList)
        }
        for selector in selectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                queue,
                block
            )
        }
        listenerBlocksInstalled = false
        listenerBlock = nil
    }

    private func handleSystemAudioPropertyChanged() {
        dispatchPrecondition(condition: .onQueue(queue))
        signalInputSwitchWaiters()
        guard !audioStopped else { return }
        refreshDevicePropertyListenersLocked()
        reconcileActiveTapsLocked()
        let callback = onChangedCallback
        if let callback {
            DispatchQueue.global(qos: .userInitiated).async {
                callback()
            }
        }
    }

    // MARK: - Snapshot Reading

    func readSnapshot() -> SystemAudioSnapshot {
        queue.sync {
            let defaultOut = installHardwareListeners ? readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice) : nil
            let devices = installHardwareListeners ? readOutputDevices(defaultOutputID: defaultOut) : []

            var outVolume: Float = 1.0
            var outMuted = false
            var canControlOutVol = false
            if let defaultOut {
                if let vol = readOutputVolume(deviceID: defaultOut) {
                    outVolume = vol
                    canControlOutVol = isOutputVolumeSettable(deviceID: defaultOut)
                }
                outMuted = readMute(deviceID: defaultOut, scope: kAudioDevicePropertyScopeOutput) ?? (canControlOutVol && outVolume < AudioThresholds.outputMuteCutoff)
            }

            let alertVol = installHardwareListeners ? readAlertVolume() : 1.0

            let defaultIn = resolveDefaultInputDeviceIDLocked()
            let inputEnum = readInputDevicesLocked(defaultInputID: defaultIn)
            let inputDevices = inputEnum.devices
            let inputEnumerationFailed = inputEnum.failed

            let rawInputDeviceKey = defaultIn.flatMap { resolveInputDeviceKeyLocked($0) }
            let matchedDefaultInput: AudioInputDevice? = {
                guard let defaultIn else { return nil }
                if let key = rawInputDeviceKey {
                    return inputDevices.first(where: { $0.id == defaultIn && $0.uid == key })
                }
                return nil
            }()

            let defaultInputMissingFromList: Bool
            if inputEnumerationFailed {
                defaultInputMissingFromList = (defaultIn != nil)
            } else if defaultIn != nil && matchedDefaultInput == nil {
                defaultInputMissingFromList = true
            } else {
                defaultInputMissingFromList = false
            }

            let sanitizedInputDevices: [AudioInputDevice] = defaultInputMissingFromList
                ? inputDevices.map {
                    AudioInputDevice(
                        id: $0.id,
                        uid: $0.uid,
                        name: $0.name,
                        transportType: $0.transportType,
                        isDefault: false,
                        canBeDefault: $0.canBeDefault
                    )
                }
                : inputDevices

            let inputDeviceKey: String? = (defaultIn != nil && rawInputDeviceKey != nil) ? rawInputDeviceKey : nil
            let defaultInputDeviceUID: String? = matchedDefaultInput?.uid ?? inputDeviceKey
            var hasInput = false
            var inputName: String?
            var inputMuted = false
            var canMuteInput = false
            var inputMuteUsesSoftwareGain = false
            if let defaultIn {
                hasInput = true
                inputName = matchedDefaultInput?.name ?? resolveInputDeviceNameLocked(defaultIn)
                // Devices with no verifiable UID or unreadable state must never be reported as safely muted.
                if let key = inputDeviceKey, !inputEnumerationFailed, !defaultInputMissingFromList {
                    if let hwMute = readInputHardwareMuteLocked(deviceID: defaultIn), hwMute.settable {
                        inputMuted = hwMute.muted
                        canMuteInput = true
                        inputMuteUsesSoftwareGain = false
                    } else if let inputState = completeInputReadings(defaultIn, key: key) {
                        // Always driven purely by live hardware readings — never trust a stale mute flag.
                        inputMuted = InputSoftwareMuteEvaluator.isSoftwareMuted(readings: inputState.allReadings)
                        canMuteInput = true
                        inputMuteUsesSoftwareGain = true
                        if !inputMuted {
                            savedInputLevels[key] = inputState.controllable
                        }
                    } else {
                        inputMuted = false
                        canMuteInput = false
                        inputMuteUsesSoftwareGain = false
                    }
                }
            }

            let supportsPerApp = tapBackend != nil
            let apps: [AudioAppDescriptor]
            if supportsPerApp {
                if let rawApps = readLiveAppsLocked() {
                    lastLiveApps = rawApps
                    reconcileActiveTapsWithAppsLocked(rawApps)
                }
                apps = lastLiveApps.filter { $0.isPlayingAudio || desiredAppStates[$0.id] != nil }
            } else {
                apps = []
            }

            let appliedStates = desiredAppStates.mapValues {
                AppliedAppAudioState(volume: $0.volume, muted: $0.muted)
            }
            let reconcileErr = pendingReconcileError
            pendingReconcileError = nil

            return SystemAudioSnapshot(
                outputDevices: devices,
                defaultOutputDeviceID: defaultOut,
                outputVolume: outVolume,
                outputMuted: outMuted,
                canControlOutputVolume: canControlOutVol,
                alertVolume: alertVol,
                hasInputDevice: hasInput,
                inputDeviceName: inputName,
                inputMuted: inputMuted,
                canMuteInput: canMuteInput,
                inputMuteUsesSoftwareGain: inputMuteUsesSoftwareGain,
                activeApps: apps,
                appliedAppStates: appliedStates,
                supportsPerAppVolume: supportsPerApp,
                lastTapReconcileError: reconcileErr,
                inputDeviceKey: inputDeviceKey,
                inputDevices: sanitizedInputDevices,
                defaultInputDeviceID: defaultIn,
                defaultInputDeviceUID: defaultInputDeviceUID,
                inputDeviceEnumerationFailed: inputEnumerationFailed,
                defaultInputMissingFromList: defaultInputMissingFromList
            )
        }
    }

    // MARK: - System Output Volume / Mute / Device Switching (Plan C)

    func setOutputVolume(_ volume: Float) -> AudioControlError? {
        queue.sync {
            guard !audioStopped else { return AudioControlError("应用正在退出。") }
            guard let deviceID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
                return AudioControlError("未找到默认音频输出设备。")
            }
            let clamped = AudioThresholds.clampUnit(volume, fallback: 0)
            let effective: Float = clamped < AudioThresholds.outputMuteCutoff ? 0 : clamped
            guard writeOutputVolume(effective, deviceID: deviceID) else {
                return AudioControlError("当前输出设备不支持软件音量调节。")
            }
            if effective >= AudioThresholds.outputMuteCutoff {
                savedOutputVolumes[deviceKey(deviceID)] = effective
                if readMute(deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput) == true,
                   !writeMute(false, deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput) {
                    return AudioControlError("音量已调整，但设备未解除静音。")
                }
            }
            return nil
        }
    }

    func setOutputMuted(_ muted: Bool) -> AudioControlError? {
        queue.sync {
            guard !audioStopped else { return AudioControlError("应用正在退出。") }
            guard let deviceID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
                return AudioControlError("未找到默认音频输出设备。")
            }
            if isMuteSettable(deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput) {
                if writeMute(muted, deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput) {
                    return nil
                }
            }
            guard isOutputVolumeSettable(deviceID: deviceID) else {
                return AudioControlError("当前输出设备不支持静音控制。")
            }
            if muted {
                if let current = readOutputVolume(deviceID: deviceID),
                   current >= AudioThresholds.outputMuteCutoff {
                    savedOutputVolumes[deviceKey(deviceID)] = current
                }
                return writeOutputVolume(0, deviceID: deviceID) ? nil : AudioControlError("静音设置未能生效。")
            } else {
                let restore = savedOutputVolumes[deviceKey(deviceID)] ?? 0.5
                return writeOutputVolume(restore, deviceID: deviceID) ? nil : AudioControlError("取消静音未能生效。")
            }
        }
    }

    func setDefaultOutputDevice(_ deviceID: AudioDeviceID) -> AudioControlError? {
        setDefaultOutputDevice(deviceID, expectedUID: nil)
    }

    func setDefaultOutputDevice(_ deviceID: AudioDeviceID, expectedUID: String?) -> AudioControlError? {
        queue.sync {
            guard !audioStopped else { return AudioControlError("应用正在退出。") }
            let scope = kAudioDevicePropertyScopeOutput
            guard let uid = eligibleUID(deviceID, scope: scope, channels: channelCount(deviceID: deviceID, scope: scope)),
                  Self.matchesRoute(uid, expected: expectedUID) else {
                return AudioControlError("输出设备已变化或不可用，请重新选择。")
            }
            var target = deviceID
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var settable: DarwinBoolean = false
            let settableStatus = AudioObjectIsPropertySettable(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                &settable
            )
            guard AudioObjectHasProperty(AudioObjectID(kAudioObjectSystemObject), &addr),
                  settableStatus == noErr,
                  settable.boolValue else {
                return AudioControlError("系统当前不允许更改默认输出设备（状态 \(settableStatus)）。")
            }
            let status = AudioObjectSetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                0,
                nil,
                UInt32(MemoryLayout<AudioDeviceID>.size),
                &target
            )
            guard status == noErr else {
                return AudioControlError("未能切换默认输出设备（错误码 \(status)）。")
            }
            refreshDevicePropertyListenersLocked()
            reconcileActiveTapsLocked()
            let err = pendingReconcileError
            pendingReconcileError = nil
            return err
        }
    }

    // MARK: - Alert / Beep Volume (Plan C)

    func setAlertVolume(_ volume: Float) -> AudioControlError? {
        queue.sync {
            guard !audioStopped else { return AudioControlError("应用正在退出。") }
            let clamped = AudioThresholds.clampUnit(volume, fallback: 0)
            let effective: Float = clamped < AudioThresholds.outputMuteCutoff ? 0 : clamped
            CFPreferencesSetValue(
                Self.alertVolumePrefKey as CFString,
                NSNumber(value: effective),
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
            let synced = CFPreferencesSynchronize(
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
            "com.apple.systemsound.alertvolumechanged".withCString { _ = notify_post($0) }
            guard synced else {
                return AudioControlError("未能保存系统提示音音量设置。")
            }
            return nil
        }
    }

    private func readAlertVolume() -> Float {
        CFPreferencesSynchronize(
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        guard let raw = CFPreferencesCopyValue(
            Self.alertVolumePrefKey as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) else {
            return 1.0
        }
        if let number = raw as? NSNumber {
            return min(max(number.floatValue, 0), 1)
        }
        return 1.0
    }

    // MARK: - Microphone Input Device Selection & Mute

    static func filterInputDevices(
        candidates: [InputDeviceCandidate],
        defaultInputID: AudioDeviceID?
    ) -> [AudioInputDevice] {
        var byUID: [String: AudioInputDevice] = [:]
        var orderedUIDs: [String] = []
        for candidate in candidates {
            guard candidate.inputChannelCount > 0,
                  candidate.isAlive,
                  !candidate.isHidden,
                  candidate.canBeDefaultInput else {
                continue
            }
            guard let rawUID = candidate.uid?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawUID.isEmpty,
                  !Self.isPrivateTapUID(rawUID) else {
                continue
            }
            let trimmedName = candidate.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = (trimmedName?.isEmpty == false) ? trimmedName! : "未知麦克风"
            let device = AudioInputDevice(
                id: candidate.id,
                uid: rawUID,
                name: resolvedName,
                transportType: candidate.transportType,
                isDefault: candidate.id == defaultInputID,
                canBeDefault: candidate.canBeDefaultInput
            )
            if let existing = byUID[rawUID] {
                if !existing.isDefault && device.isDefault {
                    byUID[rawUID] = device
                }
            } else {
                byUID[rawUID] = device
                orderedUIDs.append(rawUID)
            }
        }
        return orderedUIDs.compactMap { byUID[$0] }
    }

    func setDefaultInputDevice(_ deviceID: AudioDeviceID, expectedUID: String) -> AudioControlError? {
        let trimmedExpectedUID = expectedUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedExpectedUID.isEmpty, !Self.isPrivateTapUID(trimmedExpectedUID) else {
            return AudioControlError("目标麦克风标识无效，无法切换。")
        }

        enum PrepareOutcome {
            case alreadyDefault
            case failed(AudioControlError)
            case submitted(initialDefaultUID: String?, waiterID: UUID, semaphore: DispatchSemaphore)
        }

        let prepare: PrepareOutcome = queue.sync {
            guard !audioStopped else {
                return .failed(AudioControlError("应用正在退出。"))
            }

            let currentDefaultID = resolveDefaultInputDeviceIDLocked()
            let currentDefaultUID = currentDefaultID.flatMap { resolveInputDeviceKeyLocked($0) }
            let enumResult = readInputDevicesLocked(defaultInputID: currentDefaultID)
            guard !enumResult.failed else {
                return .failed(AudioControlError("无法读取当前麦克风列表，请稍后重试。"))
            }

            guard let target = enumResult.devices.first(where: { $0.uid == trimmedExpectedUID && $0.id == deviceID }) else {
                if let reused = enumResult.devices.first(where: { $0.id == deviceID }), reused.uid != trimmedExpectedUID {
                    return .failed(AudioControlError("目标麦克风设备标识已变化，请重新选择。"))
                }
                return .failed(AudioControlError("目标麦克风已断开或当前不可设为默认输入。"))
            }

            guard target.canBeDefault else {
                return .failed(AudioControlError("所选设备当前不支持设为系统默认输入。"))
            }

            if currentDefaultID == deviceID && currentDefaultUID == trimmedExpectedUID {
                return .alreadyDefault
            }

            let settableCheck = checkDefaultInputPropertySettableLocked()
            guard settableCheck.exists && settableCheck.settable && settableCheck.status == noErr else {
                return .failed(AudioControlError("系统当前不允许更改默认麦克风（状态 \(settableCheck.status)）。"))
            }

            guard !installHardwareListeners || readValidDeviceUIDLocked(deviceID) == trimmedExpectedUID else {
                return .failed(AudioControlError("麦克风设备已变化，请重新选择。"))
            }
            let (waiterID, semaphore) = registerInputSwitchWaiter()
            let status = writeDefaultInputDeviceRawLocked(deviceID)
            guard status == noErr else {
                unregisterInputSwitchWaiter(waiterID)
                return .failed(AudioControlError("未能切换默认麦克风（错误码 \(status)）。"))
            }

            return .submitted(initialDefaultUID: currentDefaultUID, waiterID: waiterID, semaphore: semaphore)
        }

        switch prepare {
        case .alreadyDefault:
            return nil
        case .failed(let error):
            return error
        case .submitted(let initialDefaultUID, let waiterID, let semaphore):
            defer { unregisterInputSwitchWaiter(waiterID) }
            let deadline = Date().addingTimeInterval(inputSwitchConfirmTimeout)

            while true {
                enum VerifyOutcome {
                    case confirmed
                    case failed(AudioControlError)
                    case pending
                }

                let check: VerifyOutcome = queue.sync {
                    if audioStopped {
                        return .failed(AudioControlError("应用正在退出。"))
                    }
                    let liveDefaultID = resolveDefaultInputDeviceIDLocked()
                    let liveDefaultUID = liveDefaultID.flatMap { resolveInputDeviceKeyLocked($0) }
                    let liveEnum = readInputDevicesLocked(defaultInputID: liveDefaultID)

                    if !liveEnum.failed,
                       let liveDefaultID,
                       liveDefaultUID == trimmedExpectedUID,
                       liveEnum.devices.contains(where: { $0.uid == trimmedExpectedUID && $0.id == liveDefaultID }) {
                        refreshDevicePropertyListenersLocked()
                        return .confirmed
                    }

                    if !liveEnum.failed,
                       !liveEnum.devices.contains(where: { $0.uid == trimmedExpectedUID }) {
                        refreshDevicePropertyListenersLocked()
                        return .failed(AudioControlError("目标麦克风在切换过程中已断开。"))
                    }

                    if let liveDefaultUID,
                       liveDefaultUID != trimmedExpectedUID,
                       liveDefaultUID != initialDefaultUID {
                        refreshDevicePropertyListenersLocked()
                        return .failed(AudioControlError("系统已将默认麦克风切换为其他设备，请重新确认。"))
                    }

                    return .pending
                }

                switch check {
                case .confirmed:
                    return nil
                case .failed(let err):
                    return err
                case .pending:
                    let remaining = deadline.timeIntervalSinceNow
                    if remaining <= 0 {
                        queue.sync {
                            refreshDevicePropertyListenersLocked()
                        }
                        return AudioControlError("未能确认系统默认麦克风已切换，请检查系统声音设置。")
                    }
                    let waitSlice = min(remaining, 0.05)
                    _ = semaphore.wait(timeout: .now() + waitSlice)
                }
            }
        }
    }

    func setInputMuted(_ muted: Bool) -> AudioControlError? {
        setInputMuted(muted, expectedDevice: nil)
    }

    func setInputMuted(_ muted: Bool, expectedDevice: String?) -> AudioControlError? {
        queue.sync {
            guard !audioStopped else { return AudioControlError("应用正在退出。") }
            guard let deviceID = resolveDefaultInputDeviceIDLocked() else {
                return AudioControlError("未找到默认音频输入设备。")
            }
            guard let key = resolveInputDeviceKeyLocked(deviceID) else {
                return AudioControlError("无法确认当前默认麦克风设备标识，请在系统设置中检查。")
            }
            guard expectedDevice == nil || expectedDevice == key else {
                return AudioControlError("默认麦克风已切换，请确认设备后重试。")
            }
            let scope = kAudioDevicePropertyScopeInput
            guard !installHardwareListeners || eligibleUID(deviceID, scope: scope,
                    channels: channelCount(deviceID: deviceID, scope: scope)) == key else {
                return AudioControlError("麦克风不可用，请重新检查输入设备。")
            }
            if let hw = readInputHardwareMuteLocked(deviceID: deviceID), hw.settable {
                guard hw.muted != muted else { return nil }
                guard writeInputHardwareMuteLocked(muted, deviceID: deviceID) else {
                    return AudioControlError("未能确认麦克风静音状态，请检查系统设置和会议软件。")
                }
                let confirmed = readInputHardwareMuteLocked(deviceID: deviceID)?.muted == muted
                let sameDevice = resolveDefaultInputDeviceIDLocked() == deviceID && resolveInputDeviceKeyLocked(deviceID) == key
                guard confirmed && sameDevice else {
                    let rolledBack = resolveInputDeviceKeyLocked(deviceID) == key && writeInputHardwareMuteLocked(hw.muted, deviceID: deviceID)
                        && readInputHardwareMuteLocked(deviceID: deviceID)?.muted == hw.muted
                    return AudioControlError(
                        rolledBack
                            ? "默认麦克风已切换或静音未能确认，已恢复原静音状态。"
                            : "未能确认麦克风静音状态，请检查系统设置和会议软件。"
                    )
                }
                return nil
            }

            guard let beforeState = completeInputReadings(deviceID, key: key) else {
                return AudioControlError("无法核实所有输入声道，请在系统设置中检查麦克风。")
            }
            if InputSoftwareMuteEvaluator.isSoftwareMuted(readings: beforeState.allReadings) == muted { return nil }
            let before = beforeState.controllable
            let beforeAllElements = Set(beforeState.allReadings.map(\.element))
            let target: [InputChannelReading]
            if muted {
                savedInputLevels[key] = before
                target = before.map { InputChannelReading(element: $0.element, volume: 0, isSettable: $0.isSettable) }
            } else {
                guard let saved = savedInputLevels[key], saved.map(\.element) == before.map(\.element),
                      !InputSoftwareMuteEvaluator.isSoftwareMuted(readings: saved) else {
                    return AudioControlError("没有可核实的原始增益，请在系统设置中调节输入音量。")
                }
                target = saved
            }

            guard writeAndCheckLevels(
                target,
                expectingSilence: muted,
                expectedAllElements: beforeAllElements,
                deviceID: deviceID,
                key: key
            ), resolveDefaultInputDeviceIDLocked() == deviceID, resolveInputDeviceKeyLocked(deviceID) == key else {
                let restored = resolveInputDeviceKeyLocked(deviceID) == key && writeAndCheckLevels(
                    before,
                    expectingSilence: InputSoftwareMuteEvaluator.isSoftwareMuted(readings: before),
                    expectedAllElements: beforeAllElements,
                    deviceID: deviceID,
                    key: key,
                    rollback: true
                )
                return AudioControlError(restored
                    ? "麦克风调整未能确认，已恢复原增益。请检查默认输入设备。"
                    : "麦克风增益或回退结果无法确认，请立即检查系统设置和会议软件。")
            }
            return nil
        }
    }

    private struct CompleteInputState {
        let allReadings: [InputChannelReading]
        let controllable: [InputChannelReading]
    }

    private func readValidDeviceUIDLocked(_ id: AudioDeviceID) -> String? {
        if let customInputDeviceUID {
            let trimmed = customInputDeviceUID(id)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }
        guard installHardwareListeners else { return nil }
        let trimmed = readStringProperty(objectID: id, selector: kAudioDevicePropertyDeviceUID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    private func resolveInputDeviceKeyLocked(_ id: AudioDeviceID) -> String? {
        if customInputDeviceUID != nil {
            return readValidDeviceUIDLocked(id)
        }
        if let customInputDeviceEnumeration {
            if case .success(let candidates) = customInputDeviceEnumeration(),
               let matched = candidates.first(where: { $0.id == id }),
               let uid = matched.uid?.trimmingCharacters(in: .whitespacesAndNewlines),
               !uid.isEmpty {
                return uid
            }
            return nil
        }
        if installHardwareListeners {
            return readValidDeviceUIDLocked(id)
        }
        return "id:\(id)"
    }

    private func resolveInputDeviceNameLocked(_ id: AudioDeviceID) -> String? {
        if let customInputDeviceName {
            return customInputDeviceName(id)
        }
        if let customInputDeviceEnumeration {
            if case .success(let candidates) = customInputDeviceEnumeration(),
               let matched = candidates.first(where: { $0.id == id }) {
                return matched.name
            }
            return nil
        }
        return installHardwareListeners
            ? readStringProperty(objectID: id, selector: kAudioObjectPropertyName)
            : "模拟输入设备"
    }

    private func readInputDevicesLocked(defaultInputID: AudioDeviceID?) -> (devices: [AudioInputDevice], failed: Bool) {
        if let customInputDeviceEnumeration {
            switch customInputDeviceEnumeration() {
            case .success(let candidates):
                return (Self.filterInputDevices(candidates: candidates, defaultInputID: defaultInputID), false)
            case .failure:
                return ([], true)
            }
        }
        if installHardwareListeners {
            switch enumerateLiveInputDeviceCandidatesLocked() {
            case .success(let candidates):
                return (Self.filterInputDevices(candidates: candidates, defaultInputID: defaultInputID), false)
            case .failure:
                return ([], true)
            }
        }
        if let defaultInputID, let key = resolveInputDeviceKeyLocked(defaultInputID) {
            let name = resolveInputDeviceNameLocked(defaultInputID) ?? "模拟输入设备"
            return ([AudioInputDevice(
                id: defaultInputID,
                uid: key,
                name: name,
                transportType: kAudioDeviceTransportTypeBuiltIn,
                isDefault: true
            )], false)
        }
        return ([], false)
    }

    private func enumerateLiveInputDeviceCandidatesLocked() -> InputDeviceEnumerationResult {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr else {
            return .failure(sizeStatus)
        }
        if dataSize == 0 {
            return .success([])
        }
        let stride = UInt32(MemoryLayout<AudioDeviceID>.stride)
        guard dataSize % stride == 0 else {
            return .failure(OSStatus(kAudioHardwareBadPropertySizeError))
        }
        let capacity = dataSize
        let count = Int(dataSize / stride)
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        let dataStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )
        guard dataStatus == noErr else {
            return .failure(dataStatus)
        }
        guard dataSize <= capacity, dataSize % stride == 0 else {
            return .failure(OSStatus(kAudioHardwareBadPropertySizeError))
        }

        let actualCount = Int(dataSize / stride)
        var candidates: [InputDeviceCandidate] = []
        candidates.reserveCapacity(actualCount)
        for devID in deviceIDs.prefix(actualCount) {
            let inChannels = channelCount(deviceID: devID, scope: kAudioDevicePropertyScopeInput)
            guard let uid = eligibleUID(devID, scope: kAudioDevicePropertyScopeInput, channels: inChannels) else { continue }
            let name = readStringProperty(objectID: devID, selector: kAudioObjectPropertyName)
            let transport = readUInt32Property(objectID: devID, selector: kAudioDevicePropertyTransportType) ?? 0
            candidates.append(InputDeviceCandidate(
                id: devID,
                uid: uid,
                name: name,
                transportType: transport,
                inputChannelCount: inChannels,
                isAlive: true,
                isHidden: false,
                canBeDefaultInput: true
            ))
        }
        return .success(candidates)
    }

    private func checkDefaultInputPropertySettableLocked() -> (exists: Bool, settable: Bool, status: OSStatus) {
        if let customIsDefaultInputSettable {
            return customIsDefaultInputSettable()
        }
        guard installHardwareListeners else {
            if customSetDefaultInputDevice != nil {
                return (true, true, noErr)
            }
            return (false, false, OSStatus(kAudioHardwareUnknownPropertyError))
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(AudioObjectID(kAudioObjectSystemObject), &addr) else {
            return (false, false, OSStatus(kAudioHardwareUnknownPropertyError))
        }
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(AudioObjectID(kAudioObjectSystemObject), &addr, &settable)
        return (true, status == noErr && settable.boolValue, status)
    }

    private func writeDefaultInputDeviceRawLocked(_ deviceID: AudioDeviceID) -> OSStatus {
        if let customSetDefaultInputDevice {
            return customSetDefaultInputDevice(deviceID)
        }
        guard installHardwareListeners else {
            return OSStatus(kAudioHardwareUnsupportedOperationError)
        }
        var target = deviceID
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &target
        )
    }

    private func deviceKey(_ id: AudioDeviceID) -> String {
        if let resolved = resolveInputDeviceKeyLocked(id) {
            return resolved
        }
        if installHardwareListeners,
           let uid = readStringProperty(objectID: id, selector: kAudioDevicePropertyDeviceUID) {
            return uid
        }
        return "id:\(id)"
    }

    private func writeInputHardwareMuteLocked(_ muted: Bool, deviceID: AudioDeviceID) -> Bool {
        if let customInputHardwareMuteWriter {
            return customInputHardwareMuteWriter(deviceID, muted)
        }
        guard installHardwareListeners else { return false }
        return writeMute(muted, deviceID: deviceID, scope: kAudioDevicePropertyScopeInput)
    }

    // A shorter list after a read error must never be accepted as proof of silence,
    // while authoritative channel-count reconfigurations (e.g., 2ch -> 1ch USB/Bluetooth mode switch)
    // remain supported without permanently locking out the device.
    private func completeInputReadings(_ id: AudioDeviceID, key: String) -> CompleteInputState? {
        let readings = readInputChannelReadingsLocked(deviceID: id).sorted { $0.element < $1.element }
        let elements = Set(readings.map(\.element))
        guard !readings.isEmpty, elements.count == readings.count,
              readings.allSatisfy({ $0.volume.isFinite && (0...1).contains($0.volume) }) else { return nil }

        let hasAuthoritativeCount: Bool
        if let customExpected = customInputExpectedChannelCount {
            guard let expectedCount = customExpected(id), expectedCount > 0 else { return nil }
            let individualCount = readings.filter { $0.element != kAudioObjectPropertyElementMain }.count
            guard individualCount == expectedCount
                || (individualCount == 0 && readings.first?.element == kAudioObjectPropertyElementMain) else {
                return nil
            }
            hasAuthoritativeCount = true
        } else {
            hasAuthoritativeCount = (customInputChannelReader == nil)
        }

        if hasAuthoritativeCount {
            if let previous = knownInputElements[key], previous != elements {
                savedInputLevels.removeValue(forKey: key)
            }
            knownInputElements[key] = elements
        } else {
            knownInputElements[key, default: []].formUnion(elements)
            guard knownInputElements[key] == elements else { return nil }
        }

        guard let controllable = InputSoftwareMuteEvaluator.controllableReadings(from: readings) else {
            return nil
        }
        return CompleteInputState(allReadings: readings, controllable: controllable)
    }

    private func writeAndCheckLevels(
        _ target: [InputChannelReading],
        expectingSilence: Bool,
        expectedAllElements: Set<UInt32>,
        deviceID: AudioDeviceID,
        key: String,
        rollback: Bool = false
    ) -> Bool {
        guard resolveInputDeviceKeyLocked(deviceID) == key else { return false }
        var wroteAll = true
        for channel in target where channel.isSettable {
            guard resolveInputDeviceKeyLocked(deviceID) == key else { return false }
            if !writeSingleInputChannelLocked(deviceID: deviceID, element: channel.element, value: channel.volume) {
                wroteAll = false
            }
        }
        guard let actualState = completeInputReadings(deviceID, key: key),
              Set(actualState.allReadings.map(\.element)) == expectedAllElements,
              actualState.controllable.count == target.count else {
            return false
        }
        if expectingSilence {
            guard InputSoftwareMuteEvaluator.isSoftwareMuted(readings: actualState.allReadings) else {
                return false
            }
        }
        let matches = zip(actualState.controllable, target).allSatisfy { read, expected in
            InputSoftwareMuteEvaluator.readbackMatches(actual: read, expected: expected)
        }
        return matches && (wroteAll || rollback)
    }

    private func resolveDefaultInputDeviceIDLocked() -> AudioDeviceID? {
        if let customInputDeviceID {
            return customInputDeviceID()
        }
        return readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
    }

    private func readInputHardwareMuteLocked(deviceID: AudioDeviceID) -> (muted: Bool, settable: Bool)? {
        if let customInputHardwareMute {
            return customInputHardwareMute(deviceID)
        }
        guard let muted = readMute(deviceID: deviceID, scope: kAudioDevicePropertyScopeInput) else {
            return nil
        }
        return (muted, isMuteSettable(deviceID: deviceID, scope: kAudioDevicePropertyScopeInput))
    }

    private func readInputChannelReadingsLocked(deviceID: AudioDeviceID) -> [InputChannelReading] {
        if let customInputChannelReader {
            return customInputChannelReader(deviceID)
        }
        var readings: [InputChannelReading] = []

        let count = channelCount(deviceID: deviceID, scope: kAudioDevicePropertyScopeInput)
        guard count > 0 else { return [] }
        for element in 0...UInt32(count) {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeInput,
                mElement: element)
            guard AudioObjectHasProperty(deviceID, &addr) else { continue }
            var volume: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            var settable: DarwinBoolean = false
            guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &volume) == noErr,
                  AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr else { return [] }
            readings.append(InputChannelReading(element: element, volume: volume, isSettable: settable.boolValue))
        }
        // Devices exposing a single master scalar need no per-channel scalars.
        let individual = readings.filter { $0.element != 0 }.count
        if individual != count && !(individual == 0 && readings.first?.element == 0) { return [] }
        return readings
    }

    private func writeSingleInputChannelLocked(deviceID: AudioDeviceID, element: UInt32, value: Float) -> Bool {
        let clamped = Float32(min(max(value, 0), 1))
        if let customInputChannelWriter {
            return customInputChannelWriter(deviceID, element, clamped)
        }
        var val = clamped
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: element
        )
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(deviceID, &addr),
              AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr,
              settable.boolValue else {
            return false
        }
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &val) == noErr
    }

    // MARK: - Per-application volume

    func setAppVolume(_ volume: Float, muted: Bool, for app: AudioAppDescriptor) -> AudioControlError? {
        queue.sync {
            guard !audioStopped else { return AudioControlError("应用正在退出。") }
            guard let tapBackend else {
                return AudioControlError("应用分音量控制需要 macOS 14.2 或更高版本。")
            }
            let clamped = AudioThresholds.clampUnit(volume, fallback: 1)
            let needsTap = muted || clamped < 0.995

            if !needsTap {
                desiredAppStates.removeValue(forKey: app.id)
                destroyTapSessionLocked(appID: app.id)
                return nil
            }

            // Validate output device BEFORE mutating desiredAppStates so failed attempts
            // never leave stale targets that silently trigger retries on device reconnect.
            guard let outputUID = currentDefaultOutputUIDLocked() else {
                desiredAppStates.removeValue(forKey: app.id)
                destroyTapSessionLocked(appID: app.id)
                return AudioControlError("未找到可用的音频输出设备。")
            }

            let effectiveGain: Float = muted ? 0.0 : Self.perceptualGain(for: clamped)

            // Fast lock-free update if existing tap matches output device & process set.
            if let existing = activeTapSessions[app.id],
               existing.outputDeviceUID == outputUID,
               Set(existing.processObjectIDs) == Set(app.processObjectIDs) {
                existing.updateGain(effectiveGain)
                desiredAppStates[app.id] = DesiredAppAudio(
                    volume: clamped,
                    muted: muted,
                    processObjectIDs: app.processObjectIDs
                )
                return nil
            }

            // Replace old tap (if any) and commit desiredAppStates ONLY on creation success.
            destroyTapSessionLocked(appID: app.id)
            do {
                let session = try ProcessTapSession(
                    appID: app.id,
                    processObjectIDs: app.processObjectIDs,
                    outputDeviceUID: outputUID,
                    initialGain: effectiveGain,
                    backend: tapBackend
                )
                activeTapSessions[app.id] = session
                desiredAppStates[app.id] = DesiredAppAudio(
                    volume: clamped,
                    muted: muted,
                    processObjectIDs: app.processObjectIDs
                )
                return nil
            } catch let err as AudioControlError {
                desiredAppStates.removeValue(forKey: app.id)
                return err
            } catch {
                desiredAppStates.removeValue(forKey: app.id)
                return AudioControlError("无法建立应用音量控制：\(error.localizedDescription)")
            }
        }
    }

    func releaseAppTap(appID: String) {
        queue.sync {
            desiredAppStates.removeValue(forKey: appID)
            destroyTapSessionLocked(appID: appID)
        }
    }

    func releaseAllAppTaps() {
        queue.sync { releaseAllLocked() }
    }

    func shutdownAudio() {
        // A queued write either finishes before cleanup or observes the terminal state.
        signalInputSwitchWaiters()
        queue.sync {
            audioStopped = true
            onChangedCallback = nil
            removeCoreAudioListenersLocked()
            releaseAllLocked()
        }
        signalInputSwitchWaiters()
    }

    private func releaseAllLocked() {
        desiredAppStates.removeAll()
        pendingReconcileError = nil
        for id in Array(activeTapSessions.keys) {
            destroyTapSessionLocked(appID: id)
        }
    }

    private func destroyTapSessionLocked(appID: String) {
        if let session = activeTapSessions.removeValue(forKey: appID) {
            session.stopAndCleanup()
        }
    }

    private func reconcileActiveTapsLocked() {
        guard tapBackend != nil else { return }
        guard !desiredAppStates.isEmpty || !activeTapSessions.isEmpty else { return }
        guard let apps = readLiveAppsLocked() else { return }
        lastLiveApps = apps
        reconcileActiveTapsWithAppsLocked(apps)
    }

    private func reconcileActiveTapsWithAppsLocked(_ liveApps: [AudioAppDescriptor]) {
        guard let tapBackend else { return }
        guard !desiredAppStates.isEmpty || !activeTapSessions.isEmpty else { return }
        let outputUID = currentDefaultOutputUIDLocked()
        let liveByID = Dictionary(uniqueKeysWithValues: liveApps.map { ($0.id, $0) })

        for (appID, desired) in Array(desiredAppStates) {
            guard let live = liveByID[appID], !live.processObjectIDs.isEmpty else {
                // Target app exited or closed all audio clients -> tear down and clear stale target.
                desiredAppStates.removeValue(forKey: appID)
                destroyTapSessionLocked(appID: appID)
                continue
            }
            guard let outputUID else {
                // Output device became unavailable -> tear down active tap, clear target, and surface feedback.
                desiredAppStates.removeValue(forKey: appID)
                destroyTapSessionLocked(appID: appID)
                reportReconcileError(AudioControlError("默认音频输出设备已断开，已恢复 \(live.name) 的原始音量。"))
                continue
            }

            let effectiveGain: Float = desired.muted ? 0.0 : Self.perceptualGain(for: desired.volume)
            if let existing = activeTapSessions[appID],
               existing.outputDeviceUID == outputUID,
               Set(existing.processObjectIDs) == Set(live.processObjectIDs) {
                existing.updateGain(effectiveGain)
                continue
            }

            // Output device switched or app spawned new audio helper PID -> rebuild and report on failure.
            destroyTapSessionLocked(appID: appID)
            do {
                let session = try ProcessTapSession(
                    appID: appID,
                    processObjectIDs: live.processObjectIDs,
                    outputDeviceUID: outputUID,
                    initialGain: effectiveGain,
                    backend: tapBackend
                )
                activeTapSessions[appID] = session
                desiredAppStates[appID] = DesiredAppAudio(
                    volume: desired.volume,
                    muted: desired.muted,
                    processObjectIDs: live.processObjectIDs
                )
            } catch let err as AudioControlError {
                desiredAppStates.removeValue(forKey: appID)
                reportReconcileError(AudioControlError(
                    "切换音频通道后未能恢复 \(live.name) 的独立音量（已恢复原音量）：\(err.message)",
                    needsAudioCapturePermission: err.needsAudioCapturePermission
                ))
            } catch {
                desiredAppStates.removeValue(forKey: appID)
                reportReconcileError(AudioControlError("切换音频通道后未能恢复 \(live.name) 的独立音量，已恢复原音量。"))
            }
        }

        // Remove any orphaned sessions no longer in desiredAppStates.
        for id in Array(activeTapSessions.keys) where desiredAppStates[id] == nil {
            destroyTapSessionLocked(appID: id)
        }
    }

    // MARK: - CoreAudio Process Enumeration & Multi-Process App Grouping

    private func readLiveAppsLocked() -> [AudioAppDescriptor]? {
        if let customLiveApps {
            return customLiveApps()
        }
        if #available(macOS 14.2, *) {
            return readAudioAppsLocked()
        }
        return []
    }

    @available(macOS 14.2, *)
    private func readAudioAppsLocked() -> [AudioAppDescriptor]? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        // A failed query is not evidence that the user’s muted applications exited.
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr else {
            return nil
        }
        if dataSize == 0 { return [] }
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard dataSize % stride == 0 else { return nil }
        let capacity = dataSize
        let count = Int(dataSize / stride)
        var objectIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &objectIDs) == noErr,
              dataSize <= capacity,
              dataSize % stride == 0 else {
            return nil
        }

        let runningApps = NSWorkspace.shared.runningApplications
        var regularByPID: [pid_t: NSRunningApplication] = [:]
        var regularByBundle: [String: NSRunningApplication] = [:]
        for app in runningApps {
            regularByPID[app.processIdentifier] = app
            if app.activationPolicy == .regular, let bid = app.bundleIdentifier {
                regularByBundle[bid] = app
            }
        }

        struct GroupBuilder {
            let id: String
            var name: String
            var bundleID: String?
            var primaryPID: pid_t
            var objectIDs: [AudioObjectID]
            var isPlaying: Bool
        }

        var groups: [String: GroupBuilder] = [:]

        for objID in objectIDs.prefix(Int(dataSize) / MemoryLayout<AudioObjectID>.size) {
            guard let pid = readProcessPID(objID) else {
                if desiredAppStates.values.contains(where: { $0.processObjectIDs.contains(objID) }) { return nil }
                continue
            }
            guard pid > 0, pid != ownPID else { continue }
            let isPlaying = readProcessIsRunningOutput(objID)
            let rawBundleID = readStringProperty(objectID: objID, selector: kAudioProcessPropertyBundleID)

            let resolved = resolveParentApp(
                pid: pid,
                rawBundleID: rawBundleID,
                byPID: regularByPID,
                byBundle: regularByBundle
            )
            if resolved.isSystemDaemon && !desiredAppStates.keys.contains(resolved.id) {
                continue
            }
            if resolved.primaryPID == ownPID || resolved.bundleID == Bundle.main.bundleIdentifier {
                continue
            }

            if var existing = groups[resolved.id] {
                if !existing.objectIDs.contains(objID) {
                    existing.objectIDs.append(objID)
                }
                existing.isPlaying = existing.isPlaying || isPlaying
                groups[resolved.id] = existing
            } else {
                groups[resolved.id] = GroupBuilder(
                    id: resolved.id,
                    name: resolved.name,
                    bundleID: resolved.bundleID,
                    primaryPID: resolved.primaryPID,
                    objectIDs: [objID],
                    isPlaying: isPlaying
                )
            }
        }

        return groups.values
            .map {
                AudioAppDescriptor(
                    id: $0.id,
                    name: $0.name,
                    bundleID: $0.bundleID,
                    primaryPID: $0.primaryPID,
                    processObjectIDs: $0.objectIDs,
                    isPlayingAudio: $0.isPlaying
                )
            }
            .sorted { lhs, rhs in
                if lhs.isPlayingAudio != rhs.isPlayingAudio {
                    return lhs.isPlayingAudio && !rhs.isPlayingAudio
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    private struct ResolvedAppIdentity {
        let id: String
        let name: String
        let bundleID: String?
        let primaryPID: pid_t
        let isSystemDaemon: Bool
    }

    private func resolveParentApp(
        pid: pid_t,
        rawBundleID: String?,
        byPID: [pid_t: NSRunningApplication],
        byBundle: [String: NSRunningApplication]
    ) -> ResolvedAppIdentity {
        if let app = byPID[pid], app.activationPolicy == .regular {
            let bid = app.bundleIdentifier ?? rawBundleID
            let name = app.localizedName ?? bid ?? "PID \(pid)"
            return ResolvedAppIdentity(id: bid ?? "pid:\(pid)", name: name, bundleID: bid, primaryPID: pid, isSystemDaemon: false)
        }

        var cursor = pid
        for _ in 0..<6 {
            let parent = parentPID(of: cursor)
            guard parent > 1, parent != cursor else { break }
            if let parentApp = byPID[parent], parentApp.activationPolicy == .regular {
                let bid = parentApp.bundleIdentifier
                let name = parentApp.localizedName ?? bid ?? "PID \(parent)"
                return ResolvedAppIdentity(id: bid ?? "pid:\(parent)", name: name, bundleID: bid, primaryPID: parent, isSystemDaemon: false)
            }
            cursor = parent
        }

        if let rawBundleID, !rawBundleID.isEmpty {
            for (regularBid, regularApp) in byBundle {
                if rawBundleID == regularBid || rawBundleID.hasPrefix(regularBid + ".") {
                    return ResolvedAppIdentity(
                        id: regularBid,
                        name: regularApp.localizedName ?? regularBid,
                        bundleID: regularBid,
                        primaryPID: regularApp.processIdentifier,
                        isSystemDaemon: false
                    )
                }
            }
        }

        if let app = byPID[pid], let name = app.localizedName, !name.isEmpty {
            let bid = app.bundleIdentifier ?? rawBundleID
            let isDaemon = bid?.hasPrefix("com.apple.") == true && app.activationPolicy == .prohibited
            return ResolvedAppIdentity(id: bid ?? "pid:\(pid)", name: name, bundleID: bid, primaryPID: pid, isSystemDaemon: isDaemon)
        }

        let fallbackName = rawBundleID?.split(separator: ".").last.map(String.init) ?? "应用 (\(pid))"
        let isDaemon = rawBundleID == nil || rawBundleID?.hasPrefix("com.apple.") == true
        return ResolvedAppIdentity(id: rawBundleID ?? "pid:\(pid)", name: fallbackName, bundleID: rawBundleID, primaryPID: pid, isSystemDaemon: isDaemon)
    }

    private func parentPID(of pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let result = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard result == 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    // MARK: - Low-Level CoreAudio Property Helpers

    private func readDefaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }

    private func currentDefaultOutputUIDLocked() -> String? {
        if let customDefaultOutputUID {
            return customDefaultOutputUID()
        }
        guard let devID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
            return nil
        }
        return readStringProperty(objectID: devID, selector: kAudioDevicePropertyDeviceUID)
    }

    // Inactive routes can still be selectable. Check direction and format, not running state.
    struct RouteStream {
        let direction: UInt32
        let channels: UInt32
        let rate: Double
    }

    static func matchesRoute(_ current: String?, expected: String?) -> Bool {
        guard let current = current?.trimmingCharacters(in: .whitespacesAndNewlines),
              !current.isEmpty else { return false }
        guard let expected else { return true }
        let trimmedExpected = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedExpected.isEmpty else { return false }
        return trimmedExpected == current
    }

    static func isPrivateTapUID(_ uid: String) -> Bool {
        uid.hasPrefix("com.yubox.tap.") || uid.hasPrefix("com.quickswitch.tap.")
    }

    static func supportsRoute(scope: AudioObjectPropertyScope, uid: String?, alive: UInt32?,
                              hidden: UInt32?, canDefault: UInt32?, channels: Int,
                              streams: [RouteStream]) -> Bool {
        guard let uid = uid?.trimmingCharacters(in: .whitespacesAndNewlines),
              !uid.isEmpty, !isPrivateTapUID(uid),
              alive == 1, hidden == 0, canDefault == 1, channels > 0,
              scope == kAudioDevicePropertyScopeInput || scope == kAudioDevicePropertyScopeOutput
        else { return false }
        let direction: UInt32 = scope == kAudioDevicePropertyScopeInput ? 1 : 0
        return streams.contains {
            $0.direction == direction && $0.channels > 0 && $0.rate.isFinite && $0.rate > 0
        }
    }

    private func routeStreams(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> [RouteStream] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope,
                                              mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioStreamID>.stride)
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &bytes) == noErr,
              bytes > 0, bytes % stride == 0 else { return [] }
        let capacity = bytes
        var ids = [AudioStreamID](repeating: 0, count: Int(bytes / stride))
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &bytes, &ids) == noErr,
              bytes <= capacity, bytes % stride == 0 else { return [] }
        return ids.prefix(Int(bytes / stride)).compactMap { stream in
            guard let direction = readUInt32Property(objectID: stream, selector: kAudioStreamPropertyDirection)
            else { return nil }
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout.size(ofValue: format))
            var property = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(stream, &property, 0, nil, &size, &format) == noErr,
                  size == MemoryLayout<AudioStreamBasicDescription>.size else { return nil }
            return RouteStream(direction: direction, channels: format.mChannelsPerFrame, rate: format.mSampleRate)
        }
    }

    private func eligibleUID(_ id: AudioDeviceID, scope: AudioObjectPropertyScope, channels: Int) -> String? {
        guard channels > 0, let uid = readValidDeviceUIDLocked(id),
              Self.supportsRoute(scope: scope, uid: uid,
                alive: readUInt32Property(objectID: id, selector: kAudioDevicePropertyDeviceIsAlive),
                hidden: readUInt32Property(objectID: id, selector: kAudioDevicePropertyIsHidden),
                canDefault: readUInt32Property(objectID: id, selector: kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: scope),
                channels: channels, streams: routeStreams(id, scope: scope)),
              readValidDeviceUIDLocked(id) == uid else { return nil }
        return uid
    }

    private func readOutputDevices(defaultOutputID: AudioDeviceID?) -> [AudioOutputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioDeviceID>.stride)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0, dataSize % stride == 0 else {
            return []
        }

        let capacity = dataSize
        let count = Int(dataSize / stride)
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &deviceIDs) == noErr,
              dataSize <= capacity, dataSize % stride == 0 else {
            return []
        }

        var result: [AudioOutputDevice] = []
        for devID in deviceIDs.prefix(Int(dataSize / stride)) {
            let scope = kAudioDevicePropertyScopeOutput
            guard let uid = eligibleUID(devID, scope: scope, channels: channelCount(deviceID: devID, scope: scope)) else { continue }
            let name = readStringProperty(objectID: devID, selector: kAudioObjectPropertyName) ?? "未知输出设备"
            let transport = readUInt32Property(objectID: devID, selector: kAudioDevicePropertyTransportType) ?? 0
            let device = AudioOutputDevice(
                id: devID,
                uid: uid,
                name: name,
                transportType: transport,
                isDefault: devID == defaultOutputID
            )
            if let duplicate = result.firstIndex(where: { $0.uid == uid }) {
                guard devID == defaultOutputID else { continue }
                result[duplicate] = device
            } else {
                result.append(device)
            }
        }
        return result
    }

    private func channelCount(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &dataSize) == noErr, dataSize > 0 else {
            return 0
        }
        let capacity = dataSize
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(dataSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &dataSize, rawPtr) == noErr else {
            return 0
        }
        guard dataSize <= capacity, let offset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers),
              Int(dataSize) >= offset,
              Int(rawPtr.load(as: UInt32.self)) <= (Int(dataSize) - offset) / MemoryLayout<AudioBuffer>.stride else { return 0 }
        let listPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func readStringProperty(objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let value = cfStr?.takeRetainedValue() else { return nil }
        return value as String
    }

    private func readUInt32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &val) == noErr, size == 4 else { return nil }
        return val
    }

    @available(macOS 14.2, *)
    private func readProcessPID(_ objectID: AudioObjectID) -> pid_t? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &pid) == noErr else { return nil }
        return pid
    }

    @available(macOS 14.2, *)
    private func readProcessIsRunningOutput(_ objectID: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    private func isOutputVolumeSettable(deviceID: AudioDeviceID) -> Bool {
        var vAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        if AudioObjectHasProperty(deviceID, &vAddr),
           AudioObjectIsPropertySettable(deviceID, &vAddr, &settable) == noErr,
           settable.boolValue {
            return true
        }
        var chAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: 1
        )
        if AudioObjectHasProperty(deviceID, &chAddr),
           AudioObjectIsPropertySettable(deviceID, &chAddr, &settable) == noErr,
           settable.boolValue {
            return true
        }
        return false
    }

    private func readOutputVolume(deviceID: AudioDeviceID) -> Float? {
        var vAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectHasProperty(deviceID, &vAddr),
           AudioObjectGetPropertyData(deviceID, &vAddr, 0, nil, &size, &vol) == noErr {
            return min(max(vol, 0), 1)
        }
        return readScalarVolume(deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput)
    }

    private func writeOutputVolume(_ volume: Float, deviceID: AudioDeviceID) -> Bool {
        var val = Float32(min(max(volume, 0), 1))
        var vAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        if AudioObjectHasProperty(deviceID, &vAddr),
           AudioObjectIsPropertySettable(deviceID, &vAddr, &settable) == noErr,
           settable.boolValue,
           AudioObjectSetPropertyData(deviceID, &vAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &val) == noErr {
            return true
        }
        return writeScalarVolume(val, deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput)
    }

    private func readScalarVolume(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Float? {
        for element: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: scope,
                mElement: element
            )
            var vol: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectHasProperty(deviceID, &addr),
               AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr {
                return min(max(vol, 0), 1)
            }
        }
        return nil
    }

    private func writeScalarVolume(_ value: Float32, deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var val = value
        var mainAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        if AudioObjectHasProperty(deviceID, &mainAddr),
           AudioObjectIsPropertySettable(deviceID, &mainAddr, &settable) == noErr,
           settable.boolValue,
           AudioObjectSetPropertyData(deviceID, &mainAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &val) == noErr {
            return true
        }
        var anyWrote = false
        for channel: UInt32 in [1, 2] {
            var chAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: scope,
                mElement: channel
            )
            if AudioObjectHasProperty(deviceID, &chAddr),
               AudioObjectIsPropertySettable(deviceID, &chAddr, &settable) == noErr,
               settable.boolValue,
               AudioObjectSetPropertyData(deviceID, &chAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &val) == noErr {
                anyWrote = true
            }
        }
        return anyWrote
    }

    private func isMuteSettable(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(deviceID, &addr)
            && AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr
            && settable.boolValue
    }

    private func readMute(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &muted) == noErr else { return nil }
        return muted != 0
    }

    private func writeMute(_ muted: Bool, deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(
            deviceID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &val
        ) == noErr
    }
}
