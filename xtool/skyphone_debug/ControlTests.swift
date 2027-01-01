import Foundation
import XCTest
@testable import SaugerCore

final class ControlTests: XCTestCase {
    private func layout(_ direction: DisplayLayout.Direction = .portrait,
                        scale: CGFloat = 2, nativeScale: CGFloat = 1.6,
                        pad: Bool = true, adjustment: CGFloat = 0,
                        mirrored: Bool = false) -> DisplayLayout {
        let fixed = CGSize(width:960,height:1280)
        let bounds = CGRect(origin:.zero,size:fixed)
        let wide = direction == .left || direction == .right
        let scene = wide ? CGSize(width:1280,height:960) : fixed
        let window = CGRect(x:0,y:0,width:scene.width+adjustment,height:scene.height)
        let corners = DisplayLayout.corners(bounds)
        let order = direction == .left ? [1,3,0,2] : direction == .right ? [2,0,3,1] : [0,1,2,3]
        let converted = order.map { corners[$0] }
        var actual = converted
        if mirrored { actual.swapAt(0,1); actual.swapAt(2,3) }
        return DisplayLayout(direction:direction,pad:pad,fixed:fixed,native:CGSize(width:1536,height:2048),
            scale:scale,nativeScale:nativeScale,scene:scene,window:window,
            sceneCorners:converted,windowCorners:actual)
    }

    func testVerifiedScalesAndOrientedSamplePositions() {
        for direction in [DisplayLayout.Direction.portrait,.left,.right] {
            let grid = layout(direction)
            XCTAssertNil(grid.invalid())
            XCTAssertEqual(grid.tag,direction == .portrait ? 0 : direction == .left ? 4 : 8)
            XCTAssertNotEqual(grid.physical,grid.rendered)
            for pixels in [grid.physical,grid.rendered] {
                XCTAssertTrue(grid.accepts(pixels,previous:nil))
                XCTAssertTrue(grid.accepts(pixels,previous:pixels))
                for i in 0..<64 {
                    let sample = grid.sample(i,pixels:pixels)
                    let side = min(pixels.width,pixels.height) * 0.075
                    let x = pixels.width/2 + CGFloat(2*(i%8)-7)*side/2
                    let y = pixels.height/2 + CGFloat(2*(i/8)-7)*side/2
                    XCTAssertEqual(sample.minX+2,x,accuracy:0.501)
                    XCTAssertEqual(sample.minY+2,y,accuracy:0.501)
                }
            }
            XCTAssertFalse(grid.accepts(grid.rendered,previous:grid.physical))
            XCTAssertFalse(grid.accepts(CGSize(width:grid.rendered.width+1,height:grid.rendered.height),previous:nil))
            XCTAssertFalse(grid.accepts(CGSize(width:grid.physical.height,height:grid.physical.width),previous:nil))
            XCTAssertEqual(layout(direction,mirrored:true).invalid(),.coordinates)
        }
        let standard = layout(scale:1.6)
        XCTAssertNil(standard.invalid())
        XCTAssertEqual(standard.physical,standard.rendered)
        XCTAssertNil(layout(nativeScale:1.6005).invalid())
        XCTAssertNil(layout(adjustment:-0.125).invalid())
        XCTAssertEqual(layout(adjustment:-1).invalid(),.window)
        XCTAssertEqual(layout(adjustment:-300).invalid(),.window)
        XCTAssertEqual(layout(nativeScale:2).invalid(),.scale)
        XCTAssertEqual(layout(nativeScale:.nan).invalid(),.scale)
        XCTAssertEqual(layout(.unknown).invalid(),.orientation)
        XCTAssertEqual(layout(.inverted).invalid(),.inverted)
        XCTAssertEqual(layout(.left,pad:false).invalid(),.phoneLandscape)
        XCTAssertNil(layout(.portrait,pad:false).invalid())
    }

    func testResizeAndRotationRequireNewStableSamples() {
        var gate = DisplaySettlement()
        let grid = layout(.right)
        for _ in 1...3 { XCTAssertFalse(gate.observe(grid,resizing:false)) }
        XCTAssertFalse(gate.observe(grid,resizing:true))
        XCTAssertEqual(gate.failure,.resizing)
        for _ in 1...3 { XCTAssertFalse(gate.observe(grid,resizing:false)) }
        XCTAssertFalse(gate.observe(layout(.left),resizing:false))
        XCTAssertFalse(gate.observe(layout(.left,adjustment:-250),resizing:false))
        XCTAssertEqual(gate.failure,.window)
        for _ in 1...3 { XCTAssertFalse(gate.observe(grid,resizing:false)) }
        XCTAssertTrue(gate.observe(grid,resizing:false))
        XCTAssertNotEqual(grid,layout(.left))
        XCTAssertNotEqual(grid,layout(.right,adjustment:-0.125))
        XCTAssertNotEqual(grid,layout(.right,scale:1.6))
    }

