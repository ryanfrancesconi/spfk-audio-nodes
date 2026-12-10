// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-nodes

import AVFoundation
import SPFKAUHost
import SPFKBase

/// A track containing a mixer input, channel gain output, and an effects chain.
///
/// Isolated to `@MainActor` - all access originates from `@MainActor AudioWorkspace`.
/// Protocol conformances to `AudioUnitChainDelegate` and `AudioEngineNode` use
/// `@preconcurrency` because those protocols aren't `@MainActor`-qualified and
/// delegate callbacks arrive from the `AudioUnitChain` actor. `AVAudioNode`
/// parameters crossing isolation boundaries use `nonisolated(unsafe)` bindings.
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
    public private(set) lazy var audioUnitChain: AudioUnitChain = .init(delegate: self)

    /// Host AU state forwarded to the effects chain after each insert or un-bypass.
    /// Set by the workspace coordinator after creation.
    public var hostAUState: HostAUState?

    public weak var delegate: AudioTrackDelegate?

    public init(delegate: AudioTrackDelegate?) async throws {
        self.delegate = delegate

        mixer = MixerWrapper()
        channelGain = try await ChannelGain()

        try await audioUnitChain.updateIO(input: mixer.avAudioNode, output: channelGain.avAudioNode)
    }
}

extension AudioTrack: @preconcurrency AudioUnitChainDelegate {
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
        switch event {
        case .didInsert, .didBypass(_, isBypassed: false):
            if let hostAUState {
                let data = await audioUnitChain.data
                await data.update(hostAUState: hostAUState)
            }
        default:
            break
        }
        await delegate?.audioUnitChain(audioUnitChain, event: event)
    }

    public var availableAudioUnitComponents: [AVAudioUnitComponent]? {
        guard let delegate else {
            assertionFailure("delegate is nil")
            return []
        }

        return delegate.availableAudioUnitComponents
    }

    public var audioUnitManufacturerCollection: [AudioUnitManufacturerCollection] {
        guard let delegate else {
            assertionFailure("delegate is nil")
            return []
        }

        return delegate.audioUnitManufacturerCollection
    }
}

extension AudioTrack: @preconcurrency AudioEngineNode {
    public var inputNode: AVAudioNode? { mixer.avAudioNode }
    public var outputNode: AVAudioNode? { channelGain.avAudioNode }
}

public protocol AudioTrackDelegate: AnyObject, AudioUnitChainDelegate {}
