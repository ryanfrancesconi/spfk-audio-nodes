// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-nodes

import AVFoundation
import os
import SPFKAudioBase
import SPFKAUHost
import SPFKBase

/// A sample-accurate metronome that generates click audio via an `AVAudioSourceNode`.
///
/// The render block tracks a running sample counter and inserts click samples
/// at beat boundaries computed from the current BPM, beats per bar, and
/// subdivision count. Because it uses `AVAudioSourceNode`, it works with both
/// realtime playback and offline rendering (`engine.renderOffline`).
///
/// Attach to a mixer via ``AudioEngineNodeAU/avAudioNode`` and call
/// ``play()``/``stop()`` in sync with your transport.
///
/// ```swift
/// let soundSet = try MetronomeSoundSet(directory: sampleDir, prefix: "drums")
/// let metronome = try Metronome(soundSet: soundSet, sampleRate: 48000)
/// // attach metronome.sourceNode to mixer...
/// metronome.bpm = Bpm(120)!
/// metronome.play()
/// ```
public final class Metronome: Sendable {
    /// The source node that generates click audio. Connect this to a mixer.
    public let sourceNode: AVAudioSourceNode

    // MARK: - Lock-protected state

    /// Shared mutable state accessed from both the render thread and the
    /// calling thread. The lock is captured by the render block, never `self`.
    private struct State: Sendable {
        var bpm: Double = 120
        var beatsPerBar: Int = 4
        var subdivisions: Int = 1
        var isMuted: Bool = false
        var isPlaying: Bool = false
        var samplePosition: Int64 = 0
        /// A start still to come, until the render that reaches its host time.
        var pendingStart: PendingStart?
    }

    private struct PendingStart {
        var samplePosition: Int64
        var hostTime: UInt64
        /// Clicks already playing run on until the start; otherwise it is silent until then.
        var isPlayingUntilStart: Bool
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The tempo in beats per minute. A change takes effect from the next render: the position is
    /// kept in samples, so the click grid moves at once rather than at the next beat.
    public var bpm: Bpm? {
        get { Bpm(state.withLock { $0.bpm }) }
        set {
            guard let newValue else { return }
            state.withLock { $0.bpm = newValue.rawValue }
        }
    }

    /// Number of beats per bar (time signature numerator). Default is 4.
    public var beatsPerBar: Int {
        get { state.withLock { $0.beatsPerBar } }
        set { state.withLock { $0.beatsPerBar = max(1, newValue) } }
    }

    /// Number of subdivisions per beat.
    /// 1 = quarter notes only,
    /// 2 = eighth notes,
    /// 4 = sixteenth notes, etc.
    ///
    /// Default is 1.
    public var subdivisions: Int {
        get { state.withLock { $0.subdivisions } }
        set { state.withLock { $0.subdivisions = max(1, newValue) } }
    }

    /// Mutes audio output without stopping the metronome.
    /// The sample counter continues advancing so beat position stays in sync.
    public var isMuted: Bool {
        get { state.withLock { $0.isMuted } }
        set { state.withLock { $0.isMuted = newValue } }
    }

    /// Whether the metronome is currently generating audio.
    public var isPlaying: Bool {
        state.withLock { $0.isPlaying }
    }

    // MARK: - Immutable after init

    private let sampleRate: Double

    // MARK: - Init