    func testCancelledGrantCannotResumeOnForegroundOrReconfirmation() throws {
        var consent = DisplayConsent<NSObject>()
        XCTAssertFalse(consent.allow())
        let source = NSObject()
        consent.request(source)
        XCTAssertNil(consent.token)
        consent.cancel()
        XCTAssertFalse(consent.allow())
        consent.request(source)
        XCTAssertTrue(consent.allow())
        let grant = try XCTUnwrap(consent.token)
        consent.request(NSObject())
        XCTAssertTrue(consent.pending === source)
        XCTAssertFalse(consent.allow())
        XCTAssertTrue(consent.valid(grant,active:true))
        XCTAssertFalse(consent.valid(grant,active:false))
        consent.cancel()
        XCTAssertFalse(consent.valid(grant,active:true))
        consent.request(NSObject())
        XCTAssertTrue(consent.allow())
        XCTAssertFalse(consent.valid(grant,active:true))
    }

    func testDisplayPulseExpiresAndRevocationIsFinal() {
        let pulse = DisplayPulse()
        XCTAssertEqual(pulse.read(at:1),0)
        pulse.update(2,at:2)
        XCTAssertEqual(pulse.read(at:1),0)
        XCTAssertEqual(pulse.read(at:2.1),2)
        XCTAssertEqual(pulse.read(at:2.26),0)
        pulse.revoke()
        pulse.update(3,at:3)
        XCTAssertEqual(pulse.read(at:3),0)
    }

    func testOnlyTheCurrentFreshChallengeMatches() {
        let first = DisplayPattern(bits:0x55aa55aa55aa55aa,since:10)
        let next = DisplayPattern(bits:0xaa55aa55aa55aa55,since:11)
        var sample = (0..<64).map { first.light($0) ? UInt8(220) : UInt8(32) }
        XCTAssertTrue(first.matches(sample,time:10.1,now:10.3))
        XCTAssertFalse(first.matches(sample,time:10,now:10.1))
        XCTAssertFalse(first.matches(sample,time:10.1,now:12))
        XCTAssertFalse(first.matches(sample,time:10.2,now:10.1))
        XCTAssertFalse(next.matches(sample,time:11.1,now:11.3))
        XCTAssertFalse(next.matches(Array(repeating:0,count:64),time:11.1,now:11.3))
        sample[42] = 128
        XCTAssertFalse(first.matches(sample,time:10.1,now:10.3))
    }

    func testEachRoundRejectsOppositeAndMirroredTileOrder() {
        for bits: UInt64 in [0x64985c3af16822a4,0xc97a4b8153ace750] {
            let pattern = DisplayPattern(bits:bits,since:1)
            let levels = (0..<64).map { pattern.light($0) ? UInt8(224) : UInt8(31) }
            XCTAssertTrue(pattern.matches(levels,time:1.05,now:1.1))
            XCTAssertFalse(pattern.matches(levels.reversed(),time:1.05,now:1.1))
            let mirrored = (0..<64).map { levels[$0 ^ 7] }
            XCTAssertFalse(pattern.matches(mirrored,time:1.05,now:1.1))
            for index in 0..<64 {
                var occluded = levels
                occluded[index] = 127
                XCTAssertFalse(pattern.matches(occluded,time:1.05,now:1.1))
            }
        }
    }

    func testModelBoundaries() throws {
        for bad in ["http://host.invalid", "https://key@host.invalid", "https://host.invalid?x=1", "file:///secret"] {
            XCTAssertThrowsError(try Connection(bad,model:"vision",key:"example"))
        }
        XCTAssertThrowsError(try Connection("https://host.invalid",model:"vision",key:"x\ry"))
        for path in ["responses", "chat/completions", "messages"] {
            let c = try Connection("https://host.invalid/v1/" + path,model:"vision",key:"sample-key")
            XCTAssertThrowsError(try c.request(input:[],tools:[["name":"other"]],choice:"auto",context:""))
            let req = try c.request(input:[["role":"user","content":"test"]],tools:[],choice:"none",context:"only-control")
            let body = try XCTUnwrap(req.httpBody)
            let raw = String(decoding:body,as:UTF8.self)
            XCTAssertFalse(raw.contains("sample-key"))
            XCTAssertFalse(raw.contains("coding agent"))
            XCTAssertTrue(raw.contains("only-control"))
            XCTAssertEqual(req.url?.path,"/v1/" + path)
            if path == "messages" {
                XCTAssertEqual(req.value(forHTTPHeaderField:"x-api-key"),"sample-key")
                XCTAssertNil(req.value(forHTTPHeaderField:"Authorization"))
            } else {
                XCTAssertEqual(req.value(forHTTPHeaderField:"Authorization"),"Bearer sample-key")
            }
        }
    }

    func testIncompleteModelOutputCannotBecomeInput() throws {
        var stream = EventStream()
        XCTAssertNil(try stream.line(#"data: {"type":"response.incomplete"}"#) { _ in })
        XCTAssertThrowsError(try stream.line("") { _ in })
    }
}
