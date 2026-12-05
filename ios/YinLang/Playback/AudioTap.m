#import "AudioTap.h"
#import "AudioDSP.h"
#import <MediaToolbox/MediaToolbox.h>
#include <stdlib.h>
#include <math.h>
typedef struct { YLDSP *dsp; BOOL interleaved,valid; unsigned channels; uint64_t source; } TapState;
static void tapInit(MTAudioProcessingTapRef tap,void *clientInfo,void **storage) {
    TapState *s=calloc(1,sizeof(TapState));
    if(s)s->source=(uint64_t)(uintptr_t)clientInfo;
    *storage=s;
}
static void tapFinalize(MTAudioProcessingTapRef tap) { TapState *s=MTAudioProcessingTapGetStorage(tap); if(s){YLDestroyDSP(s->dsp);free(s);} }
static void tapPrepare(MTAudioProcessingTapRef tap,CMItemCount maxFrames,const AudioStreamBasicDescription *format) {
    TapState *s=MTAudioProcessingTapGetStorage(tap); if(!s)return;
    s->valid=format->mFormatID==kAudioFormatLinearPCM&&(format->mFormatFlags&kAudioFormatFlagIsFloat)&&format->mBitsPerChannel==32&&format->mChannelsPerFrame>0&&format->mChannelsPerFrame<=2;
    s->interleaved=!(format->mFormatFlags&kAudioFormatFlagIsNonInterleaved);s->channels=format->mChannelsPerFrame;
    YLDestroyDSP(s->dsp);s->dsp=s->valid?YLCreateDSP(format->mSampleRate,s->channels):NULL;
    YLSetDSPWaveformSource(s->dsp,s->source);
}
static void tapUnprepare(MTAudioProcessingTapRef tap) { TapState *s=MTAudioProcessingTapGetStorage(tap);if(s){YLDestroyDSP(s->dsp);s->dsp=NULL;} }
static void tapProcess(MTAudioProcessingTapRef tap,CMItemCount frames,MTAudioProcessingTapFlags flags,AudioBufferList *buffers,CMItemCount *outFrames,MTAudioProcessingTapFlags *outFlags) {
    CMTimeRange range=kCMTimeRangeInvalid;
    if(MTAudioProcessingTapGetSourceAudio(tap,frames,buffers,outFlags,&range,outFrames)!=noErr){*outFrames=0;return;}
    TapState *s=MTAudioProcessingTapGetStorage(tap);if(!s||!s->valid||!s->dsp||!*outFrames||!buffers->mNumberBuffers)return;
    float *left=buffers->mBuffers[0].mData,*right=NULL;if(!left)return;
    if(s->channels==2)right=s->interleaved?left+1:(buffers->mNumberBuffers>1?buffers->mBuffers[1].mData:NULL);
    double seconds=CMTIMERANGE_IS_VALID(range)?CMTimeGetSeconds(range.start):NAN;
    YLProcessDSPAtTime(s->dsp,left,right,*outFrames,s->interleaved?s->channels:1,seconds);
}
BOOL YLAttachAudioEffects(AVPlayerItem *item,AVAssetTrack *track) {
    return YLAttachAudioEffectsForSource(item,track,0);
}
BOOL YLAttachAudioEffectsForSource(AVPlayerItem *item,AVAssetTrack *track,uint64_t source) {
    MTAudioProcessingTapCallbacks callbacks;
    memset(&callbacks,0,sizeof(callbacks));
    callbacks.version=kMTAudioProcessingTapCallbacksVersion_0;
    callbacks.clientInfo=(void *)(uintptr_t)source;
    callbacks.init=tapInit;callbacks.finalize=tapFinalize;callbacks.prepare=tapPrepare;callbacks.unprepare=tapUnprepare;callbacks.process=tapProcess;
    MTAudioProcessingTapRef tap=NULL;
    if(MTAudioProcessingTapCreate(kCFAllocatorDefault,&callbacks,kMTAudioProcessingTapCreationFlag_PostEffects,&tap)!=noErr)return NO;
    AVMutableAudioMixInputParameters *parameters=[AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];parameters.audioTapProcessor=tap;
    AVMutableAudioMix *mix=[AVMutableAudioMix audioMix];mix.inputParameters=@[parameters];item.audioMix=mix;CFRelease(tap);return YES;
}
