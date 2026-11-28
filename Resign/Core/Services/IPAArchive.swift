import CArchive
import Darwin
import Foundation

/// Extracts into a newly created, private workspace. Only regular files and
/// directories are materialized. Count implicit directories as well as ZIP entries.
struct IPAArchive {
    var maxBytes: Int64 = 8 * 1024 * 1024 * 1024
    var maxEntries = 100_000
    private typealias ArchiveError = IPASigner.SigningError

    func extract(_ input: URL, to destination: URL, deadline: ContinuousClock.Instant) throws {
        try checkDeadline(deadline)
        let file = try FileHandle(forReadingFrom: input)
        defer { try? file.close() }
        guard try file.read(upToCount: 4) == Data([0x50, 0x4b, 0x03, 0x04]) else {
            throw ArchiveError("IPA 文件不是有效的 ZIP 归档。")
        }
        try file.seek(toOffset: 0)
        guard let archive = archive_read_new() else { throw ArchiveError("无法创建 ZIP 读取器。") }
        defer { archive_read_free(archive) }
        guard archive_read_support_format_zip_seekable(archive) == ARCHIVE_OK,
              archive_read_open_fd(archive, file.fileDescriptor, 64 * 1024) == ARCHIVE_OK
        else { throw readError(archive) }

        let fm = FileManager.default
        let volume = try fm.attributesOfFileSystem(forPath: destination.deletingLastPathComponent().path)
        guard let free = volume[.systemFreeSize] as? NSNumber else { throw ArchiveError("无法确定解包卷的可用空间。") }
        let budget = min(maxBytes, free.int64Value - 1024 * 1024 * 1024)
        guard budget > 0 else { throw ArchiveError("解包 IPA 需要为磁盘保留 1 GiB 可用空间。") }
        guard mkdir(destination.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            try unpack(archive, to: destination, budget: budget, deadline: deadline)
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }

    private func unpack(_ archive: OpaquePointer, to destination: URL, budget: Int64, deadline: ContinuousClock.Instant) throws {
        var remaining = budget
        var entries = 0
        var items = 0
        var buffer = Data(count: 64 * 1024)
        let limitError = ArchiveError("IPA 展开大小超过解包上限或可用磁盘空间。")
        let countError = ArchiveError("IPA 的文件和目录数量超过解包上限。")

        while true {
            try checkDeadline(deadline)
            var header: OpaquePointer?
            let status = archive_read_next_header(archive, &header)
            if status == ARCHIVE_EOF { return }
            guard status == ARCHIVE_OK, let entry = header else { throw readError(archive) }
            entries += 1
            guard entries <= maxEntries else { throw countError }

            guard let raw = archive_entry_pathname_utf8(entry), let path = String(validatingUTF8: raw),
                  !path.hasPrefix("/"), archive_entry_hardlink(entry) == nil, archive_entry_symlink(entry) == nil
            else { throw ArchiveError("IPA 包含无效路径、链接或特殊文件。") }
            let parts = path.split(separator: "/").filter { $0 != "." }
            let mode = archive_entry_mode(entry)
            let kind = mode & S_IFMT
            let isDirectory = kind == S_IFDIR
            guard !parts.contains(".."), isDirectory || (kind == S_IFREG && !parts.isEmpty) else {
                throw ArchiveError("IPA 包含无效路径、链接或特殊文件。")
            }
            var target = destination
            for part in parts.prefix(isDirectory ? parts.count : parts.count - 1) {
                target.appendPathComponent(String(part), isDirectory: true)
                var existing = stat()
                if lstat(target.path, &existing) == 0 {
                    guard existing.st_mode & S_IFMT == S_IFDIR else { throw ArchiveError("IPA 中的文件和目录路径冲突。") }
                } else {
                    guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    guard items < maxEntries else { throw countError }
                    guard mkdir(target.path, 0o755) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    items += 1
                }
            }
            if isDirectory { continue }
            items += 1
            guard items <= maxEntries else { throw countError }
            let size = archive_entry_size(entry)
            guard size >= 0, size <= remaining else { throw limitError }
            target.appendPathComponent(String(parts[parts.count - 1]))
            let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644 | (mode & 0o111))
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            while true {
                try checkDeadline(deadline)
                let count = buffer.withUnsafeMutableBytes { archive_read_data(archive, $0.baseAddress, $0.count) }
                guard count >= 0 else { throw readError(archive) }
                if count == 0 { break }
                guard Int64(count) <= remaining else { throw limitError }
                try output.write(contentsOf: buffer.prefix(count))
                remaining -= Int64(count)
            }
            try output.close()
        }
    }

    private func checkDeadline(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw ArchiveError("IPA 解包超过设定时限。") }
    }

    private func readError(_ archive: OpaquePointer) -> ArchiveError {
        ArchiveError("解包 IPA 失败：" + (archive_error_string(archive).map { String(cString: $0) } ?? "无法读取 ZIP"))
    }
}
