//
//  AudioPipeline.swift
//
//  Signal flow (one clock, one real-time callback — same shape as FineTune/Mimir):
//
//    chosen app(s) ──► process tap (their direct output muted while tapped)
//                        │
//                        ▼
//    private aggregate device  [clock = your real output device, e.g. AirPods]
//                        │  IOProc (real-time)
//                        ▼
//    AVAudioEngine in manual rendering mode:
//      source ─► 10-band EQ ─► high-pass ─► low-pass ─► mixer
//                        │
//                        ▼
//    ReverbProcessor (ReverbDSP, ported from the reverb-room sibling project):
//      convolution reverb built from a synthesized room response, a reverb-return
//      EQ, true stereo crossfeed, a de-ess/transient-soften send conditioner,
//      BS.1770 loudness matching and a lookahead true-peak limiter — applied on
//      the engine's already-rendered output, in Renderer, not as a graph node.
//                        │
//                        ▼
//    aggregate output stream ─► your speakers / AirPods
//

import AVFoundation
import AudioToolbox
import CoreAudio
import AVMAtomics
import ReverbDSP

/// ISO-standard 10-band graphic EQ center frequencies.
enum EqualizerBands {
    static let frequencies: [Float] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    /// Octaves. Bands are an octave apart, so neighbours overlap and their boosts add up.
    static let bandwidth: Float = 1.0

    /// The highest point, in dB, of the combined response of all bands. Used as
    /// an automatic preamp: pulling the EQ's global gain down by this much keeps
    /// boosts from driving the signal past full scale into the limiter, which is
    /// what made boosted presets sound rough. Models each band as an RBJ peaking
    /// biquad, which is close to (if not exactly) what AVAudioUnitEQ uses.
    static func peakBoost(gains: [Float], sampleRate: Double) -> Float {
        guard sampleRate > 0, gains.contains(where: { $0 > 0 }) else { return 0 }
        let nyquist = sampleRate / 2
        var peak = 0.0
        // Log-spaced probe frequencies, 20 Hz up to just under Nyquist.
        let low = log(20.0), high = log(min(20_000, nyquist * 0.95))
        for step in 0...240 {
            let f = exp(low + (high - low) * Double(step) / 240)
            var totalDB = 0.0
            for (center, gain) in zip(frequencies, gains) where gain != 0 && Double(center) < nyquist {
                totalDB += peakingResponseDB(at: f, center: Double(center), gainDB: Double(gain),
                                             octaves: Double(bandwidth), sampleRate: sampleRate)
            }
            peak = max(peak, totalDB)
        }
        return Float(peak)
    }

    private static func peakingResponseDB(at f: Double, center: Double, gainDB: Double,
                                          octaves: Double, sampleRate: Double) -> Double {
        let a = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * center / sampleRate
        let alpha = sin(w0) * sinh(log(2) / 2 * octaves * w0 / sin(w0))
        let cosW0 = cos(w0)
        let (b0, b1, b2) = (1 + alpha * a, -2 * cosW0, 1 - alpha * a)
        let (a0, a1, a2) = (1 + alpha / a, -2 * cosW0, 1 - alpha / a)
        // |H(e^jw)| for a biquad, evaluated at w = 2πf/fs.
        let w = 2 * Double.pi * f / sampleRate
        let (c1, s1, c2, s2) = (cos(w), sin(w), cos(2 * w), sin(2 * w))
        let numRe = b0 + b1 * c1 + b2 * c2, numIm = -(b1 * s1 + b2 * s2)
        let denRe = a0 + a1 * c1 + a2 * c2, denIm = -(a1 * s1 + a2 * s2)
        let magnitude = sqrt((numRe * numRe + numIm * numIm) / (denRe * denRe + denIm * denIm))
        return 20 * log10(magnitude)
    }
}

