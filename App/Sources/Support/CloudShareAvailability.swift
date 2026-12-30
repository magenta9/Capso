import Observation
import ShareKit

/// Upload controls follow the live service, including when saved settings
/// are unusable in Offline Mode or while the Keychain is locked.
@MainActor @Observable
final class CloudShareAvailability {
    static let shared = CloudShareAvailability()
    private(set) var isAvailable = false

    func update(with coordinator: ShareCoordinator?, onChange: (Bool) -> Void = { _ in }) {
        let available = coordinator != nil
        guard isAvailable != available else { return }
        isAvailable = available
        onChange(available)
    }
}
