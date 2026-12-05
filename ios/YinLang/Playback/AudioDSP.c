#include "AudioDSP.h"
#include "AudioProcessing.h"
#include <math.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <string.h>

#define DELAY 131072
#define MASK (DELAY - 1)
static _Atomic bool active = false;
static _Atomic float reverbWet, pitchSemitones, stereoWidth, orbitSpeed=25, orbitDistance=5;
static _Atomic float reverbDry=1, roomScale=1, roomFeedback=.67;
struct YLDSP { double rate,phase,orbit; unsigned channels,write; YLAdvanced *advanced; float *delay[2],*reverb[2]; };

void YLSetEffects(bool enabled, const float gains[10], float wet, float pitch, float surround) {
    YLConfigureGraphic(enabled,gains);
    atomic_store(&reverbWet,fmaxf(0,fminf(1,wet)));
    atomic_store(&pitchSemitones,fmaxf(-12,fminf(12,pitch)));
    atomic_store(&stereoWidth,fmaxf(0,fminf(1,surround)));
    atomic_store(&active,enabled);
}
void YLSetEnvironment(float dry,float scale,float feedback) { atomic_store(&reverbDry,fmaxf(0,fminf(1,dry)));atomic_store(&roomScale,fmaxf(.4,fminf(3.5,scale)));atomic_store(&roomFeedback,fmaxf(0,fminf(.92,feedback))); }
void YLSetSpatial(float speed,float distance) { atomic_store(&orbitSpeed,fmaxf(1,fminf(50,speed)));atomic_store(&orbitDistance,fmaxf(1,fminf(30,distance))); }
YLDSP *YLCreateDSP(double rate, unsigned channels) {
    if (rate < 8000 || rate > 384000 || channels < 1 || channels > 2) return NULL;
    YLDSP *s = calloc(1,sizeof(YLDSP)); if (!s) return NULL;
    s->rate=rate; s->channels=channels;
    for(int c=0;c<2;c++) { s->delay[c]=calloc(DELAY,sizeof(float)); s->reverb[c]=calloc(DELAY,sizeof(float)); }
    s->advanced=YLCreateAdvanced(rate,channels);
    if(!s->delay[0]||!s->delay[1]||!s->reverb[0]||!s->reverb[1]||!s->advanced) { YLDestroyDSP(s); return NULL; }
    return s;
}
void YLDestroyDSP(YLDSP *s) { if (!s) return; for(int c=0;c<2;c++){free(s->delay[c]);free(s->reverb[c]);}YLDestroyAdvanced(s->advanced);free(s); }
void YLSetDSPWaveformSource(YLDSP *s, uint64_t source) {
    if (s) YLSetAdvancedWaveformSource(s->advanced, source);
}
static float readDelay(float *data, double position) {
    int index=(int)floor(position); double frac=position-floor(position);
    return data[index&MASK]*(1-frac)+data[(index+1)&MASK]*frac;
}
void YLProcessDSP(YLDSP *s, float *left, float *right, size_t frames, size_t stride) {
    if(!s||!left||!stride)return;
    YLApplyAdvanced(s->advanced,left,right,frames,stride);
    if(!atomic_load(&active))return;
    const double pitch=atomic_load(&pitchSemitones), ratio=pow(2,pitch/12), window=s->rate*.05;
    const float wet=atomic_load(&reverbWet), width=atomic_load(&stereoWidth),dry=atomic_load(&reverbDry),scale=atomic_load(&roomScale),feedback=atomic_load(&roomFeedback);
    const double speed=atomic_load(&orbitSpeed),distance=atomic_load(&orbitDistance);
    const int taps[4]={(int)(s->rate*.0297*scale),(int)(s->rate*.0371*scale),(int)(s->rate*.0411*scale),(int)(s->rate*.0437*scale)};
    for(size_t f=0;f<frames;f++) {
        float sample[2]={left[f*stride],right?right[f*stride]:left[f*stride]};
        for(unsigned c=0;c<s->channels;c++) {
            double x=sample[c]; if(!isfinite(x))x=0;
            s->delay[c][s->write]=x;
            if(fabs(pitch)>.001) {
                double phase2=fmod(s->phase+.5,1), weight=.5-.5*cos(2*M_PI*s->phase);
                x=readDelay(s->delay[c],s->write-(32+s->phase*window))*weight + readDelay(s->delay[c],s->write-(32+phase2*window))*(1-weight);
            }
            double echo=0; for(int j=0;j<4;j++)echo+=s->reverb[c][(s->write-taps[j]-c*127)&MASK]*.25;
            s->reverb[c][s->write]=fmax(-2,fmin(2,x+echo*feedback));
            sample[c]=x*dry+echo*wet;
        }
        if(right&&s->channels==2&&width>0) {
            float delayedLeft=s->delay[0][(s->write-(unsigned)(s->rate*.0007))&MASK];
            float delayedRight=s->delay[1][(s->write-(unsigned)(s->rate*.0009))&MASK];
            sample[0]=(sample[0]-delayedRight*.3*width)/(1+.3*width);
            sample[1]=(sample[1]-delayedLeft*.3*width)/(1+.3*width);
            s->orbit=fmod(s->orbit+.18*speed/s->rate,2*M_PI);
            double pan=sin(s->orbit)*(.40+distance/55.0)*width;
            double attenuation=1-(.5+.5*cos(s->orbit))*distance/100*width;
            sample[0]*=attenuation*sqrt(1-fmax(0,pan));sample[1]*=attenuation*sqrt(1+fmin(0,pan));
        }
        // Keep full-scale output bounded without changing low-level samples.
        left[f*stride]=fmaxf(-1,fminf(1,sample[0])); if(right)right[f*stride]=fmaxf(-1,fminf(1,sample[1]));
        s->write=(s->write+1)&MASK;
        s->phase+= (1-ratio)/window; s->phase-=floor(s->phase);
    }
}
void YLProcessDSPAtTime(YLDSP *s,float *left,float *right,size_t frames,size_t stride,double seconds) {
    YLProcessDSP(s,left,right,frames,stride);
    if(s)YLAnalyseAdvanced(s->advanced,left,right,frames,stride,seconds);
}
