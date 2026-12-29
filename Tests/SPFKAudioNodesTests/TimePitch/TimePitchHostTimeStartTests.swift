// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-nodes

import AVFoundation
import Foundation
import SPFKBaseTesting
import os
import SPFKAudioBase
import SPFKBase
import SPFKTesting
import Testing

@testable import SPFKAudioNodes

/// The transport's real-time start: the node held until its latency before a future host time H,
/// and the player started at the release, after the node has been pulling at the rate. Source p
/// must be heard at H + p / r. Runs on the output device, silenced after the node.
@Suite(.tags(.hardware, .engine), .serialized)
final class TimePitchHostTimeStartTests: TestCaseModel {
    private struct Capture: Sendable {
        var blocks: [(hostTime: UInt64, samples: [Float])] = []
        var playedBackHostTime: UInt64?
    }

    /// The control: the node bypassed and the player started on its own host time, which the
    /// transport relies on landing to the frame. Whatever this reports is the measurement's own offset.
    @Test func bypassedControl() async throws {
        try await measure(rate: 1, held: false, bypassed: true)
    }

    @Test(arguments: [(0.5, false), (1, false), (2, false), (1, true)] as [(Double, Bool)])
    func heldStartLandsAtItsTime(rate: Double, bypassed: Bool) async throws {
        try await measure(rate: rate, held: true, bypassed: bypassed)
    }

    /// The reference for an overload: a player with no node in its path skips what the device missed.
    @Test func playerAloneStaysOnTimeAcrossAnOverload() async throws {
        try await measure(rate: 1, held: false, bypassed: true, overload: true, inPath: false)
    }

    @Test(arguments: [(0.5, false), (1, false), (2, false), (1, true)] as [(Double, Bool)])
    func heldStartStaysOnTimeAcrossAnOverload(rate: Double, bypassed: Bool) async throws {
        try await measure(rate: rate, held: true, bypassed: bypassed, overload: true)
    }

    /// The hold and the player's start both asked for while a render cycle is under way, which the
    /// node pulls at the rate, having begun before the hold.
    @Test(arguments: [0.5, 2] as [Double])
    func aStartAskedForDuringARenderCycleLandsAtItsTime(rate: Double) async throws {
        let engine = AVAudioEngine()
        let sampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let player = AVAudioPlayerNode()
        let mixer = AVAudioMixerNode()
        let timePitch = try await TimePitch()
        timePitch.rate = AUValue(rate)

        for node in [player, mixer, timePitch.avAudioNode] { engine.attach(node) }
        engine.connect(player, to: mixer, format: format)
        engine.connect(mixer, to: timePitch.avAudioNode, format: format)
        engine.connect(timePitch.avAudioNode, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0

        let onset = Locked<UInt64?>(nil)
        timePitch.avAudioNode.installTap(onBus: 0, bufferSize: 512, format: format) { buffer, time in
            guard let data = buffer.floatChannelData?[0],
                  let frame = (0 ..< Int(buffer.frameLength)).first(where: { abs(data[$0]) > 0.3 }) else { return }
            let hostTime = time.hostTime + AVAudioTime.hostTime(forSeconds: Double(frame) / sampleRate)
            onset.withLock { $0 = $0 ?? hostTime }
        }

        // Holds one cycle for 4 ms inside the node's pull, before the player is reached.
        let gate = OSAllocatedUnfairLock(initialState: (isArmed: false, isInside: false))
        let token = mixer.auAudioUnit.token { flags, _, _, _ in
            guard flags.contains(.unitRenderAction_PreRender) else { return }
            let holds = gate.withLock { state in
                guard state.isArmed else { return false }
                state = (isArmed: false, isInside: true)
                return true
            }
            if holds { usleep(4000) }
        }

        try engine.start()
        defer {
            mixer.auAudioUnit.removeRenderObserver(token)
            timePitch.avAudioNode.removeTap(onBus: 0)
            engine.stop()
        }
        try await Task.sleep(for: .milliseconds(150))

        let click = Int(sampleRate / 10)
        let input = try TimePitchRig.makeClicks(frames: 3 * click, every: 3 * click, first: click, sampleRate: sampleRate)
        player.enqueue(input)

        let latency = AVAudioTime.hostTime(forSeconds: timePitch.latency(atRate: rate))
        gate.withLock { $0.isArmed = true }
        let deadline = ContinuousClock.now + .seconds(1)
        while !gate.withLock({ $0.isInside }), ContinuousClock.now < deadline { usleep(20) }
        try #require(gate.withLock { $0.isInside })

        let release = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.08)
        timePitch.holdStart(untilHostTime: release)
        player.play(at: AVAudioTime(hostTime: release))

        try await waitUntil("the click is heard") { onset.value != nil }
        let heard = AVAudioTime.seconds(forHostTime: try #require(onset.value))
        let expected = AVAudioTime.seconds(forHostTime: release + latency) + Double(click) / sampleRate / rate
        #expect(abs(heard - expected) * 1000 < 0.2)
    }

    private func measure(rate: Double, held: Bool, bypassed: Bool, overload: Bool = false, inPath: Bool = true) async throws {
        let engine = AVAudioEngine()
        let sampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let player = AVAudioPlayerNode()
        let mixer = AVAudioMixerNode()
        let timePitch = try await TimePitch()
        timePitch.rate = AUValue(rate)
        timePitch.isBypassed = bypassed

        engine.attach(player)
        engine.attach(mixer)
        engine.connect(player, to: mixer, format: format)
        let tapped: AVAudioNode = inPath ? timePitch.avAudioNode : mixer
        if inPath {
            engine.attach(timePitch.avAudioNode)
            engine.connect(mixer, to: timePitch.avAudioNode, format: format)
        }
        engine.connect(tapped, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0

        let capture = Locked(Capture())
        tapped.installTap(onBus: 0, bufferSize: 512, format: format) { buffer, time in
            guard time.isHostTimeValid, let data = buffer.floatChannelData else { return }
            let samples = Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
            capture.withLock { $0.blocks.append((time.hostTime, samples)) }
        }

        // Blocks one render cycle at or after `hostTime`, so the device skips the frames it missed.
        // 30 ms is more than two 512-frame cycles at 44.1 kHz.
        let stall = OSAllocatedUnfairLock(initialState: (hostTime: UInt64.max, hasStalled: false))
        let stallToken = engine.mainMixerNode.auAudioUnit.token { flags, timestamp, _, _ in
            guard flags.contains(.unitRenderAction_PostRender) else { return }
            let hostTime = timestamp.pointee.mHostTime
            let stalls = stall.withLock { state in
                guard !state.hasStalled, hostTime >= state.hostTime else { return false }
                state.hasStalled = true
                return true
            }
            if stalls { usleep(30000) }
        }

        try engine.start()
        defer {
            engine.mainMixerNode.auAudioUnit.removeRenderObserver(stallToken)
            tapped.removeTap(onBus: 0)
            engine.stop()
        }

        // The node pulls at the rate for a while before anything plays.
        try await Task.sleep(for: .milliseconds(500))

        let spacing = Int(sampleRate / 2)
        let passFrames = 3 * Int(sampleRate)
        let input = try TimePitchRig.makeClicks(frames: passFrames, every: spacing, first: spacing / 2)
        let rebuilt = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: input.frameLength))
        rebuilt.frameLength = input.frameLength
        for c in 0 ..< 2 { rebuilt.floatChannelData?[c].update(from: input.floatChannelData![c], count: Int(input.frameLength)) }

        let latency = bypassed ? 0 : timePitch.latency(atRate: rate)
        let heardRate = bypassed ? 1 : rate
        let heardHostTime = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.1 + latency)
        let releaseHostTime = heardHostTime - AVAudioTime.hostTime(forSeconds: latency)
        player.scheduleBuffer(rebuilt, at: AVAudioTime(sampleTime: 0, atRate: sampleRate), completionCallbackType: .dataPlayedBack) { _ in
            let now = mach_absolute_time()
            capture.withLock { $0.playedBackHostTime = now }
        }
        // Between the first click and the second.
        if overload {
            let stallAt = heardHostTime + AVAudioTime.hostTime(forSeconds: 0.4 / heardRate)
            stall.withLock { $0.hostTime = stallAt }
        }
        if held { timePitch.holdStart(untilHostTime: releaseHostTime) }
        player.play(at: AVAudioTime(hostTime: releaseHostTime))

