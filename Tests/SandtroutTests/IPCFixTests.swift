import XCTest
@testable import Sandtrout

final class IPCFixTests: XCTestCase {
    func testHeadParsesBeforeBodyArrives() {
        let raw = Data("POST /hook HTTP/1.1\r\nContent-Length: 100\r\nX-HT-Session: abc\r\n\r\npartial".utf8)
        guard case .complete(let head) = HookHTTPRequest.parseHead(raw) else { return XCTFail("the head is all there") }
        XCTAssertEqual(head.request.method, "POST")
        XCTAssertEqual(head.request.headers["x-ht-session"], "abc")
        XCTAssertEqual(head.length, 100)
        XCTAssertNil(head.request(in: raw), "the whole request still waits for its body")
    }

    func testHeadWaitsForTheBlankLine() {
        guard case .incomplete = HookHTTPRequest.parseHead(Data("POST /hook HTTP/1.1\r\nContent-Length: 5\r\n".utf8)) else {
            return XCTFail("the headers haven't ended")
        }
    }
}
