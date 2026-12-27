import CoreGraphics
import RecordingKit
@testable import Capso

extension RecordingCoordinator {
    func stubRecorderStart(
        _ start: @escaping @MainActor (RecordingConfig, [CGWindowID], [CGWindowID]) async throws -> Void
    ) {
        startRecorder = { config, excluded, included, _, _ in
            try await start(config, excluded, included)
            return config.codec
        }
    }
}
