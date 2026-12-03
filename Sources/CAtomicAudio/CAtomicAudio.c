#include "CAtomicAudio.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct MySoundAtomicGainState {
    _Atomic uint32_t target_gain_bits;
    _Atomic uint8_t is_muted;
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

MySoundAtomicGainState *mysound_gain_state_create(float initial_gain) {
    MySoundAtomicGainState *state = (MySoundAtomicGainState *)calloc(1, sizeof(MySoundAtomicGainState));
    if (state == NULL) {
        return NULL;
    }
    float clamped = mysound_clamp_gain(initial_gain);
    atomic_init(&state->target_gain_bits, float_to_bits(clamped));
    atomic_init(&state->is_muted, 0);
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
    const float target_gain = muted ? 0.0f : mysound_clamp_gain(bits_to_float(bits));
    const float start_gain = state->current_gain;
    float end_gain = start_gain;

    if (in_data == NULL) {
        for (uint32_t b = 0; b < out_data->mNumberBuffers; ++b) {
            AudioBuffer out_buf = out_data->mBuffers[b];
            if (out_buf.mData != NULL && out_buf.mDataByteSize > 0) {
                memset(out_buf.mData, 0, out_buf.mDataByteSize);
            }
        }
        state->current_gain = target_gain;
        atomic_fetch_add_explicit(&state->callback_count, 1, memory_order_relaxed);
        return;
    }

    const uint32_t in_count = in_data->mNumberBuffers;
    const uint32_t out_count = out_data->mNumberBuffers;
    const uint32_t shared_count = in_count < out_count ? in_count : out_count;

    bool has_non_zero = false;
    const float eps = 1e-7f;

    for (uint32_t b = 0; b < shared_count; ++b) {
        const AudioBuffer in_buf = in_data->mBuffers[b];
        AudioBuffer out_buf = out_data->mBuffers[b];

        if (out_buf.mData == NULL || out_buf.mDataByteSize == 0) {
            continue;
        }
        if (in_buf.mData == NULL || in_buf.mDataByteSize == 0) {
            memset(out_buf.mData, 0, out_buf.mDataByteSize);
            continue;
        }

        const uint32_t copy_bytes = in_buf.mDataByteSize < out_buf.mDataByteSize
            ? in_buf.mDataByteSize
            : out_buf.mDataByteSize;
        const uint32_t sample_count = copy_bytes / (uint32_t)sizeof(float);

        const float *in_samples = (const float *)in_buf.mData;
        float *out_samples = (float *)out_buf.mData;

        if (sample_count == 0) {
            memset(out_buf.mData, 0, out_buf.mDataByteSize);
            continue;
        }

        const bool same_gain = fabsf(target_gain - start_gain) < 1e-5f;
        if (same_gain) {
            for (uint32_t i = 0; i < sample_count; ++i) {
                const float s = in_samples[i];
                if (!has_non_zero && fabsf(s) > eps) {
                    has_non_zero = true;
                }
                float scaled = s * target_gain;
                if (scaled > 1.0f) {
                    scaled = 1.0f;
                } else if (scaled < -1.0f) {
                    scaled = -1.0f;
                }
                out_samples[i] = scaled;
            }
            end_gain = target_gain;
        } else {
            const float step = (target_gain - start_gain) / (float)sample_count;
            float g = start_gain;
            for (uint32_t i = 0; i < sample_count; ++i) {
                g += step;
                const float s = in_samples[i];
                if (!has_non_zero && fabsf(s) > eps) {
                    has_non_zero = true;
                }
                float scaled = s * g;
                if (scaled > 1.0f) {
                    scaled = 1.0f;
                } else if (scaled < -1.0f) {
                    scaled = -1.0f;
                }
                out_samples[i] = scaled;
            }
            end_gain = target_gain;
        }

        if (out_buf.mDataByteSize > copy_bytes) {
            uint8_t *tail = ((uint8_t *)out_buf.mData) + copy_bytes;
            memset(tail, 0, out_buf.mDataByteSize - copy_bytes);
        }
    }

    // Zero any extra output buffers beyond in_data->mNumberBuffers
    for (uint32_t b = shared_count; b < out_count; ++b) {
        AudioBuffer out_buf = out_data->mBuffers[b];
        if (out_buf.mData != NULL && out_buf.mDataByteSize > 0) {
            memset(out_buf.mData, 0, out_buf.mDataByteSize);
        }
    }

    state->current_gain = end_gain;
    atomic_fetch_add_explicit(&state->callback_count, 1, memory_order_relaxed);
    if (has_non_zero) {
        atomic_fetch_add_explicit(&state->non_zero_buffer_count, 1, memory_order_relaxed);
    }
}
