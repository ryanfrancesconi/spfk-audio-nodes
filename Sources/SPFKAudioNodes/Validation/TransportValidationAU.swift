// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-nodes

import AudioToolbox
import AVFoundation
import SPFKAudioBase
import SPFKBase
import os

/// Point-in-time snapshot of host transport and musical context captured on each render cycle.
public struct TransportSnapshot: Sendable {
    // MARK: - Musical Context

    public var currentTempo: Double = 0
    public var timeSignatureNumerator: Double = 0
    public var timeSignatureDenominator: Int = 0
    public var currentBeatPosition: Double = 0
    public var currentMeasureDownbeatPosition: Double = 0
    public var sampleOffsetToNextBeat: Int = 0

    // MARK: - Transport State

    public var transportFlags: AUHostTransportStateFlags = []
    public var currentSamplePosition: Double = 0
    public var cycleStartBeatPosition: Double = 0
    public var cycleEndBeatPosition: Double = 0

    public init() {}
}

/// In-process `AUAudioUnit` that caches `musicalContextBlock` and `transportStateBlock` when its
/// render resources are allocated, as `AUAudioUnit.h` advises, and calls the cached blocks on every
/// render cycle. Audio passes through unmodified; the block calls are the only work performed.
///
/// `@unchecked Sendable` restated from `AUAudioUnit`; the bus arrays are set only in `init`, and the
/// cached blocks and the snapshot are under a lock.
public final class TransportValidationAU: AUAudioUnit, @unchecked Sendable {
    public static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: "tval".fourCC ?? 0,
        componentManufacturer: kAudioUnitManufacturer_Spongefork,
        componentFlags: AudioComponentFlags.sandboxSafe.rawValue,
        componentFlagsMask: 0
    )

    private let renderState = TransportValidationRenderState()

    /// Most-recent values read from the host blocks, written whole by each render.
    public var snapshot: TransportSnapshot { renderState.value.withLockUnchecked { $0.snapshot } }

    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!

    public override var inputBusses: AUAudioUnitBusArray { _inputBusses }
    public override var outputBusses: AUAudioUnitBusArray { _outputBusses }
    public override var canProcessInPlace: Bool { true }

    public override var channelCapabilities: [NSNumber] {
        [NSNumber(value: 2), NSNumber(value: 2)]
    }

    override public init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
        try super.init(componentDescription: componentDescription, options: options)

        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        _inputBusses = AUAudioUnitBusArray(
            audioUnit: self,
            busType: .input,
            busses: [try AUAudioUnitBus(format: format)]
        )
        _outputBusses = AUAudioUnitBusArray(
            audioUnit: self,
            busType: .output,
            busses: [try AUAudioUnitBus(format: format)]
        )
        parameterTree = AUParameterTree.createTree(withChildren: [])
    }

    override public func allocateRenderResources() throws {
        try super.allocateRenderResources()

        let musicalContextBlock = musicalContextBlock
        let transportStateBlock = transportStateBlock

        // Unchecked: the host's blocks are not declared Sendable; the lock serializes every access.
        renderState.value.withLockUnchecked {
            $0.musicalContextBlock = musicalContextBlock
            $0.transportStateBlock = transportStateBlock
        }
    }

    override public func deallocateRenderResources() {
        renderState.value.withLockUnchecked {
            $0.musicalContextBlock = nil
            $0.transportStateBlock = nil
        }

        super.deallocateRenderResources()
    }

    override public var internalRenderBlock: AUInternalRenderBlock {
        let renderState = renderState

        return {
            actionFlags, timestamp, frameCount,
            outputBusNumber, outputData, realtimeEventListHead, pullInputBlock in

            let status = pullInputBlock?(actionFlags, timestamp, frameCount, 0, outputData) ?? noErr
            guard status == noErr else { return status }

            renderState.value.withLockUnchecked { state in
                var snap = TransportSnapshot()

                var tempo: Double = 0, num: Double = 0, denom: Int = 0
                var beat: Double = 0, downbeat: Double = 0
                var sampleOffset: Int = 0

                _ = state.musicalContextBlock?(&tempo, &num, &denom, &beat, &sampleOffset, &downbeat)
                snap.currentTempo = tempo
                snap.timeSignatureNumerator = num
                snap.timeSignatureDenominator = denom
                snap.currentBeatPosition = beat
                snap.currentMeasureDownbeatPosition = downbeat
                snap.sampleOffsetToNextBeat = sampleOffset

                var flags = AUHostTransportStateFlags()
                var samplePos: Double = 0
                var cycleStart: Double = 0, cycleEnd: Double = 0

                _ = state.transportStateBlock?(&flags, &samplePos, &cycleStart, &cycleEnd)
                snap.transportFlags = flags
                snap.currentSamplePosition = samplePos
                snap.cycleStartBeatPosition = cycleStart
                snap.cycleEndBeatPosition = cycleEnd

                state.snapshot = snap
            }

            return noErr
        }
    }
}

/// The host blocks a ``TransportValidationAU`` cached at allocation, and its latest snapshot: the
/// render block's only state, taken under one lock per render.
private final class TransportValidationRenderState: Sendable {
    struct Value {
        var musicalContextBlock: AUHostMusicalContextBlock?
        var transportStateBlock: AUHostTransportStateBlock?
        var snapshot = TransportSnapshot()
    }

    let value = OSAllocatedUnfairLock(uncheckedState: Value())
}