/// Initial state for every effect in the chain, applied once at build time.
/// Later changes go through TapPipeline's individual setters instead.
struct EffectsSettings {
    var reverbEnabled: Bool
    var wetDryMix: Float
    var shape: ReverbShape

    var filterEnabled: Bool
    var highPassCutoff: Float
    var lowPassCutoff: Float

    var eqEnabled: Bool
    var eqGains: [Float]
}

// MARK: - Real-time shared state

/// Input level, a "have we ever seen non-zero audio" flag and a "rendering keeps
/// failing" flag. Written by the real-time thread, read by the UI and the health
/// check. Backed by C11 relaxed atomics (AVMAtomics): no locks, no torn values.
final class Meter {
    private let state: OpaquePointer

    init() {
        guard let state = avm_meter_create() else { fatalError("Couldn't allocate the level meter") }
        self.state = state
    }
    deinit { avm_meter_destroy(state) }

    var peak: Float { avm_meter_peak(state) }
    /// Short-term RMS (about 50 ms) of the tapped audio, before any effects. 0...1.
    var rms: Float { avm_meter_rms(state) }
    /// Bass (below ~150 Hz) and treble (above ~5 kHz) levels, as fast-decaying
    /// peaks so drum hits register. Before any effects. 0...1.
    var bassRMS: Float { avm_meter_bass_rms(state) }
    var trebleRMS: Float { avm_meter_treble_rms(state) }
    var receivedSignal: Bool { avm_meter_received_signal(state) }
    var renderFailed: Bool { avm_meter_render_failed(state) }

    func reset() { avm_meter_reset(state) }

    @inline(__always) func update(cyclePeak: Float, cycleMeanSquare: Float) {
        avm_meter_update(state, cyclePeak)
        avm_meter_update_rms(state, cycleMeanSquare)
    }
    @inline(__always) func updateBands(bassMeanSquare: Float, trebleMeanSquare: Float) {
        avm_meter_update_bands(state, bassMeanSquare, trebleMeanSquare)
    }
    @inline(__always) func markRenderFailure() { avm_meter_mark_render_failure(state) }
}

/// Points the engine's source node at the current IO cycle's tap samples.
/// Touched only on the real-time thread.
final class SourceContext {
    var samples: UnsafeMutablePointer<Float>?
    var channels = 2
    var frames = 0
}

/// Everything the IOProc needs, captured strongly by the IO block. Holds no
/// reference back to the pipeline, so there's no retain cycle.
final class Renderer {
    private let renderBlock: AVAudioEngineManualRenderingBlock
    private let renderBuffer: AVAudioPCMBuffer   // keeps the channel memory alive
    private let renderABL: UnsafeMutablePointer<AudioBufferList>
    private let channelData: UnsafePointer<UnsafeMutablePointer<Float>>
    private let channelCount: Int
    private let maxFrames: Int
    private let source: SourceContext
    private let meter: Meter
    private var bands: BandSplitter      // real-time thread only
    private let reverb: ReverbProcessor

