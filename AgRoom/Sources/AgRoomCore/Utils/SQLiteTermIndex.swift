import Foundation
import GRDB

/// Table and column names are fixed by migrations. Each operation uses the caller's space transaction.
struct SQLiteTermIndex: Sendable {
    let tableName: String
    let ownerColumn: String

    init(tableName: String, ownerColumn: String) {
        precondition(Self.identifier(tableName) && Self.identifier(ownerColumn))
        self.tableName = tableName
        self.ownerColumn = ownerColumn
    }

    private static func identifier(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z_][A-Za-z_0-9]*$"#, options: .regularExpression) != nil
    }

    func create(in db: Database, referencing owners: String) throws {
        precondition(Self.identifier(owners))
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS \(tableName) (
                term TEXT NOT NULL, \(ownerColumn) TEXT NOT NULL REFERENCES \(owners)(id) ON DELETE CASCADE,
                PRIMARY KEY(term, \(ownerColumn))
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS \(tableName)_by_item ON \(tableName)(\(ownerColumn));
            """)
    }

    func synchronize(owner: String, text: String, indexSingleCJK: Bool = false, in db: Database) throws {
        try db.execute(sql: "DELETE FROM \(tableName) WHERE \(ownerColumn)=?", arguments: [owner])
        let insert = try db.cachedStatement(sql: "INSERT INTO \(tableName)(term,\(ownerColumn)) VALUES (?,?)")
        for term in KnowledgeRanker.tokenize(text, indexSingleCJK: indexSingleCJK) { try insert.execute(arguments: [term, owner]) }
    }

    /// The callback clears its dirty marker inside the same transaction as the new terms.
    func rebuild(in db: Database, pending: String, update: (Row) throws -> Void) throws {
        while true {
            let batch = try Row.fetchAll(db, sql: pending + " LIMIT 128")
            if batch.isEmpty { return }
            for row in batch { try update(row) }
        }
    }

    /// BINARY collation orders valid UTF-8 by scalar. Keep each lookup on the leading primary key.
    func prefixHits(_ tokens: [String]) -> (sql: String, arguments: StatementArguments) {
        var args = StatementArguments()
        let selects = tokens.map { token -> String in
            let predicate: String
            if token.count >= 2, token.allSatisfy({ !KnowledgeRanker.isCJK($0) && ($0.isLetter || $0.isNumber) }),
               let last = token.unicodeScalars.last,
               let next = UnicodeScalar(last.value == 0xd7ff ? 0xe000 : last.value + 1) {
                let upper = String(token.unicodeScalars.dropLast()) + String(next)
                predicate = "term >= ? AND term < ?"
                args += [token, upper]
            } else {
                predicate = "term = ?"
                args += [token]
            }
            // A prefix earns one hit per owner even if it starts many different words.
            return "SELECT \(ownerColumn), \(min(12, token.count)) AS weight FROM \(tableName) WHERE \(predicate) GROUP BY \(ownerColumn)"
        }
        return ("SELECT \(ownerColumn), SUM(weight) AS score FROM (\(selects.joined(separator: " UNION ALL "))) GROUP BY \(ownerColumn)", args)
    }

    func hits(termCount: Int) -> String {
        let slots = Array(repeating: "?", count: termCount).joined(separator: ",")
        return "SELECT \(ownerColumn), SUM(MIN(12,length(term))) AS score FROM \(tableName) WHERE term IN (\(slots)) GROUP BY \(ownerColumn)"
    }
}
