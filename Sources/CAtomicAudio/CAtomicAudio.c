#include "CAtomicAudio.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct MySoundAtomicGainState {
    _Atomic uint32_t target_gain_bits;
    _Atomic uint8_t is_muted;
    _Atomic uint32_t input_buffer_offset;
    _Atomic uint64_t callback_count;
    _Atomic uint64_t non_zero_buffer_count;
    // Owned exclusively by the single real-time IOProc thread for smooth ramping.
    float current_gain;
};

static inline float mysound_clamp_gain(float gain) {
    if (!isfinite(gain)) {
        return 1.0f;
    }
    if (gain < 0.0f) {
        return 0.0f;
    }
    if (gain > 2.0f) {
        return 2.0f;
    }
    return gain;
}

static inline float mysound_hard_clamp(float sample) {
    if (!isfinite(sample)) {
        return 0.0f;
    }
    if (sample > 1.0f) {
        return 1.0f;
    }
    if (sample < -1.0f) {
        return -1.0f;
    }
    return sample;
}

static inline float mysound_soft_clip(float sample) {
    if (!isfinite(sample)) {
        return 0.0f;
    }
    const float abs_s = fabsf(sample);
    const float knee = 0.85f;
    if (abs_s <= knee) {
        return sample;
    }
    const float headroom = 0.15f;
    const float shaped = knee + headroom * tanhf((abs_s - knee) / headroom);
    return copysignf(shaped > 1.0f ? 1.0f : shaped, sample);
}

