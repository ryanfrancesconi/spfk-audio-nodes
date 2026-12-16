// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-nodes

#pragma once

#import <AudioToolbox/AudioToolbox.h>
#include <stdarg.h>

CF_EXTERN_C_BEGIN

/* visible to swift */

/// Pointer to an instance of a DSPBase subclass
typedef struct DSPBase *DSPRef;

/// Creates the DSP for an AU `componentSubType`, or returns NULL for one with no DSP.
DSPRef dspCreate(OSType code);

AUInternalRenderBlock dspInternalRenderBlock(DSPRef pDSP);

size_t dspInputBusCount(DSPRef pDSP);

bool dspCanProcessInPlace(DSPRef pDSP);

void dspSetBuffer(DSPRef pDSP, AudioBufferList *buffer, size_t busIndex);

void dspAllocateRenderResources(DSPRef pDSP, uint32_t channelCount, double sampleRate, uint32_t maximumFrames);
void dspDeallocateRenderResources(DSPRef pDSP);

void dspReset(DSPRef pDSP);

void dspSetParameterValue(DSPRef pDSP, AUParameterAddress address, AUValue value);
AUValue dspParameterValue(DSPRef pDSP, AUParameterAddress address);

void dspSetBypassed(DSPRef pDSP, bool bypassed);
bool dspIsBypassed(DSPRef pDSP);

double dspLatencySeconds(DSPRef pDSP);

void dspDestroy(DSPRef pDSP);

CF_EXTERN_C_END
