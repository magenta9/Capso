import Darwin
import Foundation

public struct DeliveryFileIdentity: Equatable, Sendable {
    let deviceID: dev_t
    let inode: ino_t
    public let fileSize: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    public nonisolated static func of(_ url: URL) -> DeliveryFileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return DeliveryFileIdentity(
            deviceID: info.st_dev,
            inode: info.st_ino,
            fileSize: Int64(info.st_size),
            modifiedSeconds: info.st_mtimespec.tv_sec,
            modifiedNanoseconds: info.st_mtimespec.tv_nsec
        )
    }
}
