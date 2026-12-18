// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-nodes

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKAudioNodesC
import SPFKBase
import SPFKBaseTesting
import SPFKTesting
import Testing

@testable import SPFKAudioNodes

/// Gain parameters set from one thread while another allocates, renders and frees the node's
/// render resources. Run under Thread Sanitizer, this is the race check for the DSP's parameter path.
@Suite(.tags(.engine), .serialized)
final class ChannelGainParameterThreadTests: TestCaseModel {
    private let blockSize: AVAudioFrameCount = 512

    @Test func gainSetDuringAllocationCyclesRendersTheLastValueSet() async throws {
        let input = try GainRenderHarness.makeDC(frames: blockSize)
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let channelGain = try await ChannelGain()

        engine.attach(player)
        engine.attach(channelGain.avAudioNode)
        engine.connect(player, to: channelGain.avAudioNode, format: input.format)
        engine.connect(channelGain.avAudioNode, to: engine.outputNode, format: input.format)
        try engine.enableManualRenderingMode(.offline, format: input.format, maximumFrameCount: blockSize)

        let dsp = try #require((channelGain.avAudioNode.auAudioUnit as? SPFKAudioUnit)?.dsp)
        // The DSP handle crosses to the setter as its bit pattern; the parameter tree's observer
        // makes this same call on whichever thread sets the value.
        let dspBits = UInt(bitPattern: dsp)
        let address = ChannelGainParameter.leftGain.rawValue

        let setter = Task.detached {
            guard let dsp = DSPRef(bitPattern: dspBits) else { return }
            for index in 0 ..< 20000 {
                dspSetParameterValue(dsp, address, index.isMultiple(of: 2) ? 0.25 : 0.75)
            }
        }

        let block = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: blockSize))

        for _ in 0 ..< 200 {
            try engine.start()
            player.enqueue(input)
            player.play()
            for _ in 0 ..< 2 {
                try #require(try engine.renderOffline(blockSize, to: block) == .success)
            }
            player.stop()
            engine.stop()
        }

        await setter.value

        channelGain.leftGain = 0.5

        try engine.start()
        defer { engine.stop() }
        player.enqueue(input)
        player.play()
        try #require(try engine.renderOffline(blockSize, to: block) == .success)

        let output = GainRenderHarness.channels(block)
        #expect(output[0].allSatisfy { $0 == 0.5 })
        #expect(output[1].allSatisfy { $0 == 1 })
    }
}
