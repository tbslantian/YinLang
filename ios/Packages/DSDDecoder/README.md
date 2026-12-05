# YinLang DSD decoder package

This local SwiftPM package wraps the iOS universal **audio-full v0.7.3** binaries from media-kit/libmpv-darwin-build. It is used only for on-device DSD decoding. Ordinary playback remains on AVPlayer.

Package.swift and artifacts.json pin every archive URL and SHA-256 checksum. No floating branch or latest-release URL is used by the build. The upstream iOS binary headers and DSF/IFF demuxer and DSD decoder identities were inspected before selecting this flavor; a trimmed build containing DSD decoders alone is not sufficient.

The DSDDecoder Clang module exposes the upstream mpv client API. No Flutter runtime or video UI is included. The app configures libmpv for audio-only floating-point stereo PCM, with bounded memory prefetch and no persistent mpv disk cache. The app's existing offline cache stores the original DSF/DFF separately.

Corresponding source revisions, dependency licenses and rebuild recipes are documented by the pinned upstream release:
https://github.com/media-kit/libmpv-darwin-build/tree/v0.7.3

`Sources/DSDDecoder/FFmpeg6` contains the public FFmpeg 6.0 headers needed by the DSD-to-PCM bridge and their LGPL notices. They come from the [FFmpeg 6.0 source archive](https://ffmpeg.org/releases/ffmpeg-6.0.tar.xz), SHA-256 `57be87c22d9b49c112b6d24bc67d42508660e6b718b3db89c44e47e289137082`. The local `avconfig.h` describes the little-endian iOS framework slices.

Application acknowledgments and LGPL notices are included in YinLang/Resources/DSD-LICENSES.txt. Build the audio-full flavor when rebuilding these dependencies; do not substitute a default or encodersgpl flavor. All dependency changes require updating both recorded checksums and the workflow cache key.