        try await Task.sleep(for: .seconds(0.9 + latency + 3.2 / heardRate))

        let blocks = capture.value.blocks
        var landings: [Double] = []
        for click in stride(from: spacing / 2, to: passFrames, by: spacing) {
            let expected = AVAudioTime.seconds(forHostTime: heardHostTime) + Double(click) / sampleRate / heardRate
            var bestTime = 0.0, bestValue: Float = 0
            for block in blocks {
                let blockStart = AVAudioTime.seconds(forHostTime: block.hostTime)
                for (i, value) in block.samples.enumerated() where abs(value) > bestValue {
                    let time = blockStart + Double(i) / sampleRate
                    if abs(time - expected) < 0.2 {
                        bestValue = abs(value)
                        bestTime = time
                    }
                }
            }
            if bestValue > 0.05 { landings.append((bestTime - expected) * 1000) }
        }

        reportTimePitch(
            "host time start \(rate)x, held \(held), bypassed \(bypassed)\(overload ? ", overload" : "")\(inPath ? "" : ", player alone"), at \(sampleRate) Hz",
            "\(landings.count) clicks, deviations ms \(landings.map { String(format: "%.3f", $0) })"
        )
        // When the transport's completion fires, against when the pass's last frame is heard. A report.
        let lastHeard = AVAudioTime.seconds(forHostTime: heardHostTime) + Double(passFrames - 1) / sampleRate / heardRate
        let playedBack = capture.value.playedBackHostTime
        if overload { #expect(stall.withLock { $0.hasStalled }) }
        if overload, inPath { #expect(timePitch.outputFramesSkipped > 0) }
        reportTimePitch(
            "dataPlayedBack \(rate)x, held \(held), bypassed \(bypassed)",
            playedBack.map { String(format: "fired %.1f ms after the last frame was heard", (AVAudioTime.seconds(forHostTime: $0) - lastHeard) * 1000) } ?? "never fired"
        )

        #expect(landings.count == 6)
        #expect(abs(landings.first ?? .infinity) < 0.1)
        // Tap host times drift from the device clock by about 15 ppm, in the control too.
        #expect(landings.allSatisfy { abs($0) < 0.2 })
    }
}
