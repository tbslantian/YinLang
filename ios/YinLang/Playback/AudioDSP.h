#pragma once
#include <stddef.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct { int32_t type; double frequency, gain, q; bool enabled; } YLFilterBand;
typedef struct YLDSP YLDSP;
typedef struct { double sampleRate; unsigned channels; } YLPCMFormat;
typedef struct { uint64_t frames; double renderedUntil; } YLRenderState;
void YLSetEffects(bool enabled, const float gains[10], float wet, float pitch, float surround);
void YLSetEnvironment(float dry, float roomScale, float feedback);
void YLSetParametric(bool parametric, const YLFilterBand *bands, size_t count, float preamp, float replayGain, bool peakProtection);
void YLSetSpatial(float speed, float distance);
YLDSP *YLCreateDSP(double rate, unsigned channels);
void YLDestroyDSP(YLDSP *state);
void YLProcessDSP(YLDSP *state, float *left, float *right, size_t frames, size_t stride);
void YLProcessDSPAtTime(YLDSP *state, float *left, float *right, size_t frames, size_t stride, double seconds);
double YLResponseDB(double frequency, double rate);
float YLReadGainReduction(void);
void YLResetWaveform(void);
uint64_t YLNewWaveformSource(void);
void YLSelectWaveformSource(uint64_t source);
void YLSetDSPWaveformSource(YLDSP *state, uint64_t source);
bool YLReadWaveform(double seconds, float levels[41], float *pulse);
YLPCMFormat YLReadPCMFormat(void);
YLRenderState YLReadRenderState(void);
bool YLReadOscilloscope(double seconds, float samples[97]);
