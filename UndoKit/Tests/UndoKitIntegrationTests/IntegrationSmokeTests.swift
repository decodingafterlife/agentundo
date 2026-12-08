import Testing
@testable import UndoKit

// Integration tests run on temporary APFS disk images. The disk-image helper arrives with the
// "test seams" plan item; this smoke test keeps the target building until then.
@Test func engineLinks() {
    #expect(!UndoKitInfo.version.isEmpty)
}
