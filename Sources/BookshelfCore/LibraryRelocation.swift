import Foundation
import Darwin

/// A stored file path under the old root and where it points after relocation.
public struct RelocationFile: Codable, Sendable, Equatable {
    public var from: String
    public var to: String
    /// False for a file that exists in neither place; its record moves with the book.
    public var found: Bool
    /// False when there was nothing to compare: the old or the new file does not exist.
    public var sizeCompared: Bool
}

public struct RelocationMatch: Codable, Sendable, Equatable {
    public var bookID: String
    public var title: String
    public var files: [RelocationFile]
}

public enum RelocationReason: String, Codable, Sendable {
    /// No regular file at the new path, for the file the book opens or one still at the old place.
    case missing
    /// The new file differs in size from the old one, or is empty while the old one is gone.
    case sizeMismatch = "size_mismatch"
    /// Another book already owns the new path or file.
    case conflict
    /// The book's recorded import folder is above the old root, so moving it would change that folder and its category.
    case rootAboveOldRoot = "root_above_old_root"
}

public struct RelocationSkip: Codable, Sendable, Equatable {
    public var bookID: String
    public var title: String
    public var reason: RelocationReason
    /// The new path that blocks the book. For `root_above_old_root`, the book's recorded import folder.
    public var path: String
    public var conflictBookID: String?
}

public struct RelocationCounts: Codable, Sendable, Equatable {
    public var matched: Int
    public var unchanged: Int
    /// Files of matched books found at the new path without a size check, because the old file is gone.
    public var sizeNotCompared: Int
    /// Files of matched books that exist in neither place.
    public var notFound: Int
}

public enum OCRReviewBlock: String, Codable, Sendable {
    case reportOutsideLogs = "report_outside_logs"
    /// The report is missing, is not an OCR report or describes another candidate.
    case reportInvalid = "report_invalid"
    case sourceChanged = "source_changed"
    case copyMissing = "copy_missing"
}

/// A pending OCR candidate of a matched book.
public struct RelocationOCRReview: Codable, Sendable, Equatable {
    public var bookID: String
    /// The candidate PDF as recorded after the move.
    public var path: String
    /// The report recorded after this run: the saved file in a dry run, the new copy after applying.
    public var report: String
    /// A path in the saved report moves, so applying writes a copy of it with the new paths.
    public var rewrite: Bool
    /// Why accepting would still fail, as far as the report and file metadata tell; a report outside
    /// `Logs` is not examined. PDF contents are not compared.
    public var blocked: OCRReviewBlock?
}

public struct RelocationResult: Codable, Sendable {
    /// False for a dry run, which writes nothing.
    public var applied: Bool
    public var oldRoot: String
    public var newRoot: String
    public var counts: RelocationCounts
    public var matched: [RelocationMatch]
    public var unchanged: [RelocationSkip]
    /// Pending OCR reviews of the matched books. The app reviews the last one listed for a book.
    public var pendingOCRReviews: [RelocationOCRReview]
}

/// A row of `ocr_versions` or, with a report, of `ocr_candidates`.
struct OCRPathRow: Equatable {
    var path: String
    var bookID: String
    var reportPath: String?
}

/// Plans the move of a library root from stored rows, file metadata and the saved OCR reports.
/// No PDF is opened, so cloud placeholders under the new root are not downloaded.
enum LibraryRelocation {
    /// The new values of every row of one matched book.
    struct Move {
        var book: Book
        var versions: [(from: String, row: OCRPathRow)]
        var candidates: [(from: String, row: OCRPathRow)]
    }
    /// A report copy to write when applying, for the review at `review` in the result.
    struct ReportCopy {
        var review: Int
        var url: URL
        var data: Data
    }
    struct Plan {
        var result: RelocationResult
        var moves: [Move]
        var reports: [ReportCopy]
        var lastImportRoot: String?
    }

