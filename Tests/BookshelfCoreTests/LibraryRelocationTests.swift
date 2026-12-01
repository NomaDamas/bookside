import XCTest
import Foundation
@testable import BookshelfCore

final class LibraryRelocationTests: XCTestCase {
    var root: URL!
    var old: URL { root.appendingPathComponent("Old Library") }
    var new: URL { root.appendingPathComponent("New Library") }
    var data: URL { root.appendingPathComponent("data") }
    var logs: URL { data.appendingPathComponent("Logs") }
    override func setUpWithError() throws {
        let created = FileManager.default.temporaryDirectory.appendingPathComponent("bookside-relocate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        root = created.resolvingSymlinksInPath()
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    // MARK: - Fixture

    private struct Library {
        let store: LibraryStore
        /// Original, an older accepted OCR copy, the selected OCR copy and a pending candidate.
        let alpha: Book
        let beta: Book
        /// Imported as a single file after the library, so its recorded root is the `Later` folder.
        let gamma: Book
        /// In a sibling folder whose name starts with the old root's name.
        let sibling: Book
        var moving: Set<String> { [alpha.id, beta.id, gamma.id] }
    }

    @discardableResult private func write(_ relative: String, in folder: URL, _ text: String? = nil) throws -> URL {
        let url = folder.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((text ?? "synthetic " + relative).utf8).write(to: url)
        return url
    }
    private func path(_ folder: URL, _ relative: String = "") -> String {
        FileAccess.canonicalPath(relative.isEmpty ? folder : folder.appendingPathComponent(relative))
    }
    private func remove(_ folder: URL, _ relative: String) throws { try FileManager.default.removeItem(at: folder.appendingPathComponent(relative)) }
    private func copyLibrary() throws { try FileManager.default.copyItem(at: old, to: new) }
    private func moveLibrary() throws { try FileManager.default.moveItem(at: old, to: new) }
    private func moved(_ path: String) -> String {
        path == self.path(old) || path.hasPrefix(self.path(old) + "/") ? self.path(new) + path.dropFirst(self.path(old).count) : path
    }

    private func makeLibrary() throws -> Library {
        try write("Science/alpha.pdf", in: old)
        try write("Science/alpha_ocr.pdf", in: old)
        try write("Social/beta.pdf", in: old)
        let store = try LibraryStore(directory: data)
        let imported = try LibraryImporter.add(old, to: store)
        let alpha = try XCTUnwrap(imported.first { $0.title == "alpha" }), beta = try XCTUnwrap(imported.first { $0.title == "beta" })
        try store.attachOCR(bookID: alpha.id, url: write("Science/alpha_2_ocr.pdf", in: old), pageCount: 9, textPages: 9)
        let candidate = try write("Science/alpha_3_ocr.pdf", in: old)
        try store.holdOCRCandidate(bookID: alpha.id, url: candidate, report: report("pending.json", store.book(alpha.id), candidate))
        let gamma = try XCTUnwrap(LibraryImporter.add(write("Later/gamma.pdf", in: old), to: store).first)
        let siblingRoot = root.appendingPathComponent("Old Library 2")
        let sibling = try store.register(source: write("epsilon.pdf", in: siblingRoot), ocr: nil, root: siblingRoot)

        for id in [alpha.id, beta.id] {
            try store.saveNotebook(bookID: id, body: "note " + id, expectedRevision: 0)
            try store.saveHighlight(Highlight(bookID: id, page: 2, quote: "quote", comment: "comment", rects: [PageRect(x: 1, y: 2, width: 3, height: 4)]))
            try store.toggleBookmark(bookID: id, page: 3)
            try store.savePosition(bookID: id, page: 4)
        }
        try store.completeReading(bookID: beta.id)
        let first = try store.saveConversation(bookID: alpha.id, messages: [BookChatMessage(role: "user", text: "question", backend: "codex", page: 1)], expectedRevision: 0)
        try store.saveConversation(bookID: alpha.id, messages: [], expectedRevision: first.revision, preservePrevious: true)
        let engine = StructureEngineInfo(engine: "e", engineVersion: "1", model: "m", layoutModel: "l", server: "s", serverVersion: "1", concurrency: 1)
        for page in [1, 2] {
            try store.saveStructurePage(StructurePage(bookID: alpha.id, fileSHA256: "digest", page: page, state: .candidate, markdown: "text", blocks: [], engine: engine,
                                                      geometry: StructureGeometry(cropBox: [0, 0, 1, 1], rotation: 0, renderDPI: 200, imageSize: [1, 1])))
        }
        _ = try store.acceptStructure(bookID: alpha.id, fileSHA256: "digest", range: 1...1)
        try store.setSetting("library.sort", value: "{}")
        try store.setSetting("preferOriginal." + beta.id, value: "true")
        try store.setSetting("readerInspection." + alpha.id, value: "{\"version\":{\"path\":\"\(path(old, "Science/alpha_2_ocr.pdf"))\"}}")
        return Library(store: store, alpha: try store.book(alpha.id), beta: try store.book(beta.id), gamma: try store.book(gamma.id), sibling: try store.book(sibling.id))
    }

    /// A report as `OCRService.run` saves it, plus a field no current version knows.
    @discardableResult private func report(_ name: String, _ book: Book, _ candidate: URL) throws -> URL {
        let url = logs.appendingPathComponent(name)
        let quality = OCRQuality(pageCount: 9, textPages: 9, substantialTextPages: 9, spacingSuspectPages: [], improvedSpacingPages: [2], textLossPages: [],
                                 textGrowthPages: nil, changedTextPages: [], extractorDisagreementPages: [], renderedPages: [1],
                                 renderingChecks: [OCRRenderingCheck(page: 1, pixels: 10, changedPixels: 0, maximumChannelDifference: 0, passed: true)], popplerChecked: true)
        let result = OCRResult(bookID: book.id, path: candidate.path, sourcePath: book.activePath, sourceSHA256: try OCRQualityCheck.digest(book.url),
                               outputSHA256: try OCRQualityCheck.digest(candidate), mode: .missingText, inspection: PDFInspection(pageCount: 9, textPages: 9, emptyPages: []),
                               quality: quality, logPath: logs.appendingPathComponent("pending.log").path, reportPath: url.path)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
        fields["laterField"] = ["note": "kept", "ratio": 0.5]
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: fields).write(to: url)
        return url
    }
    private func fields(_ report: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: report))) as? [String: Any])
    }
    private func decode(_ report: String) throws -> OCRResult { try JSONDecoder().decode(OCRResult.self, from: Data(contentsOf: URL(fileURLWithPath: report))) }

    // MARK: - Database inspection

    @discardableResult private func sqlite(_ sql: String) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-quote", data.appendingPathComponent("library.sqlite3").path, sql]; process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, sql)
        return String(decoding: output, as: UTF8.self)
    }
    /// Every row of every table, in rowid order, keyed by table name.
    private func snapshot() throws -> [String: String] {
        let tables = try sqlite("SELECT name FROM sqlite_master WHERE type='table'").split(separator: "\n").map { String($0.dropFirst().dropLast()) }
        XCTAssertTrue(tables.contains("structure_pages") && tables.contains("conversation_edits"))
        let sections = try sqlite(tables.map { "SELECT '--table--'; SELECT rowid,* FROM \($0) ORDER BY rowid;" }.joined())
            .components(separatedBy: "'--table--'\n").dropFirst()
        XCTAssertEqual(sections.count, tables.count)
        return Dictionary(uniqueKeysWithValues: zip(tables, sections).map { ($0, $1) })
    }
    private func files(_ folder: URL) throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted() }
    private func reasons(_ result: RelocationResult) -> [String: RelocationReason] { Dictionary(uniqueKeysWithValues: result.unchanged.map { ($0.bookID, $0.reason) }) }

    // MARK: - Successful relocation

    func testDryRunListsEveryMoveAndChangesNothing() throws {
        let library = try makeLibrary(); try copyLibrary()
        let tables = try snapshot(), copies = try files(new), originals = try files(old), reports = try files(logs)
        let result = try library.store.relocate(from: old, to: new)
        XCTAssertFalse(result.applied)
        XCTAssertEqual(result.oldRoot, path(old)); XCTAssertEqual(result.newRoot, path(new))
        XCTAssertEqual(Set(result.matched.map(\.bookID)), library.moving)
        XCTAssertEqual(result.counts, RelocationCounts(matched: 3, unchanged: 0, sizeNotCompared: 0, notFound: 0))
        XCTAssertEqual(result.pendingOCRReviews, [RelocationOCRReview(bookID: library.alpha.id, path: path(new, "Science/alpha_3_ocr.pdf"),
                                                                      report: logs.appendingPathComponent("pending.json").path, rewrite: true)])
        let alpha = try XCTUnwrap(result.matched.first { $0.bookID == library.alpha.id })
        XCTAssertEqual(Set(alpha.files.map(\.to)), Set(["alpha.pdf", "alpha_ocr.pdf", "alpha_2_ocr.pdf", "alpha_3_ocr.pdf"].map { path(new, "Science/" + $0) }))
        XCTAssertTrue(alpha.files.allSatisfy { $0.to == moved($0.from) && $0.found && $0.sizeCompared })
        XCTAssertEqual(try snapshot(), tables)
        XCTAssertEqual(try files(new), copies); XCTAssertEqual(try files(old), originals); XCTAssertEqual(try files(logs), reports)
    }

    func testApplyRewritesStoredPathsAndKeepsIdentityAndEveryRecord() throws {
        let library = try makeLibrary(); try copyLibrary()
        let app = try LibraryStore(directory: data) // The app can hold the database open.
        let books = try library.store.books(), tables = try snapshot()
        let versions = try sqlite("SELECT rowid,path,book_id FROM ocr_versions ORDER BY rowid")
        let candidates = try sqlite("SELECT rowid,path,book_id FROM ocr_candidates ORDER BY rowid")
        let settings = try sqlite("SELECT key,value FROM settings WHERE key<>'lastImportRoot' ORDER BY key")
        XCTAssertEqual(try library.store.setting("lastImportRoot"), path(old, "Later"))
        let planned = try library.store.relocate(from: old, to: new)

        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertTrue(result.applied)
        XCTAssertEqual(result.matched, planned.matched); XCTAssertEqual(result.counts, planned.counts)

        XCTAssertEqual(try app.books().count, books.count)
        for before in books {
            var expected = before
            if library.moving.contains(before.id) {
                expected.sourcePath = moved(before.sourcePath); expected.ocrPath = before.ocrPath.map(moved); expected.rootPath = moved(before.rootPath)
                expected.fileIdentity = FileAccess.identity(URL(fileURLWithPath: expected.sourcePath))
                XCTAssertNotEqual(expected.fileIdentity, before.fileIdentity, "A copy has its own identity")
            }
            XCTAssertEqual(try app.book(before.id), expected)
        }
        XCTAssertEqual(try app.book(library.gamma.id).rootPath, path(new, "Later"), "Each book keeps its own import folder")
        XCTAssertEqual(try app.book(library.sibling.id), library.sibling)
        let rewritten = { (text: String) in text.replacingOccurrences(of: self.path(self.old) + "/", with: self.path(self.new) + "/") }
        XCTAssertEqual(try sqlite("SELECT rowid,path,book_id FROM ocr_versions ORDER BY rowid"), rewritten(versions))
        XCTAssertEqual(try sqlite("SELECT rowid,path,book_id FROM ocr_candidates ORDER BY rowid"), rewritten(candidates))
        XCTAssertTrue(candidates.contains("alpha_3_ocr.pdf"))
        XCTAssertEqual(try app.ocrReviewReport(bookID: library.alpha.id), result.pendingOCRReviews.first?.report)
        XCTAssertEqual(try app.setting("lastImportRoot"), path(new, "Later"))
        XCTAssertEqual(try sqlite("SELECT key,value FROM settings WHERE key<>'lastImportRoot' ORDER BY key"), settings, "The inspection cache invalidates itself")
        let after = try snapshot()
        for table in tables.keys where !["books", "ocr_versions", "ocr_candidates", "settings"].contains(table) { XCTAssertEqual(after[table], tables[table], table) }

        let reopened = try LibraryStore(directory: data)
        XCTAssertEqual(try snapshot(), after)
        XCTAssertEqual(try reopened.notebook(bookID: library.alpha.id).body, "note " + library.alpha.id)
        XCTAssertEqual(try reopened.acceptedStructureMarkdown(bookID: library.alpha.id, fileSHA256: "digest"), [1: "text"])

        let reports = try files(logs)
        let rerun = try reopened.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(rerun.counts, RelocationCounts(matched: 0, unchanged: 0, sizeNotCompared: 0, notFound: 0))
        XCTAssertEqual(rerun.pendingOCRReviews, [])
        XCTAssertEqual(try snapshot(), after)
        XCTAssertEqual(try files(logs), reports)
    }

    func testImportingTheNewRootAfterwardsAddsNoBook() throws {
        let library = try makeLibrary(); try copyLibrary()
        _ = try library.store.relocate(from: old, to: new, apply: true)
        let count = try library.store.books().count
        let sameRoot = "SELECT * FROM books WHERE id IN ('\(library.alpha.id)','\(library.beta.id)') ORDER BY id"
        let paths = "SELECT id,source_path,ocr_path,file_identity FROM books ORDER BY id"
        let books = try sqlite(sameRoot), allPaths = try sqlite(paths)
        let versions = try sqlite("SELECT * FROM ocr_versions"), candidates = try sqlite("SELECT * FROM ocr_candidates")
        for _ in 1...2 {
            let imported = try LibraryImporter.add(new, to: library.store)
            XCTAssertEqual(Set(imported.map(\.id)), library.moving)
            XCTAssertEqual(try library.store.books().count, count)
        }
        XCTAssertEqual(try sqlite(sameRoot), books)
        XCTAssertEqual(try sqlite(paths), allPaths)
        XCTAssertEqual(try sqlite("SELECT * FROM ocr_versions"), versions)
        XCTAssertEqual(try sqlite("SELECT * FROM ocr_candidates"), candidates)
    }

    func testMovedFolderIsMatchedByPresenceWhenTheOldFilesAreGone() throws {
        let library = try makeLibrary(); try moveLibrary()
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(result.counts, RelocationCounts(matched: 3, unchanged: 0, sizeNotCompared: 6, notFound: 0))
        XCTAssertTrue(result.matched.flatMap(\.files).allSatisfy { $0.found && !$0.sizeCompared })
        XCTAssertEqual(try library.store.book(library.alpha.id).activePath, path(new, "Science/alpha_2_ocr.pdf"))
        XCTAssertEqual(Set(try LibraryImporter.add(new, to: library.store).map(\.id)), library.moving)
        XCTAssertEqual(try library.store.books().count, 4)
        let review = try XCTUnwrap(result.pendingOCRReviews.first)
        XCTAssertTrue(review.rewrite); XCTAssertNil(review.blocked)
        try OCRService.accept(decode(review.report), store: library.store)
        XCTAssertEqual(try library.store.book(library.alpha.id).activePath, path(new, "Science/alpha_3_ocr.pdf"))
    }

    /// An unreadable file proves the check uses metadata only; reading a cloud placeholder would download it.
    func testMatchingNeverReadsFileContents() throws {
        let library = try makeLibrary(); try copyLibrary()
        let pdfs = try [old, new].flatMap { folder in try files(folder).filter { $0.hasSuffix(".pdf") }.map { folder.appendingPathComponent($0).path } }
        for file in pdfs { try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file) }
        defer { for file in pdfs { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file) } }
        XCTAssertThrowsError(try Data(contentsOf: new.appendingPathComponent("Social/beta.pdf")))
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(result.counts.matched, 3)
        XCTAssertEqual(result.pendingOCRReviews.map(\.rewrite), [true])
    }

    func testDecomposedNamesMatchAndPathsStayComposed() throws {
        let folder = "분류".precomposedStringWithCanonicalMapping, name = "한글 café.pdf".precomposedStringWithCanonicalMapping
        try write(folder + "/" + name, in: old, "same")
        let store = try LibraryStore(directory: data)
        let book = try XCTUnwrap(LibraryImporter.add(old, to: store).first)
        try write(folder.decomposedStringWithCanonicalMapping + "/" + name.decomposedStringWithCanonicalMapping, in: new, "same")
        let typed = URL(fileURLWithPath: path(new).decomposedStringWithCanonicalMapping)
        XCTAssertEqual(try store.relocate(from: old, to: typed, apply: true).counts.matched, 1)
        let after = try store.book(book.id)
        let expected = (path(new) + "/" + folder + "/" + name).precomposedStringWithCanonicalMapping
        XCTAssertEqual(Array(after.sourcePath.utf8), Array(expected.utf8))
        XCTAssertEqual(after.category, book.category)
        XCTAssertEqual(try LibraryImporter.add(new, to: store).map(\.id), [book.id])
        XCTAssertEqual(try store.books().count, 1)
    }

    func testOnlyPathsInsideTheOldRootMove() throws {
        let library = try makeLibrary()
        let outside = root.appendingPathComponent("Elsewhere")
        let delta = try library.store.register(source: write("delta.pdf", in: outside), ocr: write("Science/delta_ocr.pdf", in: old), root: outside)
        try copyLibrary()
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(Set(result.matched.map(\.bookID)), library.moving.union([delta.id]))
        var expected = delta; expected.ocrPath = path(new, "Science/delta_ocr.pdf")
        XCTAssertEqual(try library.store.book(delta.id), expected)
        XCTAssertEqual(try library.store.book(library.sibling.id), library.sibling)
    }

    func testOldRootCanBeTypedThroughALinkOrThePrivateAlias() throws {
        let library = try makeLibrary(); try copyLibrary()
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
        XCTAssertEqual(try library.store.relocate(from: link, to: new).oldRoot, path(old))
        try FileManager.default.removeItem(at: old)
        guard path(old).hasPrefix("/var/") else { throw XCTSkip("the temporary directory has no /private alias") }
        let result = try library.store.relocate(from: URL(fileURLWithPath: "/private" + path(old) + "/"), to: new)
        XCTAssertEqual(result.oldRoot, path(old)); XCTAssertEqual(result.counts.matched, 3)
    }

    func testAlreadyRecordedNewCopyDoesNotBlockTheBook() throws {
        let library = try makeLibrary(); try copyLibrary()
        try sqlite("INSERT INTO ocr_versions(path,book_id) VALUES('\(path(new, "Science/alpha_ocr.pdf"))','\(library.alpha.id)')")
        XCTAssertEqual(try library.store.relocate(from: old, to: new, apply: true).counts.matched, 3)
        XCTAssertEqual(try sqlite("SELECT COUNT(*) FROM ocr_versions WHERE path IN ('\(path(old, "Science/alpha_ocr.pdf"))','\(path(new, "Science/alpha_ocr.pdf"))')"), "2\n")
        let tables = try snapshot()
        XCTAssertEqual(try library.store.relocate(from: old, to: new, apply: true).counts.matched, 0)
        XCTAssertEqual(try snapshot(), tables)
    }

    // MARK: - Pending OCR reviews

    func testPendingOCRReviewCanBeAcceptedAfterRelocation() throws {
        let library = try makeLibrary(); try copyLibrary()
        let saved = logs.appendingPathComponent("pending.json").path
        let original = try Data(contentsOf: URL(fileURLWithPath: saved)), reports = try files(logs)
        let review = try XCTUnwrap(library.store.relocate(from: old, to: new, apply: true).pendingOCRReviews.first)
        try FileManager.default.removeItem(at: old)

        XCTAssertTrue(review.rewrite); XCTAssertNil(review.blocked)
        XCTAssertNotEqual(review.report, saved)
        XCTAssertEqual(try files(logs), (reports + [URL(fileURLWithPath: review.report).lastPathComponent]).sorted())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: saved)), original, "The saved report is never modified")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: review.report)[.posixPermissions] as? Int, 0o600)
        var expected = try fields(saved)
        expected["sourcePath"] = path(new, "Science/alpha_2_ocr.pdf")
        expected["path"] = path(new, "Science/alpha_3_ocr.pdf")
        expected["reportPath"] = review.report
        XCTAssertEqual(try fields(review.report) as NSDictionary, expected as NSDictionary)

        XCTAssertThrowsError(try OCRService.accept(decode(saved), store: library.store), "The old report names the old paths")
        // The path the app takes from its review button to accepting.
        let result = try decode(XCTUnwrap(library.store.ocrReviewReport(bookID: library.alpha.id)))
        XCTAssertEqual(try library.store.book(result.bookID).activePath, result.sourcePath)
        try OCRService.accept(result, store: library.store)
        XCTAssertEqual(try library.store.book(library.alpha.id).activePath, path(new, "Science/alpha_3_ocr.pdf"))
        XCTAssertEqual(try library.store.heldOCRPaths(), [])
        XCTAssertEqual(try library.store.notebook(bookID: library.alpha.id).body, "note " + library.alpha.id)
    }

    func testReviewsThatStillCannotBeAcceptedSayWhy() throws {
        let library = try makeLibrary()
        let beta = library.beta, gamma = library.gamma
        func hold(_ name: String, _ book: Book, report: URL) throws {
            try library.store.holdOCRCandidate(bookID: book.id, url: old.appendingPathComponent(name), report: report)
        }
        let candidate = { (name: String) in try self.write(name, in: self.old) }
        let elsewhere = try write("outside.json", in: root.appendingPathComponent("Elsewhere"), "{}")
        try hold("Social/outside_ocr.pdf", beta, report: elsewhere)
        _ = try candidate("Social/outside_ocr.pdf"); _ = try candidate("Social/broken_ocr.pdf")
        _ = try candidate("Social/absent_ocr.pdf"); _ = try candidate("Social/other_ocr.pdf")
        try hold("Social/broken_ocr.pdf", beta, report: write("Logs/broken.json", in: data, "{"))
        try hold("Social/absent_ocr.pdf", beta, report: logs.appendingPathComponent("absent.json"))
        try hold("Social/other_ocr.pdf", beta, report: logs.appendingPathComponent("pending.json"))
        let gone = try candidate("Later/gone_ocr.pdf")
        try hold("Later/gone_ocr.pdf", gamma, report: report("gone.json", gamma, gone))
        try remove(old, "Later/gone_ocr.pdf")
        var earlier = gamma; earlier.ocrPath = try candidate("Later/earlier_ocr.pdf").path
        try hold("Later/stale_ocr.pdf", gamma, report: report("stale.json", earlier, candidate("Later/stale_ocr.pdf")))
        try copyLibrary()
        let reports = try files(logs)
        let planned = try library.store.relocate(from: old, to: new)
        XCTAssertEqual(try files(logs), reports)
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(result.counts.matched, 3)

        let blocked = { (list: [RelocationOCRReview], id: String) in list.filter { $0.bookID == id }.map { "\(URL(fileURLWithPath: $0.path).lastPathComponent) \($0.blocked?.rawValue ?? "-") \($0.rewrite)" } }
        for list in [planned.pendingOCRReviews, result.pendingOCRReviews] {
            XCTAssertEqual(blocked(list, beta.id), ["outside_ocr.pdf report_outside_logs false", "broken_ocr.pdf report_invalid false",
                                                    "absent_ocr.pdf report_invalid false", "other_ocr.pdf report_invalid false"])
            XCTAssertEqual(blocked(list, gamma.id), ["gone_ocr.pdf copy_missing true", "stale_ocr.pdf source_changed true"])
        }
        XCTAssertEqual(try files(logs).count, reports.count + 3, "alpha and the two gamma reviews get a new report")
        for review in result.pendingOCRReviews {
            XCTAssertEqual(try library.store.heldOCRPaths().contains(review.path), true)
            XCTAssertEqual(try sqlite("SELECT report_path FROM ocr_candidates WHERE path='\(review.path)'"), "'\(review.report)'\n")
        }
        XCTAssertEqual(result.pendingOCRReviews.first { $0.blocked == .reportOutsideLogs }?.report, elsewhere.path)
        // A candidate that arrives later is accepted with the report written during relocation.
        let arrived = try XCTUnwrap(result.pendingOCRReviews.first { $0.blocked == .copyMissing })
        try write("Later/gone_ocr.pdf", in: new)
        try OCRService.accept(decode(arrived.report), store: library.store)
        XCTAssertEqual(try library.store.book(gamma.id).activePath, path(new, "Later/gone_ocr.pdf"))
    }

    func testReportWithoutAMovingPathIsLeftAlone() throws {
        let library = try makeLibrary()
        let elsewhere = root.appendingPathComponent("Elsewhere")
        let solo = try library.store.register(source: write("Social/solo.pdf", in: old), ocr: write("solo_ocr.pdf", in: elsewhere), root: old)
        let candidate = try write("solo_2_ocr.pdf", in: elsewhere)
        let saved = try report("solo.json", solo, candidate)
        try library.store.holdOCRCandidate(bookID: solo.id, url: candidate, report: saved)
        try copyLibrary()
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(result.pendingOCRReviews.first { $0.bookID == solo.id },
                       RelocationOCRReview(bookID: solo.id, path: FileAccess.canonicalPath(candidate), report: saved.path, rewrite: false))
        try OCRService.accept(decode(saved.path), store: library.store)
    }

    func testReportOfACandidateOutsideTheOldRootFollowsItsMovedSource() throws {
        let library = try makeLibrary()
        let candidate = try write("beta_ocr.pdf", in: root.appendingPathComponent("Elsewhere"))
        try library.store.holdOCRCandidate(bookID: library.beta.id, url: candidate, report: report("beta.json", library.beta, candidate))
        try moveLibrary()
        let result = try library.store.relocate(from: old, to: new, apply: true)
        let review = try XCTUnwrap(result.pendingOCRReviews.first { $0.bookID == library.beta.id })
        XCTAssertEqual(review.path, FileAccess.canonicalPath(candidate)); XCTAssertTrue(review.rewrite); XCTAssertNil(review.blocked)
        XCTAssertEqual(try decode(review.report).path, candidate.path)
        try OCRService.accept(decode(review.report), store: library.store)
        XCTAssertEqual(try library.store.book(library.beta.id).activePath, FileAccess.canonicalPath(candidate))
    }

    // MARK: - Books that stay unchanged

    /// Applies and checks that `book` kept every path while the other books moved.
    private func assertUnchanged(_ library: Library, _ book: Book, _ reason: RelocationReason, _ file: String, line: UInt = #line) throws {
        let rows = "SELECT * FROM books WHERE id='\(book.id)'; SELECT * FROM ocr_versions WHERE book_id='\(book.id)'; SELECT * FROM ocr_candidates WHERE book_id='\(book.id)'"
        let before = try sqlite(rows)
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(reasons(result), [book.id: reason], line: line)
        XCTAssertEqual(result.unchanged.first?.path, path(new, file), line: line)
        XCTAssertEqual(Set(result.matched.map(\.bookID)), library.moving.subtracting([book.id]), line: line)
        XCTAssertEqual(try sqlite(rows), before, line: line)
        XCTAssertTrue(result.pendingOCRReviews.allSatisfy { $0.bookID != book.id }, line: line)
    }

    func testBookWithoutItsSourceAtTheNewRootStaysUntilTheFileArrives() throws {
        let library = try makeLibrary(); try copyLibrary(); try remove(new, "Social/beta.pdf")
        try assertUnchanged(library, library.beta, .missing, "Social/beta.pdf")
        try FileManager.default.copyItem(at: old.appendingPathComponent("Social/beta.pdf"), to: new.appendingPathComponent("Social/beta.pdf"))
        let retry = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(retry.matched.map(\.bookID), [library.beta.id]); XCTAssertEqual(retry.unchanged, [])
    }

    func testBookWithoutItsSelectedOCRCopyStaysWhole() throws {
        let library = try makeLibrary(); try copyLibrary(); try remove(new, "Science/alpha_2_ocr.pdf")
        try assertUnchanged(library, library.alpha, .missing, "Science/alpha_2_ocr.pdf")
    }

    func testSelectedOCRCopyGoneFromBothPlacesKeepsTheBook() throws {
        let library = try makeLibrary(); try copyLibrary()
        try remove(old, "Science/alpha_2_ocr.pdf"); try remove(new, "Science/alpha_2_ocr.pdf")
        try assertUnchanged(library, library.alpha, .missing, "Science/alpha_2_ocr.pdf")
    }

    func testOlderCopyLeftBehindKeepsTheBook() throws {
        let library = try makeLibrary(); try copyLibrary(); try remove(new, "Science/alpha_ocr.pdf")
        try assertUnchanged(library, library.alpha, .missing, "Science/alpha_ocr.pdf")
    }

    func testCopiesGoneFromBothPlacesMoveWithTheirBook() throws {
        let library = try makeLibrary(); try copyLibrary()
        for name in ["Science/alpha_ocr.pdf", "Science/alpha_3_ocr.pdf"] { try remove(old, name); try remove(new, name) }
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(result.counts, RelocationCounts(matched: 3, unchanged: 0, sizeNotCompared: 0, notFound: 2))
        XCTAssertEqual(result.matched.first { $0.bookID == library.alpha.id }?.files.filter { !$0.found }.map(\.to).sorted(),
                       ["Science/alpha_3_ocr.pdf", "Science/alpha_ocr.pdf"].map { path(new, $0) }.sorted())
        XCTAssertEqual(try sqlite("SELECT COUNT(*) FROM ocr_versions WHERE path='\(path(new, "Science/alpha_ocr.pdf"))'"), "1\n")
        XCTAssertTrue(try library.store.heldOCRPaths().contains(path(new, "Science/alpha_3_ocr.pdf")))
    }

    /// A source lost before the move must not strand a book that still opens its OCR copy.
    func testSourceGoneFromBothPlacesFollowsTheSelectedCopy() throws {
        let library = try makeLibrary()
        let pair = try library.store.register(source: write("Social/pair.pdf", in: old), ocr: write("Social/pair_ocr.pdf", in: old), root: old)
        try remove(old, "Science/alpha.pdf"); try remove(old, "Social/pair.pdf")
        try copyLibrary()
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(result.counts, RelocationCounts(matched: 4, unchanged: 0, sizeNotCompared: 0, notFound: 2))
        for (id, source, selected) in [(library.alpha.id, "Science/alpha.pdf", "Science/alpha_2_ocr.pdf"), (pair.id, "Social/pair.pdf", "Social/pair_ocr.pdf")] {
            let book = try library.store.book(id)
            XCTAssertEqual(book.sourcePath, path(new, source)); XCTAssertEqual(book.activePath, path(new, selected))
            XCTAssertEqual(book.fileIdentity, path(new, source), "A missing file is identified by its path")
        }
        let books = try sqlite("SELECT * FROM books WHERE id IN ('\(library.alpha.id)','\(pair.id)') ORDER BY id")
        XCTAssertEqual(Set(try LibraryImporter.add(new, to: library.store).map(\.id)), library.moving.union([pair.id]))
        XCTAssertEqual(try library.store.books().count, 5)
        XCTAssertEqual(try sqlite("SELECT * FROM books WHERE id IN ('\(library.alpha.id)','\(pair.id)') ORDER BY id"), books)
    }

    func testSourceLeftBehindKeepsTheBook() throws {
        let library = try makeLibrary(); try copyLibrary(); try remove(new, "Science/alpha.pdf")
        try assertUnchanged(library, library.alpha, .missing, "Science/alpha.pdf")
    }

    func testSourceIsRequiredWhenTheSelectedCopyDoesNotMove() throws {
        let library = try makeLibrary()
        let solo = try library.store.register(source: write("Social/solo.pdf", in: old), ocr: write("solo_ocr.pdf", in: root.appendingPathComponent("Elsewhere")), root: old)
        try remove(old, "Social/solo.pdf"); try copyLibrary()
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(reasons(result), [solo.id: .missing])
        XCTAssertEqual(try library.store.book(solo.id), solo)
    }

    func testDifferentSizeKeepsTheBook() throws {
        let library = try makeLibrary(); try copyLibrary()
        try write("Later/gamma.pdf", in: new, "a different, longer synthetic file")
        try assertUnchanged(library, library.gamma, .sizeMismatch, "Later/gamma.pdf")
    }

    func testEmptyFileDoesNotReplaceAGoneOne() throws {
        let library = try makeLibrary(); try moveLibrary(); try write("Social/beta.pdf", in: new, "")
        try assertUnchanged(library, library.beta, .sizeMismatch, "Social/beta.pdf")
    }

    func testLinkOrFolderAtTheNewPathIsMissing() throws {
        let library = try makeLibrary(); try copyLibrary(); try remove(new, "Social/beta.pdf")
        let target = new.appendingPathComponent("Social/beta.pdf")
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: old.appendingPathComponent("Social/beta.pdf"))
        XCTAssertEqual(reasons(try library.store.relocate(from: old, to: new)), [library.beta.id: .missing])
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try assertUnchanged(library, library.beta, .missing, "Social/beta.pdf")
    }

    func testBookAlreadyImportedFromTheNewPathIsAConflict() throws {
        let library = try makeLibrary(); try copyLibrary()
        let duplicate = try XCTUnwrap(LibraryImporter.add(new.appendingPathComponent("Social/beta.pdf"), to: library.store).first)
        XCTAssertNotEqual(duplicate.id, library.beta.id)
        try assertUnchanged(library, library.beta, .conflict, "Social/beta.pdf")
        XCTAssertEqual(try library.store.relocate(from: old, to: new).unchanged.first?.conflictBookID, duplicate.id)
        XCTAssertEqual(try library.store.book(duplicate.id), duplicate)
    }

    func testImportingTheWholeNewRootFirstLeavesEveryRecordInPlace() throws {
        let library = try makeLibrary(); try copyLibrary()
        _ = try LibraryImporter.add(new, to: library.store)
        let tables = try snapshot()
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(reasons(result), Dictionary(uniqueKeysWithValues: library.moving.map { ($0, .conflict) }))
        XCTAssertTrue(result.unchanged.allSatisfy { $0.conflictBookID != nil && !library.moving.contains($0.conflictBookID!) })
        XCTAssertEqual(result.matched, [])
        XCTAssertEqual(try snapshot(), tables)
    }

    func testSameFileRecordedUnderAnotherPathIsAConflict() throws {
        let library = try makeLibrary(); try copyLibrary()
        let elsewhere = root.appendingPathComponent("Elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let link = elsewhere.appendingPathComponent("linked.pdf")
        try FileManager.default.linkItem(at: new.appendingPathComponent("Social/beta.pdf"), to: link)
        let other = try library.store.register(source: link, ocr: nil, root: elsewhere)
        try assertUnchanged(library, library.beta, .conflict, "Social/beta.pdf")
        XCTAssertEqual(try library.store.relocate(from: old, to: new).unchanged.first?.conflictBookID, other.id)
    }

    func testTwoBooksResolvingToOneFileAreBothConflicts() throws {
        let library = try makeLibrary(); try copyLibrary()
        for name in ["Social/beta.pdf", "Later/gamma.pdf"] { try remove(old, name) }
        try remove(new, "Social/beta.pdf")
        try FileManager.default.linkItem(at: new.appendingPathComponent("Later/gamma.pdf"), to: new.appendingPathComponent("Social/beta.pdf"))
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(reasons(result), [library.beta.id: .conflict, library.gamma.id: .conflict])
        XCTAssertEqual(result.matched.map(\.bookID), [library.alpha.id])
        XCTAssertEqual(try library.store.book(library.beta.id), library.beta)
        XCTAssertEqual(try library.store.book(library.gamma.id), library.gamma)
    }

    func testFolderBelowTheRecordedImportRootIsNotMovedAlone() throws {
        let library = try makeLibrary(); try copyLibrary()
        let tables = try snapshot()
        let result = try library.store.relocate(from: old.appendingPathComponent("Science"), to: new.appendingPathComponent("Science"), apply: true)
        XCTAssertEqual(reasons(result), [library.alpha.id: .rootAboveOldRoot])
        XCTAssertEqual(result.unchanged.first?.path, path(old))
        XCTAssertEqual(try snapshot(), tables)
        // A folder that is itself a recorded root moves alone.
        let later = try library.store.relocate(from: old.appendingPathComponent("Later"), to: new.appendingPathComponent("Later"), apply: true)
        XCTAssertEqual(later.matched.map(\.bookID), [library.gamma.id])
        XCTAssertEqual(try library.store.book(library.gamma.id).rootPath, path(new, "Later"))
        XCTAssertEqual(try library.store.setting("lastImportRoot"), path(new, "Later"))
        XCTAssertEqual(try library.store.book(library.alpha.id), library.alpha)
    }

    func testFolderWithoutTheBooksChangesNothing() throws {
        let library = try makeLibrary()
        try FileManager.default.createDirectory(at: new.appendingPathComponent("Later"), withIntermediateDirectories: true)
        let tables = try snapshot()
        let result = try library.store.relocate(from: old, to: new, apply: true)
        XCTAssertEqual(result.counts, RelocationCounts(matched: 0, unchanged: 3, sizeNotCompared: 0, notFound: 0))
        XCTAssertEqual(try snapshot(), tables, "The last import folder follows only a moved book")
    }

    // MARK: - Failures

    func testInvalidFoldersAreRejected() throws {
        let library = try makeLibrary(); try copyLibrary()
        let tables = try snapshot()
        let invalid: [(URL, URL)] = [
            (old, root.appendingPathComponent("absent")), (old, new.appendingPathComponent("Social/beta.pdf")), (old, old),
            (old, old.appendingPathComponent("Science")), (old.appendingPathComponent("Science"), old), (URL(fileURLWithPath: "/"), new),
        ]
        for (from, to) in invalid { XCTAssertThrowsError(try library.store.relocate(from: from, to: to, apply: true), "\(from.path) -> \(to.path)") }
        XCTAssertEqual(try snapshot(), tables)
    }

    func testFailureWhileApplyingRollsEverythingBack() throws {
        let library = try makeLibrary(); try copyLibrary()
        try sqlite("CREATE TABLE deferred_check(book_id TEXT REFERENCES books(id) DEFERRABLE INITIALLY DEFERRED)")
        let tables = try snapshot(), reports = try files(logs)
        // A later book row, an OCR table, the last write and the commit each fail after earlier writes.
        // The last two fail after the new report file was written.
        let abort = "BEGIN SELECT RAISE(ABORT,'injected failure'); END"
        let triggers = [
            ("BEFORE UPDATE ON books WHEN OLD.id='\(library.gamma.id)' \(abort)", "injected failure"),
            ("BEFORE UPDATE ON ocr_candidates \(abort)", "injected failure"),
            ("BEFORE UPDATE ON settings WHEN OLD.key='lastImportRoot' \(abort)", "injected failure"),
            ("AFTER UPDATE ON settings WHEN OLD.key='lastImportRoot' BEGIN INSERT INTO deferred_check VALUES('no such book'); END", "FOREIGN KEY"),
        ]
        for (trigger, message) in triggers {
            try sqlite("CREATE TRIGGER injected \(trigger)")
            XCTAssertThrowsError(try library.store.relocate(from: old, to: new, apply: true), trigger) {
                XCTAssertTrue($0.localizedDescription.contains(message), $0.localizedDescription)
            }
            XCTAssertEqual(try snapshot(), tables, trigger)
            XCTAssertEqual(try files(logs), reports, trigger)
            XCTAssertEqual(try LibraryStore(directory: data).book(library.alpha.id), library.alpha, trigger)
            try sqlite("DROP TRIGGER injected")
        }
        XCTAssertEqual(try library.store.relocate(from: old, to: new, apply: true).counts.matched, 3)
        XCTAssertEqual(try files(logs).count, reports.count + 1)
    }

    func testReportThatCannotBeWrittenRollsEverythingBack() throws {
        let library = try makeLibrary(); try copyLibrary()
        let tables = try snapshot(), reports = try files(logs)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: logs.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: logs.path) }
        XCTAssertThrowsError(try library.store.relocate(from: old, to: new, apply: true))
        XCTAssertEqual(try snapshot(), tables)
        XCTAssertEqual(try files(logs), reports)
    }
}
