// Copyright Ryan Francesconi. All Rights Reserved.

import AVFoundation
import Foundation
import SPFKBaseTesting
import os
import SPFKAudioBase
import SPFKBase
import SPFKTesting
import Synchronization
import Testing

@testable import SPFKAudioNodes

/// A ramp: sample *n* is *n*, so any frame that comes out of the engine says which frame it is.
///
/// Synthetic rather than a real decoder on purpose. What is under test is the scheduling - that the
/// right frames reach the node, in order, from the position asked for - and a codec in the middle
/// would only add a way for the test to fail for reasons that are not that. The real decoder is
/// exercised where it lives, in `spfk-audio-conversion`.
///
/// Holds a read position, so one consumer may drive it, as ``SeekablePCMSource`` asks. Its state
/// sits behind a lock because a test polls the counters while the feed task is still reading.
private final class RampSource: Sendable, SeekablePCMSource {
    let processingFormat: AVAudioFormat
    let totalFrameCount: AVAudioFramePosition

    private struct State {
        var framePosition: AVAudioFramePosition = 0
        var seekCount = 0
        var readCount = 0
        var failsSeek = false
        var failsReadNumber: Int?
    }

    private let state = Mutex(State())

    var framePosition: AVAudioFramePosition { state.withLock { $0.framePosition } }

    /// How many times ``seek(toFrame:)`` was called, so a test can tell a seek from a rewind that
    /// happened to produce the same samples.
    var seekCount: Int { state.withLock { $0.seekCount } }

    /// How many times ``readNextChunk(into:frameCount:)`` was called. The feed's read-ahead is
    /// counted in *reads*, so this is the quantity the bound is expressed in.
    var readCount: Int { state.withLock { $0.readCount } }

    /// Makes ``seek(toFrame:)`` fail, standing in for a container that cannot be repositioned.
    var failsSeek: Bool {
        get { state.withLock { $0.failsSeek } }
        set { state.withLock { $0.failsSeek = newValue } }
    }

    /// Makes the `n`th read fail, standing in for a packet that will not decode partway through a
    /// file. Counted from 1, so `prefillBuffers + 1` is the first read the feed task makes.
    var failsReadNumber: Int? {
        get { state.withLock { $0.failsReadNumber } }
        set { state.withLock { $0.failsReadNumber = newValue } }
    }

    init(sampleRate: Double = 44100, frames: AVAudioFramePosition = 44100 * 4) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            fatalError("standard mono format is always constructible")
        }

        processingFormat = format
        totalFrameCount = frames
    }

    func seek(toFrame frame: AVAudioFramePosition) throws {
        let fails = state.withLock { state in
            state.seekCount += 1
            guard !state.failsSeek else { return true }
            state.framePosition = max(0, min(frame, totalFrameCount))
            return false
        }

        if fails {
            throw NSError(domain: "RampSource", code: 1)
        }
    }

    func readNextChunk(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws -> AVAudioFrameCount {
        let read: (start: AVAudioFramePosition, written: AVAudioFrameCount)? = state.withLock { state in
            state.readCount += 1
            guard state.readCount != state.failsReadNumber else { return nil }

            let available = AVAudioFrameCount(max(0, totalFrameCount - state.framePosition))
            let written = min(frameCount, available)
            let start = state.framePosition
            state.framePosition += AVAudioFramePosition(written)
            return (start, written)
        }

        guard let read else {
            throw NSError(domain: "RampSource", code: 2)
        }

        buffer.frameLength = read.written

        guard read.written > 0, let channel = buffer.floatChannelData?[0] else { return 0 }

        for index in 0 ..< Int(read.written) {
            channel[index] = Float(read.start + AVAudioFramePosition(index))
        }

        return read.written
    }
}

/// Reports whether more than one caller was ever inside it at once.
///
/// ``SeekablePCMSource`` allows exactly one consumer and nothing enforces it, so an overlap is not a
/// wrong sample - it is a decode against a reader another thread is tearing down. The read is slowed
/// deliberately so the window is wide enough to land in on purpose rather than by luck.
private final class ConcurrencyProbeSource: @unchecked Sendable, SeekablePCMSource {
    let processingFormat: AVAudioFormat
    let totalFrameCount: AVAudioFramePosition

    /// How long one read occupies the source. Longer than the poll interval a test waits on, so a
    /// call made after observing a read in flight is still inside that same read.
    private let readDelay: TimeInterval

    private struct Probe {
        var callers = 0
        var peakCallers = 0
        var reads = 0
    }

    private let probe = OSAllocatedUnfairLock(initialState: Probe())

    private(set) var framePosition: AVAudioFramePosition = 0

    /// The most callers observed inside the source simultaneously. Anything above 1 is the invariant
    /// broken.
    var peakConcurrentCallers: Int { probe.withLock { $0.peakCallers } }

    /// Whether a caller is inside the source right now.
    var isInUse: Bool { probe.withLock { $0.callers > 0 } }

    var readCount: Int { probe.withLock { $0.reads } }

