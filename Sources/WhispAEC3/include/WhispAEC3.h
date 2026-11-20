#ifndef WHISP_AEC3_H_
#define WHISP_AEC3_H_

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct WhispAEC3Processor WhispAEC3Processor;

/// Creates a mono render/capture AEC3 processor. Supported rates: 16, 32, and 48 kHz.
WhispAEC3Processor* whisp_aec3_create(int sample_rate_hz, int initial_delay_ms);

void whisp_aec3_destroy(WhispAEC3Processor* processor);

/// Number of samples required by each call (always 10 ms at the configured rate).
size_t whisp_aec3_frame_samples(const WhispAEC3Processor* processor);

/// Removes render echo from capture. Inputs and output use normalized float PCM [-1, 1].
bool whisp_aec3_process(WhispAEC3Processor* processor,
                        const float* render,
                        const float* capture,
                        float* output,
                        size_t sample_count);

/// Latest AEC3 delay estimate in milliseconds, or -1 before an estimate is available.
int whisp_aec3_delay_ms(const WhispAEC3Processor* processor);

#ifdef __cplusplus
}
#endif

#endif  // WHISP_AEC3_H_
