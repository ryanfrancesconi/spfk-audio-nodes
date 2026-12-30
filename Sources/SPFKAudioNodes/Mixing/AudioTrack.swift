// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-nodes

import AVFoundation
import SPFKAUHost
import SPFKBase

/// A track containing a mixer input, channel gain output, and an effects chain.
///
/// Isolated to `@MainActor` - all access originates from `@MainActor AudioWorkspace`.
/// Its `AudioEngineNode` conformance is too, so a cast to that protocol off the main actor fails.
@MainActor
public final class AudioTrack {
    /// input
    public let mixer: MixerWrapper

    /// output
    public let channelGain: ChannelGain
    
    public var gain: AUValue {
        get { channelGain.gain }
        set { channelGain.gain = newValue }
    }

    /// effects
    public private(set) lazy var audioUnitChain: AudioUnitChain = .init(delegate: self, hostAUState: hostAUState)

    /// The host transport the effects chain gives each Audio Unit it inserts.
    public let hostAUState: HostAUState?

    public weak var delegate: AudioTrackDelegate?

    public init(delegate: AudioTrackDelegate?, hostAUState: HostAUState? = nil) async throws {
        self.delegate = delegate
        self.hostAUState = hostAUState

        mixer = MixerWrapper()
        channelGain = try await ChannelGain()

        try await audioUnitChain.updateIO(input: mixer.avAudioNode, output: channelGain.avAudioNode)
    }
}

extension AudioTrack: AudioUnitChainDelegate {
    public func connectAndAttach(_ node1: AVAudioNode, to node2: AVAudioNode, format: AVAudioFormat?) async throws {
        try await delegate?.connectAndAttach(node1, to: node2, format: format)
    }

    /// Forwarded with the connections, so it runs where the delegate makes them; with no delegate,
    /// on the main actor here.
    public func performGraphWork(_ work: @Sendable () throws -> Void) async throws {
        if let delegate {
            try await delegate.performGraphWork(work)
        } else {
            try work()
        }
    }

    public func audioUnitChain(_ audioUnitChain: AudioUnitChain, event: AudioUnitChainEvent) async {
        await delegate?.audioUnitChain(audioUnitChain, event: event)
    }
}

extension AudioTrack: @MainActor AudioEngineNode {
    public var inputNode: AVAudioNode? { mixer.avAudioNode }
    public var outputNode: AVAudioNode? { channelGain.avAudioNode }
}

public protocol AudioTrackDelegate: AnyObject, AudioUnitChainDelegate {}
