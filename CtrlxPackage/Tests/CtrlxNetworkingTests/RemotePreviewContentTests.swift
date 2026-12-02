import CtrlxNetworking
import Foundation
import Testing

@Suite("Conditional remote preview")
struct RemotePreviewContentTests {
    @Test
    func browserRequiresExactContentAndGeometryAndKeepsControlMetadata() throws {
        let frame = RemoteBrowserFrame(jpeg: Data([1, 2]), width: 800, height: 600, generation: 4)
        let response = RemoteBrowserResponse(frame: frame, controlID: UUID())
        #expect(response.omittingUnchangedFrame(knownID: nil) == response)
        let reduced = response.omittingUnchangedFrame(knownID: frame.contentID)
        #expect(reduced.frame == nil)
        #expect(reduced.controlID == response.controlID)
        #expect(try reduced.restoringFrame(from: frame, requestedID: frame.contentID) == response)
        #expect(throws: RemotePreviewContentError.self) { try reduced.restoringFrame(from: nil, requestedID: frame.contentID) }
        #expect(throws: RemotePreviewContentError.self) { try reduced.restoringFrame(from: frame, requestedID: "old") }
        let resized = RemoteBrowserFrame(jpeg: frame.jpeg, width: 900, height: 600, generation: 4)
        #expect(RemoteBrowserResponse(frame: resized).omittingUnchangedFrame(knownID: frame.contentID).frame != nil)
        let navigated = RemoteBrowserFrame(jpeg: frame.jpeg, width: 800, height: 600, generation: 5)
        #expect(navigated.contentID != frame.contentID)
    }

    @Test
    func simulatorRetainsGeometryAndRejectsAnUnrelatedBase() throws {
        let tab = RemoteSimulatorTab(id: UUID(), sessionName: "s", title: "phone", runtime: "ios", isPrimary: true)
        let frame = RemoteSimulatorFrame(jpeg: Data([3, 4]), width: 500, height: 800, inputGeometry: .init(epoch: "epoch", geometryVersion: 3))
        let response = RemoteSimulatorResponse(tab: tab, frame: frame, generation: 2)
        let reduced = response.omittingUnchangedFrame(knownID: response.contentID)
        #expect(reduced.frame.jpeg.isEmpty)
        #expect(reduced.frame.inputGeometry == frame.inputGeometry)
        #expect(try reduced.restoringFrame(from: response, requestedID: response.contentID) == response)
        let changed = RemoteSimulatorResponse(tab: tab, frame: frame, generation: 3)
        #expect(changed.omittingUnchangedFrame(knownID: response.contentID) == changed)
        #expect(throws: RemotePreviewContentError.self) { try reduced.restoringFrame(from: changed, requestedID: response.contentID) }
        let invalid = RemoteSimulatorResponse(tab: tab, frame: .init(jpeg: Data(), width: 600, height: 800), generation: 2, unchangedFrameID: response.contentID)
        #expect(throws: RemotePreviewContentError.self) { try invalid.restoringFrame(from: response, requestedID: response.contentID) }
    }

    @Test
    func olderRequestsAndResponsesDoNotOptIn() throws {
        let request = BrowseBrowser(sessionName: "s", surfaceID: UUID(), operation: .frame)
        let encoded = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(BrowseBrowser.self, from: encoded).knownFrameID == nil)
        let frame = RemoteBrowserFrame(jpeg: Data([1]), width: 10, height: 10, generation: 0)
        let response = RemoteBrowserResponse(frame: frame)
        #expect(try JSONDecoder().decode(RemoteBrowserResponse.self, from: JSONEncoder().encode(response)).unchangedFrameID == nil)
        #expect(try response.restoringFrame(from: nil, requestedID: nil).frame == frame)
    }
}
