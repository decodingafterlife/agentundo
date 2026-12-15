import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

/// A checkpoint tells a change made before its marker from one made after it by comparing an
/// item's change time with the marker file's (`Watcher.review`). That holds only while:
/// - our own copies leave the source's change time alone (else every file we copy while a
///   checkpoint is pending would count as changed after it, and every checkpoint would be
///   approximate);
/// - an item changed before the marker is created has an earlier change time than the marker.
/// These tests fail if a macOS release changes either.
@Suite("Change times checkpoints rely on", .temporaryAPFSVolume, .timeLimit(.minutes(5)))
struct ChangeTimeTests {
    private static func changeTime(_ path: String) throws -> FileTime {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileTime(info.st_ctimespec)
    }

    @Test("cloning a file (clonefile with and without CLONE_ACL, copyfile with COPYFILE_CLONE_FORCE), a symlink and a folder leaves the source's change time as it was",
          .safety("M80"))
    func cloningKeepsTheSourceChangeTime() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let root = try volume.makeScratchDirectory().path
        let file = root + "/file.txt"
        let link = root + "/link"
        let folder = root + "/folder"
        try Data("contents".utf8).write(to: URL(fileURLWithPath: file))
        try setExtendedAttribute(file, "com.example.test", Data("value".utf8))
        try denyDelete(file)
        guard symlink("file.txt", link) == 0, mkdir(folder, 0o755) == 0 else { throw POSIXError(.EIO) }
        try Data("inside".utf8).write(to: URL(fileURLWithPath: folder + "/inner.txt"))
        // Change times are taken after a pause, so a change time moved by the clone cannot equal it.
        try await Task.sleep(for: .milliseconds(20))
        let before = try [file, link, folder, folder + "/inner.txt"].map(Self.changeTime)

        let copies = root + "/copies"
        guard mkdir(copies, 0o755) == 0 else { throw POSIXError(.EIO) }
        try await offPool {
            for (index, flags) in [UInt32(CLONE_NOFOLLOW), UInt32(CLONE_NOFOLLOW | CLONE_ACL)].enumerated() {
                guard clonefile(file, copies + "/clone\(index)", flags) == 0 else { throw POSIXError(.EIO) }
            }
            guard copyfile(file, copies + "/copyfile", nil,
                           copyfile_flags_t(COPYFILE_CLONE_FORCE | COPYFILE_ALL | COPYFILE_NOFOLLOW)) == 0,
                  clonefile(link, copies + "/link", UInt32(CLONE_NOFOLLOW)) == 0,
                  clonefile(folder, copies + "/folder", UInt32(CLONE_NOFOLLOW | CLONE_ACL)) == 0
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        let after = try [file, link, folder, folder + "/inner.txt"].map(Self.changeTime)
        #expect(after == before)
    }

    @Test("a capture through the store, and a baseline, leave every source item's change time as it was: files with xattrs and an ACL, symlinks, folders",
          .safety("M80"))
    func capturesKeepTheSourceChangeTime() async throws {
        try await StoreFixture.with(files: ["a.txt": "a", "dir/b.txt": "b", "dir/deeper/c.txt": "c"]) { fixture in
            try setExtendedAttribute(fixture.path("a.txt"), "com.example.test", Data("value".utf8))
            try denyDelete(fixture.path("dir/b.txt"))
            guard symlink("a.txt", fixture.path("link")) == 0 else { throw POSIXError(.EIO) }
            let paths = ["", "a.txt", "dir", "dir/b.txt", "dir/deeper", "dir/deeper/c.txt", "link"]
            try await Task.sleep(for: .milliseconds(20))
            let before = try paths.map { try Self.changeTime(fixture.path($0)) }

            let (folder, _) = try await fixture.store.watch(fixture.watched)  // the baseline copies everything
            #expect(try paths.map { try Self.changeTime(fixture.path($0)) } == before)

            try fixture.write("new.txt", "n")
            try fixture.write("a.txt", "a2")  // a new version is copied too
            try await Task.sleep(for: .milliseconds(20))
            let beforeCapture = try paths.map { try Self.changeTime(fixture.path($0)) }
            _ = try await fixture.store.capture(folder: folder.id, paths: ["new.txt", "a.txt", "dir"])
            #expect(try paths.map { try Self.changeTime(fixture.path($0)) } == beforeCapture)
        }
    }

    @Test("an item changed before a marker file is created has an earlier change time than the marker, 500 times in a row",
          .safety("M80"))
    func changesBeforeAMarkerAreEarlier() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let root = try volume.makeScratchDirectory().path
        let failures = try await offPool { () -> [String] in
            var failures: [String] = []
            for round in 0..<500 {
                let file = root + "/f\(round % 10)"
                let descriptor = open(file, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o644)
                guard descriptor >= 0 else { throw POSIXError(.EIO) }
                _ = write(descriptor, "\(round)", "\(round)".utf8.count)
                close(descriptor)
                let marker = root + "/marker\(round)"
                let markerDescriptor = open(marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard markerDescriptor >= 0 else { throw POSIXError(.EIO) }
                var info = stat()
                fstat(markerDescriptor, &info)
                close(markerDescriptor)
                unlink(marker)
                let changed = try Self.changeTime(file)
                if !Watcher.isEarlier(changed, than: FileTime(info.st_ctimespec)) {
                    failures.append("round \(round): \(changed) vs marker \(FileTime(info.st_ctimespec))")
                }
            }
            return failures
        }
        #expect(failures.isEmpty, "\(failures.prefix(5))")
    }
}
