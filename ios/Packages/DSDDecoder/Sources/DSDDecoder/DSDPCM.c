#include "DSDDecoder.h"
#include "libavcodec/avcodec.h"
#include "libavformat/avformat.h"
#include "libavutil/opt.h"
#include "libswresample/swresample.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

struct YLDSDPCMDecoder {
    AVFormatContext *file;
    AVStream *stream;
    AVCodecContext *codec;
    AVPacket *packet;
    AVFrame *frame;
    SwrContext *resampler;
    unsigned char *pcm;
    unsigned int pcm_capacity;
    int output_rate;
    int stored_frames;
    int consumed_frames;
    double discard_before;
    int sent_eof;
    int reached_eof;
};

static int is_dsd(enum AVCodecID id) {
    return id == AV_CODEC_ID_DSD_LSBF || id == AV_CODEC_ID_DSD_MSBF ||
           id == AV_CODEC_ID_DSD_LSBF_PLANAR || id == AV_CODEC_ID_DSD_MSBF_PLANAR;
}

static int init_resampler(YLDSDPCMDecoder *d) {
    AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
    int r = swr_alloc_set_opts2(&d->resampler, &stereo, AV_SAMPLE_FMT_S32, d->output_rate,
                               &d->codec->ch_layout, d->codec->sample_fmt, d->codec->sample_rate, 0, NULL);
    if (r < 0) return r;
    r = av_opt_set_sample_fmt(d->resampler, "internal_sample_fmt", AV_SAMPLE_FMT_DBLP, 0);
    if (r < 0) return r;
    r = av_opt_set_double(d->resampler, "cutoff", 0.97, 0);
    return r < 0 ? r : swr_init(d->resampler);
}

void yl_dsd_pcm_close(YLDSDPCMDecoder *d) {
    if (!d) return;
    swr_free(&d->resampler);
    av_frame_free(&d->frame);
    av_packet_free(&d->packet);
    avcodec_free_context(&d->codec);
    avformat_close_input(&d->file);
    av_free(d->pcm);
    free(d);
}

YLDSDPCMDecoder *yl_dsd_pcm_open(const char *path, int output_rate, int *error) {
    if (error) *error = AVERROR(EINVAL);
    if (!path || !error || output_rate < 44000 || output_rate > 384000) return NULL;
    YLDSDPCMDecoder *d = calloc(1, sizeof(*d));
    if (!d) { *error = AVERROR(ENOMEM); return NULL; }
    d->output_rate = output_rate;
    d->discard_before = -1;
    AVDictionary *options = NULL;
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    av_dict_set(&options, "format_whitelist", "dsf,iff", 0);
    *error = avformat_open_input(&d->file, path, NULL, &options);
    av_dict_free(&options);
    if (*error < 0) goto fail;
    // DSD demuxers provide the stream parameters in their file headers.
    for (unsigned int i = 0; i < d->file->nb_streams; ++i) {
        if (is_dsd(d->file->streams[i]->codecpar->codec_id)) {
            d->stream = d->file->streams[i];
            break;
        }
    }
    *error = AVERROR_INVALIDDATA;
    if (!d->stream || d->stream->codecpar->ch_layout.nb_channels < 1 ||
        d->stream->codecpar->ch_layout.nb_channels > 2 ||
        d->stream->codecpar->sample_rate < 352800 ||
        d->stream->codecpar->sample_rate > 6144000 ||
        d->stream->codecpar->block_align > 131072) goto fail;
    const AVCodec *codec = avcodec_find_decoder(d->stream->codecpar->codec_id);
    if (!codec) goto fail;
    d->codec = avcodec_alloc_context3(codec);
    d->packet = av_packet_alloc();
    d->frame = av_frame_alloc();
    if (!d->codec || !d->packet || !d->frame) { *error = AVERROR(ENOMEM); goto fail; }
    *error = avcodec_parameters_to_context(d->codec, d->stream->codecpar);
    if (*error < 0) goto fail;
    d->codec->pkt_timebase = d->stream->time_base;
    *error = avcodec_open2(d->codec, codec, NULL);
    if (*error < 0) goto fail;
    *error = init_resampler(d);
    if (*error >= 0) return d;
fail:
    yl_dsd_pcm_close(d);
    return NULL;
}

int yl_dsd_pcm_seek(YLDSDPCMDecoder *d, double seconds) {
    if (!d || !isfinite(seconds) || seconds < 0 || seconds > (double)INT64_MAX / AV_TIME_BASE)
        return AVERROR(EINVAL);
    int64_t start = d->stream->start_time == AV_NOPTS_VALUE ? 0 : d->stream->start_time;
    int64_t offset = av_rescale_q((int64_t)(seconds * AV_TIME_BASE), AV_TIME_BASE_Q, d->stream->time_base);
    if (offset < 0 || (start > 0 && offset > INT64_MAX - start)) return AVERROR(EINVAL);
    int r = av_seek_frame(d->file, d->stream->index, start + offset, AVSEEK_FLAG_BACKWARD);
    if (r < 0) return r;
    avcodec_flush_buffers(d->codec);
    av_packet_unref(d->packet);
    av_frame_unref(d->frame);
    swr_close(d->resampler);
    d->sent_eof = d->reached_eof = d->stored_frames = d->consumed_frames = 0;
    d->discard_before = seconds;
    return swr_init(d->resampler);
}

