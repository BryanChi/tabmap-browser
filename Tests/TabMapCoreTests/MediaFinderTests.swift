import XCTest
@testable import TabMapCore

final class MediaFinderTests: XCTestCase {
    func testDeliveryFromAddressAndType() {
        XCTAssertEqual(MediaFinder.delivery(for: "https://cdn.example/clip.mp4?sig=1"), .file("mp4"))
        XCTAssertEqual(MediaFinder.delivery(for: "https://cdn.example/song.MP3"), .file("mp3"))
        XCTAssertEqual(MediaFinder.delivery(for: "https://cdn.example/x/master.m3u8"), .hls)
        XCTAssertEqual(MediaFinder.delivery(for: "https://cdn.example/play", type: "application/vnd.apple.mpegurl"), .hls)
        XCTAssertEqual(MediaFinder.delivery(for: "https://cdn.example/manifest.mpd"), .dash)
        XCTAssertEqual(MediaFinder.delivery(for: "blob:https://www.example/6f1c"), .blob)
        XCTAssertEqual(MediaFinder.delivery(for: "https://cdn.example/v", type: "video/webm; codecs=vp9"), .file("webm"))
        XCTAssertEqual(MediaFinder.delivery(for: "https://cdn.example/v"), .file(""))
        XCTAssertEqual(MediaFinder.delivery(for: "data:audio/wav;base64,AAAA"), .unknown)
        XCTAssertEqual(MediaFinder.delivery(for: "https://cdn.example/clip.mp4", encrypted: true), .protected)
    }

    func testSegmentsAreNotListed() {
        XCTAssertTrue(MediaFinder.isSegment("https://cdn.example/seg-12-v1-a1.ts"))
        XCTAssertTrue(MediaFinder.isSegment("https://cdn.example/720p/00042.m4s"))
        XCTAssertTrue(MediaFinder.isSegment("https://cdn.example/init-v1.mp4"))
        XCTAssertTrue(MediaFinder.isSegment("https://cdn.example/video.mp4?range=0-50000"))
        XCTAssertFalse(MediaFinder.isSegment("https://cdn.example/interview.mp4"))
        XCTAssertFalse(MediaFinder.isSegment("https://cdn.example/master.m3u8"))
    }

