#import <AVFoundation/AVFoundation.h>
#include <stdint.h>
BOOL YLAttachAudioEffects(AVPlayerItem * _Nonnull item, AVAssetTrack * _Nonnull track);
BOOL YLAttachAudioEffectsForSource(AVPlayerItem * _Nonnull item, AVAssetTrack * _Nonnull track, uint64_t source);