    /// Creates a metronome with the given sound set and sample rate.
    ///
    /// - Parameters:
    ///   - soundSet: The click samples to use.
    ///   - sampleRate: The audio engine's sample rate.
    public init(soundSet: MetronomeSoundSet, sampleRate: Double) {
        self.sampleRate = sampleRate

        // Extract mono float data from each buffer (immutable after init)
        let barSamples = Self.extractSamples(from: soundSet.bar)
        let beatSamples = Self.extractSamples(from: soundSet.beat)
        let subdivisionSamples = Self.extractSamples(from: soundSet.subdivision)

        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!

        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let framesPerHostTick = sampleRate * Double(timebase.numer) / Double(timebase.denom) / 1e9

        // Capture the lock and sample arrays - not `self`.
        let state = state

        // AVAudioSourceNode calls this render block on the realtime audio thread
        // each time the engine needs more audio. The block must fill `outputData`
        // with `frameCount` samples and return `noErr`.
        //
        // Swift is safe here because nothing in the block allocates on the heap:
        // - The [Float] sample arrays are captured at init and never mutated,
        //   so element access is a direct pointer dereference (no COW copy).
        // - OSAllocatedUnfairLock blocks with priority donation under contention,
        //   so the critical section must stay a short, allocation-free snapshot.
        // - All arithmetic uses stack-local scalars and UnsafePointer math.
        // - memset/memcpy are C functions with no Swift runtime overhead.
        // No swift_allocObject, no objc_msgSend, no autorelease pools.
        sourceNode = AVAudioSourceNode(format: format) { isSilence, timestamp, frameCount, outputData in
            // Read out of the pointer first: `withLock` takes a `@Sendable` closure.
            let hostTime = timestamp.pointee.mHostTime
            let isHostTimeValid = timestamp.pointee.mFlags.contains(.hostTimeValid)

            // Snapshot all mutable state and advance the sample counter in a single lock
            // acquisition, so the lock is not held during the per-frame loop below and a `play`
            // landing mid-render is never overwritten by this render's advance.
            //
            // Frames before `startFrame` run on from `earlierPosition`, or are silent when it is nil.
            let (bpm, beatsPerBar, subdivisions, isMuted, isPlaying, samplePosition, startFrame, earlierPosition): (Double, Int, Int, Bool, Bool, Int64, Int64, Int64?) = state.withLock { state in
                var startFrame: Int64 = 0
                var earlierPosition: Int64?

                // A start at a host time: still ahead, or advanced by the frames it has missed.
                if state.isPlaying, let start = state.pendingStart {
                    let ticks = start.hostTime >= hostTime ? Double(start.hostTime - hostTime) : -Double(hostTime - start.hostTime)
                    let offset = isHostTimeValid ? Int64((ticks * framesPerHostTick).rounded()) : 0

                    startFrame = min(max(0, offset), Int64(frameCount))
                    earlierPosition = start.isPlayingUntilStart ? state.samplePosition : nil

                    if offset < Int64(frameCount) {
                        state.pendingStart = nil
                        state.samplePosition = start.samplePosition - min(0, offset)
                    } else if state.bpm > 0 {
                        state.samplePosition += Int64(frameCount)
                    }
                }

                let snapshot = (state.bpm, state.beatsPerBar, state.subdivisions, state.isMuted, state.isPlaying, state.samplePosition, startFrame, earlierPosition)
                if state.isPlaying, state.bpm > 0 {
                    state.samplePosition += Int64(frameCount) - startFrame
                }
                return snapshot
            }

            let ablPointer = UnsafeMutableAudioBufferListPointer(outputData)

            // Not playing - zero the buffers. The output buffers contain
            // uninitialized memory, so we must write zeros explicitly;
            // setting isSilence alone is only a hint and doesn't guarantee
            // the engine will clear the buffers for us.
            guard isPlaying, bpm > 0, startFrame < Int64(frameCount) || earlierPosition != nil else {
                for buffer in ablPointer {
                    if let data = buffer.mData {
                        memset(data, 0, Int(buffer.mDataByteSize))
                    }
                }
                isSilence.pointee = true
                return noErr
            }

            // Muted - zero the buffers. The sample counter has already advanced,
            // so beat position stays in sync with the transport and clicks
            // resume at the correct beat when unmuted mid-playback.
            if isMuted {
                for buffer in ablPointer {
                    if let data = buffer.mData {
                        memset(data, 0, Int(buffer.mDataByteSize))
                    }
                }
                isSilence.pointee = true
                return noErr
            }

            // Total clicks per bar (e.g. 4 beats * 2 subdivisions = 8 clicks).
            let clicksPerBar = beatsPerBar * subdivisions

            // Number of samples between consecutive clicks at the current tempo.
            // At 120 BPM with subdivisions=1: 48000 * 60 / 120 / 1 = 24000 samples.
            let samplesPerClick = sampleRate * 60.0 / bpm / Double(subdivisions)

            guard let ch0Ptr = ablPointer[0].mData?.assumingMemoryBound(to: Float.self) else {
                isSilence.pointee = true
                return noErr
            }

            // Fill the first channel sample-by-sample. For each frame we figure
            // out which click we're in and how far into that click's sample data
            // we are, then write the corresponding sample (or silence if past
            // the end of the click waveform).
            for frame in 0 ..< Int(frameCount) {
                let pos: Int64
                if frame >= Int(startFrame) {
                    pos = samplePosition + Int64(frame) - startFrame
                } else if let earlierPosition {
                    pos = earlierPosition + Int64(frame)
                } else {
                    ch0Ptr[frame] = 0
                    continue
                }

                // Which click number we're on (monotonically increasing).
                let clickIndex = Int(Double(pos) / samplesPerClick)

                // How many samples into the current click waveform.
                let positionInClick = Int(Double(pos) - Double(clickIndex) * samplesPerClick)

                // Pick the right sample set based on where this click falls
                // within the bar: first click = bar accent, beat boundaries =
                // regular beat, everything else = subdivision tick.
                let clickInBar = clickIndex % clicksPerBar
                let samples: [Float] = if clickInBar == 0 {
                    barSamples
                } else if clickInBar % subdivisions == 0 {
                    beatSamples
                } else {
                    subdivisionSamples
                }

                if positionInClick >= 0, positionInClick < samples.count {
                    ch0Ptr[frame] = samples[positionInClick]
                } else {
                    ch0Ptr[frame] = 0
                }
            }

            // Duplicate channel 0 to all remaining channels (stereo: L=R).
            let byteCount = Int(frameCount) * MemoryLayout<Float>.size
            for i in 1 ..< ablPointer.count {
                if let dest = ablPointer[i].mData {
                    memcpy(dest, ch0Ptr, byteCount)
                }
            }

            isSilence.pointee = false
            return noErr
        }
    }