    func testElementAndRequestForSameAddressAppearOnce() {
        let frame = MediaFrameReport(
            frameURL: "https://news.example/story",
            elements: [MediaElementReport(kind: .video, sources: ["https://cdn.example/clip.mp4"], playing: true,
                                          duration: 64, width: 1280, height: 720)],
            network: [NetworkMediaReport(url: "https://cdn.example/clip.mp4", initiator: "video", size: 5_000_000),
                      NetworkMediaReport(url: "https://cdn.example/seg-1.ts"),
                      NetworkMediaReport(url: "https://cdn.example/app.js", initiator: "script")])
        let items = MediaFinder.items(from: [frame])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].fromNetwork, false)
        XCTAssertEqual(items[0].size, 5_000_000)
        XCTAssertTrue(items[0].canSave)
        XCTAssertEqual(items[0].details, "1280×720 · 1:04 · 5 MB")
    }

    func testPlayingAndSaveableComeFirst() {
        let frame = MediaFrameReport(frameURL: "https://site.example/", elements: [
            MediaElementReport(kind: .audio, sources: ["https://site.example/a.mp3"]),
            MediaElementReport(kind: .video, sources: ["blob:https://site.example/1"], playing: false, width: 1920, height: 1080),
            MediaElementReport(kind: .video, sources: ["https://site.example/b.mp4"], playing: true, width: 640, height: 360),
            MediaElementReport(kind: .video, sources: ["https://site.example/c.mp4"], width: 1920, height: 1080),
        ])
        let order = MediaFinder.items(from: [frame]).map(\.address)
        XCTAssertEqual(order, ["https://site.example/b.mp4", "https://site.example/c.mp4",
                               "https://site.example/a.mp3", "blob:https://site.example/1"])
    }

    func testBlobAndDrmCannotBeSaved() {
        let frame = MediaFrameReport(frameURL: "https://tv.example/watch", elements: [
            MediaElementReport(kind: .video, sources: ["blob:https://tv.example/9"], playing: true, encrypted: true),
        ], network: [NetworkMediaReport(url: "https://tv.example/show.m3u8")])
        let items = MediaFinder.items(from: [frame])
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { !$0.canSave }, "a stream on a page that plays DRM content is not offered")
        XCTAssertTrue(items.allSatisfy { $0.delivery == .protected })
    }

    func testVariantPlaylistsHideBehindTheirMaster() {
        let master = "https://cdn.example/v/master.m3u8"
        let frame = MediaFrameReport(frameURL: "https://site.example/", network: [
            NetworkMediaReport(url: master),
            NetworkMediaReport(url: "https://cdn.example/v/720p.m3u8"),
            NetworkMediaReport(url: "https://cdn.example/v/audio.m3u8"),
        ])
        let probe = HLSProbe(isMaster: true, children: ["https://cdn.example/v/720p.m3u8", "https://cdn.example/v/audio.m3u8"],
                             width: 1280, height: 720)
        let items = MediaFinder.items(from: [frame], probes: [master: probe])
        XCTAssertEqual(items.map(\.address), [master])
        XCTAssertEqual(items[0].details, "1280×720")
        XCTAssertTrue(items[0].canSave)
    }

    func testReadsTheScriptMessage() {
        let body: [String: Any] = [
            "frame": "https://a.example/", "title": "A",
            "elements": [["kind": "video", "sources": ["https://a.example/v.mp4", ""], "types": ["video/mp4"],
                          "playing": NSNumber(value: true), "duration": NSNumber(value: Double.infinity),
                          "width": NSNumber(value: 640), "height": NSNumber(value: 480), "encrypted": false]],
            "network": [["url": "https://a.example/s.mp3", "initiator": "audio", "size": NSNumber(value: 10)]],
        ]
        let report = MediaFrameReport(body: body)
        XCTAssertEqual(report?.elements.first?.sources, ["https://a.example/v.mp4"])
        XCTAssertEqual(report?.elements.first?.playing, true)
        XCTAssertNil(report?.elements.first?.duration, "live streams report infinity")
        XCTAssertEqual(report?.network.first?.size, 10)
        XCTAssertNil(MediaFrameReport(body: "nope"))
    }

    func testFilenames() {
        XCTAssertEqual(MediaFinder.filename(server: "interview-with-ada.mp4", pageTitle: "Whatever"), "interview-with-ada.mp4")
        XCTAssertEqual(MediaFinder.filename(server: "video.mp4", pageTitle: "Rocket landing at dawn - Space News"),
                       "Rocket landing at dawn.mp4")
        XCTAssertEqual(MediaFinder.filename(server: "master.m3u8", pageTitle: "Lecture 3: Graphs | Uni", fallbackExtension: "mp4")
                       .hasSuffix(".m3u8"), true, "keeps the server's extension; the app swaps it for HLS")
        XCTAssertEqual(MediaFinder.filename(server: "a8f3e2c1d4b5a6f7e8d9.webm", pageTitle: ""), "a8f3e2c1d4b5a6f7e8d9.webm")
        XCTAssertEqual(MediaFinder.filename(server: "a8f3e2c1d4b5a6f7e8d9.webm", pageTitle: "Cat"), "Cat.webm")
        XCTAssertEqual(MediaFinder.filename(server: "1080p", pageTitle: "Trailer", fallbackExtension: "mp4"), "Trailer.mp4")
    }

    // MARK: HLS

    let base = URL(string: "https://cdn.example/show/master.m3u8")!

    func testMasterPlaylistPicksBestVariantWithSoundInside() {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",URI="audio/en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2"
        360p/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,AUDIO="aud"
        1080p/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720
        https://other.example/720p/index.m3u8
        """
        guard case .master(let variants, let renditions)? = HLSPlaylist.parse(text, base: base) else { return XCTFail() }
        XCTAssertEqual(variants.count, 3)
        XCTAssertEqual(variants[0].url.absoluteString, "https://cdn.example/show/360p/index.m3u8")
        XCTAssertTrue(variants[1].separateAudio)
        XCTAssertEqual(renditions.map(\.absoluteString), ["https://cdn.example/show/audio/en.m3u8"])
        XCTAssertEqual(HLSPlaylist.bestMuxedVariant(variants)?.height, 720)
        let probe = HLSPlaylist.parse(text, base: base)!.probe(base: base)
        XCTAssertTrue(probe.isMaster)
        XCTAssertFalse(probe.separateAudio)
        XCTAssertEqual(probe.children.count, 4)
    }

    func testMasterWhereAllSoundIsSeparateIsRefused() {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",URI="a.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1,AUDIO="a"
        v.m3u8
        """
        XCTAssertTrue(HLSPlaylist.parse(text, base: base)!.probe(base: base).separateAudio)
    }

    func testMediaPlaylistSegmentsKeysAndEnd() {
        let text = """
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:6.0,
        seg1.m4s
        #EXTINF:4.5,title
        seg2.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let media)? = HLSPlaylist.parse(text, base: base) else { return XCTFail() }
        XCTAssertEqual(media.segments.count, 2)
        XCTAssertEqual(media.duration, 10.5)
        XCTAssertEqual(media.initSegment?.url.absoluteString, "https://cdn.example/show/init.mp4")
        XCTAssertFalse(media.encrypted)
        XCTAssertFalse(media.live)
        XCTAssertEqual(media.fileExtension, "mp4")

        let live = "#EXTM3U\n#EXTINF:2,\na.ts\n"
        guard case .media(let l)? = HLSPlaylist.parse(live, base: base) else { return XCTFail() }
        XCTAssertTrue(l.live)
        XCTAssertEqual(l.fileExtension, "ts")

        let locked = "#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://k\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n#EXTINF:2,\na.ts\n#EXT-X-ENDLIST\n"
        let probe = HLSPlaylist.parse(locked, base: base)!.probe(base: base)
        XCTAssertTrue(probe.encrypted)
        let open = "#EXTM3U\n#EXT-X-KEY:METHOD=NONE\n#EXTINF:2,\na.ts\n#EXT-X-ENDLIST\n"
        XCTAssertFalse(HLSPlaylist.parse(open, base: base)!.probe(base: base).encrypted)
    }

    func testByteRangesContinueFromThePreviousOne() {
        let text = """
        #EXTM3U
        #EXTINF:5,
        #EXT-X-BYTERANGE:1000@0
        all.ts
        #EXTINF:5,
        #EXT-X-BYTERANGE:2000
        all.ts
        #EXT-X-ENDLIST
        """
        guard case .media(let media)? = HLSPlaylist.parse(text, base: base) else { return XCTFail() }
        XCTAssertEqual(media.segments.map { $0.range?.0 }, [0, 1000])
        XCTAssertEqual(media.segments.map { $0.range?.1 }, [1000, 2000])
    }

    func testNotAPlaylist() {
        XCTAssertNil(HLSPlaylist.parse("<html>", base: base))
    }
}