    init(sampleRate: Double = 44100, frames: AVAudioFramePosition = 44100 * 3600, readDelay: TimeInterval = 0.25) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            fatalError("standard mono format is always constructible")
        }

        processingFormat = format
        totalFrameCount = frames
        self.readDelay = readDelay
    }

    private func beginCall() {
        probe.withLock { state in
            state.callers += 1
            state.peakCallers = max(state.peakCallers, state.callers)
        }
    }

    private func endCall() {
        probe.withLock { $0.callers -= 1 }
    }

    func seek(toFrame frame: AVAudioFramePosition) throws {
        beginCall()
        defer { endCall() }

        framePosition = max(0, min(frame, totalFrameCount))
    }

    func readNextChunk(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws -> AVAudioFrameCount {
        beginCall()
        defer { endCall() }

        probe.withLock { $0.reads += 1 }

        // Blocking rather than awaiting, because the real read is a blocking decode: the feed task
        // sits inside `copyNextSampleBuffer` with no suspension point for cancellation to land on.
        Thread.sleep(forTimeInterval: readDelay)

        let available = AVAudioFrameCount(max(0, totalFrameCount - framePosition))
        let written = min(frameCount, available)

        buffer.frameLength = written

        guard written > 0, let channel = buffer.floatChannelData?[0] else { return 0 }

        for index in 0 ..< Int(written) {
            channel[index] = Float(framePosition + AVAudioFramePosition(index))
        }

        framePosition += AVAudioFramePosition(written)

        return written
    }
}

/// Offline manual rendering throughout: it needs no audio hardware and, more usefully, it is
/// deterministic - the engine renders exactly the frames asked for, so "which frame came out" is a
/// question with one answer.
@Suite(.tags(.engine), .serialized)
final class StreamPlayerTests: TestCaseModel {
    private struct Rig {
        let engine: AVAudioEngine
        let player: StreamPlayer
        let format: AVAudioFormat
    }

    private func makeRig(source: some SeekablePCMSource, duration: TimeInterval) async throws -> Rig {
        let engine = AVAudioEngine()
        let player = StreamPlayer()
        let format = source.processingFormat

        engine.attach(player.playerNode)

        // Straight to the output rather than through `mainMixerNode`, which applies an equal-power
        // pan law to a mono source and scales the whole ramp by 1/√2. That gain is correct mixer
        // behavior and has nothing to do with what is under test, but it makes every "which frame
        // came out" assertion read as an off-by-a-lot failure.
        engine.connect(player.playerNode, to: engine.outputNode, format: format)

        try await player.load(source: source, url: URL(fileURLWithPath: "/tmp/ramp.mka"), duration: duration)

        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()

        return Rig(engine: engine, player: player, format: format)
    }

    /// Renders `frameCount` frames and returns channel 0.
    private func render(_ rig: Rig, frameCount: AVAudioFrameCount) throws -> [Float] {
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: rig.engine.manualRenderingFormat,
            frameCapacity: rig.engine.manualRenderingMaximumFrameCount
        ) else {
            Issue.record("could not allocate a render buffer")
            return []
        }

        var samples: [Float] = []

        while samples.count < Int(frameCount) {
            let wanted = min(
                AVAudioFrameCount(Int(frameCount) - samples.count),
                rig.engine.manualRenderingMaximumFrameCount
            )

            let status = try rig.engine.renderOffline(wanted, to: buffer)

            guard status == .success, let channel = buffer.floatChannelData?[0] else { break }

            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }

