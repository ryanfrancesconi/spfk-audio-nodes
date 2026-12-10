# SPFKAudioNodes

[![Version](https://img.shields.io/github/v/tag/ryanfrancesconi/spfk-audio-nodes)](https://github.com/ryanfrancesconi/spfk-audio-nodes/tags)
[![Swift](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fryanfrancesconi%2Fspfk-audio-nodes%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/ryanfrancesconi/spfk-audio-nodes)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fryanfrancesconi%2Fspfk-audio-nodes%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/ryanfrancesconi/spfk-audio-nodes)

Custom audio units, players and mixing nodes for `AVAudioEngine`. Nothing here owns an engine. Each
piece is a node, or a small group of nodes, for the host to attach and connect.

## Features

- `ChannelGain`: stereo gain and channel operations
- `TimePitch`: time stretch and pitch shift
- `FilePlayer` and `StreamPlayer` for sample-accurate playback of a file or a decoded stream
- `Metronome`
- `AudioTrack`: a mixer track with an effects chain
- Sample-accurate parameter automation (`NodeAutomation`)
- `EngineRenderer`: offline rendering in manual rendering mode

## Concurrency

Swift 6 language mode with strict concurrency checking. `AudioTrack` is `@MainActor`;
`EngineRenderer` is an actor, and a cancelled render deletes its partial file and throws
`CancellationError`. `FilePlayer` and `StreamPlayer` are `@unchecked Sendable` on the condition that
one actor drives a player at a time; `StreamPlayer`'s async members (`schedule`, `load`, `unload()`,
`detachNodes()`) run on that actor, and `onComplete` handlers arrive on AVFoundation's callback
thread. `StreamPlayer` decodes in a single feed task off that actor, ahead of the render thread.
`stop()` returns without waiting for a decode in flight; `schedule`, `load` and `unload()` await it,
so a host tearing down a graph awaits `unload()` first. The `Metronome` render block takes only a
brief unfair lock and does not allocate, so its properties may be set from any thread.

## Notes

- `StreamPlayer` scheduling is `async`. Starting the node before scheduling completes plays an empty
  queue.
- `NodeAutomation.publish` replaces the node's whole automation, so publish every automated
  parameter together.

## About

[Spongefork](https://spongefork.com) is a small software studio in Portland, Oregon. Founded in [1999](https://spongefork.com/history/) by musician and developer [Ryan Francesconi](https://ryanfrancesconi.com/), Spongefork began as a live audio improvisation instrument of the same name. From 2026, it returns as a home for media tools and experiments for anyone curating collections of sound, photos or video. Alongside the apps, Spongefork shares open source components on [GitHub](https://github.com/ryanfrancesconi).
