import Foundation
import XCTest
@testable import KeylineCore

final class LibrarySearchTests: XCTestCase {
    func testAliasCompetesWithAccountTitlesAndBodyMatches() throws {
        let reply = LibrarySearch.Entry(id: "reply", title: "Quick reply", alias: "qr", icon: "doc",
                                        body: "This is my reply", value: "This is my reply", pinned: false)
        let library = LibrarySearch([reply])
        let doc = SearchItem(id: "drive:qr", title: "QR", detail: "", url: nil, source: .drive, icon: "doc")
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: [doc])
        let local = library.titles("QR")
        XCTAssertEqual(local, [reply.row])
        XCTAssertEqual(ranking.search("QR", indexedTitleMatches: local), [reply.row, doc])
        XCTAssertEqual(ranking.search("QR", source: .drive, indexedTitleMatches: local), [doc])
        XCTAssertEqual(ranking.search("QR", source: .snippets, indexedTitleMatches: local), [reply.row])
        XCTAssertEqual(library.contents("this REPLY"), [reply.row])
        XCTAssertTrue(library.contents("notfound").isEmpty)
        XCTAssertTrue(ranking.home().isEmpty)
        XCTAssertEqual(ranking.search("QR"), [doc], "Removing a snippet must also remove cached hits")
    }

    func testImageRecognitionIsSearchableWithCaptionAndPreservedOnRecopy() throws {
        let raw = HistoryClip(text: "Whiteboard", kind: .image, imageData: Data([0, 1, 2]))
        let serialized = try JSONEncoder().encode(raw)
        var image = try JSONDecoder().decode(HistoryClip.self, from: serialized)
        XCTAssertNil(image.recognizedText)
        image.recognizedText = "Boston\nCafé report"
        image.pinned = true
        let result = ClipboardRules.upserting(raw, into: [image])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.recognizedText, image.recognizedText)
        XCTAssertTrue(result[0].pinned)
        XCTAssertEqual(image.byteCount, raw.byteCount + "Boston\nCafé report".utf8.count)
        let library = LibrarySearch(result.map(LibrarySearch.Entry.init(clip:)))
        let match = try XCTUnwrap(library.contents("cafe whiteboard").first)
        XCTAssertEqual(library.entry(for: match)?.text, "Whiteboard\nBoston\nCafé report")
        XCTAssertTrue(LibrarySearch().entry(for: match) == nil)
        image.recognizedText = String(repeating: "x", count: 128_001)
        XCTAssertFalse(image.valid)
    }

    func testScopedSearchIsLocalEvenWithProviderConsent() {
        for source in [SearchSource.clipboard, .snippets] {
            let lookup = OnlineLookup(source: source, fullText: true, query: "secret",
                                      automatic: Set(OnlineAccount.allCases))
            XCTAssertFalse(lookup.drive)
            XCTAssertFalse(lookup.fastmail)
        }
    }

    func testCleanupPreservesOriginalQueryEncodingAndRefusesSignedLinks() {
        XCTAssertEqual(ClipIntelligence.cleanLink("https://example.org/x?UTM_source=a&q=a%20b&q=c+d&fbclid=1#foo?z"),
                       "https://example.org/x?q=a%20b&q=c+d#foo?z")
        XCTAssertEqual(ClipIntelligence.cleanLink("https://example.org/?utm_medium=social#part"),
                       "https://example.org/#part")
        for url in ["file:///x?utm_source=1", "https://x:y@example.org/?gclid=1", "https://example.org/?q=x",
                    "https://example.org/?X-Amz-Signature=abc&gclid=123", "https://example.org/?s%69g=abc&utm_source=x",
                    "https://example.org/path#part?utm_source=123"] {
            XCTAssertNil(ClipIntelligence.cleanLink(url))
        }
    }

    func testTrackingIDsDoNotTreatArbitraryNumbersAsParcels() {
        let findings = ClipIntelligence.findings(in: "FedEx 123456789012 and 1ZABCDEF1234567890 and 333333333333")
        let numbers = findings.filter { $0.kind == .tracking }.map(\.value)
        XCTAssertEqual(numbers, ["123456789012", "1ZABCDEF1234567890"])
    }

    #if canImport(Darwin)
    func testSystemDetectors() {
        let findings = ClipIntelligence.findings(in: "Meet on January 15, 2030 at noon.\nCall +1 (617) 555-0123.")
        XCTAssertTrue(findings.contains { $0.kind == .date })
        XCTAssertTrue(findings.contains { $0.kind == .phone })
    }

    @MainActor
    func testRemoteHistoryRequiresConsentAndRetiresQueueMembership() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ClipStore(directory: folder)
        let clip = HistoryClip(text: "Remote", kind: .text)
        XCTAssertFalse(store.applySync([clip], removingPins: []))
        XCTAssertTrue(store.applySync([clip], removingPins: [], includeHistory: true))
        store.toggleQueued(clip)
        XCTAssertFalse(store.applySync([], removingPins: [], removingHistory: [clip.id]))
        XCTAssertFalse(store.applySync([clip], removingPins: [], removingHistory: [clip.id], includeHistory: true))
        XCTAssertTrue(store.applySync([], removingPins: [], removingHistory: [clip.id], includeHistory: true))
        XCTAssertTrue(store.queue.isEmpty)
        XCTAssertTrue(store.clips.isEmpty)
    }
    #endif
}

#if os(macOS)
import CoreGraphics
import CoreText
import ImageIO
import CoreVideo
import Vision

extension LibrarySearchTests {
    func testImageRasterAndInvalidInput() throws {
        XCTAssertThrowsError(try ClipIntelligence.recognize(Data([0, 1])))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 10, bitsPerComponent: 8,
                                             bytesPerRow: 160, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(CGColor(gray: 0, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 20, height: 10))
        let buffer = try ClipIntelligence.pixelBuffer(XCTUnwrap(canvas.makeImage()))
        XCTAssertEqual(CVPixelBufferGetWidth(buffer), 40)
        XCTAssertEqual(CVPixelBufferGetHeight(buffer), 10)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let raw = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(raw[0], 0)
        XCTAssertEqual(raw[120], 255)
    }

    func testRecognizeAndSearchActualPixels() throws {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 1250, height: 210, bitsPerComponent: 8,
                                             bytesPerRow: 5000, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 1250, height: 210))
        canvas.textPosition = CGPoint(x: 60, y: 72)
        let title = NSAttributedString(string: "Keyline search Boston 2030", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 80, nil)
        ])
        CTLineDraw(CTLineCreateWithAttributedString(title), canvas)
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        var clip = HistoryClip(text: "", kind: .image, imageData: bytes as Data)
        do { clip.recognizedText = try ClipIntelligence.recognize(bytes as Data) }
        catch {
            // Distinguish an unavailable Vision runtime from broken Keyline
            // preprocessing. The control bypasses all of the app's image code.
            let control = VNRecognizeTextRequest()
            control.recognitionLevel = .fast
            let source = try XCTUnwrap(canvas.makeImage())
            do { try VNImageRequestHandler(cgImage: source).perform([control]) }
            catch {
                let native = error as NSError
                throw XCTSkip("The independent Apple Vision control also failed on this host (\(native.domain) \(native.code)).")
            }
            throw error
        }
        XCTAssertTrue(clip.matches(["boston", "2030"]))
    }
}
#endif