static int receive_frame(YLDSDPCMDecoder *d) {
    for (;;) {
        int r = avcodec_receive_frame(d->codec, d->frame);
        if (r != AVERROR(EAGAIN) || d->sent_eof) return r;
        r = av_read_frame(d->file, d->packet);
        if (r == AVERROR_EOF) {
            d->sent_eof = 1;
            r = avcodec_send_packet(d->codec, NULL);
        } else if (r >= 0) {
            if (d->packet->stream_index == d->stream->index)
                r = avcodec_send_packet(d->codec, d->packet);
            av_packet_unref(d->packet);
        }
        if (r < 0) return r;
    }
}

static int fill_pcm(YLDSDPCMDecoder *d) {
    d->consumed_frames = d->stored_frames = 0;
    while (d->stored_frames == 0) {
        int r = d->reached_eof ? AVERROR_EOF : receive_frame(d);
        if (r < 0 && r != AVERROR_EOF) return r;
        d->reached_eof = r == AVERROR_EOF;
        const uint8_t *input[2] = { NULL, NULL };
        int count = 0;
        if (!d->reached_eof) {
            AVFrame *f = d->frame;
            count = f->nb_samples;
            int channels = f->ch_layout.nb_channels;
            if (channels != d->codec->ch_layout.nb_channels || f->format != d->codec->sample_fmt ||
                f->sample_rate != d->codec->sample_rate || count < 0 || count > 131072) {
                av_frame_unref(f);
                return AVERROR_INVALIDDATA;
            }
            int skip = 0;
            if (d->discard_before >= 0 && f->best_effort_timestamp != AV_NOPTS_VALUE) {
                double first = f->best_effort_timestamp * av_q2d(d->stream->time_base);
                if (d->stream->start_time != AV_NOPTS_VALUE)
                    first -= d->stream->start_time * av_q2d(d->stream->time_base);
                double advance = ceil((d->discard_before - first) * f->sample_rate);
                if (advance >= count) { av_frame_unref(f); continue; }
                if (advance > 0) skip = (int)advance;
            }
            d->discard_before = -1;
            int stride = av_get_bytes_per_sample(f->format);
            if (av_sample_fmt_is_planar(f->format)) {
                for (int i = 0; i < channels; ++i)
                    input[i] = f->extended_data[i] + (size_t)skip * stride;
            } else {
                input[0] = f->extended_data[0] + (size_t)skip * stride * channels;
            }
            count -= skip;
        }
        int capacity = swr_get_out_samples(d->resampler, count);
        if (capacity <= 0 || capacity > 262144) {
            av_frame_unref(d->frame);
            return capacity == 0 && d->reached_eof ? 0 : AVERROR_INVALIDDATA;
        }
        av_fast_malloc(&d->pcm, &d->pcm_capacity, (size_t)capacity * 2 * sizeof(int32_t));
        if (!d->pcm) { av_frame_unref(d->frame); return AVERROR(ENOMEM); }
        uint8_t *dest[] = { d->pcm };
        r = swr_convert(d->resampler, dest, capacity, d->reached_eof ? NULL : input, count);
        av_frame_unref(d->frame);
        if (r < 0) return r;
        d->stored_frames = r;
        if (r == 0 && d->reached_eof) return 0;
    }
    return d->stored_frames;
}

int yl_dsd_pcm_read(YLDSDPCMDecoder *d, int32_t *samples, int capacity_frames) {
    if (!d || !samples || capacity_frames < 1) return AVERROR(EINVAL);
    int written = 0;
    while (written < capacity_frames) {
        if (d->consumed_frames == d->stored_frames) {
            int r = fill_pcm(d);
            if (r < 0) return r;
            if (!r) break;
        }
        int frames = FFMIN(capacity_frames - written, d->stored_frames - d->consumed_frames);
        memcpy(samples + (size_t)written * 2, d->pcm + (size_t)d->consumed_frames * 2 * sizeof(int32_t),
               (size_t)frames * 2 * sizeof(int32_t));
        d->consumed_frames += frames;
        written += frames;
    }
    return written;
}

int yl_dsd_pcm_decoded_rate(const YLDSDPCMDecoder *d) { return d->codec->sample_rate; }
int yl_dsd_pcm_decoded_channels(const YLDSDPCMDecoder *d) { return d->codec->ch_layout.nb_channels; }
const char *yl_dsd_pcm_decoded_format(const YLDSDPCMDecoder *d) {
    return av_get_sample_fmt_name(d->codec->sample_fmt);
}
double yl_dsd_pcm_duration(const YLDSDPCMDecoder *d) {
    if (d->stream->duration > 0) return d->stream->duration * av_q2d(d->stream->time_base);
    return d->file->duration > 0 ? (double)d->file->duration / AV_TIME_BASE : 0;
}
