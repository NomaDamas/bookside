import Foundation
import Darwin

/// A stored path and the file found for it under the new root.
public struct RelocationFile: Codable, Sendable, Equatable {
    public var from: String
    public var to: String
    /// False when the old file is gone, so only the new file could be checked.
    public var sizeCompared: Bool
}

public struct RelocationMatch: Codable, Sendable, Equatable {
    public var bookID: String
    public var title: String
    public var files: [RelocationFile]
}

public enum RelocationReason: String, Codable, Sendable {
    /// No regular file at the new path.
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
    /// Files of matched books accepted without a size check.
    public var sizeNotCompared: Int
}

public struct RelocationResult: Codable, Sendable {
    /// False for a dry run, which writes nothing.
    public var applied: Bool
    public var oldRoot: String
    public var newRoot: String
    public var counts: RelocationCounts
    public var matched: [RelocationMatch]
    public var unchanged: [RelocationSkip]
    /// Matched books with a pending OCR review. Its saved report keeps the old paths, so it cannot be accepted.
    public var pendingOCRReviews: [String]
}

/// A row of `ocr_versions` or, with a report, of `ocr_candidates`.
struct OCRPathRow: Equatable {
    var path: String
    var bookID: String
    var reportPath: String?
}

/// Plans the move of a library root from stored rows and file metadata. No PDF is opened,
/// so cloud placeholders under the new root are not downloaded.
enum LibraryRelocation {
    /// The new values of every row of one matched book.
    struct Move {
        var book: Book
        var versions: [(from: String, row: OCRPathRow)]
        var candidates: [(from: String, row: OCRPathRow)]
    }
    struct Plan {
        var result: RelocationResult
        var moves: [Move]
        var lastImportRoot: String?
    }

    static func plan(from oldURL: URL, to newURL: URL, books: [Book], versions: [OCRPathRow], candidates: [OCRPathRow], lastImportRoot: String?) throws -> Plan {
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

            // The source and the selected OCR copy must exist. Older and pending copies follow them.
            var paths: [(from: String, to: String, required: Bool)] = []
            func add(_ from: String, _ to: String, required: Bool) {
                if from != to, !paths.contains(where: { $0.from == from }) { paths.append((from, to, required)) }
            }
            add(book.sourcePath, next.sourcePath, required: true)
            if let from = book.ocrPath, let to = next.ocrPath { add(from, to, required: true) }
            for item in move.versions + move.candidates { add(item.from, item.row.path, required: false) }

            var files: [RelocationFile] = [], blocked: (reason: RelocationReason, path: String)?
            for item in paths {
                let before = fileSize(item.from)
                guard let after = fileSize(item.to) else {
                    // A copy that exists in neither place has nothing left to verify.
                    if item.required || before != nil { blocked = (.missing, item.to); break }
                    continue
                }
                if before.map({ $0 != after }) ?? (after == 0) { blocked = (.sizeMismatch, item.to); break }
                files.append(RelocationFile(from: item.from, to: item.to, sizeCompared: before != nil))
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

        let counts = RelocationCounts(matched: matches.count, unchanged: skips.count,
                                      sizeNotCompared: matches.flatMap(\.files).filter { !$0.sizeCompared }.count)
        let result = RelocationResult(applied: false, oldRoot: oldRoot, newRoot: newRoot, counts: counts, matched: matches, unchanged: skips,
                                      pendingOCRReviews: moves.map(\.book.id).filter { candidatesByBook[$0] != nil })
        // Only the starting folder of the app's file panel; it follows when some book moved and the folder exists.
        let folder = lastImportRoot.map(target)
        return Plan(result: result, moves: moves, lastImportRoot: !moves.isEmpty && folder != lastImportRoot && folder.map(isDirectory) == true ? folder : nil)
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