        return samples
    }

    /// The feed runs on its own queue, so a render immediately after `play()` can outrun it. Waits
    /// for the node to actually hold something rather than sleeping a guessed interval.
    private func waitForBuffers(_ player: StreamPlayer) async throws {
        try await wait(for: player.playerNode.isPlaying, timeout: 5)

        // `isPlaying` says the node was started, not that the pump has filled its queue - that runs
        // on the feed queue and is asynchronous by design.
        try await wait(sec: 0.25)
    }

    @Test func playsFromTheStartOfTheSource() async throws {
        let source = RampSource()
        let rig = try await makeRig(source: source, duration: 4)

        try await rig.player.schedule(from: 0, to: 4)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        let samples = try render(rig, frameCount: 512)

        try #require(samples.count == 512)

        // The ramp is the frame index, so the first rendered frame states where playback began.
        #expect(samples[0] == 0)
        #expect(samples[128] == 128)
        #expect(samples[511] == 511)
    }

    /// The case a file-backed player gets from `scheduleSegment(startingFrame:)` and a streamed one
    /// has to get from a seek.
    @Test func playsFromAnOffsetStartTime() async throws {
        let source = RampSource()
        let rig = try await makeRig(source: source, duration: 4)

        let start: TimeInterval = 1
        let startFrame = Float(start * rig.format.sampleRate)

        try await rig.player.schedule(from: start, to: 4)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        let samples = try render(rig, frameCount: 256)

        try #require(samples.count == 256)

        #expect(source.seekCount == 1)
        #expect(samples[0] == startFrame)
        #expect(samples[255] == startFrame + 255)
    }

    /// More than one buffer's worth, which is the whole point: the pump has to keep the queue fed
    /// across buffer boundaries without dropping or repeating a frame.
    @Test func rendersContinuouslyAcrossManyBuffers() async throws {
        let source = RampSource()
        let rig = try await makeRig(source: source, duration: 4)

        try await rig.player.schedule(from: 0, to: 4)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        // Well past `chunkFrames` (8192), so several refills have to have happened.
        let samples = try render(rig, frameCount: 40000)

        try #require(samples.count == 40000)

        // A gap or a repeat at a buffer seam shows up as a break in the ramp, wherever it is.
        let firstBreak = (1 ..< samples.count).first { samples[$0] != samples[$0 - 1] + 1 }

        #expect(firstBreak == nil, "the ramp breaks at frame \(firstBreak ?? -1) - a buffer seam dropped or repeated frames")
    }

    /// The feed must stay **bounded**, not read the file as fast as it can.
    ///
    /// This is the test that was missing, and its absence froze the app. Every other test here uses
    /// a four-second source, which the pump drains in about twenty buffers - so "keeps a second and
    /// a half queued ahead" and "reads the entire file immediately" produce byte-identical output
    /// and both pass. The bound only becomes observable on a source far longer than the queue, which
    /// is why a feature-length `.mkv` was the first thing to show it.
    ///
    /// Measured at the source rather than at the node: how far the decoder has been read is exactly
    /// the question, and it is the thing that grows without limit when the bound fails.
    @Test func readsAheadByABoundedAmountRatherThanDrainingTheSource() async throws {
        // An hour, so an unbounded pump would have to read ~160,000,000 frames before stopping.
        let source = RampSource(frames: 44100 * 3600)
        let rig = try await makeRig(source: source, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        // Nothing has been rendered yet, so the source should be no further along than the queue
        // depth: 8 buffers of 8192 frames. Generous headroom, because the point is the difference
        // between "a fixed lead" and "the whole file", not the exact figure.
        let readAhead = source.framePosition

        #expect(
            readAhead <= 8192 * 16,
            "the pump read \(readAhead) frames ahead of playback - it is draining the source, not leading it"
        )
    }

    @Test func stopEndsPlayback() async throws {
        let source = RampSource()
        let rig = try await makeRig(source: source, duration: 4)

        try await rig.player.schedule(from: 0, to: 4)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        #expect(rig.player.isPlaying)

        rig.player.stop()

        #expect(rig.player.isPlaying == false)
        #expect(rig.player.isScheduled == false)
    }

    /// Re-scheduling is how the transport seeks, so the second run must not be served the first
    /// run's queued audio.
    @Test func reschedulingDiscardsTheEarlierRun() async throws {
        let source = RampSource()
        let rig = try await makeRig(source: source, duration: 4)

        try await rig.player.schedule(from: 0, to: 4)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        _ = try render(rig, frameCount: 1024)

        rig.player.stop()

        let start: TimeInterval = 2
        let startFrame = Float(start * rig.format.sampleRate)

        try await rig.player.schedule(from: start, to: 4)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        let samples = try render(rig, frameCount: 256)

        try #require(samples.count == 256)

        #expect(samples[0] == startFrame, "the second run was served audio left over from the first")
    }

    // MARK: - Prefill

    /// The reason `schedule` is `async`.
    ///
    /// **Renders with no wait at all**, unlike every other test here - that is the whole assertion.
    /// A host calls `schedule` then `play` back to back, so if scheduling only armed a background
    /// feed the node would be started with an empty queue and the first frames out of it would be
    /// silence. Remove the prefill and this test reads zeros where the ramp should be.
    @Test func schedulingPutsAudioInTheQueueBeforeItReturns() async throws {
        let source = RampSource()
        let rig = try await makeRig(source: source, duration: 4)

        try await rig.player.schedule(from: 0, to: 4)
        try rig.player.play()

        let samples = try render(rig, frameCount: 256)

        try #require(samples.count == 256)

        #expect(samples[0] == 0, "the node was started before any audio reached it")
        #expect(samples[255] == 255)
    }

    /// A source that cannot be repositioned fails the *call*, rather than arming a run that will
    /// quietly produce nothing. Doing the seek on the caller is what buys this.
    @Test func schedulingThrowsWhenTheSourceCannotSeek() async throws {
        let source = RampSource()
        source.failsSeek = true

        let rig = try await makeRig(source: source, duration: 4)

        await #expect(throws: (any Error).self) {
            try await rig.player.schedule(from: 0, to: 4)
        }
    }

    // MARK: - Failure reporting

    /// The failure a file-backed player cannot have: decoding stops long after `schedule` returned,
    /// so there is no caller left to throw to. Without the event the run would just go silent.
    @Test func aDecodeFailureAfterSchedulingIsReported() async throws {
        let source = RampSource(frames: 44100 * 3600)

        // Past the prefill, so the failure lands in the feed task rather than in `schedule`.
        source.failsReadNumber = StreamPlayer.prefillBuffers + 1

        let rig = try await makeRig(source: source, duration: 3600)

        let reported = OSAllocatedUnfairLock(initialState: false)

        rig.player.eventHandler = { event in
            guard case .failed = event else { return }

            reported.withLock { $0 = true }
        }

        try await rig.player.schedule(from: 0, to: 3600)

        try await wait(for: reported.withLock { $0 }, timeout: 5)
    }

    /// The prefill runs on the caller, so a first packet that will not decode is thrown rather than
    /// reported - the distinction the event exists to preserve.
    @Test func aDecodeFailureDuringThePrefillIsThrown() async throws {
        let source = RampSource()
        source.failsReadNumber = 1

        let rig = try await makeRig(source: source, duration: 4)

        let reported = OSAllocatedUnfairLock(initialState: false)

        rig.player.eventHandler = { _ in reported.withLock { $0 = true } }

        await #expect(throws: (any Error).self) {
            try await rig.player.schedule(from: 0, to: 4)
        }

        #expect(reported.withLock { $0 } == false, "a failure the caller could catch was reported instead")
    }

    // MARK: - Backpressure

    /// The bug that froze the app, pinned exactly.
    ///
    /// Nothing is playing, so the node consumes nothing, so the feed must park at the queue depth
    /// and stay there. The earlier version bounded its loop on a counter the completion callbacks
    /// decremented *while it ran*, which on an hour-long source meant reading all of it into memory
    /// - 160 million frames instead of these 65,536. The count is exact rather than a ceiling
    /// because "roughly bounded" is what the broken version also looked like at four seconds.
    @Test func theFeedParksAtTheQueueDepthWhileNothingIsConsumed() async throws {
        let source = RampSource(frames: 44100 * 3600)
        let rig = try await makeRig(source: source, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)

        let depth = StreamPlayer.targetBuffersInFlight

        try await wait(for: source.readCount == depth, timeout: 5)

        // Long enough that a loop still running would be obvious.
        try await wait(sec: 0.5)

        #expect(
            source.readCount == depth,
            "the feed read \(source.readCount) chunks with a full queue - it is draining the source, not leading it"
        )
    }

    /// The other half: parking must not be stalling. Once the node takes buffers, the feed has to
    /// wake and refill - which is what the completion handler's signal is for.
    @Test func theFeedResumesWhenTheNodeConsumes() async throws {
        let source = RampSource(frames: 44100 * 3600)
        let rig = try await makeRig(source: source, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)

        let depth = StreamPlayer.targetBuffersInFlight

        try await wait(for: source.readCount == depth, timeout: 5)

        try rig.player.play()

        // Four buffers' worth, so several have to be consumed and replaced.
        _ = try render(rig, frameCount: StreamPlayer.chunkFrames * 4)

        try await wait(for: source.readCount > depth, timeout: 5)
    }

    /// Stopping has to end the feed, not leave a task decoding into a node that will never play it.
    ///
    /// One read may still begin: `stop()` does not wait, and a feed that passed its cancellation
    /// check just before it goes on to read. A second read would mean the loop missed the cancel.
    @Test func stopEndsTheFeed() async throws {
        let source = RampSource(frames: 44100 * 3600)
        let rig = try await makeRig(source: source, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)
        try rig.player.play()

        _ = try render(rig, frameCount: StreamPlayer.chunkFrames * 2)

        rig.player.stop()

        let atStop = source.readCount

        try await wait(sec: 0.5)

        #expect(source.readCount <= atStop + 1, "the feed kept decoding after stop()")
    }

    /// A read in flight when `stop()` returns still hands its buffer to the node, after the node was
    /// stopped. The next run must not play it.
    @Test func aBufferReadAcrossStopIsNotHeardOnTheNextRun() async throws {
        let source = ConcurrencyProbeSource()
        let rig = try await makeRig(source: source, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)
        try rig.player.play()

        // The prefill happens on the caller, so a call in flight now belongs to the feed task.
        try await wait(for: source.isInUse, timeout: 5)

        rig.player.stop()

        let start: TimeInterval = 60
        try await rig.player.schedule(from: start, to: 3600)
        try rig.player.play()

        // A second feed read has begun only once the first was scheduled.
        let afterPrefill = source.readCount
        try await wait(for: source.readCount >= afterPrefill + 2, timeout: 5)

        // Past the prefill, so a stale buffer queued behind it would be heard too.
        let frameCount = Int(StreamPlayer.chunkFrames) * (StreamPlayer.prefillBuffers + 1)
        let samples = try render(rig, frameCount: AVAudioFrameCount(frameCount))

        try #require(samples.count == frameCount)

        let startFrame = Float(start * rig.format.sampleRate)
        let firstWrong = samples.indices.first { samples[$0] != startFrame + Float($0) }

        #expect(
            firstWrong == nil,
            "frame \(firstWrong ?? -1) of the run played \(firstWrong.map { samples[$0] } ?? 0) - a buffer the outgoing feed read across stop() was heard"
        )
    }

    // MARK: - Looping

    /// What a loop is made of: the same range again, after what is already queued.
    ///
    /// Offline, which is the point - `at: nil` chaining needs no host time, and host time is
    /// ignored in manual rendering mode. The transport's own loop path cannot be tested here.
    @Test func repeatsTheRangeInPlace() async throws {
        let rate: Double = 44100
        let source = RampSource(sampleRate: rate, frames: AVAudioFramePosition(rate * 4))
        let rig = try await makeRig(source: source, duration: 4)

        // A range short enough that several passes fit in one render.
        let loop: TimeInterval = 0.05
        let loopFrames = Int(loop * rate)

        try await rig.player.schedule(from: 0, to: loop)
        try rig.player.enqueueRepeat()
        try rig.player.enqueueRepeat()
        try rig.player.play()

        try await waitForBuffers(rig.player)

        let samples = try render(rig, frameCount: AVAudioFrameCount(loopFrames * 3))

        try #require(samples.count == loopFrames * 3)

        // The ramp is the source frame index, so each pass must start over at 0.
        for pass in 0 ..< 3 {
            let start = pass * loopFrames

            #expect(samples[start] == 0, "pass \(pass) began at \(samples[start]) rather than 0")
            #expect(samples[start + 10] == 10, "pass \(pass) is not counting from its start")
        }
    }

    /// More passes than the feed keeps buffers in flight, so a pass that never gives its lead back
    /// runs the loop dry.
    @Test func aLongLoopNeverRunsDry() async throws {
        let rate: Double = 44100
        let source = RampSource(sampleRate: rate, frames: AVAudioFramePosition(rate * 4))
        let rig = try await makeRig(source: source, duration: 4)

        // Three buffers a pass.
        let loop: TimeInterval = 0.4
        let loopFrames = Int(loop * rate)
        let passes = StreamPlayer.targetBuffersInFlight * 2

        try await rig.player.schedule(from: 0, to: loop)
        // One more than is heard, since a seek into the next pass is what shows a pass is queued.
        for _ in 0 ..< passes { try rig.player.enqueueRepeat() }
        try rig.player.play()

        for pass in 0 ..< passes {
            try await waitUntil("pass \(pass) to be queued") { source.seekCount > pass + 1 }

            let samples = try render(rig, frameCount: AVAudioFrameCount(loopFrames))
            try #require(samples.count == loopFrames)
            #expect(samples[0] == 0 && samples[loopFrames - 1] == Float(loopFrames - 1), "pass \(pass) is not the range")
        }
    }

    /// A repeat queued after the range has drained has to restart the feed, not land on a task that
    /// already exited.
    @Test func repeatsAfterTheRangeHasDrained() async throws {
        let rate: Double = 44100
        let source = RampSource(sampleRate: rate, frames: AVAudioFramePosition(rate * 4))
        let rig = try await makeRig(source: source, duration: 4)

        let loop: TimeInterval = 0.05
        let loopFrames = Int(loop * rate)

        try await rig.player.schedule(from: 0, to: loop)
        try rig.player.play()

        // Long enough that the first pass is fully fed and the feed task has exited.
        try await wait(sec: 0.3)

        try rig.player.enqueueRepeat()

        let samples = try render(rig, frameCount: AVAudioFrameCount(loopFrames * 2))

        try #require(samples.count == loopFrames * 2)

        #expect(samples[loopFrames] == 0, "the second pass began at \(samples[loopFrames]) rather than 0")
    }

    /// A source that runs out inside the requested range ends the run rather than stalling it - a
    /// container states a segment length, not an audio track length, so a short read is ordinary.
    @Test func endsWhenTheSourceRunsOut() async throws {
        let source = RampSource(frames: 20000)
        let rig = try await makeRig(source: source, duration: 4)

        try await rig.player.schedule(from: 0, to: 4)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        let samples = try render(rig, frameCount: 30000)

        try #require(samples.count == 30000)

        // Everything the source had, then silence - not a repeat of the last buffer.
        #expect(samples[19999] == 19999)
        #expect(samples[20000] == 0)
        #expect(samples[25000] == 0)
    }

    /// A range the source cannot quite fill still loops.
    ///
    /// **Matroska rounds a segment's duration to its TimecodeScale**, so a losslessly coded track is
    /// short of the declared range by up to a millisecond - frames the range asks for and the source
    /// does not have. Owing them left the run waiting on a read that could only return nothing, so
    /// the repeat queued behind it was never reached and playback stopped at the end of the first
    /// pass. A lossy track hides this by decoding *longer* than declared, its encoder priming
    /// covering the deficit, which is why `.mkv` looping worked until FLAC and PCM arrived.
    @Test func repeatsARangeTheSourceFallsShortOf() async throws {
        let rate: Double = 44100
        let loop: TimeInterval = 0.05
        let loopFrames = Int(loop * rate)

        // Twelve frames short of the range, the deficit the 4.394s FLAC fixture has.
        let source = RampSource(sampleRate: rate, frames: AVAudioFramePosition(loopFrames - 12))
        let rig = try await makeRig(source: source, duration: loop)

        try await rig.player.schedule(from: 0, to: loop)
        try rig.player.enqueueRepeat()
        try rig.player.play()

        try await waitForBuffers(rig.player)

        let samples = try render(rig, frameCount: AVAudioFrameCount(loopFrames * 2))

        try #require(samples.count == loopFrames * 2)

        let secondPass = loopFrames - 12

        #expect(samples[secondPass] == 0, "the second pass began at \(samples[secondPass]) rather than 0")
        #expect(samples[secondPass + 10] == 10, "the second pass is not counting from its start")
        #expect(source.seekCount >= 2, "the repeat never seeked back")
    }


    // MARK: - Run teardown

    /// A repeat is per-run state, and the run it belonged to is gone.
    ///
    /// The repeat count and its frame range used to be cleared by neither `stop()` nor the next
    /// `schedule()`, so a loop queued on one run played a pass over its range once the *following*
    /// run had drained - audio from a range the caller had moved on from.
    @Test func aQueuedRepeatDoesNotSurviveStop() async throws {
        let rate: Double = 44100
        let source = RampSource(sampleRate: rate, frames: AVAudioFramePosition(rate * 8))
        let rig = try await makeRig(source: source, duration: 8)

        try await rig.player.schedule(from: 0, to: 1)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        try rig.player.enqueueRepeat(from: 0, to: 1)

        rig.player.stop()

        // A range with nothing in common with the one that was queued to repeat.
        try await rig.player.schedule(from: 4, to: 5)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        let samples = try render(rig, frameCount: AVAudioFrameCount(rate * 1.6))

        try #require(samples.count >= Int(rate * 1.2))

        #expect(samples[0] == Float(4 * rate), "the second run did not start where it was asked to")

        // Past the end of a one second range there is nothing left to play.
        let afterRange = samples[Int(rate * 1.1)]
        #expect(afterRange == 0, "the previous run's repeat played into this one, at frame \(afterRange)")
    }

    /// `schedule` arms a feed immediately, so a player that was never played still has a task
    /// decoding. Loading has to take the source back from it.
    @Test func loadingOverAnArmedRunReleasesTheOutgoingSource() async throws {
        let first = RampSource()
        let rig = try await makeRig(source: first, duration: 4)

        try await rig.player.schedule(from: 0, to: 4)
        try await wait(sec: 0.3)

        let readsAtLoad = first.readCount

        let second = RampSource()
        try await rig.player.load(source: second, url: URL(fileURLWithPath: "/tmp/second.mka"), duration: 4)

        // Consumption is what wakes a feed task that is parked on a full queue.
        try rig.player.play()
        try await wait(sec: 0.4)
        _ = try render(rig, frameCount: 8192)
        try await wait(sec: 0.4)

        #expect(first.readCount == readsAtLoad, "the outgoing source was read again after load()")
    }

    // MARK: - Single consumer

    /// What `TransportPlayer.restart()` does - `stop()` then `schedule()` against the **same**
    /// source - with a read deliberately in flight across it.
    ///
    /// `stop()` cancels the feed task and returns; cancellation is observed, so the read is still
    /// under way. The generation fence invalidates that run's *callbacks* and reaches no further, so
    /// what protects the source is `schedule` waiting for the task before it seeks. In the real
    /// source the overlapping call rebuilds the `AVAssetReader` the other thread is pulling sample
    /// buffers from, which is a crash rather than a wrong sample.
    @Test func restartingDoesNotPutASecondConsumerOnTheSource() async throws {
        let source = ConcurrencyProbeSource()
        let rig = try await makeRig(source: source, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)
        try rig.player.play()

        // The prefill happens on the caller, so a call in flight now belongs to the feed task.
        try await wait(for: source.isInUse, timeout: 5)

        rig.player.stop()
        try await rig.player.schedule(from: 0, to: 3600)

        #expect(
            source.peakConcurrentCallers == 1,
            "\(source.peakConcurrentCallers) callers were inside the source at once - the restart seeked while the outgoing feed was mid-read"
        )
    }

    /// Teardown releases the source, so a read still inside it is decoding against something its
    /// owner has let go of. Unlike the restart case there is no second *caller* to count - the
    /// question is whether the call returns while one is in flight.
    ///
    /// In the real source that read is inside `AVAssetReader.copyNextSampleBuffer()`, and what
    /// follows the release is the reader being deallocated underneath it.
    @Test func unloadDoesNotReturnWhileAReadIsInFlight() async throws {
        let source = ConcurrencyProbeSource()
        let rig = try await makeRig(source: source, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)
        try rig.player.play()

        // The prefill happens on the caller, so a call in flight now belongs to the feed task.
        try await wait(for: source.isInUse, timeout: 5)

        await rig.player.unload()

        #expect(
            source.isInUse == false,
            "unload() returned with a read still inside the source - the feed is decoding against a source its owner has released"
        )
    }

    /// `load()` replaces the source rather than releasing it, and the outgoing one is dropped the
    /// moment the new one is assigned. Same window as ``unloadDoesNotReturnWhileAReadIsInFlight``,
    /// reached by the path a file switch actually takes.
    @Test func loadDoesNotReturnWhileAReadIsInFlightOnTheOutgoingSource() async throws {
        let first = ConcurrencyProbeSource()
        let rig = try await makeRig(source: first, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)
        try rig.player.play()

        try await wait(for: first.isInUse, timeout: 5)

        let second = ConcurrencyProbeSource()
        try await rig.player.load(source: second, url: URL(fileURLWithPath: "/tmp/second.mka"), duration: 3600)

        #expect(
            first.isInUse == false,
            "load() replaced the source with a read still inside the outgoing one"
        )
    }

    /// `detachNodes()` reaches `unload()` through the `AudioEngineNode` conformance, which is the
    /// path `TransportPlayer` tears a player down by. Separate from the `unload()` probe because it
    /// is the protocol requirement that would have to change for a fix to reach here.
    @Test func detachingNodesDoesNotReturnWhileAReadIsInFlight() async throws {
        let source = ConcurrencyProbeSource()
        let rig = try await makeRig(source: source, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)
        try rig.player.play()

        try await wait(for: source.isInUse, timeout: 5)

        // `detachIONodes` requires a stopped engine, and a host tearing a graph down has stopped it
        // by this point. The feed task is not the engine's and is unaffected.
        rig.engine.stop()

        try await rig.player.detachNodes()

        #expect(
            source.isInUse == false,
            "detachNodes() tore the node down with a read still inside the source"
        )
    }

    /// A repeat queued while `schedule` is parked on its wait must not start a second feed against
    /// the source the newer run is taking.
    ///
    /// The reasoning is that `endRun` bumps the generation *before* the wait while `currentRun` is
    /// only replaced after it, so the repeat's generation check fails and it starts nothing. That is
    /// reasoning; this measures it.
    @Test func aRepeatQueuedDuringAScheduleWaitDoesNotOverlapOnTheSource() async throws {
        let source = ConcurrencyProbeSource()
        let rig = try await makeRig(source: source, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)
        try rig.player.play()

        try await wait(for: source.isInUse, timeout: 5)

        // The player rather than the rig: `Rig` holds a non-Sendable `AVAudioEngine`. Every
        // overlapping call runs on the main actor, as a host drives a player, so the calls
        // interleave only at their suspension points.
        let player = rig.player

        // Lands while the feed task is inside a read, so it parks on the wait.
        let rescheduled = Task { @MainActor in try await player.schedule(from: 10, to: 3600) }

        // Inside that wait, which is where the repeat has to be harmless.
        try await wait(sec: 0.05)
        await MainActor.run { try? player.enqueueRepeat() }

        _ = try? await rescheduled.value

        #expect(
            source.peakConcurrentCallers == 1,
            "\(source.peakConcurrentCallers) callers were inside the source at once - a repeat started a feed across the schedule wait"
        )
    }

    /// A run whose whole range fits in the prefill starts no feed task of its own, so it depends on
    /// the superseded run's state having been cleared. `isFeeding` is the one field `endRun` does not
    /// reset, and only the feed task's own trailing block clears it - which bails when the generation
    /// has moved.
    ///
    /// Independent of the schedule wait: what strands the flag is a superseded task, not a race.
    /// Measured at the source rather than at the node: taking a repeat means seeking back, so the
    /// seek count answers "did a feed start" without a rendered frame in the way. What reaches the
    /// node afterwards is a separate question, and one `AVAudioPlayerNode`'s own queue semantics
    /// make a poor instrument for this one.
    @Test func aRepeatIsTakenOnARunThatSupersededALongerOne() async throws {
        let rate: Double = 44100
        let source = RampSource(sampleRate: rate, frames: AVAudioFramePosition(rate * 8))
        let rig = try await makeRig(source: source, duration: 8)

        let loop: TimeInterval = 0.05

        // Long enough to start a feed task, which is then superseded rather than allowed to finish.
        try await rig.player.schedule(from: 0, to: 8)

        rig.player.stop()

        // Short enough to fit entirely in the prefill, so this run reaches `startFeeding` never.
        try await rig.player.schedule(from: 0, to: loop)

        try #require(source.seekCount == 2, "one seek per schedule")

        try rig.player.enqueueRepeat(from: 1, to: 1 + loop)

        // Long enough that a feed task, had one started, has taken the repeat and seeked.
        try await wait(sec: 0.5)

        #expect(
            source.seekCount == 3,
            "the repeat never seeked back - the superseded run left isFeeding set, so enqueueRepeat refused to start a feed"
        )
    }

    /// Superseding a run does not take back the audio it already queued.
    ///
    /// `schedule` ends the outgoing run and fences its callbacks, but the node keeps whatever was
    /// handed to it - only `playerNode.stop()` discards that, and `schedule` calls it only over an
    /// armed run. So a caller that re-schedules without stopping hears the prefill of a range it has
    /// moved on from, ahead of the range it asked for.
    ///
    /// `reschedulingDiscardsTheEarlierRun` does not cover this: it stops in between, which is what
    /// `TransportPlayer.restart()` happens to do.
    @Test func reschedulingWithoutStoppingDiscardsTheEarlierRunsQueuedAudio() async throws {
        let rate: Double = 44100
        let source = RampSource(sampleRate: rate, frames: AVAudioFramePosition(rate * 8))
        let rig = try await makeRig(source: source, duration: 8)

        try await rig.player.schedule(from: 0, to: 8)

        let start: TimeInterval = 4
        try await rig.player.schedule(from: start, to: 8)
        try rig.player.play()

        let samples = try render(rig, frameCount: 256)

        try #require(samples.count == 256)

        #expect(
            samples[0] == Float(start * rate),
            "the run began at frame \(samples[0]) - the superseded run's buffers are still queued in the node"
        )
    }

    /// The wait `schedule` performs is a suspension point, and a second `schedule` from the same
    /// actor can complete inside it: the actor serializes the calls but not across an `await`. The
    /// superseded call must not go on to seek a source the newer one has taken.
    @Test func concurrentSchedulesDoNotOverlapOnTheSource() async throws {
        let source = ConcurrencyProbeSource()
        let rig = try await makeRig(source: source, duration: 3600)

        try await rig.player.schedule(from: 0, to: 3600)
        try rig.player.play()

        try await wait(for: source.isInUse, timeout: 5)

        // The player rather than the rig: `Rig` holds a non-Sendable `AVAudioEngine`. Every
        // overlapping call runs on the main actor, as a host drives a player, so the calls
        // interleave only at their suspension points.
        let player = rig.player

        // Both land while the feed task is inside a read, so both have to wait it out.
        let first = Task { @MainActor in try await player.schedule(from: 0, to: 3600) }
        let second = Task { @MainActor in try await player.schedule(from: 10, to: 3600) }

        // One of them is superseded and throws; which one is the race and is not the assertion.
        _ = try? await first.value
        _ = try? await second.value

        #expect(
            source.peakConcurrentCallers == 1,
            "\(source.peakConcurrentCallers) callers were inside the source at once - a superseded schedule seeked anyway"
        )
    }

    /// The prefill's seek and reads suspend, so a second `schedule` can arrive while the first is
    /// still inside the source with no feed task yet started. It has to wait that prefill out too.
    @Test func aScheduleLandingDuringAnotherPrefillDoesNotOverlapOnTheSource() async throws {
        let source = ConcurrencyProbeSource()
        let rig = try await makeRig(source: source, duration: 3600)
        let player = rig.player

        // On the main actor, as a host drives a player, so the two interleave only where they suspend.
        let first = Task { @MainActor in try await player.schedule(from: 0, to: 3600) }

        // Nothing was scheduled before, so a call in flight is the first schedule's prefill.
        try await wait(for: source.isInUse, timeout: 5)

        let second = Task { @MainActor in try await player.schedule(from: 10, to: 3600) }

        _ = try? await first.value
        _ = try? await second.value

        #expect(
            source.peakConcurrentCallers == 1,
            "\(source.peakConcurrentCallers) callers were inside the source at once - a schedule seeked under another's prefill"
        )
    }

    /// `unload` releases the source, and a prefill is a read against it like any other.
    @Test func unloadDoesNotReturnWhileAPrefillIsInFlight() async throws {
        let source = ConcurrencyProbeSource()
        let rig = try await makeRig(source: source, duration: 3600)
        let player = rig.player

        // On the main actor, as a host drives a player, so the two interleave only where they suspend.
        let scheduled = Task { @MainActor in try await player.schedule(from: 0, to: 3600) }

        try await wait(for: source.isInUse, timeout: 5)

        await Task { @MainActor in await player.unload() }.value

        #expect(source.isInUse == false, "unload() returned with the prefill still inside the source")

        _ = try? await scheduled.value
    }

    /// A repeat queued while `schedule` awaits its prefill, after the new run is current.
    ///
    /// `aRepeatQueuedDuringAScheduleWaitDoesNotOverlapOnTheSource` covers the earlier wait, where the
    /// outgoing run is still current and the generation check rejects the repeat. Here the repeat
    /// passes that check, so it must not start a feed while the prefill is still reading.
    @Test func aRepeatQueuedDuringAPrefillDoesNotOverlapOnTheSource() async throws {
        let source = ConcurrencyProbeSource()
        let rig = try await makeRig(source: source, duration: 3600)
        let player = rig.player

        try await player.schedule(from: 0, to: 3600)
        try player.play()

        try await wait(for: source.isInUse, timeout: 5)

        let outgoing = try #require(await MainActor.run { player.currentRun?.generation })

        // On the main actor, as a host drives a player, so the calls interleave only where they suspend.
        let rescheduled = Task { @MainActor in try await player.schedule(from: 10, to: 3600) }

        // The new run is current once `schedule` is past its wait, and then it suspends on the prefill.
        var isPrefilling = false
        for _ in 0 ..< 1000 where !isPrefilling {
            isPrefilling = await MainActor.run { player.currentRun.map { $0.generation != outgoing } ?? false }
            if !isPrefilling { try await Task.sleep(for: .milliseconds(5)) }
        }

        try #require(isPrefilling, "the second schedule never replaced the run")

        await MainActor.run { try? player.enqueueRepeat() }

        _ = try? await rescheduled.value

        let peak = source.peakConcurrentCallers

        await Task { @MainActor in await player.unload() }.value

        #expect(peak == 1, "\(peak) callers were inside the source at once - a repeat started a feed during the prefill")
    }

    /// A run scheduled over an armed one, without a `stop()` between, plays from its own start.
    ///
    /// `reschedulingWithoutStoppingDiscardsTheEarlierRunsQueuedAudio` schedules twice before any
    /// play; here the first run is playing when the second is scheduled and played.
    @Test func reschedulingOverAPlayingRunStartsAtTheNewRunsStart() async throws {
        let rate: Double = 44100
        let source = RampSource(sampleRate: rate, frames: AVAudioFramePosition(rate * 8))
        let rig = try await makeRig(source: source, duration: 8)

        try await rig.player.schedule(from: 0, to: 8)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        _ = try render(rig, frameCount: 1024)

        let start: TimeInterval = 4
        try await rig.player.schedule(from: start, to: 8)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        let samples = try render(rig, frameCount: 256)

        try #require(samples.count == 256)

        #expect(
            samples[0] == Float(start * rate),
            "the run began at frame \(samples[0]), \(samples[0] - Float(start * rate)) frames past its start - play(at:) discarded the prefill"
        )
    }

    /// A repeat queued during the prefill of a run the prefill holds whole is still taken.
    ///
    /// The prefill leaves nothing for a feed, so `schedule` must start one for the repeat itself.
    @Test func aRepeatQueuedDuringAPrefillThatHoldsTheWholeRangeIsTaken() async throws {
        let source = ConcurrencyProbeSource()
        let rig = try await makeRig(source: source, duration: 3600)
        let player = rig.player

        // One and a half chunks, so the two prefill reads take the whole range.
        let end = Double(StreamPlayer.chunkFrames) * 1.5 / source.processingFormat.sampleRate

        let scheduled = Task { @MainActor in try await player.schedule(from: 0, to: end) }

        // No run came before, so the source is in use only by this prefill.
        try await wait(for: source.isInUse, timeout: 5)

        try await MainActor.run { try player.enqueueRepeat() }

        try await scheduled.value

        try await wait(for: source.readCount > StreamPlayer.prefillBuffers, timeout: 5)

        await Task { @MainActor in await player.unload() }.value
    }

    /// A run scheduled over a playing one and stopped before it plays leaves nothing in the node.
    ///
    /// `schedule` supersedes the playing run itself, so `stop()` finds the player unarmed with the
    /// new run's prefill still queued.
    @Test func aRunStoppedBeforeItPlaysIsNotHeardOnTheNextRun() async throws {
        let rate: Double = 44100
        let source = RampSource(sampleRate: rate, frames: AVAudioFramePosition(rate * 8))
        let rig = try await makeRig(source: source, duration: 8)

        try await rig.player.schedule(from: 0, to: 8)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        _ = try render(rig, frameCount: 1024)

        try await rig.player.schedule(from: 2, to: 8)
        rig.player.stop()

        let start: TimeInterval = 6
        try await rig.player.schedule(from: start, to: 8)
        try rig.player.play()

        try await waitForBuffers(rig.player)

        let samples = try render(rig, frameCount: 256)

        try #require(samples.count == 256)

        #expect(samples[0] == Float(start * rate), "the run began at frame \(samples[0]) - the stopped run's buffers were still queued")
    }
}
