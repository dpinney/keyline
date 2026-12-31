import Foundation
import XCTest
@testable import KeylineCore

final class DestinationHistoryTests: XCTestCase {
    private func row(_ id: String, _ source: SearchSource = .drive, folder: Bool = false) -> SearchItem {
        SearchItem(id: id, title: "Test", detail: "", url: nil, source: source,
                   icon: folder ? "folder" : "doc")
    }

    private func fingerprint(_ id: String) -> Data {
        #if canImport(CryptoKit)
        return DestinationHistory.fingerprint(id)
        #else
        return Data(id.utf8) // Deterministic test double on systems without CryptoKit.
        #endif
    }

    private let subject = "drive.document"

    private func history(_ ids: [String]) -> DestinationHistory {
        var history = DestinationHistory()
        for id in ids {
            history.record(id, for: subject, fingerprint: fingerprint)
        }
        return history
    }

    private func suggestions(_ history: DestinationHistory, _ ids: [String]) -> [String] {
        history.suggestions(for: subject, candidates: ids.map { row($0) }, fingerprint: fingerprint).map(\.id)
    }

    func testSuggestionIsLocalToTheKindOfSubject() {
        let kind = DestinationHistory.subject
        XCTAssertEqual(kind(row("drive:one")), kind(row("drive:two")))
        XCTAssertEqual(kind(row("drive:one")), subject)
        XCTAssertNotEqual(kind(row("drive:one", folder: true)), subject)
        XCTAssertNotEqual(kind(row("calendar:one", .calendar)), subject)
        XCTAssertNotEqual(kind(row("drive:A", .drive)), kind(row("drive:B", .drive, folder: true)))
        let learned = history(["send:clipboard", "send:clipboard"])
        XCTAssertTrue(learned.suggestions(for: kind(row("m", .mail)), candidates: [row("send:clipboard")],
                                          fingerprint: fingerprint).isEmpty)
    }

    func testOnlyRepeatsCountAndOldChoicesExpire() {
        let options = ["send:share", "contact:ada"]
        XCTAssertTrue(suggestions(history(options), options).isEmpty)
        var learned = history(options + ["contact:ada"])
        XCTAssertEqual(suggestions(learned, options), ["contact:ada"])
        for _ in 0..<11 {
            learned.record("send:share", for: subject, fingerprint: fingerprint)
        }
        XCTAssertEqual(suggestions(learned, options), ["send:share"])
    }

    func testFrequentThenRecentWithThreeAtMostAndNoDuplicateCommands() {
        let options = ["send:share", "contact:ada", "drive:A:", "shortcut:B"]
        let learned = history(options + options + ["send:share"])
        let results = suggestions(learned, options + options)
        XCTAssertEqual(results, ["send:share", "shortcut:B", "drive:A:"])
        let menu = DestinationHistory.presenting(results.map { row($0) },
                                                 before: [row("send:clipboard"), row("send:share"), row("drive:A:")])
        XCTAssertEqual(menu.map(\.id), results + ["send:clipboard"])
    }

    func testCannotResurrectRevokedContactsOrDisabledActions() {
        let ids = ["contact:a", "send:reminder", "send:compose", "send:event"]
        let learned = history(ids + ids)
        XCTAssertEqual(suggestions(learned, ["send:event", "send:share", "contact:b"]), ["send:event"])
        XCTAssertTrue(suggestions(learned, ["send:share", "send:original"]).isEmpty)
        var updated = row("contact:a", .contacts)
        updated.keywords = ["changed@example.org"]
        XCTAssertEqual(learned.suggestions(for: subject, candidates: [updated], fingerprint: fingerprint), [updated])
    }

    func testOnlyParentDestinationsCanBePromoted() throws {
        let person = try XCTUnwrap(DestinationPerson("contact:ada", name: "Ada",
                                                    addresses: ["one@example.org", "two@example.org"]))
        for choice in SendChoice.addresses(person) {
            XCTAssertEqual(choice.action.suggestedID(rowID: choice.row.id, originID: "drive:A:"), person.id)
            XCTAssertEqual(choice.action.suggestedID(rowID: choice.row.id, originID: person.id), "send:write")
        }
        typealias Action = SendChoice.Action
        XCTAssertNil(Action.contacts.suggestedID(rowID: "send:people", originID: "a"))
        XCTAssertNil(Action.subject(.open).suggestedID(rowID: "send:open", originID: "a"))
        XCTAssertEqual(Action.plan(.event).suggestedID(rowID: "send:event", originID: "a"), "send:event")
    }

    func testResetAlsoClearsEarlierActionHistory() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = Data("prior history".utf8)
        defaults.set(old, forKey: "tabHistory.v1")
        defaults.set(true, forKey: "disableTabSuggestions")

        XCTAssertTrue(DestinationHistory.load(from: defaults).isEmpty)
        history(["send:write", "send:write"]).save(to: defaults)
        XCTAssertEqual(defaults.data(forKey: "tabHistory.v1"), old)
        XCTAssertNotNil(defaults.data(forKey: "tabHistory.v2"))

        DestinationHistory().save(to: defaults)
        XCTAssertNil(defaults.object(forKey: "tabHistory.v1"))
        XCTAssertNil(defaults.object(forKey: "tabHistory.v2"))
        XCTAssertTrue(defaults.bool(forKey: "disableTabSuggestions"))
    }

    func testPersistenceResetAndDamagedHistory() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = "contact:private-identifier"
        let learned = history([id, id])
        learned.save(to: defaults)
        XCTAssertEqual(suggestions(.load(from: defaults), [id]), [id])
        let data = try XCTUnwrap(defaults.data(forKey: "tabHistory.v2"))
        #if canImport(CryptoKit)
        XCTAssertNil(data.range(of: Data(id.utf8)))
        XCTAssertNil(data.range(of: Data(Data(id.utf8).base64EncodedString().utf8)))
        #endif
        defaults.set(data.dropLast(), forKey: "tabHistory.v2")
        XCTAssertTrue(DestinationHistory.load(from: defaults).isEmpty)
        DestinationHistory().save(to: defaults)
        XCTAssertNil(defaults.object(forKey: "tabHistory.v2"))
    }
}
