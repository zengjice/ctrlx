import CtrlxCommon
import Testing

struct TmuxLayoutParserTests {
    @Test("tmux 3.8 uses the pane ID, not its index, in JSON layouts")
    func jsonPaneIdentity() {
        // Captured from a stopped recovery placeholder on the affected Host.
        let layout = #"{"V":2,"L":{"t":"p","w":69,"h":49,"x":0,"y":0,"a":true,"i":1,"I":"%2"}}"#
        #expect(TmuxLayoutParser.parse(layout) == .pane(id: 2, width: 69, height: 49))
    }

    @Test("JSON and legacy layouts preserve the same nested split order and proportions")
    func nestedLayouts() {
        let json = #"{"V":2,"L":{"t":"h","w":120,"h":40,"x":0,"y":0,"c":[{"t":"p","w":30,"h":40,"x":0,"y":0,"i":2,"I":"%7"},{"t":"v","w":89,"h":40,"x":31,"y":0,"c":[{"t":"p","w":89,"h":12,"x":31,"y":0,"i":1,"I":"%3"},{"t":"p","w":89,"h":27,"x":31,"y":13,"a":true,"i":3,"I":"%12"}]}]}}"#
        let legacy = "120x40,0,0{30x40,0,0,7,89x40,31,0[89x12,31,0,3,89x27,31,13,12]}"
        let expected = LayoutNode.horizontal(children: [
            .pane(id: 7, width: 30, height: 40),
            .vertical(children: [.pane(id: 3, width: 89, height: 12), .pane(id: 12, width: 89, height: 27)], width: 89, height: 40),
        ], width: 120, height: 40)
        #expect(TmuxLayoutParser.parse(json) == expected)
        #expect(TmuxLayoutParser.parse(legacy) == expected)
        #expect(TmuxLayoutParser.parse("abcd," + legacy) == expected)
    }

    @Test("Invalid or unsupported JSON layouts must not lose panes", arguments: [
        #"{"V":3,"L":{"t":"p","w":80,"h":24,"I":"%0"}}"#,
        #"{"V":2,"L":{"t":"p","w":80,"h":24,"i":0}}"#,
        #"{"V":2,"L":{"t":"p","w":80,"h":24,"I":"0"}}"#,
        #"{"V":2,"L":{"t":"p","w":0,"h":24,"I":"%0"}}"#,
        #"{"V":2,"L":{"t":"p","w":80,"h":24,"I":"%0","z":0}}"#,
        #"{"V":2,"L":{"t":"h","w":80,"h":24,"c":[]}}"#,
        #"{"V":2,"L":{"t":"h","w":80,"h":24,"c":[{"t":"p","w":39,"h":24,"I":"%1"},{"t":"unknown","w":40,"h":24,"I":"%2"}]}}"#,
        #"{"V":2,"L":null}"#,
    ])
    func invalidJSON(layout: String) {
        #expect(TmuxLayoutParser.parse(layout) == nil)
    }
}