    init?(engine: AVAudioEngine, format: AVAudioFormat, maxFrames: Int, source: SourceContext,
          meter: Meter, reverb: ReverbProcessor) {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(maxFrames)),
              let channels = buffer.floatChannelData else { return nil }
        self.renderBlock = engine.manualRenderingBlock
        self.renderBuffer = buffer
        self.renderABL = buffer.mutableAudioBufferList
        self.channelData = channels
        self.channelCount = Int(format.channelCount)
        self.maxFrames = maxFrames
        self.source = source
        self.meter = meter
        self.bands = BandSplitter(sampleRate: format.sampleRate)
        self.reverb = reverb
    }

    /// Consecutive failed render calls before the health check is told to stop
    /// (about a second at 512-frame cycles).
    private static let failureLimit = 100
    private var renderFailures = 0       // real-time thread only

    /// Where one output channel lives: its first sample and the distance between frames.
    private struct ChannelSlot {
        let base: UnsafeMutablePointer<Float>
        let stride: Int
        let frames: Int
    }

    /// Finds output channel `index`, counting channels across the buffers in order.
    /// Works for one interleaved buffer (L R L R) and for one buffer per channel.
    @inline(__always)
    private static func slot(_ buffers: UnsafeMutableAudioBufferListPointer, channel index: Int) -> ChannelSlot? {
        var remaining = index
        for i in 0..<buffers.count {
            let channels = Int(buffers[i].mNumberChannels)
            if remaining < channels {
                guard let raw = buffers[i].mData else { return nil }
                let frames = Int(buffers[i].mDataByteSize) / (MemoryLayout<Float>.size * channels)
                return ChannelSlot(base: raw.assumingMemoryBound(to: Float.self) + remaining,
                                   stride: channels, frames: frames)
            }
            remaining -= channels
        }
        return nil
    }

    /// Hard clip to full scale (and drop NaN), so nothing louder than 0 dBFS
    /// ever reaches the device.
    @inline(__always)
    private static func safe(_ sample: Float) -> Float {
        sample.isNaN ? 0 : min(max(sample, -1), 1)
    }

    @inline(__always)
    private static func write(_ l: Float, _ r: Float, frame: Int, left: ChannelSlot, right: ChannelSlot?) {
        if let right {
            left.base[frame * left.stride] = safe(l)
            right.base[frame * right.stride] = safe(r)
        } else {
            left.base[frame * left.stride] = safe((l + r) * 0.5)   // mono output: downmix
        }
    }

    /// Real-time: no allocation, no locks, no logging, no Objective-C.
    func process(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
        let outs = UnsafeMutableAudioBufferListPointer(output)
        for buffer in outs {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }

        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard ins.count > 0, outs.count > 0 else { return }

        // The tap's stream is the last input buffer; any earlier ones belong to the
        // output device's own inputs (e.g. the AirPods mic) and are ignored.
        let tap = ins[ins.count - 1]
        guard let tapRaw = tap.mData else { return }
        let tapChannels = max(Int(tap.mNumberChannels), 1)
        let tapSamples = tapRaw.assumingMemoryBound(to: Float.self)
        let inFrames = Int(tap.mDataByteSize) / (MemoryLayout<Float>.size * tapChannels)

        // Output channels 0 and 1 may share one interleaved buffer or sit in separate
        // buffers (common on USB interfaces). Anything past channel 1 stays silent.
        guard let left = Self.slot(outs, channel: 0) else { return }
        let right = Self.slot(outs, channel: 1)          // nil on a mono output
        let outFrames = min(left.frames, right?.frames ?? left.frames)

        let frames = min(inFrames, outFrames)

        var peak: Float = 0
        var sumOfSquares: Float = 0
        let sampleCount = inFrames * tapChannels
        for i in 0..<sampleCount {
            var s = tapSamples[i]
            // A NaN or infinity would stick in every filter downstream (they feed
            // back on their own output) and silence the effects until a rebuild.
            if !s.isFinite {
                s = 0
                tapSamples[i] = 0
            }
            let a = abs(s)
            if a > peak { peak = a }
            sumOfSquares += s * s
        }
        meter.update(cyclePeak: peak,
                     cycleMeanSquare: sampleCount > 0 ? sumOfSquares / Float(sampleCount) : 0)
        let bandLevels = bands.meanSquares(tapSamples, frameCount: inFrames, channels: tapChannels)
        meter.updateBands(bassMeanSquare: bandLevels.bass, trebleMeanSquare: bandLevels.treble)

        let rendered = UnsafeMutableAudioBufferListPointer(renderABL)
        var done = 0
        while done < frames {
            let n = min(frames - done, maxFrames)

            source.samples = tapSamples + done * tapChannels
            source.channels = tapChannels
            source.frames = n

            // Re-point at our own buffers each time in case the engine swapped them.
            for i in 0..<min(rendered.count, channelCount) {
                rendered[i].mData = UnsafeMutableRawPointer(channelData[i])
                rendered[i].mDataByteSize = UInt32(n * MemoryLayout<Float>.size)
            }

            var err: OSStatus = noErr
            let status = renderBlock(AVAudioFrameCount(n), renderABL, &err)

            if status == .success, rendered.count >= 2,
               let wetL = rendered[0].mData?.assumingMemoryBound(to: Float.self),
               let wetR = rendered[1].mData?.assumingMemoryBound(to: Float.self) {
                renderFailures = 0
                // Reverb (convolution, return EQ, loudness match, lookahead limiter)
                // runs here, on the engine's already EQ'd/filtered output, rather than
                // as an AVAudioEngine node — it owns the signal's last stage, including
                // the final limiting, so no separate Apple limiter node is needed.
                reverb.process(left: wetL, right: wetR, frames: n)
                for f in 0..<n {
                    Self.write(wetL[f], wetR[f], frame: done + f, left: left, right: right)
                }
            } else {
                // The source is muted while tapped, so silence here would mean the user
                // hears nothing. Play the dry tap instead, and if this keeps happening,
                // flag it so the health check turns reverb off.
                renderFailures += 1
                if renderFailures >= Self.failureLimit { meter.markRenderFailure() }
                for f in 0..<n {
                    let s = tapSamples + (done + f) * tapChannels
                    Self.write(s[0], tapChannels > 1 ? s[1] : s[0], frame: done + f, left: left, right: right)
                }
            }
            done += n
        }
        source.samples = nil
    }
}

