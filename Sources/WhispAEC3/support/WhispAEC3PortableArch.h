#ifndef WHISP_AEC3_PORTABLE_ARCH_H_
#define WHISP_AEC3_PORTABLE_ARCH_H_

// Pre-empt WebRTC's architecture header so the same SwiftPM target can build both slices of a
// universal macOS binary without per-file SIMD compiler flags. AEC3 then selects its portable C++
// implementations; macOS supported by Whisp is 64-bit little-endian on both architectures.
#define RTC_BASE_SYSTEM_ARCH_H_
#define WEBRTC_ARCH_64_BITS
#define WEBRTC_ARCH_LITTLE_ENDIAN

#endif  // WHISP_AEC3_PORTABLE_ARCH_H_
