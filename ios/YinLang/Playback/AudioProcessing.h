#pragma once
#include "AudioDSP.h"
typedef struct YLAdvanced YLAdvanced;
void YLConfigureGraphic(bool enabled, const float gains[10]);
YLAdvanced *YLCreateAdvanced(double rate, unsigned channels);
void YLDestroyAdvanced(YLAdvanced *state);
void YLSetAdvancedWaveformSource(YLAdvanced *state, uint64_t source);
void YLApplyAdvanced(YLAdvanced *state, float *left, float *right, size_t frames, size_t stride);
void YLAnalyseAdvanced(YLAdvanced *state, const float *left, const float *right, size_t frames, size_t stride, double seconds);
