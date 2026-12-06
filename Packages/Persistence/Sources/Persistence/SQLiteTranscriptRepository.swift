import AppCore
import Foundation
import GRDB

/// GRDB-backed ``TranscriptRepository``.
///
/// - Search covers non-ignored segments of non-deleted transcripts (FTS5, `unicode61` extended for Sinhala).
/// - List queries never read word blobs or segment rows (LIB-AC-03).
public struct SQLiteTranscriptRepository: TranscriptRepository {
    let writer: any DatabaseWriter

    // MARK: Library

    public func list(_ query: LibraryQuery) async throws -> [Transcript] {
        try await wrapAsync {
            try await writer.read { db in
                let (clauses, filterArgs) = Self.filters(for: query)
                var args = filterArgs
                var sql =
                    "SELECT t.* FROM transcript t WHERE \(clauses.joined(separator: " AND ")) ORDER BY \(query.pinnedOnly ? "t.pinOrder, t.id" : Self.orderBy(query.sort))"
                if let limit = query.limit {
                    sql += " LIMIT ?"
                    args += [max(0, limit)]
                }
                let rows = try Row.fetchCursor(db, sql: sql, arguments: args)
                var result: [Transcript] = []
                let decoder = JSONDecoder()
                while let row = try rows.next() { result.append(try Self.transcript(from: row, decoder: decoder)) }
                return result
            }
        }
    }

    public func transcript(_ id: TranscriptID) async throws -> Transcript? {
        try await wrapAsync {
            try await writer.read { db in
                try Row.fetchOne(db, sql: "SELECT * FROM transcript WHERE id = ?", arguments: [id.key])
                    .map { try Self.transcript(from: $0, decoder: JSONDecoder()) }
            }
        }
    }

