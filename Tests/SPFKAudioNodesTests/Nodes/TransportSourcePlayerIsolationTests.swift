// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-nodes

import AVFoundation
import Foundation
import os
import SPFKAudioBase
import SPFKBase
import SPFKTesting
import Testing

@testable import SPFKAudioNodes

/// Silence, in as many frames as asked for.
private final class SilentSource: @unchecked Sendable, SeekablePCMSource {
    let processingFormat: AVAudioFormat
    let totalFrameCount: AVAudioFramePosition

    private(set) var framePosition: AVAudioFramePosition = 0

    init(format: AVAudioFormat, frames: AVAudioFramePosition) {
        processingFormat = format
        totalFrameCount = frames
    }

    func seek(toFrame frame: AVAudioFramePosition) throws {
        framePosition = max(0, min(frame, totalFrameCount))
    }

    func readNextChunk(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws -> AVAudioFrameCount {
        let written = min(frameCount, AVAudioFrameCount(max(0, totalFrameCount - framePosition)))
        buffer.frameLength = written
        framePosition += AVAudioFramePosition(written)
        return written
    }
}

/// Records which thread `schedule` and `unload` run on, through members their bodies touch:
/// `sampleRate` before the first suspension, `currentRun` after it.
private final class RecordingStreamPlayer: StreamPlayer, @unchecked Sendable {
    let mainThreadReads = OSAllocatedUnfairLock(initialState: [Bool]())

    override var sampleRate: Double? {
        mainThreadReads.withLock { $0.append(Thread.isMainThread) }
        return super.sampleRate
    }

    override var currentRun: Run? {
        didSet { mainThreadReads.withLock { $0.append(Thread.isMainThread) } }
    }
}

private final class RecordingFilePlayer: FilePlayer, @unchecked Sendable {
    let mainThreadReads = OSAllocatedUnfairLock(initialState: [Bool]())

    override var duration: TimeInterval? {
        mainThreadReads.withLock { $0.append(Thread.isMainThread) }
        return super.duration
    }

    override func unload() {
        mainThreadReads.withLock { $0.append(Thread.isMainThread) }
        super.unload()
    }
}

/// A `@MainActor` host driving either player through the protocol, as `TransportPlayer` does, has
/// to have the player's body run on the main actor too, or it races the host's own reads.
@Suite(.tags(.engine), .serialized)
@MainActor
struct TransportSourcePlayerIsolationTests {
    private static let sampleRate: Double = 44100

    private func attach(_ player: any TransportSourcePlayer, to engine: AVAudioEngine, format: AVAudioFormat) throws {
        guard let node = player.outputNode else {
            throw NSError(description: "player has no node")
        }

        engine.attach(node)
        engine.connect(node, to: engine.outputNode, format: format)
    }

    private func drive(_ player: any TransportSourcePlayer) async throws {
        try await player.schedule(from: nil, to: nil, when: 0, hostTime: nil, onComplete: nil)
        await player.unload()
    }

    @Test func streamPlayerRunsOnTheCallersActor() async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1))
        let engine = AVAudioEngine()
        let player = RecordingStreamPlayer()

        try attach(player, to: engine, format: format)
        try await player.load(
            source: SilentSource(format: format, frames: AVAudioFramePosition(Self.sampleRate)),
            url: URL(fileURLWithPath: "/tmp/silence.mka"),
            duration: 1
        )
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        defer { engine.stop() }

        player.mainThreadReads.withLock { $0.removeAll() }

        try await drive(player)

        let reads = player.mainThreadReads.withLock { $0 }
        #expect(reads.isEmpty == false)
        #expect(reads.allSatisfy { $0 })
    }

    @Test func filePlayerRunsOnTheCallersActor() async throws {
        let url = try FilePlayerTestSupport.makeStepFile(seconds: 1)
        defer { try? FileManager.default.removeItem(at: url) }

        let player = RecordingFilePlayer()
        try player.load(url: url)

        let format = try #require(player.processingFormat)
        let engine = AVAudioEngine()

        try attach(player, to: engine, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        defer { engine.stop() }

        player.mainThreadReads.withLock { $0.removeAll() }

        try await drive(player)

        let reads = player.mainThreadReads.withLock { $0 }
        #expect(reads.isEmpty == false)
        #expect(reads.allSatisfy { $0 })
    }
}