    // MARK: - Transport

    /// Start generating click audio. Resets the sample counter to zero.
    public func play() {
        state.withLock { state in
            state.samplePosition = 0
            state.pendingStart = nil
            state.isPlaying = true
        }
    }

    /// Start generating click audio from a time offset in seconds.
    public func play(time: TimeInterval) {
        state.withLock { state in
            state.samplePosition = Int64(time * sampleRate)
            state.pendingStart = nil
            state.isPlaying = true
        }
    }

    /// Start generating click audio from a specific beat offset.
    ///
    /// - Parameter beatOffset: The beat position to start from (0-based).
    public func play(fromBeat beatOffset: Double) {
        play(fromBeat: beatOffset, startHostTime: nil)
    }

    /// As ``play(fromBeat:)``, with the beat heard at `hostTime`, or joined on its grid when that
    /// time has already passed. Until then a playing metronome runs on, and a stopped one is silent.
    public func play(fromBeat beatOffset: Double, atHostTime hostTime: UInt64) {
        play(fromBeat: beatOffset, startHostTime: hostTime)
    }

    private func play(fromBeat beatOffset: Double, startHostTime: UInt64?) {
        state.withLock { state in
            let samplesPerBeat = sampleRate * 60.0 / state.bpm
            let samplePosition = Int64(beatOffset * samplesPerBeat)

            if let startHostTime {
                // A start replacing one not yet reached keeps what was heard before it.
                let isHeard = state.isPlaying && state.pendingStart?.isPlayingUntilStart != false
                state.pendingStart = PendingStart(
                    samplePosition: samplePosition, hostTime: startHostTime, isPlayingUntilStart: isHeard
                )
            } else {
                state.samplePosition = samplePosition
                state.pendingStart = nil
            }
            state.isPlaying = true
        }
    }

    /// Stop generating click audio.
    public func stop() {
        state.withLock { state in
            state.isPlaying = false
            state.pendingStart = nil
        }
    }

    // MARK: - Private

    /// Extracts mono Float32 sample data from a buffer.
    /// If the buffer is stereo, uses only the first channel.
    private static func extractSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channelData = buffer.floatChannelData else { return [] }
        let frameCount = Int(buffer.frameLength)
        // Deinterleaved: `MetronomeSoundSet` reads into `AVAudioFile.processingFormat`, which always is.
        return Array(UnsafeBufferPointer(start: channelData[0], count: frameCount))
    }
}
