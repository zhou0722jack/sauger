import Foundation
import XCTest
@testable import SaugerCore

final class GitHubDeviceFlowTests: XCTestCase {
    private let payload = #"{"device_code":"sample+device","user_code":"ABCD-1234","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#

    func testPollingBackoffAndScope() async throws {
        var replies = [payload, #"{"error":"authorization_pending"}"#,
                       #"{"error":"slow_down","interval":11}"#,
                       #"{"access_token":"fixture","token_type":"bearer"}"#]
        var waits = [Int]()
        let flow = try GitHubDeviceFlow(clientID:"demoClientID",request:{ request in
            XCTAssertEqual(request.url?.host,"github.com")
            XCTAssertEqual(request.httpMethod,"POST")
            XCTAssertNil(request.value(forHTTPHeaderField:"Authorization"))
            let body = String(decoding:request.httpBody ?? Data(),as:UTF8.self)
            XCTAssertFalse(body.contains("client_secret"))
            if replies.count == 4 {
                XCTAssertEqual(request.url?.path,"/login/device/code")
                XCTAssertTrue(body.contains("scope=repo%20workflow"))
            } else {
                XCTAssertEqual(request.url?.path,"/login/oauth/access_token")
                XCTAssertTrue(body.contains("device_code=sample%2Bdevice"))
                XCTAssertFalse(body.contains("ABCD"))
            }
            return (Data(replies.removeFirst().utf8),200)
        },wait:{ waits.append($0) })
        let challenge = try await flow.start(privateRepos:true,workflows:true)
        XCTAssertEqual(challenge.userCode,"ABCD-1234")
        let grant = try await flow.authorize(challenge)
        XCTAssertEqual(grant.token,"fixture")
        XCTAssertEqual(waits,[5,5,11])
    }

    func testRefusesForeignVerificationPageAndSecrets() async throws {
        XCTAssertThrowsError(try GitHubDeviceFlow(clientID:""))
        XCTAssertThrowsError(try GitHubDeviceFlow(clientID:String(repeating:"a",count:40)))
        let body = payload.replacingOccurrences(of:"github.com",with:"example.org")
        let flow = try GitHubDeviceFlow(clientID:"demoClientID",request:{ _ in (Data(body.utf8),200) })
        do {
            _ = try await flow.start(privateRepos:false,workflows:false)
            XCTFail("Expected incorrect verification URL to be rejected")
        } catch { XCTAssertFalse(error.localizedDescription.contains("sample+device")) }
    }

    func testDeniedOrExpiredNeverRetries() async throws {
        for reason in ["access_denied","expired_token","device_flow_disabled"] {
            var requests = 0
            let flow = try GitHubDeviceFlow(clientID:"demoClientID",request:{ [payload] request in
                requests += 1
                if requests == 1 {
                    let body = String(decoding:request.httpBody ?? Data(),as:UTF8.self)
                    XCTAssertTrue(body.contains("scope=public_repo"))
                    return (Data(payload.utf8),200)
                }
                return (Data("{\"error\":\"\(reason)\",\"error_description\":\"private detail\"}".utf8),400)
            },wait:{ _ in })
            let challenge = try await flow.start(privateRepos:false,workflows:false)
            do {
                _ = try await flow.authorize(challenge)
                XCTFail("Expected refusal")
            } catch { XCTAssertFalse(error.localizedDescription.contains("private detail")) }
            XCTAssertEqual(requests,2)
        }
    }

    func testBackgroundResumeAndTransientDisconnectContinueAuthorization() async throws {
        var activeChecks = 0
        var attempts = 0
        let flow = try GitHubDeviceFlow(
            clientID: "demoClientID",
            request: { [payload] request in
                if request.url?.path == "/login/device/code" {
                    return (Data(payload.utf8), 200)
                }
                attempts += 1
                if attempts == 1 {
                    // Simulate transient socket drop during external browser background switch.
                    throw URLError(.networkConnectionLost)
                }
                if attempts == 2 {
                    return (Data(#"{"error":"authorization_pending"}"#.utf8), 200)
                }
                return (Data(#"{"access_token":"resumed-token","token_type":"bearer"}"#.utf8), 200)
            },
            wait: { _ in },
            waitUntilActive: {
                activeChecks += 1
            }
        )
        let challenge = try await flow.start(privateRepos: false, workflows: false)
        let grant = try await flow.authorize(challenge)
        XCTAssertEqual(grant.token, "resumed-token")
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(activeChecks, 3)
    }
}
