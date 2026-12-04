import Testing
@testable import InterleaveMac

struct HerdrAttachmentTests {
    @Test func buildsAnAttachCommandForTheExactSocketAndLocalID() {
        #expect(HerdrAttachment.command(socket: "/tmp/ben's test/default.sock", terminal: "t1b")
                == "HC_SOCKET='/tmp/ben'\\''s test/default.sock' hc attach t1b")
    }

    @Test func rejectsUnexpectedTargets() {
        for terminal in ["t1;pwd", "t7\n", "box/t7", "default", "-h", "t0"] {
            #expect(HerdrAttachment.command(socket: "/tmp/core.sock", terminal: terminal) == nil)
        }
        for socket in ["core.sock", "/tmp/first\nsecond"] {
            #expect(HerdrAttachment.command(socket: socket, terminal: "t1") == nil)
        }
    }
}