    public func save(_ transcript: Transcript) async throws {
        try await wrapAsync {
            let languages = try jsonString(transcript.languages.map(\.rawValue).sorted())
            let speakers = try jsonString(transcript.speakers)
            let tags = try jsonString(transcript.tags)
            try await writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO transcript (id, title, source, duration, languages, speakers, tags, folderID, mediaAssetID,
                          meetingID, revisionOf, createdAt, modifiedAt, deletedAt, pinOrder)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET title = excluded.title, source = excluded.source,
                          duration = excluded.duration, languages = excluded.languages, speakers = excluded.speakers,
                          tags = excluded.tags, folderID = excluded.folderID, mediaAssetID = excluded.mediaAssetID,
                          meetingID = excluded.meetingID, revisionOf = excluded.revisionOf, createdAt = excluded.createdAt,
                          modifiedAt = excluded.modifiedAt, deletedAt = excluded.deletedAt, pinOrder = excluded.pinOrder
                        """,
                    arguments: [
                        transcript.id.key, transcript.title, transcript.source.rawValue, transcript.duration,
                        languages, speakers, tags, transcript.folderID.idKey(), transcript.mediaAssetID.idKey(),
                        transcript.meetingID.idKey(), transcript.revisionOf.idKey(), transcript.createdAt.epoch,
                        transcript.modifiedAt.epoch, transcript.deletedAt?.epoch, transcript.pinOrder,
                    ])
            }
        }
    }

    /// One statement, so nothing changed by someone else between a read and a write can be undone (B-76).
    public func saveSessionProgress(_ header: Transcript) async throws {
        try await wrapAsync {
            let languages = try jsonString(header.languages.map(\.rawValue).sorted())
            let speakers = try jsonString(header.speakers)
            let tags = try jsonString(header.tags)
            try await writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO transcript (id, title, source, duration, languages, speakers, tags, folderID, mediaAssetID,
                          meetingID, revisionOf, createdAt, modifiedAt, deletedAt, pinOrder)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET duration = excluded.duration, languages = excluded.languages,
                          speakers = excluded.speakers, modifiedAt = excluded.modifiedAt
                        """,
                    arguments: [
                        header.id.key, header.title, header.source.rawValue, header.duration, languages, speakers, tags,
                        header.folderID.idKey(), header.mediaAssetID.idKey(), header.meetingID.idKey(),
                        header.revisionOf.idKey(), header.createdAt.epoch, header.modifiedAt.epoch, header.deletedAt?.epoch,
                        header.pinOrder,
                    ])
            }
        }
    }

    // MARK: Segments

    public func segments(for id: TranscriptID) async throws -> [Segment] {
        try await wrapAsync {
            try await writer.read { db in
                let rows = try Row.fetchCursor(
                    db, sql: "SELECT * FROM segment WHERE transcriptID = ? ORDER BY start, \"end\", rowid", arguments: [id.key])
                var result: [Segment] = []
                let decoder = JSONDecoder()
                while let row = try rows.next() { result.append(try Self.segment(from: row, decoder: decoder)) }
                return result
            }
        }
    }

    public func upsertSegments(_ segments: [Segment], for id: TranscriptID) async throws {
        guard !segments.isEmpty else { return }
        try await wrapAsync {
            let encoded = try segments.map(Self.encode)
            try await writer.write { db in
                for row in encoded { try Self.upsert(row, transcriptKey: id.key, in: db) }
            }
        }
    }

    public func replaceSegments(_ segments: [Segment], for id: TranscriptID) async throws {
        try await wrapAsync {
            let encoded = try segments.map(Self.encode)
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM segment WHERE transcriptID = ?", arguments: [id.key])
                for row in encoded { try Self.upsert(row, transcriptKey: id.key, in: db) }
            }
        }
    }

    // MARK: Search

    public func search(_ text: String, limit: Int) async throws -> [SearchHit] {
        guard let match = Self.ftsQuery(text), limit > 0 else { return [] }
        return try await wrapAsync {
            try await writer.read { db in
                let sql = """
                    SELECT s.id AS segmentID, s.transcriptID, s.start,
                           snippet(segmentFTS, 0, '', '', '…', 16) AS snip
                    FROM segmentFTS
                    JOIN segment s ON s.rowid = segmentFTS.rowid
                    JOIN transcript t ON t.id = s.transcriptID
                    WHERE segmentFTS MATCH ? AND t.deletedAt IS NULL AND s.isIgnored = 0
                      AND NOT EXISTS (SELECT 1 FROM transcript r WHERE r.revisionOf = t.id)
                    ORDER BY bm25(segmentFTS), t.createdAt DESC, s.start
                    LIMIT ?
                    """
                return try Row.fetchAll(db, sql: sql, arguments: [match, limit]).map { row in
                    SearchHit(
                        transcriptID: TranscriptID(row.uuid("transcriptID")), segmentID: SegmentID(row.uuid("segmentID")),
                        snippet: row["snip"], time: row["start"])
                }
            }
        }
    }

    // MARK: Soft delete lifecycle

    public func softDelete(_ ids: [TranscriptID], at date: Date) async throws {
        try await updateDeletedAt(ids, to: date.epoch, onlyIfLive: true)
    }

    public func restore(_ ids: [TranscriptID]) async throws {
        try await updateDeletedAt(ids, to: nil, onlyIfLive: false)
    }

    public func purge(_ ids: [TranscriptID]) async throws {
        try await wrapAsync {
            try await writer.write { db in
                for chunk in chunks(try Self.withMeetingDrafts(ids.map(\.key), db)) {
                    try db.execute(
                        sql: "DELETE FROM transcript WHERE id IN (\(placeholders(chunk.count)))",
                        arguments: StatementArguments(Array(chunk)))
                }
                try Self.purgeOrphanedWorkspace(db)
            }
        }
    }

    public func purgeDeleted(before date: Date) async throws -> Int {
        try await wrapAsync {
            try await writer.write { db in
                // A superseded draft is part of its meeting: it goes with it and is not counted again.
                let expired = try String.fetchAll(
                    db, sql: "SELECT t.id FROM transcript t WHERE t.deletedAt IS NOT NULL AND t.deletedAt < ?", arguments: [date.epoch])
                let drafts = Set(try Self.meetingDrafts(of: expired, db))
                let removed = expired.filter { !drafts.contains($0) }.count
                for chunk in chunks(try Self.withMeetingDrafts(expired, db)) {
                    try db.execute(
                        sql: "DELETE FROM transcript WHERE id IN (\(placeholders(chunk.count)))",
                        arguments: StatementArguments(Array(chunk)))
                }
                try Self.purgeOrphanedWorkspace(db)
                return removed
            }
        }
    }

    // MARK: Bookmarks

    public func bookmarks(for id: TranscriptID) async throws -> [TranscriptBookmark] {
        try await wrapAsync {
            try await writer.read { db in
                try Row.fetchAll(
                    db, sql: "SELECT * FROM bookmark WHERE transcriptID = ? AND deletedAt IS NULL ORDER BY time, createdAt",
                    arguments: [id.key]
                ).map { row in
                    TranscriptBookmark(
                        id: BookmarkID(row.uuid("id")), transcriptID: TranscriptID(row.uuid("transcriptID")), time: row["time"],
                        note: row["note"], createdAt: row.date("createdAt"), deletedAt: row.optionalDate("deletedAt"))
                }
            }
        }
    }

    public func save(_ bookmark: TranscriptBookmark) async throws {
        try await wrapAsync {
            try await writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO bookmark (id, transcriptID, time, note, createdAt, deletedAt) VALUES (?, ?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET transcriptID = excluded.transcriptID, time = excluded.time,
                          note = excluded.note, createdAt = excluded.createdAt, deletedAt = excluded.deletedAt
                        """,
                    arguments: [
                        bookmark.id.key, bookmark.transcriptID.key, bookmark.time, bookmark.note, bookmark.createdAt.epoch,
                        bookmark.deletedAt?.epoch,
                    ])
            }
        }
    }

    // MARK: Internals

    /// The workspace tables (notes, versions, chat, attachments) have no foreign key to `transcript`, so a permanent delete
    /// removes their rows here, together with any left behind by earlier versions. Triggers keep the search indexes in step.
    static func purgeOrphanedWorkspace(_ db: GRDB.Database) throws {
        let orphan = "transcriptID NOT IN (SELECT id FROM transcript)"
        for table in ["attachmentPage", "slideLink"] {
            try db.execute(sql: "DELETE FROM \(table) WHERE attachmentID IN (SELECT id FROM attachment WHERE \(orphan))")
        }
        for table in ["attachment", "chatMessage", "notesVersion", "transcriptNotes"] {
            try db.execute(sql: "DELETE FROM \(table) WHERE \(orphan)")
        }
    }

    private func updateDeletedAt(_ ids: [TranscriptID], to value: Double?, onlyIfLive: Bool) async throws {
        try await wrapAsync {
            try await writer.write { db in
                for chunk in chunks(try Self.withMeetingDrafts(ids.map(\.key), db)) {
                    var args: StatementArguments = [value]
                    args += StatementArguments(Array(chunk))
                    let guardClause = onlyIfLive ? " AND deletedAt IS NULL" : ""
                    try db.execute(
                        sql: "UPDATE transcript SET deletedAt = ? WHERE id IN (\(placeholders(chunk.count)))\(guardClause)",
                        arguments: args)
                }
            }
        }
    }

    /// The live drafts that the meeting transcripts in `keys` revised. Other revisions are left alone.
    private static func meetingDrafts(of keys: [String], _ db: GRDB.Database) throws -> [String] {
        var drafts: [String] = []
        for chunk in chunks(keys) {
            drafts += try String.fetchAll(
                db,
                sql: "SELECT revisionOf FROM transcript WHERE source = ? AND revisionOf IS NOT NULL AND id IN (\(placeholders(chunk.count)))",
                arguments: StatementArguments([TranscriptSource.meeting.rawValue] + Array(chunk)))
        }
        return drafts
    }

    /// `keys` and their meeting drafts: delete, restore and purge treat a meeting and its draft as one item. Only
    /// downwards, so acting on a draft never touches the transcript that revised it.
    private static func withMeetingDrafts(_ keys: [String], _ db: GRDB.Database) throws -> [String] {
        let known = Set(keys)
        return keys + (try meetingDrafts(of: keys, db)).filter { !known.contains($0) }
    }

    /// WHERE-clause fragments (AND-ed) and their arguments for a library query.
    static func filters(for query: LibraryQuery) -> ([String], StatementArguments) {
        var clauses: [String] = [query.deletedOnly ? "t.deletedAt IS NOT NULL" : "t.deletedAt IS NULL"]
        // A live transcript that a meeting's final transcript revised is that transcript's draft: listing both showed every
        // meeting twice. The draft stays in the database (a retry falls back to it) but is not listed or searched.
        // Recently Deleted hides only a meeting's draft, so a meeting is one row there too.
        let meetingOnly = query.deletedOnly ? " AND r.source = '\(TranscriptSource.meeting.rawValue)'" : ""
        clauses.append("NOT EXISTS (SELECT 1 FROM transcript r WHERE r.revisionOf = t.id\(meetingOnly))")
        var args = StatementArguments()
        if !query.sources.isEmpty {
            clauses.append("t.source IN (\(placeholders(query.sources.count)))")
            args += StatementArguments(query.sources.map(\.rawValue).sorted())
        }
        if !query.languages.isEmpty {
            clauses.append(
                "EXISTS (SELECT 1 FROM json_each(t.languages) WHERE value IN (\(placeholders(query.languages.count))))")
            args += StatementArguments(query.languages.map(\.rawValue).sorted())
        }
        if query.pinnedOnly { clauses.append("t.pinOrder IS NOT NULL") }
        if let folder = query.folderID {
            clauses.append("t.folderID = ?")
            args += [folder.key]
        }
        if !query.tags.isEmpty {
            clauses.append(
                """
                (SELECT COUNT(DISTINCT value) FROM json_each(t.tags) WHERE value IN (\(placeholders(query.tags.count)))) = ?
                """)
            args += StatementArguments(query.tags.sorted())
            args += [query.tags.count]
        }
        if !query.speakerNames.isEmpty {
            let marks = placeholders(query.speakerNames.count)
            clauses.append("EXISTS (SELECT 1 FROM json_each(t.speakers) WHERE json_extract(value, '$.name') IN (\(marks)))")
            args += StatementArguments(query.speakerNames.sorted())
        }
        if let range = query.dateRange {
            clauses.append("t.createdAt BETWEEN ? AND ?")
            args += [range.lowerBound.epoch, range.upperBound.epoch]
        }
        if let range = query.durationRange {
            clauses.append("t.duration BETWEEN ? AND ?")
            args += [range.lowerBound, range.upperBound]
        }
        if let text = query.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            var sub = "t.title LIKE ? ESCAPE '\\'"
            args += ["%" + Self.escapeLike(text) + "%"]
            if let match = Self.ftsQuery(text) {
                // Notes and summaries, and the text of attached slides and files, are searched too (SCR-019, SCR-020).
                sub += " OR t.id IN (SELECT n.transcriptID FROM transcriptNotes n WHERE n.rowid IN "
                sub += "(SELECT rowid FROM notesFTS WHERE notesFTS MATCH ?))"
                args += [match]
                sub += " OR t.id IN (SELECT a.transcriptID FROM attachment a WHERE a.deletedAt IS NULL AND a.usedInContext = 1 AND a.id IN "
                sub += "(SELECT p.attachmentID FROM attachmentPage p WHERE p.rowid IN (SELECT rowid FROM attachmentPageFTS WHERE attachmentPageFTS MATCH ?)))"
                args += [match]
                sub += " OR t.id IN (SELECT s.transcriptID FROM segment s WHERE s.rowid IN "
                sub += "(SELECT rowid FROM segmentFTS WHERE segmentFTS MATCH ?) AND s.isIgnored = 0)"
                args += [match]
            }
            clauses.append("(\(sub))")
        }
        return (clauses, args)
    }

    /// Builds an FTS5 MATCH expression: every whitespace-separated token quoted, the last one as a prefix.
    static func ftsQuery(_ text: String) -> String? {
        let tokens = text.split(whereSeparator: \.isWhitespace).map { $0.replacingOccurrences(of: "\"", with: "\"\"") }
        guard !tokens.isEmpty else { return nil }
        var parts = tokens.map { "\"\($0)\"" }
        parts[parts.count - 1] += "*"
        return parts.joined(separator: " ")
    }

    static func escapeLike(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    static func orderBy(_ sort: LibrarySort) -> String {
        switch sort {
        case .createdDesc: "t.createdAt DESC, t.id"
        case .createdAsc: "t.createdAt ASC, t.id"
        case .titleAsc: "t.title COLLATE NOCASE ASC, t.id"
        case .durationDesc: "t.duration DESC, t.id"
        case .modifiedDesc: "t.modifiedAt DESC, t.id"
        }
    }

    static func transcript(from row: Row, decoder: JSONDecoder) throws -> Transcript {
        let languageStrings = try decoder.decode([String].self, from: Data((row["languages"] as String).utf8))
        let speakers = try decoder.decode([Speaker].self, from: Data((row["speakers"] as String).utf8))
        let tags = try decoder.decode([String].self, from: Data((row["tags"] as String).utf8))
        guard let source = TranscriptSource(rawValue: row["source"]) else {
            throw AppError.persistence(reason: "Unknown transcript source")
        }
        return Transcript(
            id: TranscriptID(row.uuid("id")), title: row["title"], source: source, duration: row["duration"],
            languages: Set(languageStrings.map { LanguageCode($0) }), speakers: speakers, tags: tags,
            folderID: row.optionalUUID("folderID").map { FolderID($0) },
            mediaAssetID: row.optionalUUID("mediaAssetID").map { MediaAssetID($0) },
            meetingID: row.optionalUUID("meetingID").map { MeetingID($0) },
            revisionOf: row.optionalUUID("revisionOf").map { TranscriptID($0) }, createdAt: row.date("createdAt"),
            modifiedAt: row.date("modifiedAt"), deletedAt: row.optionalDate("deletedAt"), pinOrder: row["pinOrder"])
    }

    struct EncodedSegment: Sendable {
        var segment: Segment
        var words: Data?
        var translations: String?
    }

    static func encode(_ segment: Segment) throws -> EncodedSegment {
        let translations = segment.translations.isEmpty ? nil : try jsonString(segment.translations)
        return EncodedSegment(
            segment: segment, words: segment.words.isEmpty ? nil : WordBlob.encode(segment.words), translations: translations)
    }

    static func upsert(_ encoded: EncodedSegment, transcriptKey: String, in db: GRDB.Database) throws {
        let s = encoded.segment
        try db.execute(
            sql: """
                INSERT INTO segment (id, transcriptID, start, "end", text, speakerID, languageCode, languageConfidence,
                  confidence, noSpeechProbability, isIgnored, ignoreFlagIsManual, isUserEdited, words, translations)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET transcriptID = excluded.transcriptID, start = excluded.start,
                  "end" = excluded."end", text = excluded.text, speakerID = excluded.speakerID,
                  languageCode = excluded.languageCode, languageConfidence = excluded.languageConfidence,
                  confidence = excluded.confidence, noSpeechProbability = excluded.noSpeechProbability,
                  isIgnored = excluded.isIgnored, ignoreFlagIsManual = excluded.ignoreFlagIsManual, isUserEdited = excluded.isUserEdited,
                  words = excluded.words, translations = excluded.translations
                """,
            arguments: [
                s.id.key, transcriptKey, s.start, s.end, s.text, s.speakerID.idKey(), s.languageCode?.rawValue,
                s.languageConfidence, s.confidence, s.noSpeechProbability, s.isIgnored, s.ignoreFlagIsManual, s.isUserEdited, encoded.words, encoded.translations,
            ])
    }

    static func segment(from row: Row, decoder: JSONDecoder) throws -> Segment {
        let words: [Word]
        if let blob: Data = row["words"] { words = try WordBlob.decode(blob) } else { words = [] }
        let translations: [SegmentTranslation]
        if let json: String = row["translations"] {
            translations = try decoder.decode([SegmentTranslation].self, from: Data(json.utf8))
        } else {
            translations = []
        }
        let language: String? = row["languageCode"]
        return Segment(
            id: SegmentID(row.uuid("id")), start: row["start"], end: row["end"], text: row["text"],
            speakerID: row.optionalUUID("speakerID").map { SpeakerID($0) }, languageCode: language.map { LanguageCode($0) },
            languageConfidence: row["languageConfidence"], confidence: row["confidence"],
            noSpeechProbability: row["noSpeechProbability"], isIgnored: row["isIgnored"],
            ignoreFlagIsManual: row["ignoreFlagIsManual"], isUserEdited: row["isUserEdited"], words: words,
            translations: translations)
    }
}