    static func plan(from oldURL: URL, to newURL: URL, books: [Book], versions: [OCRPathRow], candidates: [OCRPathRow], lastImportRoot: String?, logs: URL) throws -> Plan {
        let newRoot = resolved(newURL)
        guard isDirectory(newRoot) else { throw ShelfError.message("새 폴더를 찾지 못했습니다: \(newRoot)") }
        let recorded = books.flatMap { [$0.sourcePath, $0.rootPath] + [$0.ocrPath].compactMap { $0 } }
            + (versions + candidates).flatMap { [$0.path] + [$0.reportPath].compactMap { $0 } }
        let oldRoot = recordedForm(oldURL, among: recorded)
        guard oldRoot != "/", newRoot != "/", suffix(newRoot, under: oldRoot) == nil, suffix(oldRoot, under: newRoot) == nil else {
            throw ShelfError.message("이전 폴더와 새 폴더는 서로 다른 폴더여야 하며, 한쪽이 다른 쪽 안에 있을 수 없습니다.")
        }
        func target(_ path: String) -> String { suffix(path, under: oldRoot).map { newRoot + $0 } ?? path }

        var pathOwners: [String: Set<String>] = [:], identityOwners: [String: Set<String>] = [:]
        for book in books {
            for path in [book.sourcePath, book.ocrPath].compactMap({ $0 }) { pathOwners[path, default: []].insert(book.id) }
            identityOwners[book.fileIdentity, default: []].insert(book.id)
        }
        for row in versions + candidates { pathOwners[row.path, default: []].insert(row.bookID) }
        let versionsByBook = Dictionary(grouping: versions, by: \.bookID), candidatesByBook = Dictionary(grouping: candidates, by: \.bookID)

        var moves: [Move] = [], matches: [RelocationMatch] = [], skips: [RelocationSkip] = [], newSources: Set<String> = []
        for book in books {
            var next = book
            next.sourcePath = target(book.sourcePath)
            next.ocrPath = book.ocrPath.map(target)
            next.rootPath = target(book.rootPath)
            /// The path is a primary key: a row whose new path this book already records stays where it is.
            func moved(_ rows: [OCRPathRow]) -> [(from: String, row: OCRPathRow)] {
                rows.compactMap { row in
                    var new = row
                    if !rows.contains(where: { $0.path == target(row.path) }) { new.path = target(row.path) }
                    new.reportPath = row.reportPath.map(target)
                    return new == row ? nil : (row.path, new)
                }
            }
            let move = Move(book: next, versions: moved(versionsByBook[book.id] ?? []), candidates: moved(candidatesByBook[book.id] ?? []))
            guard next != book || !move.versions.isEmpty || !move.candidates.isEmpty else { continue }
            func skip(_ reason: RelocationReason, _ path: String, owner: String? = nil) {
                skips.append(RelocationSkip(bookID: book.id, title: book.title, reason: reason, path: path, conflictBookID: owner))
            }
            let sourceMoves = next.sourcePath != book.sourcePath
            if sourceMoves, next.rootPath == book.rootPath, suffix(book.sourcePath, under: book.rootPath) != nil {
                skip(.rootAboveOldRoot, book.rootPath); continue
            }

            var paths: [(from: String, to: String)] = []
            func add(_ from: String, _ to: String) {
                if from != to, !paths.contains(where: { $0.from == from }) { paths.append((from, to)) }
            }
            add(book.sourcePath, next.sourcePath)
            if let from = book.ocrPath, let to = next.ocrPath { add(from, to) }
            for item in move.versions + move.candidates { add(item.from, item.row.path) }
            // The file the book opens must be at the new path; the source stands in when that file does not move.
            // Every other file must follow if it still exists at the old place.
            let required = paths.contains { $0.from == book.activePath } ? book.activePath : book.sourcePath

            var files: [RelocationFile] = [], blocked: (reason: RelocationReason, path: String)?
            for item in paths {
                let before = fileSize(item.from), after = fileSize(item.to)
                if let after {
                    if before.map({ $0 != after }) ?? (after == 0) { blocked = (.sizeMismatch, item.to); break }
                } else if item.from == required || before != nil {
                    blocked = (.missing, item.to); break
                }
                files.append(RelocationFile(from: item.from, to: item.to, found: after != nil, sizeCompared: before != nil && after != nil))
            }
            if let blocked { skip(blocked.reason, blocked.path); continue }

            func otherOwner(_ owners: Set<String>?) -> String? { owners?.subtracting([book.id]).min() }
            if let taken = paths.first(where: { otherOwner(pathOwners[$0.to]) != nil }) {
                skip(.conflict, taken.to, owner: otherOwner(pathOwners[taken.to])); continue
            }
            var checked = move
            if sourceMoves {
                // Imports also match on filesystem identity, so it must belong to the new file and to this book only.
                checked.book.fileIdentity = FileAccess.identity(URL(fileURLWithPath: next.sourcePath))
                if let owner = otherOwner(identityOwners[checked.book.fileIdentity]) { skip(.conflict, next.sourcePath, owner: owner); continue }
                newSources.insert(book.id)
            }
            moves.append(checked)
            matches.append(RelocationMatch(bookID: book.id, title: book.title, files: files))
        }

        // Two matched books that resolve to one file (for example paths differing only in case) cannot share it.
        let sharing = Dictionary(grouping: moves.filter { newSources.contains($0.book.id) }, by: \.book.fileIdentity).values.filter { $0.count > 1 }
        for group in sharing {
            for move in group {
                skips.append(RelocationSkip(bookID: move.book.id, title: move.book.title, reason: .conflict, path: move.book.sourcePath,
                                            conflictBookID: group.map(\.book.id).filter { $0 != move.book.id }.min()))
            }
        }
        let shared = Set(sharing.flatMap { $0.map(\.book.id) })
        moves.removeAll { shared.contains($0.book.id) }
        matches.removeAll { shared.contains($0.bookID) }

        var reviews: [RelocationOCRReview] = [], reports: [ReportCopy] = []
        for move in moves {
            for row in candidatesByBook[move.book.id] ?? [] {
                let after = move.candidates.first { $0.from == row.path }?.row ?? row
                let pending = try pendingReview(from: row, to: after, activePath: move.book.activePath, logs: logs, target: target)
                if let copy = pending.copy { reports.append(ReportCopy(review: reviews.count, url: copy.url, data: copy.data)) }
                reviews.append(pending.review)
            }
        }

        let files = matches.flatMap(\.files)
        let counts = RelocationCounts(matched: matches.count, unchanged: skips.count,
                                      sizeNotCompared: files.filter { $0.found && !$0.sizeCompared }.count,
                                      notFound: files.filter { !$0.found }.count)
        let result = RelocationResult(applied: false, oldRoot: oldRoot, newRoot: newRoot, counts: counts, matched: matches, unchanged: skips,
                                      pendingOCRReviews: reviews)
        // Only the starting folder of the app's file panel; it follows when some book moved and the folder exists.
        let folder = lastImportRoot.map(target)
        return Plan(result: result, moves: moves, reports: reports, lastImportRoot: !moves.isEmpty && folder != lastImportRoot && folder.map(isDirectory) == true ? folder : nil)
    }

