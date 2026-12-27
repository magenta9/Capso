import CapsoTestSupport
import Foundation
import os
import Testing
@testable import SharedKit

@Suite("VideoCodec & W0 AppSettings Contracts")
struct VideoCodecAndSettingsContractTests {
    @Test("VideoCodec codable round-trip and cases")
    func videoCodecCodable() throws {
        #expect(VideoCodec.allCases == [.h264, .hevc])
        let encoded = try JSONEncoder().encode(VideoCodec.hevc)
        let decoded = try JSONDecoder().decode(VideoCodec.self, from: encoded)
        #expect(decoded == .hevc)
        _ = VideoCodec.h264.isHardwareSupported
        _ = VideoCodec.isHardwareHEVCSupported
    }

    @Test("VideoCodec hardware capability cache queries once on success and caches explicit unsupported")
    func hardwareCapabilityCacheMemoizesSuccessfulSnapshot() {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let cache = VideoCodec.HardwareCapabilityCache {
            calls.withLock { $0 += 1 }
            return .init(h264: true, hevc: false)
        }

        #expect(cache.isSupported(.h264) == true)
        #expect(cache.isSupported(.hevc) == false)
        #expect(cache.isSupported(.hevc) == false)
        #expect(cache.isSupported(.h264) == true)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test("VideoCodec hardware capability cache does not permanently cache enumeration failures")
    func hardwareCapabilityCacheRetriesAfterEnumerationFailure() {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let cache = VideoCodec.HardwareCapabilityCache {
            let attempt = calls.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                return nil // Simulate transient VTCopyVideoEncoderList failure
            }
            return .init(h264: true, hevc: true)
        }

        // Transient failure returns conservative fallback without poisoning cache.
        #expect(cache.isSupported(.hevc) == false)
        #expect(calls.withLock { $0 } == 1)

        // Next call retries enumeration and caches the real result.
        #expect(cache.isSupported(.hevc) == true)
        #expect(cache.isSupported(.h264) == true)
        #expect(calls.withLock { $0 } == 2)
    }

    @Test("AppSettings persists codec and teleprompter settings and falls back to legacy videoExportCodec")
    func newSettingsRoundTrip() throws {
        try withIsolatedAppSettings(prefix: "com.capso.tests.w0") { settings, defaults in
            #expect(settings.recordingVideoCodec == .h264)
            #expect(settings.teleprompterText.isEmpty)
            #expect(settings.teleprompterFontSize == 24.0)
            #expect(settings.teleprompterSpeed == 40.0)

            let expectedCodec: VideoCodec = VideoCodec.hevc.isHardwareSupported ? .hevc : .h264
            settings.recordingVideoCodec = .hevc
            settings.teleprompterText = "Hello world"
            settings.teleprompterFontSize = 32.0
            settings.teleprompterSpeed = 55.0

            let reloaded = AppSettings(defaults: defaults)
            #expect(reloaded.recordingVideoCodec == expectedCodec)
            #expect(reloaded.teleprompterText == "Hello world")
            #expect(reloaded.teleprompterFontSize == 32.0)
            #expect(reloaded.teleprompterSpeed == 55.0)
        }

        try withIsolatedUserDefaults(prefix: "com.capso.tests.w0.legacyCodec") { defaults in
            defaults.set(VideoCodec.hevc.rawValue, forKey: "videoExportCodec")
            let settings = AppSettings(defaults: defaults)
            let expectedCodec: VideoCodec = VideoCodec.hevc.isHardwareSupported ? .hevc : .h264
            #expect(settings.recordingVideoCodec == expectedCodec)
        }
    }

    @Test("Only an effective HEVC preference needs hardware discovery")
    func hardwareDiscoveryFollowsCodecResolution() {
        var queries = 0
        func supportsHEVC() -> Bool {
            queries += 1
            return true
        }
        func resolve(_ stored: String?, legacy: String? = nil) -> VideoCodec {
            AppSettings.resolvedRecordingVideoCodec(
                stored: stored, legacy: legacy, isHEVCSupported: supportsHEVC()
            )
        }

        #expect(resolve(nil) == .h264)
        #expect(resolve(nil, legacy: "h264") == .h264)
        #expect(resolve("h264", legacy: "hevc") == .h264)
        #expect(resolve("unknown", legacy: "hevc") == .h264)
        #expect(queries == 0)

        #expect(resolve("hevc", legacy: "h264") == .hevc)
        #expect(queries == 1)
        #expect(resolve(nil, legacy: "hevc") == .hevc)
        #expect(queries == 2)
    }
}
