#ifndef C_ATOMIC_AUDIO_H
#define C_ATOMIC_AUDIO_H

#include <stdbool.h>
#include <stdint.h>
#include <CoreAudioTypes/CoreAudioBaseTypes.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MySoundAtomicGainState MySoundAtomicGainState;

/// Allocates and initializes a lock-free atomic gain state.
MySoundAtomicGainState * _Nullable mysound_gain_state_create(float initial_gain);

/// Frees the atomic gain state. Call ONLY after the RT IOProc has been destroyed.
void mysound_gain_state_destroy(MySoundAtomicGainState * _Nullable state);

/// Sets target gain (clamped to [0.0, 2.0]) lock-free.
void mysound_gain_state_set_gain(MySoundAtomicGainState * _Nonnull state, float gain);

/// Reads current target gain lock-free.
float mysound_gain_state_get_gain(const MySoundAtomicGainState * _Nonnull state);

/// Sets mute state lock-free.
void mysound_gain_state_set_muted(MySoundAtomicGainState * _Nonnull state, bool muted);

/// Reads mute state lock-free.
bool mysound_gain_state_get_muted(const MySoundAtomicGainState * _Nonnull state);

/// Sets the starting index in `in_data->mBuffers` where the Process Tap audio begins
/// (skipping preceding hardware microphone input buffers on combo devices).
void mysound_gain_state_set_input_buffer_offset(
    MySoundAtomicGainState * _Nonnull state,
    uint32_t offset
);

/// Reads the configured tap input buffer offset lock-free.
uint32_t mysound_gain_state_get_input_buffer_offset(
    const MySoundAtomicGainState * _Nonnull state
);

/// Resets callback & non-zero signal telemetry counters.
void mysound_gain_state_reset_telemetry(MySoundAtomicGainState * _Nonnull state);

/// Reads callback & non-zero buffer telemetry counters lock-free.
void mysound_gain_state_read_telemetry(
    const MySoundAtomicGainState * _Nonnull state,
    uint64_t * _Nullable callbacks,
    uint64_t * _Nullable non_zero_buffers
);

/// Strictly real-time-safe buffer gain processor supporting interleaved and planar layouts.
/// Zero allocations, zero locks, zero syscalls, zero Swift/ObjC calls.
void mysound_process_audio_buffers(
    MySoundAtomicGainState * _Nonnull state,
    const AudioBufferList * _Nullable in_data,
    AudioBufferList * _Nullable out_data
);

#ifdef __cplusplus
}
#endif

#endif /* C_ATOMIC_AUDIO_H */
