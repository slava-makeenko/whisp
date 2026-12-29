#include "WhispAEC3.h"

#include <algorithm>
#include <cmath>
#include <memory>

#include "api/echo_canceller3_config.h"
#include "api/echo_canceller3_factory.h"
#include "api/echo_control.h"
#include "api/environment.h"
#include "audio_processing/audio_buffer.h"

struct WhispAEC3Processor {
  explicit WhispAEC3Processor(int rate, int initial_delay_ms)
      : sample_rate_hz(rate),
        frame_samples(static_cast<size_t>(rate / 100)),
        render_buffer(rate, 1, rate, 1, rate, 1),
        capture_buffer(rate, 1, rate, 1, rate, 1) {
    webrtc::EchoCanceller3Config config;
    // AEC3 works internally in 4 ms blocks. This is only its starting point; its delay estimator
    // continues adapting to the actual speaker-to-microphone path in the recording.
    config.delay.default_delay =
        static_cast<size_t>(std::clamp(initial_delay_ms / 4, 0, 5000));
    config.filter.initial_state_seconds = 0.5f;
    config.filter.conservative_initial_phase = false;
    webrtc::EchoCanceller3Factory factory(config);
    echo_control = factory.Create(environment, rate, 1, 1);
  }

  const int sample_rate_hz;
  const size_t frame_samples;
  webrtc::Environment environment;
  webrtc::AudioBuffer render_buffer;
  webrtc::AudioBuffer capture_buffer;
  std::unique_ptr<webrtc::EchoControl> echo_control;
};

WhispAEC3Processor* whisp_aec3_create(int sample_rate_hz,
                                      int initial_delay_ms) {
  if (sample_rate_hz != 16000 && sample_rate_hz != 32000 &&
      sample_rate_hz != 48000) {
    return nullptr;
  }
  return new WhispAEC3Processor(sample_rate_hz, initial_delay_ms);
}

void whisp_aec3_destroy(WhispAEC3Processor* processor) { delete processor; }

size_t whisp_aec3_frame_samples(const WhispAEC3Processor* processor) {
  return processor ? processor->frame_samples : 0;
}

bool whisp_aec3_process(WhispAEC3Processor* processor,
                        const float* render,
                        const float* capture,
                        float* output,
                        size_t sample_count) {
  if (!processor || !render || !capture || !output ||
      sample_count != processor->frame_samples) {
    return false;
  }

  float* render_data = processor->render_buffer.channels()[0];
  float* capture_data = processor->capture_buffer.channels()[0];
  for (size_t i = 0; i < sample_count; ++i) {
    // This AudioBuffer generation uses S16-scaled floats internally.
    render_data[i] = std::clamp(render[i], -1.0f, 1.0f) * 32767.0f;
    capture_data[i] = std::clamp(capture[i], -1.0f, 1.0f) * 32767.0f;
  }

  // AEC3 reads and writes the 16 kHz bands, not the full-band samples. Above 16 kHz the bands only
  // exist after an explicit split, and the result only reaches the full band after a merge.
  const bool banded = processor->sample_rate_hz > 16000;
  if (banded) processor->render_buffer.SplitIntoFrequencyBands();
  processor->echo_control->AnalyzeRender(&processor->render_buffer);
  processor->echo_control->AnalyzeCapture(&processor->capture_buffer);
  if (banded) processor->capture_buffer.SplitIntoFrequencyBands();
  processor->echo_control->ProcessCapture(&processor->capture_buffer,
                                          /*level_change=*/false);
  if (banded) processor->capture_buffer.MergeFrequencyBands();

  const float* cleaned = processor->capture_buffer.channels_const()[0];
  for (size_t i = 0; i < sample_count; ++i) {
    output[i] = std::clamp(cleaned[i] / 32767.0f, -1.0f, 1.0f);
  }
  return true;
}

int whisp_aec3_delay_ms(const WhispAEC3Processor* processor) {
  return processor ? processor->echo_control->GetMetrics().delay_ms : -1;
}