// MARK: - Errors

enum PipelineError: LocalizedError {
    case sourceNotRunning(String)
    case sourceHasNoAudio(String)
    case noOutputDevice
    case tapFailed(OSStatus)
    case unsupportedTapFormat(String)
    case aggregateFailed(OSStatus)
    case aggregateNotReady
    case tapMissingFromAggregate
    case engineFailed(String)
    case ioProcFailed(OSStatus)
    case startFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .sourceNotRunning(let name): return "Open \(name) first."
        case .sourceHasNoAudio(let name): return "Press play in \(name), then turn reverb on. (An app only becomes tappable after it has produced some audio.)"
        case .noOutputDevice: return "No output device found."
        case .tapFailed(let s): return "Couldn't create the audio tap (OSStatus \(s))."
        case .unsupportedTapFormat(let d): return "Unexpected tap audio format: \(d)"
        case .aggregateFailed(let s): return "Couldn't create the aggregate device (OSStatus \(s))."
        case .aggregateNotReady: return "Aggregate device never became ready."
        case .tapMissingFromAggregate: return "The tap didn't attach to the aggregate device."
        case .engineFailed(let d): return "Audio engine failed: \(d)"
        case .ioProcFailed(let s): return "Couldn't install the audio callback (OSStatus \(s))."
        case .startFailed(let s): return "Couldn't start audio I/O (OSStatus \(s))."
        }
    }

    /// The error without app names, for the public part of the log.
    var logCode: String {
        switch self {
        case .sourceNotRunning: return "sourceNotRunning"
        case .sourceHasNoAudio: return "sourceHasNoAudio"
        case .noOutputDevice: return "noOutputDevice"
        case .tapFailed(let s): return "tapFailed(\(s))"
        case .unsupportedTapFormat(let d): return "unsupportedTapFormat(\(d))"
        case .aggregateFailed(let s): return "aggregateFailed(\(s))"
        case .aggregateNotReady: return "aggregateNotReady"
        case .tapMissingFromAggregate: return "tapMissingFromAggregate"
        case .engineFailed(let d): return "engineFailed(\(d))"
        case .ioProcFailed(let s): return "ioProcFailed(\(s))"
        case .startFailed(let s): return "startFailed(\(s))"
        }
    }
}

// MARK: - Pipeline (one per Start; torn down completely on Stop)

