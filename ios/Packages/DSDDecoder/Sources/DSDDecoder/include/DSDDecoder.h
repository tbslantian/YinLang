#ifndef YL_DSD_DECODER_H
#define YL_DSD_DECODER_H
#include <Mpv/client.h>
#include <stdint.h>

typedef struct YLDSDPCMDecoder YLDSDPCMDecoder;

YLDSDPCMDecoder *yl_dsd_pcm_open(const char *path, int output_rate, int *error);
void yl_dsd_pcm_close(YLDSDPCMDecoder *decoder);
int yl_dsd_pcm_seek(YLDSDPCMDecoder *decoder, double seconds);
int yl_dsd_pcm_read(YLDSDPCMDecoder *decoder, int32_t *samples, int capacity_frames);
int yl_dsd_pcm_decoded_rate(const YLDSDPCMDecoder *decoder);
int yl_dsd_pcm_decoded_channels(const YLDSDPCMDecoder *decoder);
double yl_dsd_pcm_duration(const YLDSDPCMDecoder *decoder);
const char *yl_dsd_pcm_decoded_format(const YLDSDPCMDecoder *decoder);
#endif
