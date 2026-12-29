// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-nodes

#include "TimePitchDSP.hpp"
#include <cmath>
#include <unistd.h>

double timePitchDSPHoldStartUntilSampleTime(DSPRef pDSP, double sampleTime) {
    return static_cast<TimePitchDSP *>(pDSP)->holdStartUntilSampleTime(sampleTime);
}

void timePitchDSPHoldStartUntilHostTime(DSPRef pDSP, uint64_t hostTime) {
    static_cast<TimePitchDSP *>(pDSP)->holdStartUntilHostTime(hostTime);
}

void TimePitchDSP::hold(HoldKind kind, double sampleTime, uint64_t hostTime) {
    holdSequence.fetch_add(1, std::memory_order_acq_rel);
    holdKind.store(kind, std::memory_order_relaxed);
    holdSampleTime.store(sampleTime, std::memory_order_relaxed);
    holdHostTime.store(hostTime, std::memory_order_relaxed);
    holdSequence.fetch_add(1, std::memory_order_release);
}

// Held frames are pulled 1:1, so the upstream runs on from the last block in step with the output.
double TimePitchDSP::holdStartUntilSampleTime(double sampleTime) {
    const double outputTime = publishedOutputTime.load(std::memory_order_acquire);
    const double start = std::max(std::round(sampleTime), outputTime);
    hold(HoldSample, start, 0);
    return publishedInputTime.load(std::memory_order_relaxed) + (start - outputTime);
}

// A player started inside a cycle that began before the hold binds its host time to an upstream
// that cycle still pulls at the rate, and starts late by the difference.
void TimePitchDSP::holdStartUntilHostTime(uint64_t hostTime) {
    hold(HoldHost, 0, hostTime);
    waitForCycleUnderWay();
}

// Bounded, so that a stalled device delays a start rather than hanging its caller.
void TimePitchDSP::waitForCycleUnderWay() const {
    constexpr useconds_t kPollMicroseconds = 50;
    constexpr int kMaximumPolls = 200;

    std::atomic_thread_fence(std::memory_order_seq_cst);
    const uint64_t cycle = cycleSequence.load(std::memory_order_acquire);
    if (!(cycle & 1)) return;

    for (int i = 0; i < kMaximumPolls && cycleSequence.load(std::memory_order_acquire) == cycle; ++i) {
        usleep(kPollMicroseconds);
    }
}

std::optional<AUAudioFrameCount> TimePitchDSP::framesHeld(const AudioTimeStamp *timestamp, AUAudioFrameCount frameCount) {
    const uint64_t sequence = holdSequence.load(std::memory_order_acquire);
    if (sequence == releasedHold) return std::nullopt;
    if (sequence & 1) return frameCount;

    const int kind = holdKind.load(std::memory_order_relaxed);
    double start = holdSampleTime.load(std::memory_order_relaxed);
    const uint64_t hostTime = holdHostTime.load(std::memory_order_relaxed);
    std::atomic_thread_fence(std::memory_order_acquire);
    if (holdSequence.load(std::memory_order_relaxed) != sequence) return frameCount;

    if (kind == HoldHost) {
        if (!(timestamp->mFlags & kAudioTimeStampHostTimeValid)) return frameCount;
        start = timestamp->mSampleTime + (double(hostTime) - double(timestamp->mHostTime)) / hostTicksPerSecond * sampleRate;
    }

    const double into = std::max(0.0, std::round(start - timestamp->mSampleTime));
    if (into >= frameCount) return frameCount;

    releasedHold = sequence;
    return AUAudioFrameCount(into);
}