/// Touch only from the controller's work queue (except the IO block, which uses Renderer).
final class TapPipeline {
    private static let maxFrames = 4096

    private var tapID = CA.unknown
    private var aggregateID = CA.unknown
    private var procID: AudioDeviceIOProcID?
    private var engine: AVAudioEngine?
    private var renderer: Renderer?
    private var reverbProcessor: ReverbProcessor?
    /// The user's mix slider (0...100) and the module's on/off switch, combined
    /// into the 0...1 amount actually sent to `reverbProcessor.setMix`. Kept here
    /// (not read back from the processor) so either setter can recompute it
    /// without the other.
    private var reverbMixPercent: Float = 35
    private var reverbIsEnabled = true
    private let equalizer = AVAudioUnitEQ(numberOfBands: EqualizerBands.frequencies.count)
    private let highPass = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_HighPassFilter,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0))
    private let lowPass = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_LowPassFilter,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0))
    private let meter: Meter
    private let ioQueue = DispatchQueue(label: "AVM.io", qos: .userInteractive)
    private let listenerQueue = DispatchQueue(label: "AVM.listener")
    private var listeners: [(object: AudioObjectID, address: AudioObjectPropertyAddress,
                             block: AudioObjectPropertyListenerBlock)] = []
    private let onDeviceChange: () -> Void

    private(set) var outputDeviceID = CA.unknown
    private(set) var outputName = ""
    private(set) var sampleRate: Float64 = 0

    /// `onDeviceChange` fires (on a listener queue) when the output device changes
    /// sample rate or disappears. Either way the pipeline needs rebuilding.
    init(meter: Meter, onDeviceChange: @escaping () -> Void) {
        self.meter = meter
        self.onDeviceChange = onDeviceChange
    }

    deinit { teardown() }

    // All setters below run on the work queue while the IO thread renders. Setting
    // an Audio Unit property or parameter from outside the render thread is the
    // standard host pattern (the AU synchronizes internally); ReverbProcessor's own
    // control methods (setMix, submit) are documented safe from any thread, same
    // contract.

    func setWetDryMix(_ value: Float) {
        reverbMixPercent = value
        reverbProcessor?.setMix(reverbIsEnabled ? value / 100 : 0)
    }
    /// The running reverb, for the controller to rebuild its room on a queue of its
    /// own. Building a response takes tens of ms (more for a long room), so it must
    /// not hold up the control queue. `makeSpectra` and `submit` are safe from any thread.
    var reverb: ReverbProcessor? { reverbProcessor }
    func setReverbEnabled(_ enabled: Bool) {
        reverbIsEnabled = enabled
        reverbProcessor?.setMix(enabled ? reverbMixPercent / 100 : 0)
    }
    /// Frees the impulse response the audio thread has finished with. Called from
    /// the controller's periodic health check, same as reverb-room's own tick.
    func collectGarbage() {
        reverbProcessor?.collectGarbage()
    }

    func setHighPassCutoff(_ value: Float) {
        setAUParam(kHipassParam_CutoffFrequency, on: highPass, value: value)
    }
    func setLowPassCutoff(_ value: Float) {
        setAUParam(kLowPassParam_CutoffFrequency, on: lowPass, value: value)
    }
    func setFilterEnabled(_ enabled: Bool) {
        setBypass(!enabled, on: highPass)
        setBypass(!enabled, on: lowPass)
    }

    func setEQGains(_ gains: [Float]) {
        for (i, gain) in gains.enumerated() where i < equalizer.bands.count {
            equalizer.bands[i].gain = gain
        }
        equalizer.globalGain = -EqualizerBands.peakBoost(gains: gains, sampleRate: sampleRate)
    }
    func setEQEnabled(_ enabled: Bool) { setBypass(!enabled, on: equalizer) }

    private func setAUParam(_ param: AudioUnitParameterID, on unit: AVAudioUnit, value: Float) {
        AudioUnitSetParameter(unit.audioUnit, param, kAudioUnitScope_Global, 0, value, 0)
    }

    /// Soft on/off for an AU node without touching the engine's graph while it's
    /// rendering in real time.
    private func setBypass(_ bypass: Bool, on unit: AVAudioUnit) {
        var flag: UInt32 = bypass ? 1 : 0
        AudioUnitSetProperty(unit.audioUnit, kAudioUnitProperty_BypassEffect,
                             kAudioUnitScope_Global, 0, &flag, UInt32(MemoryLayout<UInt32>.size))
    }

    /// Builds everything. The source is only muted at the very last step
    /// (AudioDeviceStart), so any earlier failure leaves it playing normally.
    /// Caller must call teardown() if this throws.
    func start(processes: [AudioObjectID], settings: EffectsSettings) throws {
        guard let output = CA.defaultOutputDevice(),
              let outputUID = CA.string(output, kAudioDevicePropertyDeviceUID) else {
            throw PipelineError.noOutputDevice
        }
        outputDeviceID = output
        outputName = CA.string(output, kAudioObjectPropertyName) ?? "Output"
        let bluetooth = CA.isBluetooth(output)
        dlog("Output (bluetooth=\(bluetooth)):", private: "\(outputName) [\(outputUID)]")

        // 1. Process tap. Muting only kicks in once the tap is actually being read.
        dlog("Tapping process objects \(processes)")
        let tapDescription = CATapDescription(stereoMixdownOfProcesses: processes)
        tapDescription.uuid = UUID()
        tapDescription.isPrivate = true   // visible only to this process
        tapDescription.muteBehavior = .mutedWhenTapped
        var newTap = CA.unknown
        let tapErr = AudioHardwareCreateProcessTap(tapDescription, &newTap)
        guard tapErr == noErr, newTap != CA.unknown else { throw PipelineError.tapFailed(tapErr) }
        tapID = newTap

        if let asbd = CA.read(tapID, kAudioTapPropertyFormat, fallback: AudioStreamBasicDescription()) {
            let desc = "\(asbd.mSampleRate) Hz, \(asbd.mChannelsPerFrame) ch, flags \(asbd.mFormatFlags)"
            dlog("Tap format: \(desc)")
            let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            guard asbd.mFormatID == kAudioFormatLinearPCM, isFloat, asbd.mBitsPerChannel == 32 else {
                throw PipelineError.unsupportedTapFormat(desc)
            }
        }

        // 2. Aggregate device: real output device as clock + the tap as input.
        // Drift compensation OFF for Bluetooth — tap and output share the BT clock,
        // and turning it on causes periodic crackle (per FineTune's findings).
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Apple Visualized Music",
            kAudioAggregateDeviceUIDKey: "AppleVisualizedMusic-\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceClockDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: outputUID,
                    kAudioSubDeviceDriftCompensationKey: false
                ]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: !bluetooth
                ]
            ]
        ]
        var newAggregate = CA.unknown
        let aggErr = AudioHardwareCreateAggregateDevice(description as CFDictionary, &newAggregate)
        guard aggErr == noErr, newAggregate != CA.unknown else { throw PipelineError.aggregateFailed(aggErr) }
        aggregateID = newAggregate

        guard waitUntilReady(aggregateID, timeout: 2.0) else { throw PipelineError.aggregateNotReady }
        let inputStreams = CA.streamCount(aggregateID, kAudioObjectPropertyScopeInput)
        let outputStreams = CA.streamCount(aggregateID, kAudioObjectPropertyScopeOutput)
        dlog("Aggregate ready: \(inputStreams) input stream(s), \(outputStreams) output stream(s)")
        guard inputStreams >= 1 else { throw PipelineError.tapMissingFromAggregate }

        sampleRate = CA.nominalSampleRate(aggregateID) ?? CA.nominalSampleRate(output) ?? 48_000
        dlog("Running at \(sampleRate) Hz")

        // 3. Effects engine in manual rendering mode — never touches hardware itself,
        // and we never access engine.inputNode, so it can't open a microphone.
        try buildEngine(settings: settings)

        // 4. IOProc on the aggregate.
        guard let renderer else { throw PipelineError.engineFailed("renderer missing") }
        var newProc: AudioDeviceIOProcID?
        let procErr = AudioDeviceCreateIOProcIDWithBlock(&newProc, aggregateID, ioQueue) { _, inInputData, _, outOutputData, _ in
            renderer.process(inInputData, outOutputData)
        }
        guard procErr == noErr, let createdProc = newProc else { throw PipelineError.ioProcFailed(procErr) }
        procID = createdProc

        // Don't power on the output device's own inputs (AirPods mic would force
        // the low-quality hands-free Bluetooth profile and a mic permission prompt).
        disableHardwareInputStreams(inputCount: inputStreams, procID: createdProc)

        // 5. Go. From here the source's direct output is muted and we own playback.
        let startErr = AudioDeviceStart(aggregateID, createdProc)
        guard startErr == noErr else { throw PipelineError.startFailed(startErr) }

        installDeviceListeners()
        dlog("Pipeline running")
    }

    private func buildEngine(settings: EffectsSettings) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw PipelineError.engineFailed("couldn't create format")
        }
        let engine = AVAudioEngine()
        do {
            // Must happen before touching mainMixerNode/outputNode.
            try engine.enableManualRenderingMode(.realtime, format: format,
                                                 maximumFrameCount: AVAudioFrameCount(Self.maxFrames))
        } catch {
            throw PipelineError.engineFailed("manual rendering: \(error.localizedDescription)")
        }

        let source = SourceContext()
        let sourceNode = AVAudioSourceNode(format: format) { isSilence, _, frameCount, audioBufferList -> OSStatus in
            let outs = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let n = Int(frameCount)
            guard let src = source.samples, outs.count >= 2,
                  let left = outs[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = outs[1].mData?.assumingMemoryBound(to: Float.self) else {
                for buffer in outs {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
                isSilence.pointee = true
                return noErr
            }
            let ch = source.channels
            let available = min(n, source.frames)
            for f in 0..<available {
                left[f] = src[f * ch]
                right[f] = ch > 1 ? src[f * ch + 1] : src[f * ch]
            }
            if available < n {
                for f in available..<n {
                    left[f] = 0
                    right[f] = 0
                }
            }
            isSilence.pointee = false
            return noErr
        }

        // Builds the reverb's convolution engine for this pipeline's real sample
        // rate and loads the chosen room before any audio flows. No separate Apple
        // peak limiter node: ReverbProcessor carries its own lookahead true-peak
        // limiter as its last internal stage (see ReverbProcessor.swift), which is
        // the one that now sits before Renderer's hard clip.
        reverbMixPercent = settings.wetDryMix
        reverbIsEnabled = settings.reverbEnabled
        let reverbProcessor = ReverbProcessor(sampleRate: sampleRate,
                                              mix: reverbIsEnabled ? reverbMixPercent / 100 : 0,
                                              nextRoom: false)
        reverbProcessor.submit(reverbProcessor.makeSpectra(settings.shape))
        self.reverbProcessor = reverbProcessor

        engine.attach(sourceNode)
        engine.attach(equalizer)
        engine.attach(highPass)
        engine.attach(lowPass)

        setAUParam(kHipassParam_CutoffFrequency, on: highPass, value: settings.highPassCutoff)
        setAUParam(kLowPassParam_CutoffFrequency, on: lowPass, value: settings.lowPassCutoff)
        setBypass(!settings.filterEnabled, on: highPass)
        setBypass(!settings.filterEnabled, on: lowPass)

        for (i, frequency) in EqualizerBands.frequencies.enumerated() {
            let band = equalizer.bands[i]
            band.filterType = .parametric
            band.frequency = frequency
            band.bandwidth = EqualizerBands.bandwidth
            band.bypass = false
        }
        setEQGains(settings.eqGains)
        setBypass(!settings.eqEnabled, on: equalizer)

        engine.connect(sourceNode, to: equalizer, format: format)
        engine.connect(equalizer, to: highPass, format: format)
        engine.connect(highPass, to: lowPass, format: format)
        engine.connect(lowPass, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)

        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw PipelineError.engineFailed("start: \(error.localizedDescription)")
        }

        guard let renderer = Renderer(engine: engine, format: format, maxFrames: Self.maxFrames,
                                      source: source, meter: meter, reverb: reverbProcessor) else {
            engine.stop()
            throw PipelineError.engineFailed("couldn't allocate render buffer")
        }
        self.engine = engine
        self.renderer = renderer
    }

    /// Idempotent. Stopping the IOProc is what un-mutes the source.
    func teardown() {
        removeListeners()
        if let procID, aggregateID != CA.unknown {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != CA.unknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = CA.unknown
        }
        if tapID != CA.unknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = CA.unknown
        }
        engine?.stop()
        engine = nil
        renderer = nil
        reverbProcessor = nil
    }

    // MARK: Helpers

    private func waitUntilReady(_ device: AudioObjectID, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if CA.streamCount(device, kAudioObjectPropertyScopeOutput) > 0 { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    /// Marks only the trailing (tap) input stream as used. Same technique as FineTune.
    private func disableHardwareInputStreams(inputCount: Int, procID: AudioDeviceIOProcID) {
        guard inputCount > 1 else { return }

        // AudioHardwareIOProcStreamUsage: { void* mIOProc; UInt32 mNumberStreams; UInt32 mStreamIsOn[]; }
        let headerSize = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let totalSize = headerSize + inputCount * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: totalSize,
                                                   alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { raw.deallocate() }

        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(inputCount), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        let flags = raw.advanced(by: headerSize)
        for i in 0..<inputCount {
            let isOn: UInt32 = (i == inputCount - 1) ? 1 : 0
            flags.advanced(by: i * MemoryLayout<UInt32>.size).storeBytes(of: isOn, as: UInt32.self)
        }

        var addr = CA.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let err = AudioObjectSetPropertyData(aggregateID, &addr, 0, nil, UInt32(totalSize), raw)
        dlog(err == noErr
             ? "Disabled \(inputCount - 1) hardware input stream(s)"
             : "Couldn't disable hardware input streams (\(err)) — a mic prompt may appear")
    }

    private func installDeviceListeners() {
        guard outputDeviceID != CA.unknown else { return }
        let builtRate = sampleRate
        let device = outputDeviceID
        let callback = onDeviceChange

        // Bluetooth devices can change rate mid-session (A2DP <-> hands-free).
        addListener(device, kAudioDevicePropertyNominalSampleRate) {
            if let rate = CA.nominalSampleRate(device), rate != builtRate {
                dlog("Output sample rate changed \(builtRate) -> \(rate)")
                callback()
            }
        }
        // The device went away (unplugged, AirPods disconnected). The aggregate is
        // dead even if the device comes back later with the same ID.
        addListener(device, kAudioDevicePropertyDeviceIsAlive) {
            let alive = CA.read(device, kAudioDevicePropertyDeviceIsAlive, fallback: UInt32(0)) ?? 0
            if alive == 0 {
                dlog("Output device is no longer available")
                callback()
            }
        }
    }

    private func addListener(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                             _ handler: @escaping () -> Void) {
        var addr = CA.address(selector)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        if AudioObjectAddPropertyListenerBlock(object, &addr, listenerQueue, block) == noErr {
            listeners.append((object: object, address: addr, block: block))
        }
    }

    private func removeListeners() {
        for var listener in listeners {
            AudioObjectRemovePropertyListenerBlock(listener.object, &listener.address, listenerQueue, listener.block)
        }
        listeners.removeAll()
    }
}
