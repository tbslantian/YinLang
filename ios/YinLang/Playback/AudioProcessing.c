#include "AudioProcessing.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <stdatomic.h>

#define BANDS 10
#define BARS 41
#define HISTORY 128
#define SCOPE 97
static const double hz[BANDS]={31,62,125,250,500,1000,2000,4000,8000,16000};
static _Atomic unsigned revision=0, meterEpoch=1, meterNext=0;
static _Atomic uint64_t meterSource=0, nextSource=1, pcmSource=0;
static _Atomic bool enabled=false, parametric=false, protected=true;
static _Atomic double graphic[BANDS], bandHz[BANDS], bandGain[BANDS], bandQ[BANDS], preamp=0, replay=0;
static _Atomic int bandType[BANDS], bandCount=0;
static _Atomic bool bandOn[BANDS];
static _Atomic float reduction=0;
static _Atomic unsigned pcmEpoch=0, pcmChannels=0;
static _Atomic double pcmRate=0;
static _Atomic uint64_t renderedFrames=0;
static _Atomic double renderedUntil=0;
typedef struct { _Atomic unsigned seq,epoch; _Atomic uint64_t source; _Atomic double time; _Atomic float levels[BARS],scope[SCOPE],pulse; } MeterFrame;
static MeterFrame history[HISTORY];
typedef struct { double b0,b1,b2,a1,a2,z1[2],z2[2]; } Filter;
typedef struct { Filter filters[BANDS]; unsigned count; double gain; bool limiter; } Path;
struct YLAdvanced {
    double rate,release,attenuation; unsigned channels,version,epoch,remaining,fadeFrames;
    uint64_t source;
    Path current,previous;
    unsigned meterStride,meterSkip,windowFrames,windowIndex;
    float peaks[BARS],scope[SCOPE],pulse;
    double windowTime,low,high,bass,bassEnergy,bassAverage,lowCoefficient,highCoefficient;
};
static double bounded(double value,double lo,double hi,double fallback) { return isfinite(value)?fmax(lo,fmin(hi,value)):fallback; }
void YLConfigureGraphic(bool on,const float gains[10]) {
    atomic_fetch_add(&revision,1);
    for(int i=0;i<BANDS;i++)atomic_store(&graphic[i],bounded(gains?gains[i]:0,-12,12,0));
    atomic_store(&enabled,on);atomic_fetch_add(&revision,1);
}
void YLSetParametric(bool use,const YLFilterBand *bands,size_t count,float level,float gain,bool protect) {
    atomic_fetch_add(&revision,1);
    count=count>BANDS?BANDS:count;
    for(size_t i=0;i<count;i++) {
        atomic_store(&bandType[i],bands[i].type);atomic_store(&bandHz[i],bounded(bands[i].frequency,20,20000,1000));
        atomic_store(&bandGain[i],bounded(bands[i].gain,-12,12,0));atomic_store(&bandQ[i],bounded(bands[i].q,.1,12,1));atomic_store(&bandOn[i],bands[i].enabled);
    }
    atomic_store(&bandCount,(int)count);atomic_store(&parametric,use);
    atomic_store(&preamp,bounded(level,-24,12,0));atomic_store(&replay,bounded(gain,-40,20,0));atomic_store(&protected,protect);
    atomic_fetch_add(&revision,1);
}
static Filter coefficients(int type,double frequency,double gain,double q,double rate) {
    double w=2*M_PI*fmin(frequency,.475*rate)/rate,c=cos(w),s=sin(w),a=pow(10,gain/40),alpha=s/(2*q);
    double b0=1,b1=0,b2=0,a0=1,a1=0,a2=0,p=a+1,m=a-1,t=2*sqrt(a)*alpha;
    switch(type) {
    case 1:b0=a*(p-m*c+t);b1=2*a*(m-p*c);b2=a*(p-m*c-t);a0=p+m*c+t;a1=-2*(m+p*c);a2=p+m*c-t;break;
    case 2:b0=a*(p+m*c+t);b1=-2*a*(m+p*c);b2=a*(p+m*c-t);a0=p-m*c+t;a1=2*(m-p*c);a2=p-m*c-t;break;
    case 3:b0=(1-c)/2;b1=1-c;b2=b0;a0=1+alpha;a1=-2*c;a2=1-alpha;break;
    case 4:b0=(1+c)/2;b1=-(1+c);b2=b0;a0=1+alpha;a1=-2*c;a2=1-alpha;break;
    default:b0=1+alpha*a;b1=-2*c;b2=1-alpha*a;a0=1+alpha/a;a1=-2*c;a2=1-alpha/a;break;
    }
    Filter f={0};f.b0=b0/a0;f.b1=b1/a0;f.b2=b2/a0;f.a1=a1/a0;f.a2=a2/a0;return f;
}
static Path profile(double rate) {
    Path p={0};p.gain=1;
    if(!atomic_load(&enabled))return p;
    bool use=atomic_load(&parametric);int count=use?atomic_load(&bandCount):BANDS;
    count=count<0?0:(count>BANDS?BANDS:count);
    double level=atomic_load(&preamp)+atomic_load(&replay);p.gain=pow(10,level/20);
    for(int i=0;i<count;i++) {
        int type=use?atomic_load(&bandType[i]):0;
        double gain=use?atomic_load(&bandGain[i]):atomic_load(&graphic[i]);
        if((use&&!atomic_load(&bandOn[i]))||(gain==0&&type!=3&&type!=4))continue;
        double frequency=use?atomic_load(&bandHz[i]):hz[i],q=use?atomic_load(&bandQ[i]):1.4;
        p.filters[p.count++]=coefficients(type,frequency,gain,q,rate);
    }
    p.limiter=atomic_load(&protected)&&(p.count>0||level!=0);return p;
}
YLAdvanced *YLCreateAdvanced(double rate,unsigned channels) {
    YLAdvanced *s=calloc(1,sizeof(*s));if(!s)return NULL;
    s->rate=rate;s->channels=channels;s->release=exp(-1/(rate*.12));s->attenuation=1;s->fadeFrames=(unsigned)fmax(1,rate/50);
    s->version=atomic_load(&revision);s->current=profile(rate);s->epoch=atomic_load(&meterEpoch);
    s->meterStride=(unsigned)fmax(1,floor(rate/6000));double analysisRate=rate/s->meterStride;
    s->windowFrames=(unsigned)fmax(1,round(analysisRate*.02));s->lowCoefficient=1-exp(-2*M_PI*35/analysisRate);s->highCoefficient=1-exp(-2*M_PI*155/analysisRate);
    return s;
}
void YLDestroyAdvanced(YLAdvanced *state) { free(state); }
void YLSetAdvancedWaveformSource(YLAdvanced *state,uint64_t source) { if(state)state->source=source; }
static double sample(Path *p,double x,unsigned channel) {
    x*=p->gain;
    for(unsigned i=0;i<p->count;i++) {
        Filter *f=&p->filters[i];double y=f->b0*x+f->z1[channel];
        f->z1[channel]=f->b1*x-f->a1*y+f->z2[channel];f->z2[channel]=f->b2*x-f->a2*y;x=y;
    }
    return isfinite(x)?x:0;
}
void YLApplyAdvanced(YLAdvanced *s,float *left,float *right,size_t frames,size_t stride) {
    if(!s||!left||!stride)return;
    unsigned version=atomic_load(&revision);
    if(!s->remaining&&version!=s->version&&!(version&1)) {
        Path next=profile(s->rate);
        if(version==atomic_load(&revision)){s->previous=s->current;s->current=next;s->version=version;s->remaining=s->fadeFrames;}
    }
    const double ceiling=.8912509381337456;
    for(size_t i=0;i<frames;i++) {
        double input[2]={left[i*stride],right?right[i*stride]:left[i*stride]},out[2]={0},peak=0;
        double mix=1-(double)s->remaining/s->fadeFrames;
        for(unsigned c=0;c<s->channels;c++) {
            double x=isfinite(input[c])?input[c]:0,y=sample(&s->current,x,c);
            if(s->remaining)y=y*mix+sample(&s->previous,x,c)*(1-mix);
            out[c]=isfinite(y)?y:0;peak=fmax(peak,fabs(out[c]));
        }
        bool limiting=s->current.limiter||(s->remaining&&s->previous.limiter);
        double target=limiting&&peak>ceiling?ceiling/peak:1;
        s->attenuation=fmin(target,1-s->release*(1-s->attenuation));if(s->attenuation>.9999)s->attenuation=1;
        left[i*stride]=(float)(out[0]*s->attenuation);if(right)right[i*stride]=(float)(out[1]*s->attenuation);
        if(s->remaining)--s->remaining;
    }
    if(s->epoch==atomic_load(&meterEpoch)&&s->source==atomic_load(&meterSource))
        atomic_store(&reduction,(float)(-20*log10(fmax(.000001,s->attenuation))));
}
double YLResponseDB(double frequency,double rate) {
    if(!isfinite(frequency)||rate<8000)return 0;
    Path p=profile(rate);double w=2*M_PI*frequency/rate,c=cos(w),s=sin(w),c2=cos(2*w),s2=sin(2*w),db=20*log10(p.gain);
    for(unsigned i=0;i<p.count;i++) {
        Filter *f=&p.filters[i];double nr=f->b0+f->b1*c+f->b2*c2,ni=-f->b1*s-f->b2*s2,dr=1+f->a1*c+f->a2*c2,di=-f->a1*s-f->a2*s2;
        db+=10*log10(fmax(1e-20,nr*nr+ni*ni)/fmax(1e-20,dr*dr+di*di));
    }
    return db;
}
float YLReadGainReduction(void) { return atomic_load(&reduction); }
uint64_t YLNewWaveformSource(void) { return atomic_fetch_add(&nextSource,1); }
void YLSelectWaveformSource(uint64_t source) {
    // Preserve pre-roll history. Invalidate only the previously active tap's
    // format and progress counters, which use a different media timeline.
    atomic_store(&meterSource,source);
    atomic_store(&pcmEpoch,0);
    atomic_store(&renderedFrames,0);
    atomic_store(&renderedUntil,0);
    atomic_store(&reduction,0);
}
void YLResetWaveform(void) { atomic_fetch_add(&meterEpoch,1);YLSelectWaveformSource(0); }
YLRenderState YLReadRenderState(void) {
    unsigned epoch=atomic_load(&meterEpoch);YLRenderState result={0};
    uint64_t source=atomic_load(&meterSource);
    if(atomic_load(&pcmEpoch)!=epoch||atomic_load(&pcmSource)!=source)return result;
    result.frames=atomic_load(&renderedFrames);result.renderedUntil=atomic_load(&renderedUntil);
    if(atomic_load(&meterEpoch)!=epoch||atomic_load(&meterSource)!=source||atomic_load(&pcmSource)!=source){result.frames=0;result.renderedUntil=0;}
    return result;
}
YLPCMFormat YLReadPCMFormat(void) {
    unsigned epoch=atomic_load(&meterEpoch);
    YLPCMFormat result={0};
    uint64_t source=atomic_load(&meterSource);
    if(atomic_load(&pcmEpoch)!=epoch||atomic_load(&pcmSource)!=source)return result;
    result.sampleRate=atomic_load(&pcmRate);result.channels=atomic_load(&pcmChannels);
    if(atomic_load(&pcmEpoch)!=epoch||atomic_load(&meterEpoch)!=epoch||atomic_load(&meterSource)!=source||atomic_load(&pcmSource)!=source){result.sampleRate=0;result.channels=0;}
    return result;
}
static void publish(YLAdvanced *s) {
    if(s->epoch!=atomic_load(&meterEpoch))return;
    unsigned index=atomic_fetch_add(&meterNext,1)%HISTORY;MeterFrame *frame=&history[index];
    unsigned seq=atomic_load(&frame->seq);
    if((seq&1)||!atomic_compare_exchange_strong(&frame->seq,&seq,seq+1))return;
    atomic_store(&frame->epoch,s->epoch);atomic_store(&frame->source,s->source);atomic_store(&frame->time,s->windowTime);
    for(int i=0;i<BARS;i++)atomic_store(&frame->levels[i],sqrtf(s->peaks[i]));
    for(int i=0;i<SCOPE;i++)atomic_store(&frame->scope[i],s->scope[i]);
    atomic_store(&frame->pulse,s->pulse);atomic_store(&frame->seq,seq+2);
}
void YLAnalyseAdvanced(YLAdvanced *s,const float *left,const float *right,size_t frames,size_t stride,double seconds) {
    if(!s||!left||!stride||s->epoch!=atomic_load(&meterEpoch))return;
    if(s->source==atomic_load(&meterSource)) {
        atomic_store(&pcmRate,s->rate);atomic_store(&pcmChannels,s->channels);
        atomic_fetch_add(&renderedFrames,frames);
        if(isfinite(seconds))atomic_store(&renderedUntil,seconds+(double)frames/s->rate);
        atomic_store(&pcmSource,s->source);atomic_store(&pcmEpoch,s->epoch);
    }
    if(!isfinite(seconds))return;
    for(size_t i=0;i<frames;i++) {
        if(s->meterSkip){--s->meterSkip;continue;}s->meterSkip=s->meterStride-1;
        if(!s->windowIndex)s->windowTime=seconds+(double)i/s->rate;
        double l=left[i*stride],r=right?right[i*stride]:l;
        if(!isfinite(l))l=0;
        if(!isfinite(r))r=0;
        unsigned bin=s->windowIndex*BARS/s->windowFrames;if(bin>=BARS)bin=BARS-1;
        s->peaks[bin]=fmaxf(s->peaks[bin],(float)fmin(1,fmax(fabs(l),fabs(r))));
        double mono=(l+r)*.5;s->low+=(mono-s->low)*s->lowCoefficient;s->high+=(mono-s->low-s->high)*s->highCoefficient;s->bass+=(s->high-s->bass)*s->highCoefficient;s->bassEnergy+=s->bass*s->bass;
        unsigned point=s->windowIndex*SCOPE/s->windowFrames;if(point>=SCOPE)point=SCOPE-1;
        float signedPeak=(float)fmax(-1,fmin(1,mono));
        if(fabsf(signedPeak)>fabsf(s->scope[point]))s->scope[point]=signedPeak;
        if(++s->windowIndex>=s->windowFrames) {
            double rms=sqrt(s->bassEnergy/s->windowFrames),transient=rms-fmax(.008,s->bassAverage*1.35);
            s->pulse=fmaxf(s->pulse*.76f,(float)fmin(1,fmax(0,transient*8)));s->bassAverage+=(rms-s->bassAverage)*.065;
            publish(s);memset(s->peaks,0,sizeof(s->peaks));memset(s->scope,0,sizeof(s->scope));s->windowIndex=0;s->bassEnergy=0;
        }
    }
}
bool YLReadWaveform(double seconds,float levels[41],float *pulse) {
    if(!levels||!pulse)return false;
    memset(levels,0,sizeof(float)*BARS);*pulse=0;
    unsigned epoch=atomic_load(&meterEpoch),next=atomic_load(&meterNext);
    uint64_t source=atomic_load(&meterSource);
    for(unsigned n=0;n<HISTORY&&n<next;n++) {
        MeterFrame *frame=&history[(next-1-n)%HISTORY];unsigned seq=atomic_load(&frame->seq);
        if((seq&1)||!seq||atomic_load(&frame->epoch)!=epoch||atomic_load(&frame->source)!=source)continue;
        double time=atomic_load(&frame->time);if(time>seconds+.025||seconds-time>.12)continue;
        for(int i=0;i<BARS;i++)levels[i]=atomic_load(&frame->levels[i]);
        *pulse=atomic_load(&frame->pulse);
        if(seq==atomic_load(&frame->seq)&&epoch==atomic_load(&meterEpoch)&&source==atomic_load(&meterSource))return true;
    }
    memset(levels,0,sizeof(float)*BARS);*pulse=0;return false;
}
bool YLReadOscilloscope(double seconds,float samples[97]) {
    if(!samples)return false;
    memset(samples,0,sizeof(float)*SCOPE);
    unsigned epoch=atomic_load(&meterEpoch),next=atomic_load(&meterNext);
    uint64_t source=atomic_load(&meterSource);
    for(unsigned n=0;n<HISTORY&&n<next;n++) {
        MeterFrame *frame=&history[(next-1-n)%HISTORY];unsigned seq=atomic_load(&frame->seq);
        if((seq&1)||!seq||atomic_load(&frame->epoch)!=epoch||atomic_load(&frame->source)!=source)continue;
        double time=atomic_load(&frame->time);if(time>seconds+.025||seconds-time>.12)continue;
        for(int i=0;i<SCOPE;i++)samples[i]=atomic_load(&frame->scope[i]);
        if(seq==atomic_load(&frame->seq)&&epoch==atomic_load(&meterEpoch)&&source==atomic_load(&meterSource))return true;
    }
    memset(samples,0,sizeof(float)*SCOPE);return false;
}
