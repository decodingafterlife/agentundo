import Darwin
import Foundation

/// An item's ACL as `setattrlist` takes it (`ATTR_CMN_EXTENDED_SECURITY`: an `attrreference_t`
/// followed by the `kauth_filesec`), read and written without opening or following the item. A
/// restore clears the ACL of its temporary clone, since a "deny delete" entry would stop it from being
/// renamed into place, and sets it again once every item is in place.
enum RestoreACL {
    /// The ACL of `name` in `directory`, or nil if it has none.
    static func read(_ name: String, in directory: Int32) throws -> [UInt8]? {
        var request = StoreUnlock.attributes(common: Int32(bitPattern: ATTR_CMN_RETURNED_ATTRS) | ATTR_CMN_EXTENDED_SECURITY)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let result = buffer.withUnsafeMutableBytes {
            getattrlistat(directory, name, &request, $0.baseAddress, $0.count, UInt(FSOPT_NOFOLLOW))
        }
        guard result == 0 else { throw RestoreExecutor.Failure.system("getattrlistat(acl)", errno) }
        return reference(in: buffer)
    }

    /// Whether the ACL has an entry that denies deleting the item (`KAUTH_ACE_DENY` with
    /// `KAUTH_VNODE_DELETE`): then the item cannot be renamed over or deleted. Layout of
    /// `kauth_filesec` (spelled out: `<sys/kauth.h>` is not visible to Swift): magic, owner and group
    /// GUIDs (36 bytes), then `kauth_acl`: entry count, flags, and 24-byte entries (GUID, flags,
    /// rights). Read in either byte order, told apart by the magic.
    static func deniesDelete(_ filesec: [UInt8]) -> Bool {
        guard filesec.count >= 44 else { return false }
        let magic: UInt32 = 0x012C_C16D
        func word(_ offset: Int) -> UInt32 {
            filesec.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        }
        let swapped: Bool
        if word(0) == magic {
            swapped = false
        } else if word(0).byteSwapped == magic {
            swapped = true
        } else {
            return false
        }
        func value(_ offset: Int) -> UInt32 { swapped ? word(offset).byteSwapped : word(offset) }
        let count = value(36)
        guard count != 0xFFFF_FFFF else { return false }  // KAUTH_FILESEC_NOACL
        let deny: UInt32 = 2, kindMask: UInt32 = 0xF, deleteRight: UInt32 = 1 << 4
        for index in 0..<Int(min(count, 128)) {
            let entry = 44 + index * 24
            guard entry + 24 <= filesec.count else { break }
            if value(entry + 16) & kindMask == deny && value(entry + 20) & deleteRight != 0 { return true }
        }
        return false
    }

    /// The ACL of the open item `fd`, or nil if it has none.
    static func read(_ fd: Int32) throws -> [UInt8]? {
        var request = StoreUnlock.attributes(common: Int32(bitPattern: ATTR_CMN_RETURNED_ATTRS) | ATTR_CMN_EXTENDED_SECURITY)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let result = buffer.withUnsafeMutableBytes { fgetattrlist(fd, &request, $0.baseAddress, $0.count, 0) }
        guard result == 0 else { throw RestoreExecutor.Failure.system("fgetattrlist(acl)", errno) }
        return reference(in: buffer)
    }

    /// The ACL's entry count, flags and entries from a `kauth_filesec` (after its magic and owner
    /// and group GUIDs), nil for none: what two items with the same ACL have in common.
    static func entries(of filesec: [UInt8]?) throws -> [UInt8]? {
        guard let filesec, filesec.count >= 44 else { return nil }
        let count = filesec.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 36, as: UInt32.self) }
        if count == 0xFFFF_FFFF || count.byteSwapped == 0xFFFF_FFFF || count == 0 { return nil }  // KAUTH_FILESEC_NOACL, empty
        return Array(filesec[36...])
    }

    /// Sets the ACL read by `read` on the open item `fd`, or removes its ACL if `filesec` is nil.
    static func write(_ filesec: [UInt8]?, to fd: Int32) throws {
        guard let filesec else {
            var request = StoreUnlock.attributes(common: ATTR_CMN_EXTENDED_SECURITY)
            var noACL = StoreUnlock.noACLRequest
            guard fsetattrlist(fd, &request, &noACL, StoreUnlock.noACLRequestSize, 0) == 0 else {
                throw RestoreExecutor.Failure.system("fsetattrlist(no acl)", errno)
            }
            return
        }
        var data = request(filesec)
        var request = StoreUnlock.attributes(common: ATTR_CMN_EXTENDED_SECURITY)
        let result = data.withUnsafeMutableBytes { fsetattrlist(fd, &request, $0.baseAddress, $0.count, 0) }
        guard result == 0 else { throw RestoreExecutor.Failure.system("fsetattrlist(acl)", errno) }
    }

    private static func request(_ filesec: [UInt8]) -> [UInt8] {
        var data = [UInt8]()
        withUnsafeBytes(of: UInt32(8).littleEndian) { data += $0 }
        withUnsafeBytes(of: UInt32(filesec.count).littleEndian) { data += $0 }
        data += filesec
        while data.count % 4 != 0 { data.append(0) }
        return data
    }

    /// The `kauth_filesec` in a `getattrlist` reply: length, attribute_set_t (5 words, common
    /// attributes first), then the attribute reference.
    private static func reference(in buffer: [UInt8]) -> [UInt8]? {
        func word(_ offset: Int) -> UInt32 {
            buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        }
        let returned = word(4)
        guard returned & UInt32(bitPattern: ATTR_CMN_EXTENDED_SECURITY) != 0 else { return nil }
        let referenceAt = 4 + 20
        let dataOffset = Int(Int32(bitPattern: word(referenceAt))), length = Int(word(referenceAt + 4))
        let start = referenceAt + dataOffset
        guard length > 0, start >= referenceAt, start + length <= Int(word(0)) else { return nil }
        return Array(buffer[start..<(start + length)])
    }

    /// Sets the ACL read by `read` on `name` in `directory`.
    static func write(_ filesec: [UInt8], to name: String, in directory: Int32) throws {
        var data = [UInt8]()
        withUnsafeBytes(of: UInt32(8).littleEndian) { data += $0 }
        withUnsafeBytes(of: UInt32(filesec.count).littleEndian) { data += $0 }
        data += filesec
        while data.count % 4 != 0 { data.append(0) }
        var request = StoreUnlock.attributes(common: ATTR_CMN_EXTENDED_SECURITY)
        let result = data.withUnsafeMutableBytes {
            setattrlistat(directory, name, &request, $0.baseAddress, $0.count, UInt32(FSOPT_NOFOLLOW))
        }
        guard result == 0 else { throw RestoreExecutor.Failure.system("setattrlistat(acl)", errno) }
    }
}