    /// Checks a candidate's saved report and, when a path in it moves, builds the copy with the new
    /// paths. Every other field is carried over, including ones this version does not know.
    private static func pendingReview(from row: OCRPathRow, to moved: OCRPathRow, activePath: String, logs: URL,
                                      target: (String) -> String) throws -> (review: RelocationOCRReview, copy: (url: URL, data: Data)?) {
        let saved = URL(fileURLWithPath: moved.reportPath!) // `ocr_candidates.report_path` is NOT NULL.
        var review = RelocationOCRReview(bookID: row.bookID, path: moved.path, report: moved.reportPath!, rewrite: false)
        guard resolved(saved.deletingLastPathComponent()) == resolved(logs) else {
            review.blocked = .reportOutsideLogs
            return (review, nil)
        }
        let normalized = { (path: String) in FileAccess.canonicalPath(URL(fileURLWithPath: path)) }
        guard fileSize(saved.path) != nil, let data = try? Data(contentsOf: saved),
              let report = try? JSONDecoder().decode(OCRResult.self, from: data),
              var fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              report.bookID == row.bookID, normalized(report.path) == normalized(row.path) else {
            review.blocked = .reportInvalid
            return (review, nil)
        }
        let source = target(report.sourcePath)
        review.blocked = source != activePath ? .sourceChanged : fileSize(moved.path) == nil ? .copyMissing : nil
        guard source != report.sourcePath || moved.path != row.path else { return (review, nil) }
        let url = logs.appendingPathComponent("ocr-\(UUID().uuidString)-result.json")
        fields["sourcePath"] = source
        if moved.path != row.path { fields["path"] = moved.path }
        fields["reportPath"] = url.path
        review.rewrite = true
        return (review, (url, try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])))
    }

    /// The form `LibraryImporter` records for a chosen folder.
    private static func resolved(_ url: URL) -> String { FileAccess.canonicalPath(url.standardizedFileURL.resolvingSymlinksInPath()) }

    /// The old root may be gone, so it is matched as recorded text. Resolved links and the `/private`
    /// alias are fallbacks for a folder typed in another form than the recorded one.
    private static func recordedForm(_ url: URL, among recorded: [String]) -> String {
        let typed = FileAccess.canonicalPath(url)
        var forms = [typed, resolved(url)]
        if ["/private/var/", "/private/tmp/", "/private/etc/"].contains(where: typed.hasPrefix) { forms.append(String(typed.dropFirst("/private".count))) }
        return forms.first { root in recorded.contains { suffix($0, under: root) != nil } } ?? typed
    }

    /// `""` for the root itself, `"/..."` for a path inside it, nil otherwise. `/a/bc` is not inside `/a/b`.
    private static func suffix(_ path: String, under root: String) -> String? {
        let path = path.precomposedStringWithCanonicalMapping
        if path == root { return "" }
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count)) : nil
    }

    private static func isDirectory(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    /// The size of a regular file from `lstat`, which never reads or downloads it. Stored paths are NFC
    /// while a volume may match names byte by byte, so the decomposed form is tried as well.
    private static func fileSize(_ path: String) -> Int64? {
        for form in [path, path.decomposedStringWithCanonicalMapping] {
            var info = stat()
            if form.withCString({ lstat($0, &info) }) == 0 { return info.st_mode & S_IFMT == S_IFREG ? Int64(info.st_size) : nil }
        }
        return nil
    }
}
