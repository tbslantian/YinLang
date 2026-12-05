// swift-tools-version:5.9
import PackageDescription

// Pinned media-kit audio-full build. Default/trimmed builds omit DSF/IFF.
let package = Package(
    name: "DSDDecoder",
    platforms: [.iOS(.v17)],
    products: [.library(name: "DSDDecoder", targets: ["DSDDecoder"])],
    targets: [
        .target(name: "DSDDecoder", dependencies: ["Avcodec", "Avfilter", "Avformat", "Avutil", "Mbedcrypto", "Mbedtls", "Mbedx509", "Mpv", "Swresample", "Swscale"],
                exclude: ["FFmpeg6/COPYING.LGPLv2.1", "FFmpeg6/COPYING.LGPLv3"],
                publicHeadersPath: "include",
                cSettings: [.headerSearchPath("FFmpeg6")],
                linkerSettings: [
                    .linkedFramework("Foundation"),
                    .linkedFramework("AVFoundation"),
                    .linkedFramework("AudioToolbox"),
                    .linkedFramework("CoreAudio"),
                    .linkedFramework("CoreFoundation"),
                    .linkedFramework("CoreMedia"),
                    .linkedFramework("CoreVideo"),
                    .linkedFramework("VideoToolbox"),
                    .linkedFramework("CoreGraphics"),
                    .linkedFramework("QuartzCore"),
                    .linkedFramework("Security"),
                    .linkedLibrary("z"),
                    .linkedLibrary("bz2"),
                    .linkedLibrary("iconv"),
                    .linkedLibrary("resolv"),
                    .linkedLibrary("xml2"),
                    .linkedLibrary("c++"),
                ]),
        .binaryTarget(name: "Avcodec", url: "https://github.com/media-kit/libmpv-darwin-build/releases/download/v0.7.3/libmpv-xcframeworks_v0.7.3_ios-universal-audio-full_Avcodec.zip", checksum: "585738e67414f7d035b335794c39c45f547cfa0fe27b9d0594aa1057b23243e1"),
        .binaryTarget(name: "Avfilter", url: "https://github.com/media-kit/libmpv-darwin-build/releases/download/v0.7.3/libmpv-xcframeworks_v0.7.3_ios-universal-audio-full_Avfilter.zip", checksum: "5f43f1be0d6a562f1d3015ca423e8fa6290456e0b2c6ae6c94642cc2663530fd"),
        .binaryTarget(name: "Avformat", url: "https://github.com/media-kit/libmpv-darwin-build/releases/download/v0.7.3/libmpv-xcframeworks_v0.7.3_ios-universal-audio-full_Avformat.zip", checksum: "60a463e1de366ca449a5792b5a2ceabf5ce88fce51ba21d19abe8b84cad433bc"),
        .binaryTarget(name: "Avutil", url: "https://github.com/media-kit/libmpv-darwin-build/releases/download/v0.7.3/libmpv-xcframeworks_v0.7.3_ios-universal-audio-full_Avutil.zip", checksum: "570f2bbbfa0fc4c4669e0d923bf31ad96b8d9a37a0903b8f50170dd497d58c90"),
        .binaryTarget(name: "Mbedcrypto", url: "https://github.com/media-kit/libmpv-darwin-build/releases/download/v0.7.3/libmpv-xcframeworks_v0.7.3_ios-universal-audio-full_Mbedcrypto.zip", checksum: "3d4f49fcd48d65d89ecbd6a08b6a15489ec52badec9c318a2a5fa0e2e576e7d6"),
        .binaryTarget(name: "Mbedtls", url: "https://github.com/media-kit/libmpv-darwin-build/releases/download/v0.7.3/libmpv-xcframeworks_v0.7.3_ios-universal-audio-full_Mbedtls.zip", checksum: "9dc33c09ae5ae58ac17bc93a31f21dd3fb963c2bb10bc6903b531a8e109b528f"),
        .binaryTarget(name: "Mbedx509", url: "https://github.com/media-kit/libmpv-darwin-build/releases/download/v0.7.3/libmpv-xcframeworks_v0.7.3_ios-universal-audio-full_Mbedx509.zip", checksum: "bb9474a944d199b7b08c1304be08f4ec6e5ecd96bb1d9ae61adc2b54836f59e9"),
        .binaryTarget(name: "Mpv", url: "https://github.com/media-kit/libmpv-darwin-build/releases/download/v0.7.3/libmpv-xcframeworks_v0.7.3_ios-universal-audio-full_Mpv.zip", checksum: "0ff269119212815a24cd612d7b87e13cd9fe7c2401dba7bacbc5e55cf8ab5ce1"),
        .binaryTarget(name: "Swresample", url: "https://github.com/media-kit/libmpv-darwin-build/releases/download/v0.7.3/libmpv-xcframeworks_v0.7.3_ios-universal-audio-full_Swresample.zip", checksum: "322ec45c20bfb52bfe778acfb947645affce3867f07484cfb42972653feff818"),
        .binaryTarget(name: "Swscale", url: "https://github.com/media-kit/libmpv-darwin-build/releases/download/v0.7.3/libmpv-xcframeworks_v0.7.3_ios-universal-audio-full_Swscale.zip", checksum: "aea8aab523539c164629e10e21c47803034caf9aa16358e0f85411b62f15e8df"),
    ]
)