static inline uint32_t float_to_bits(float value) {
    uint32_t bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static inline float bits_to_float(uint32_t bits) {
    float value = 0.0f;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static inline void zero_output_buffers(AudioBufferList *out_data, uint32_t start_index) {
    for (uint32_t b = start_index; b < out_data->mNumberBuffers; ++b) {
        AudioBuffer out_buf = out_data->mBuffers[b];
        if (out_buf.mData != NULL && out_buf.mDataByteSize > 0) {
            memset(out_buf.mData, 0, out_buf.mDataByteSize);
        }
    }
}

MySoundAtomicGainState *mysound_gain_state_create(float initial_gain) {
    MySoundAtomicGainState *state = (MySoundAtomicGainState *)calloc(1, sizeof(MySoundAtomicGainState));
    if (state == NULL) {
        return NULL;
    }
    float clamped = mysound_clamp_gain(initial_gain);
    atomic_init(&state->target_gain_bits, float_to_bits(clamped));
    atomic_init(&state->is_muted, 0);
    atomic_init(&state->input_buffer_offset, 0);
    atomic_init(&state->callback_count, 0);
    atomic_init(&state->non_zero_buffer_count, 0);
    state->current_gain = clamped;
    return state;
}

void mysound_gain_state_destroy(MySoundAtomicGainState *state) {
    free(state);
}

void mysound_gain_state_set_gain(MySoundAtomicGainState *state, float gain) {
    float clamped = mysound_clamp_gain(gain);
    atomic_store_explicit(&state->target_gain_bits, float_to_bits(clamped), memory_order_relaxed);
}

float mysound_gain_state_get_gain(const MySoundAtomicGainState *state) {
    uint32_t bits = atomic_load_explicit(&state->target_gain_bits, memory_order_relaxed);
    return bits_to_float(bits);
}

void mysound_gain_state_set_muted(MySoundAtomicGainState *state, bool muted) {
    atomic_store_explicit(&state->is_muted, muted ? 1 : 0, memory_order_relaxed);
}

bool mysound_gain_state_get_muted(const MySoundAtomicGainState *state) {
    return atomic_load_explicit(&state->is_muted, memory_order_relaxed) != 0;
}

void mysound_gain_state_set_input_buffer_offset(
    MySoundAtomicGainState *state,
    uint32_t offset
) {
    atomic_store_explicit(&state->input_buffer_offset, offset, memory_order_relaxed);
}

uint32_t mysound_gain_state_get_input_buffer_offset(const MySoundAtomicGainState *state) {
    return atomic_load_explicit(&state->input_buffer_offset, memory_order_relaxed);
}

void mysound_gain_state_reset_telemetry(MySoundAtomicGainState *state) {
    atomic_store_explicit(&state->callback_count, 0, memory_order_relaxed);
    atomic_store_explicit(&state->non_zero_buffer_count, 0, memory_order_relaxed);
}

void mysound_gain_state_read_telemetry(
    const MySoundAtomicGainState *state,
    uint64_t *callbacks,
    uint64_t *non_zero_buffers
) {
    if (callbacks != NULL) {
        *callbacks = atomic_load_explicit(&state->callback_count, memory_order_relaxed);
    }
    if (non_zero_buffers != NULL) {
        *non_zero_buffers = atomic_load_explicit(&state->non_zero_buffer_count, memory_order_relaxed);
    }
}

void mysound_process_audio_buffers(
    MySoundAtomicGainState *state,
    const AudioBufferList *in_data,
    AudioBufferList *out_data
) {
    if (out_data == NULL) {
        return;
    }

    const uint32_t bits = atomic_load_explicit(&state->target_gain_bits, memory_order_relaxed);
    const bool muted = atomic_load_explicit(&state->is_muted, memory_order_relaxed) != 0;
    const uint32_t input_offset = atomic_load_explicit(&state->input_buffer_offset, memory_order_relaxed);
    const float target_gain = muted ? 0.0f : mysound_clamp_gain(bits_to_float(bits));
    const float start_gain = state->current_gain;
    const bool use_soft_clip = (target_gain > 1.0001f) || (start_gain > 1.0001f);

    if (in_data == NULL || input_offset >= in_data->mNumberBuffers || out_data->mNumberBuffers == 0) {
        zero_output_buffers(out_data, 0);
        state->current_gain = target_gain;
        atomic_fetch_add_explicit(&state->callback_count, 1, memory_order_relaxed);
        return;
    }

    const AudioBuffer *in_bufs = in_data->mBuffers + input_offset;
    const uint32_t in_avail = in_data->mNumberBuffers - input_offset;
    const uint32_t out_count = out_data->mNumberBuffers;

    const AudioBuffer in_buf0 = in_bufs[0];
    if (in_buf0.mData == NULL || in_buf0.mDataByteSize < sizeof(float)) {
        zero_output_buffers(out_data, 0);
        state->current_gain = target_gain;
        atomic_fetch_add_explicit(&state->callback_count, 1, memory_order_relaxed);
        return;
    }

    const bool input_planar = (in_avail >= 2) && (in_buf0.mNumberChannels == 1);
    const uint32_t in_ch0 = in_buf0.mNumberChannels > 0 ? in_buf0.mNumberChannels : 1;
    uint32_t in_frames = in_buf0.mDataByteSize / ((uint32_t)sizeof(float) * in_ch0);

    const float *in_samples0 = (const float *)in_buf0.mData;
    const float *in_samples1 = NULL;
    if (input_planar) {
        const AudioBuffer in_buf1 = in_bufs[1];
        const uint32_t in_ch1 = in_buf1.mNumberChannels > 0 ? in_buf1.mNumberChannels : 1;
        if (in_buf1.mData != NULL && in_buf1.mDataByteSize >= sizeof(float)) {
            const uint32_t in_frames1 = in_buf1.mDataByteSize / ((uint32_t)sizeof(float) * in_ch1);
            if (in_frames1 < in_frames) {
                in_frames = in_frames1;
            }
            in_samples1 = (const float *)in_buf1.mData;
        }
    }

    if (in_frames == 0) {
        zero_output_buffers(out_data, 0);
        state->current_gain = target_gain;
        atomic_fetch_add_explicit(&state->callback_count, 1, memory_order_relaxed);
        return;
    }

    const AudioBuffer out_buf0 = out_data->mBuffers[0];
    const uint32_t out_ch0 = out_buf0.mNumberChannels > 0 ? out_buf0.mNumberChannels : 1;
    const bool output_planar = (out_count >= 2) && (out_ch0 == 1);

    bool has_non_zero = false;
    const float eps = 1e-7f;
    const bool same_gain = fabsf(target_gain - start_gain) < 1e-5f;

    if (output_planar) {
        // Planar output: buffer 0 -> L, buffer 1 -> R, buffers >= 2 -> zeroed.
        const AudioBuffer out_buf1 = out_data->mBuffers[1];
        const uint32_t out_ch1 = out_buf1.mNumberChannels > 0 ? out_buf1.mNumberChannels : 1;

        if (out_buf0.mData == NULL || out_buf0.mDataByteSize < sizeof(float)) {
            zero_output_buffers(out_data, 0);
            state->current_gain = target_gain;
            atomic_fetch_add_explicit(&state->callback_count, 1, memory_order_relaxed);
            return;
        }

        const uint32_t out_frames0 = out_buf0.mDataByteSize / ((uint32_t)sizeof(float) * out_ch0);
        uint32_t out_frames = out_frames0;
        float *out_samples0 = (float *)out_buf0.mData;
        float *out_samples1 = NULL;

        if (out_buf1.mData != NULL && out_buf1.mDataByteSize >= sizeof(float) && out_ch1 == 1) {
            const uint32_t out_frames1 = out_buf1.mDataByteSize / (uint32_t)sizeof(float);
            if (out_frames1 < out_frames) {
                out_frames = out_frames1;
            }
            out_samples1 = (float *)out_buf1.mData;
        } else if (out_buf1.mData != NULL && out_buf1.mDataByteSize > 0) {
            memset(out_buf1.mData, 0, out_buf1.mDataByteSize);
        }

        const uint32_t frames = in_frames < out_frames ? in_frames : out_frames;
        if (frames == 0) {
            zero_output_buffers(out_data, 0);
            state->current_gain = target_gain;
            atomic_fetch_add_explicit(&state->callback_count, 1, memory_order_relaxed);
            return;
        }

        const float step = same_gain ? 0.0f : (target_gain - start_gain) / (float)frames;
        float g = same_gain ? target_gain : start_gain;

        for (uint32_t f = 0; f < frames; ++f) {
            if (!same_gain) {
                g += step;
            }
            const float sL = input_planar ? in_samples0[f] : in_samples0[f * in_ch0];
            const float sR = input_planar
                ? (in_samples1 != NULL ? in_samples1[f] : sL)
                : (in_ch0 >= 2 ? in_samples0[f * in_ch0 + 1] : sL);

            if (!has_non_zero && (fabsf(sL) > eps || fabsf(sR) > eps)) {
                has_non_zero = true;
            }

            const float scaledL = sL * g;
            const float scaledR = sR * g;
            out_samples0[f] = use_soft_clip ? mysound_soft_clip(scaledL) : mysound_hard_clamp(scaledL);
            if (out_samples1 != NULL) {
                out_samples1[f] = use_soft_clip ? mysound_soft_clip(scaledR) : mysound_hard_clamp(scaledR);
            }
        }

        const uint32_t written_bytes = frames * (uint32_t)sizeof(float);
        if (out_buf0.mDataByteSize > written_bytes) {
            memset(((uint8_t *)out_buf0.mData) + written_bytes, 0, out_buf0.mDataByteSize - written_bytes);
        }
        if (out_samples1 != NULL && out_buf1.mDataByteSize > written_bytes) {
            memset(((uint8_t *)out_buf1.mData) + written_bytes, 0, out_buf1.mDataByteSize - written_bytes);
        }
        zero_output_buffers(out_data, 2);
    } else {
        // Interleaved (or single mono) output on buffer 0; zero any trailing buffers.
        if (out_buf0.mData == NULL || out_buf0.mDataByteSize < sizeof(float) * out_ch0) {
            zero_output_buffers(out_data, 0);
            state->current_gain = target_gain;
            atomic_fetch_add_explicit(&state->callback_count, 1, memory_order_relaxed);
            return;
        }

        const uint32_t out_frames = out_buf0.mDataByteSize / ((uint32_t)sizeof(float) * out_ch0);
        const uint32_t frames = in_frames < out_frames ? in_frames : out_frames;
        if (frames == 0) {
            zero_output_buffers(out_data, 0);
            state->current_gain = target_gain;
            atomic_fetch_add_explicit(&state->callback_count, 1, memory_order_relaxed);
            return;
        }

        float *out_samples0 = (float *)out_buf0.mData;
        const float step = same_gain ? 0.0f : (target_gain - start_gain) / (float)frames;
        float g = same_gain ? target_gain : start_gain;

        for (uint32_t f = 0; f < frames; ++f) {
            if (!same_gain) {
                g += step;
            }
            const float sL = input_planar ? in_samples0[f] : in_samples0[f * in_ch0];
            const float sR = input_planar
                ? (in_samples1 != NULL ? in_samples1[f] : sL)
                : (in_ch0 >= 2 ? in_samples0[f * in_ch0 + 1] : sL);

            if (!has_non_zero && (fabsf(sL) > eps || fabsf(sR) > eps)) {
                has_non_zero = true;
            }

            if (out_ch0 == 1) {
                const float mono = 0.5f * (sL + sR) * g;
                out_samples0[f] = use_soft_clip ? mysound_soft_clip(mono) : mysound_hard_clamp(mono);
            } else {
                const uint32_t base = f * out_ch0;
                const float scaledL = sL * g;
                const float scaledR = sR * g;
                out_samples0[base] = use_soft_clip ? mysound_soft_clip(scaledL) : mysound_hard_clamp(scaledL);
                out_samples0[base + 1] = use_soft_clip ? mysound_soft_clip(scaledR) : mysound_hard_clamp(scaledR);
                for (uint32_t ch = 2; ch < out_ch0; ++ch) {
                    out_samples0[base + ch] = 0.0f;
                }
            }
        }

        const uint32_t written_bytes = frames * (uint32_t)sizeof(float) * out_ch0;
        if (out_buf0.mDataByteSize > written_bytes) {
            memset(((uint8_t *)out_buf0.mData) + written_bytes, 0, out_buf0.mDataByteSize - written_bytes);
        }
        zero_output_buffers(out_data, 1);
    }

    state->current_gain = target_gain;
    atomic_fetch_add_explicit(&state->callback_count, 1, memory_order_relaxed);
    if (has_non_zero) {
        atomic_fetch_add_explicit(&state->non_zero_buffer_count, 1, memory_order_relaxed);
    }
}
