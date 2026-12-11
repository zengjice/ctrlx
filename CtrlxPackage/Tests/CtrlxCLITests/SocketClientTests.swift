import Darwin
import Foundation
import Testing
@testable import CtrlxCLI

struct SocketClientTests {
    @Test(arguments: [EPERM, EPIPE, ECONNRESET], [0, 3])
    func writeFailurePreservesCauseAndProgress(_ failure: Int32, sentBytes: Int) {
        let request = Data("private socket request".utf8)
        var calls = 0
        do {
            try SocketClient.writeAll(request) { _ in
                calls += 1
                if calls == 1, sentBytes > 0 {
                    return sentBytes
                }
                errno = failure
                return -1
            }
            Issue.record("The failed write must propagate")
        } catch let CLIError.writeFailed(code, sent, total) {
            #expect(code == failure && sent == sentBytes && total == request.count)
            #expect(calls == (sentBytes == 0 ? 1 : 2))
            let message = CLIError.writeFailed(code: code, sent: sent, total: total).description
            #expect(message.contains("errno \(failure)"))
            #expect(message.contains("sent \(sentBytes)/\(request.count) bytes"))
            #expect(message.contains("Request was not retried"))
            #expect(!message.contains("private socket request"))
        } catch {
            Issue.record("Unexpected write failure: \(error)")
        }
    }

    @Test
    func writeShutdownReportsNativeFailureWithoutRetrying() throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.ENFILE) }
        defer {
            close(descriptors[0])
            close(descriptors[1])
        }
        var noSIGPIPE: Int32 = 1
        guard setsockopt(descriptors[0], SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout.size(ofValue: noSIGPIPE))) == 0 else {
            throw POSIXError(.EINVAL)
        }
        guard shutdown(descriptors[0], SHUT_WR) == 0 else { throw POSIXError(.EINVAL) }
        let request = Data("private request\n".utf8)
        var calls = 0
        do {
            try SocketClient.writeAll(request) { bytes in
                calls += 1
                return Darwin.write(descriptors[0], bytes.baseAddress, bytes.count)
            }
            Issue.record("The shut-down write side must fail the write")
        } catch let CLIError.writeFailed(code, sent, total) {
            #expect(code == EPIPE && sent == 0 && total == request.count)
            #expect(calls == 1)
        }
    }

    @Test
    func zeroWriteDoesNotReportAStaleErrno() {
        do {
            try SocketClient.writeAll(Data([1])) { _ in
                errno = EINTR
                return 0
            }
            Issue.record("A zero-byte write cannot finish the request")
        } catch let CLIError.writeFailed(code, sent, total) {
            #expect(code == EIO && sent == 0 && total == 1)
        } catch {
            Issue.record("Unexpected zero-byte write failure: \(error)")
        }
    }

    @Test
    func shortWritesContinueOnlyUnsentBytes() throws {
        let bytes = Data(String(repeating: "分块数据\n", count: 10_000).utf8)
        var output = Data()
        var interrupted = false
        try SocketClient.writeAll(bytes) { remaining in
            if !interrupted {
                interrupted = true
                errno = EINTR
                return -1
            }
            let count = min(remaining.count, 173)
            output.append(contentsOf: remaining.prefix(count))
            return count
        }
        #expect(output == bytes)
        for count in [0, -1] {
            #expect(throws: CLIError.self) {
                try SocketClient.writeAll(bytes) { _ in
                    errno = EPIPE
                    return count
                }
            }
        }
    }
}
