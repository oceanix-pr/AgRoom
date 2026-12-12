import Foundation
import GRDB

/// Space-bound usage receipts; final request bodies live in a separate, credential-free store.
public struct ProviderUsageRecorder: Sendable {
    let service: UsageService
    let source: String
    let space: AppSpace?
    let sessionID: UUID?
    public init(service: UsageService, source: String, sessionID: UUID? = nil, space: AppSpace? = nil) {
        self.space = space
        self.service = service; self.source = source; self.sessionID = sessionID
    }
    func begin(providerID: UUID, model: String, providerName: String? = nil) async -> UUID {
        let id = UUID()
        do {
            try await service.begin(id: id, providerID: providerID, model: model, source: source, sessionID: sessionID,
                providerName: providerName, request: ProviderRequestContext.current)
        } catch { HubLogger.shared.warning("Usage request receipt could not be saved") }
        return id
    }
    func beginAttempt(providerID: UUID, model: String, providerName: String, request: URLRequest, credential: String, transportSpace: AppSpace? = nil) async throws -> UUID {
        let id = UUID(), metadata = ProviderRequestContext.current
        guard space == nil || metadata?.space == nil || space == metadata?.space else { throw LLMError.requestRecordingFailed }
        guard space == nil || transportSpace == nil || space == transportSpace else { throw LLMError.requestRecordingFailed }
        do {
            let prepared = try await Task.detached {
                try ProviderRequestStore.Prepared(ProviderRequestSnapshot.capture(id: id, request: request, credential: credential))
            }.value
            try Task.checkCancellation()
            try await service.begin(id: id, providerID: providerID, model: model, source: source,
                sessionID: sessionID ?? metadata?.sessionID, providerName: providerName, request: metadata, payload: prepared)
            return id
        } catch is CancellationError { throw CancellationError() }
        catch {
            HubLogger.shared.warning("LLM request could not be retained; inference was not sent")
            throw LLMError.requestRecordingFailed
        }
    }
    func finish(id: UUID, input: Int?, output: Int?, status: String, details: ProviderTokenUsage = .init()) async {
        do { try await Task.detached { try await service.finish(id: id, input: input, output: output, status: status, details: details) }.value }
        catch { HubLogger.shared.warning("Usage result receipt could not be saved") }
    }
}

/// Counts already observed from a stream remain usable even when the connection ends early.
final class ProviderUsageProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var usage = ProviderTokenUsage()
    func update(input: Int?, output: Int?) {
        lock.withLock {
            if let input, input >= 0 { self.usage.input = input }
            if let output, output >= 0 { self.usage.output = output }
        }
    }
    func observe(_ json: [String: Any], anthropic: Bool) {
        let message = json["message"] as? [String: Any]
        var incoming = ProviderTokenUsage.decode(message?["usage"] as? [String: Any] ?? json["usage"] as? [String: Any], anthropic: anthropic)
        incoming.reportedModel = (message?["model"] as? String ?? json["model"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(300)) }
        lock.withLock { usage.merge(incoming, anthropic: anthropic) }
    }
    func merge(_ incoming: ProviderTokenUsage, anthropic: Bool) {
        lock.withLock { usage.merge(incoming, anthropic: anthropic) }
    }
    var snapshot: ProviderTokenUsage { lock.withLock { usage } }
}

/// Bound to one space database. Receipts outlive display edits and conversation deletion.
public final class UsageService: Sendable {
    public static let didChange = Notification.Name("agroom.usage.didChange")
    public static let requestBodiesRemoved = Notification.Name("agroom.usage.requestBodiesRemoved")
    private let databaseQueue: any DatabaseWriter
    public init(databaseQueue: any DatabaseWriter) { self.databaseQueue = databaseQueue }

    static func createSchema(_ db: Database) throws {
        try db.create(table: "provider_usage", ifNotExists: true) { t in
            t.column("id", .text).primaryKey()
            t.column("sessionId", .text) // No cascading foreign key: deleting a chat does not undo a request.
            t.column("providerId", .text)
            t.column("model", .text).notNull().defaults(to: "")
            t.column("source", .text).notNull()
            t.column("startedAt", .datetime).notNull().indexed()
            t.column("finishedAt", .datetime)
            t.column("inputTokens", .integer)
            t.column("outputTokens", .integer)
            t.column("status", .text).notNull()
        }
        try addBreakdownColumns(db)
    }

    static func addBreakdownColumns(_ db: Database) throws {
        let columns = Set(try db.columns(in: "provider_usage").map(\.name))
        for name in ["providerName", "reportedModel", "requestContextJSON"] where !columns.contains(name) {
            try db.alter(table: "provider_usage") { $0.add(column: name, .text) }
        }
        for name in ["cacheReadTokens", "cacheWriteTokens", "ordinaryInputTokens", "reasoningTokens", "inputTextTokens", "inputImageTokens", "outputImageTokens"] where !columns.contains(name) {
            try db.alter(table: "provider_usage") { $0.add(column: name, .integer) }
        }
        try db.create(index: "idx_usage_model_date", on: "provider_usage", columns: ["providerId", "model", "startedAt"], ifNotExists: true)
    }

    func begin(id: UUID, providerID: UUID, model: String, source: String, sessionID: UUID?, at: Date = Date(), providerName: String? = nil,
               request: ProviderRequestMetadata? = nil, payload: ProviderRequestStore.Prepared? = nil) async throws {
        let contextJSON = try request.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try await databaseQueue.maintenanceWrite { db in
            try db.execute(sql: "INSERT INTO provider_usage (id, sessionId, providerId, model, source, startedAt, status, providerName, requestContextJSON) VALUES (?, ?, ?, ?, ?, ?, 'started', ?, ?)",
                arguments: [id.uuidString, sessionID?.uuidString, providerID.uuidString, model, source, at, providerName, contextJSON])
            if let payload { try ProviderRequestStore.insert(payload, sessionID: sessionID, in: db) }
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// Lazy body loading keeps prompts and binary inputs out of usage lists and portable exports.
    public func requestSnapshot(id: String) async throws -> ProviderRequestSnapshot? {
        try await databaseQueue.read { db in try ProviderRequestStore.read(id: id, in: db) }
    }
    func finish(id: UUID, input: Int?, output: Int?, status: String, details: ProviderTokenUsage = .init()) async throws {
        let input = input.flatMap { $0 >= 0 ? $0 : nil }, output = output.flatMap { $0 >= 0 ? $0 : nil }
        try await databaseQueue.maintenanceWrite { db in
            // Idempotent finalization; delayed callbacks cannot change an already committed receipt.
            try db.execute(sql: "UPDATE provider_usage SET inputTokens = ?, outputTokens = ?, status = ?, finishedAt = ?, reportedModel = ?, cacheReadTokens = ?, cacheWriteTokens = ?, ordinaryInputTokens = ?, reasoningTokens = ?, inputTextTokens = ?, inputImageTokens = ?, outputImageTokens = ? WHERE id = ? AND status = 'started'",
                arguments: [input, output, status, Date(), details.reportedModel, details.cacheRead, details.cacheWrite, details.ordinaryInput, details.reasoning, details.inputText, details.inputImage, details.outputImage, id.uuidString])
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    public func getStats(in interval: DateInterval? = nil, calendar: Calendar = .current) async throws -> UsageStats {
        try await databaseQueue.read { db in
            let predicate = Self.predicate(interval: interval, filter: .all)
            let from = "FROM provider_usage u " + predicate.sql
            let counts = """
                COUNT(*) AS turns, COALESCE(SUM(inputTokens),0) AS input, COALESCE(SUM(outputTokens),0) AS output,
                COUNT(inputTokens) AS reportedInput, COUNT(outputTokens) AS reportedOutput,
                COALESCE(SUM(cacheReadTokens),0) AS cacheRead, COALESCE(SUM(cacheWriteTokens),0) AS cacheWrite,
                COUNT(cacheReadTokens) AS reportedRead, COUNT(cacheWriteTokens) AS reportedWrite,
                COUNT(*) FILTER(WHERE cacheReadTokens IS NULL OR cacheWriteTokens IS NULL) AS unknownCache
                """
            var stats = UsageStats()
            let completeImage = "inputTextTokens>=0 AND inputImageTokens>=0 AND outputImageTokens>=0 AND inputTokens-inputTextTokens=inputImageTokens AND outputImageTokens=outputTokens"
            let models = try Row.fetchAll(db, sql: """
                SELECT \(counts), providerId, providerName, COALESCE(reportedModel,model) AS label,
                    COUNT(*) FILTER(WHERE source='legacy') AS legacy,
                    COUNT(*) FILTER(WHERE source!='legacy' AND (inputTokens IS NULL OR outputTokens IS NULL)) AS unreported,
                    COUNT(*) FILTER(WHERE source!='legacy' AND status IN ('failed','cancelled')) AS failed,
                    COUNT(*) FILTER(WHERE source!='legacy' AND status='started') AS unfinished,
                    reportedModel IS NOT NULL AS reported, MAX(startedAt || id) AS latest,
                    COUNT(*) FILTER(WHERE \(completeImage)) AS images,
                    COALESCE(SUM(inputTextTokens) FILTER(WHERE \(completeImage)),0) AS imageText,
                    COALESCE(SUM(inputImageTokens) FILTER(WHERE \(completeImage)),0) AS imageInput,
                    COALESCE(SUM(outputImageTokens) FILTER(WHERE \(completeImage)),0) AS imageOutput
                \(from) GROUP BY providerId, reported, label ORDER BY input+output DESC, providerId, label
                """, arguments: predicate.arguments)
            // Model groups partition all receipts, so their sums also give the overall totals.
            for row in models {
                let provider: String? = row["providerId"], model: String = row["label"], reported: Bool = row["reported"]
                var group = UsageModelSummary(id: "\(provider ?? "legacy"):\(reported):\(model)", model: model,
                    providerName: row["providerName"], isReportedModel: reported, providerID: provider)
                group.input = row["input"]; group.output = row["output"]; group.requests = row["turns"]
                group.cacheRead = row["cacheRead"]; group.cacheWrite = row["cacheWrite"]
                group.reportedInputRecords = row["reportedInput"]; group.reportedOutputRecords = row["reportedOutput"]
                group.reportedCacheReadRecords = row["reportedRead"]; group.reportedCacheWriteRecords = row["reportedWrite"]
                group.unknownCacheRequests = row["unknownCache"]; group.completeImageRecords = row["images"]
                group.imageInputText = row["imageText"]; group.imageInputImage = row["imageInput"]; group.imageOutputImage = row["imageOutput"]
                stats.byModel.append(group)
                stats.totalTurns += group.requests
                stats.totalInputTokens += group.input
                stats.totalOutputTokens += group.output
                stats.reportedInputRecords += group.reportedInputRecords
                stats.reportedOutputRecords += group.reportedOutputRecords
                stats.totalCacheReadTokens += group.cacheRead
                stats.totalCacheWriteTokens += group.cacheWrite
                stats.reportedCacheReadRecords += group.reportedCacheReadRecords
                stats.reportedCacheWriteRecords += group.reportedCacheWriteRecords
                stats.unknownCacheRequests += group.unknownCacheRequests
                stats.legacyTurns += row["legacy"] as Int
                stats.failedRequests += row["failed"] as Int
                stats.unfinishedRequests += row["unfinished"] as Int
                stats.unreportedRequests += row["unreported"] as Int
            }
            guard stats.totalTurns > 0 else { return stats }
            stats.totalRequests = stats.totalTurns - stats.legacyTurns
            stats.bySession = try Row.fetchAll(db, sql: """
                SELECT u.sessionId,s.title,COALESCE(SUM(inputTokens),0) AS input,COALESCE(SUM(outputTokens),0) AS output,
                    COUNT(*) AS turns,MAX(startedAt) AS updated FROM provider_usage u LEFT JOIN chat_sessions s ON s.id=u.sessionId
                \(predicate.sql) GROUP BY u.sessionId ORDER BY updated DESC, u.sessionId
                """, arguments: predicate.arguments).map { row in
                    let session: String? = row["sessionId"], title: String? = row["title"]
                    return .init(id: session ?? "auxiliary", title: title ?? "", inputTokens: row["input"], outputTokens: row["output"],
                                 turns: row["turns"], updatedAt: row["updated"], isDeleted: session != nil && title == nil)
                }

            let zone = calendar.timeZone
            let day = DatabaseFunction("agroom_stats_day", argumentCount: 1, pure: true) { values -> Int? in
                guard let epoch = Double.fromDatabaseValue(values[0]) else { return nil }
                let offset = zone.secondsFromGMT(for: Date(timeIntervalSince1970: epoch))
                return Int(floor((epoch + Double(offset)) / 86_400))
            }
            let local = zone == TimeZone.current
            if !local { db.add(function: day) }
            defer { if !local { db.remove(function: day) } }
            let key = local ? "date(startedAt,'localtime')" : "agroom_stats_day(unixepoch(startedAt))"
            // SQLite already returns the local Gregorian key. Other calendars are formatted
            // once per occupied day, using dates from this same read transaction.
            let localGregorian = local && (calendar.identifier == .gregorian || calendar.identifier == .iso8601)
            let formatter: DateFormatter? = localGregorian ? nil : {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = calendar; formatter.timeZone = zone; formatter.dateFormat = "yyyy-MM-dd"
                return formatter
            }()
            for row in try Row.fetchAll(db, sql: """
                SELECT \(localGregorian ? key : "MAX(startedAt)") AS bucket,COALESCE(SUM(inputTokens),0) AS input,
                    COALESCE(SUM(outputTokens),0) AS output,COUNT(*) AS turns \(from) GROUP BY \(key)
                """, arguments: predicate.arguments) {
                let label: String = formatter.map { $0.string(from: row["bucket"]) } ?? row["bucket"]
                stats.byDay[label] = (row["input"], row["output"], row["turns"])
            }
            return stats
        }
    }

    static func record(_ row: Row) -> ProviderUsageRecord {
        ProviderUsageRecord(id: row["id"], sessionID: row["sessionId"], providerID: row["providerId"], providerName: row["providerName"],
            requestedModel: row["model"], source: row["source"], startedAt: row["startedAt"], finishedAt: row["finishedAt"], status: row["status"],
            usage: .init(input: row["inputTokens"], output: row["outputTokens"], cacheRead: row["cacheReadTokens"], cacheWrite: row["cacheWriteTokens"],
                         ordinaryInput: row["ordinaryInputTokens"], reasoning: row["reasoningTokens"], reportedModel: row["reportedModel"],
                         inputText: row["inputTextTokens"], inputImage: row["inputImageTokens"], outputImage: row["outputImageTokens"]),
            sessionTitle: row.hasColumn("sessionTitle") ? row["sessionTitle"] : nil,
            sessionDeleted: row.hasColumn("sessionTitle") && (row["sessionId"] as String?) != nil && (row["sessionTitle"] as String?) == nil,
            request: (row["requestContextJSON"] as String?).flatMap { try? JSONDecoder().decode(ProviderRequestMetadata.self, from: Data($0.utf8)) })
    }

    private static let costCheckpointKey = "cost-checkpoint"

    /// Reads the baseline and its costs in one transaction. Date filtering affects
    /// consumption only; provider account balances retain their observation time.
    public func costAccounting(prices: [ProductModelPrice], providers: [LLMProviderConfig],
                               in interval: DateInterval? = nil) async throws -> ProductCostAccountingSnapshot {
        try await databaseQueue.read { db in
            let checkpoint = try Self.costCheckpoint(in: db)
            var predicate = Self.predicate(interval: interval, filter: .all)
            if let checkpoint {
                predicate.sql += predicate.sql.isEmpty ? " WHERE " : " AND "
                predicate.sql += "u.startedAt >= ?"
                predicate.arguments += [checkpoint.startedAt]
                if let ids = checkpoint.excludedBoundaryRequestIDs, !ids.isEmpty {
                    predicate.sql += " AND u.id NOT IN (SELECT value FROM json_each(?))"
                    predicate.arguments += [String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)]
                }
            }
            let groups = try Row.fetchAll(db, sql: """
                SELECT u.providerId, COALESCE(u.reportedModel, u.model) AS costModel,
                    COUNT(*) AS records, COUNT(u.inputTokens) AS reportedInput, COUNT(u.outputTokens) AS reportedOutput,
                    SUM(u.inputTokens) AS input, SUM(u.outputTokens) AS output,
                    SUM(u.inputTextTokens) AS inputText, SUM(u.inputImageTokens) AS inputImage, SUM(u.outputImageTokens) AS outputImage,
                    SUM(CASE WHEN u.inputTextTokens >= 0 AND u.inputImageTokens >= 0 AND u.outputImageTokens >= 0
                        AND u.inputTextTokens + u.inputImageTokens = u.inputTokens AND u.outputImageTokens = u.outputTokens THEN 1 ELSE 0 END) AS completeImages
                FROM provider_usage u \(predicate.sql)
                GROUP BY u.providerId, u.reportedModel IS NOT NULL, COALESCE(u.reportedModel, u.model)
                """, arguments: predicate.arguments)
            let configs = providers.reduce(into: [UUID: LLMProviderConfig]()) { $0[$1.id] = $1 }
            var snapshot = ProductCostAccountingSnapshot(checkpoint: checkpoint)
            for group in groups {
                let count: Int = group["records"]
                let rawID: String? = group["providerId"], model: String = group["costModel"]
                snapshot.requests += count
                guard let providerID = rawID.flatMap(UUID.init(uuidString:)),
                      let price = prices.first(where: { $0.providerID == providerID && $0.model == model }),
                      configs[providerID].map({ price.applies(to: $0) }) != false,
                      group["reportedInput"] as Int == count, group["reportedOutput"] as Int == count,
                      let amount = price.estimate(usage: .init(input: group["input"], output: group["output"],
                        inputText: group["completeImages"] as Int == count ? group["inputText"] : nil,
                        inputImage: group["completeImages"] as Int == count ? group["inputImage"] : nil,
                        outputImage: group["completeImages"] as Int == count ? group["outputImage"] : nil)) else {
                    snapshot.unknownGroups += 1; continue
                }
                snapshot.amounts[price.currency, default: 0] += amount
            }
            if checkpoint != nil, snapshot.requests == 0 {
                let currencies = Set(prices.filter { price in configs[price.providerID].map { price.applies(to: $0) } != false }.map(\.currency))
                for currency in currencies.isEmpty ? [ProductModelPrice.defaultCurrency] : currencies.sorted() {
                    snapshot.amounts[currency] = 0
                }
            }
            return snapshot
        }
    }

    /// Both balances and the new start time commit together. Competing windows
    /// cannot silently reset one another, and no usage records are deleted.
    public func recountCosts(balances: [ProductCostBalance], replacing expectedID: UUID?, at date: Date = Date()) async throws -> ProductCostCheckpoint {
        guard date.timeIntervalSince1970.isFinite, balances.allSatisfy(\.isValid), Set(balances.map(\.id)).count == balances.count else {
            throw ProductCostAccountingError.invalidBalance
        }
        try Task.checkCancellation()
        let checkpoint = try await databaseQueue.maintenanceWrite { db in
            guard try Self.costCheckpoint(in: db)?.id == expectedID else { throw ProductCostAccountingError.changed }
            let boundaryIDs = try String.fetchAll(db, sql: "SELECT id FROM provider_usage WHERE startedAt = ?", arguments: [date])
            let value = ProductCostCheckpoint(startedAt: date, balances: balances, excludedBoundaryRequestIDs: boundaryIDs)
            try Self.saveCostCheckpoint(value, in: db)
            return value
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        return checkpoint
    }

    /// A balance refresh does not move the spending baseline. A late reply cannot
    /// overwrite balances from a newer lookup or a later recount.
    public func updateCostBalances(_ balances: [ProductCostBalance], checkpointID: UUID) async throws {
        guard balances.allSatisfy(\.isValid), Set(balances.map(\.id)).count == balances.count else {
            throw ProductCostAccountingError.invalidBalance
        }
        try Task.checkCancellation()
        try await databaseQueue.maintenanceWrite { db in
            guard var checkpoint = try Self.costCheckpoint(in: db), checkpoint.id == checkpointID else {
                throw ProductCostAccountingError.changed
            }
            var merged = checkpoint.balances.reduce(into: [String: ProductCostBalance]()) { $0[$1.id] = $1 }
            for (providerID, values) in Dictionary(grouping: balances, by: \.providerID) {
                let incoming = values.map(\.observedAt).min() ?? .distantPast
                let previous = merged.values.filter { $0.providerID == providerID }.map(\.observedAt).max() ?? .distantPast
                guard incoming >= previous else { continue }
                merged = merged.filter { $0.value.providerID != providerID }
                for value in values { merged[value.id] = value }
            }
            checkpoint.balances = merged.values.sorted { $0.id < $1.id }
            try Self.saveCostCheckpoint(checkpoint, in: db)
        }
    }

    private static func costCheckpoint(in db: Database) throws -> ProductCostCheckpoint? {
        guard let data = try Data.fetchOne(db, sql: "SELECT value FROM product_preferences WHERE key = ?", arguments: [costCheckpointKey]) else { return nil }
        let checkpoint = try JSONDecoder().decode(ProductCostCheckpoint.self, from: data)
        guard checkpoint.startedAt.timeIntervalSince1970.isFinite, checkpoint.balances.allSatisfy(\.isValid),
              Set(checkpoint.balances.map(\.id)).count == checkpoint.balances.count else {
            throw ProductCostAccountingError.invalidBalance
        }
        return checkpoint
    }

    private static func saveCostCheckpoint(_ checkpoint: ProductCostCheckpoint, in db: Database) throws {
        try db.execute(sql: "INSERT INTO product_preferences (key, value, updatedAt) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt",
            arguments: [costCheckpointKey, try JSONEncoder().encode(checkpoint), Date()])
    }

    public func getRecords(in interval: DateInterval? = nil, filter: UsageRequestFilter = .all,
                           before: ProviderUsageRecord? = nil, limit: Int = 50) async throws -> [ProviderUsageRecord] {
        let limit = min(max(limit, 1), 500)
        return try await databaseQueue.read { db in
            var sql = "SELECT u.*, s.title AS sessionTitle FROM provider_usage u LEFT JOIN chat_sessions s ON s.id = u.sessionId"
            let predicate = Self.predicate(interval: interval, filter: filter)
            sql += predicate.sql
            var arguments = predicate.arguments
            if let before {
                sql += predicate.sql.isEmpty ? " WHERE " : " AND "
                sql += "(u.startedAt < ? OR (u.startedAt = ? AND u.id < ?))"
                arguments += [before.startedAt, before.startedAt, before.id]
            }
            sql += " ORDER BY u.startedAt DESC, u.id DESC LIMIT ?"
            arguments += [limit]
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map(Self.record)
        }
    }

    private static func predicate(interval: DateInterval?, filter: UsageRequestFilter) -> (sql: String, arguments: StatementArguments) {
        var conditions: [String] = []
        var arguments: StatementArguments = []
        if let interval {
            conditions.append("u.startedAt >= ? AND u.startedAt < ?")
            arguments += [interval.start, interval.end]
        }
        switch filter {
        case .all: break
        case .failedOrCancelled: conditions.append("u.status IN ('failed', 'cancelled')")
        case .failed: conditions.append("u.status = 'failed'")
        case .cancelled: conditions.append("u.status = 'cancelled'")
        case .unreported: conditions.append("u.source != 'legacy' AND (u.inputTokens IS NULL OR u.outputTokens IS NULL)")
        case .incompleteCache: conditions.append("(u.cacheReadTokens IS NULL OR u.cacheWriteTokens IS NULL)")
        case .unfinished: conditions.append("u.status = 'started'")
        }
        return (conditions.isEmpty ? "" : " WHERE " + conditions.map { "(\($0))" }.joined(separator: " AND "), arguments)
    }

    public func exportRecords() async throws -> [ProviderUsageRecord] {
        try await databaseQueue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM provider_usage ORDER BY startedAt, id").map(Self.record)
        }
    }

    public func importRecords(_ records: [ProviderUsageRecord]) async throws {
        try await databaseQueue.maintenanceWrite { db in
            for record in records {
                guard !record.id.isEmpty, record.id.count <= 300,
                      [record.usage.input, record.usage.output, record.usage.cacheRead, record.usage.cacheWrite,
                       record.usage.ordinaryInput, record.usage.reasoning, record.usage.inputText, record.usage.inputImage, record.usage.outputImage].compactMap({ $0 }).allSatisfy({ $0 >= 0 }),
                      record.request?.estimate?.isValid != false else {
                    throw LLMError.configurationError(reason: "Invalid usage receipt")
                }
                try db.execute(sql: """
                    INSERT OR IGNORE INTO provider_usage
                    (id,sessionId,providerId,providerName,model,source,startedAt,finishedAt,status,inputTokens,outputTokens,
                     reportedModel,cacheReadTokens,cacheWriteTokens,ordinaryInputTokens,reasoningTokens,inputTextTokens,inputImageTokens,outputImageTokens,requestContextJSON)
                    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """, arguments: [record.id, record.sessionID, record.providerID, record.providerName, record.requestedModel,
                        record.source, record.startedAt, record.finishedAt, record.status, record.usage.input, record.usage.output,
                        record.usage.reportedModel, record.usage.cacheRead, record.usage.cacheWrite, record.usage.ordinaryInput, record.usage.reasoning, record.usage.inputText, record.usage.inputImage, record.usage.outputImage,
                        try record.request.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }])
            }
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func missingIDs(_ ids: [String]) async throws -> [String] {
        try await databaseQueue.read { db in
            let existing = Set(try String.fetchAll(db, sql: "SELECT id FROM provider_usage"))
            return ids.filter { !existing.contains($0) }
        }
    }

    /// Restore recovery only; ordinary conversation deletion never calls this method.
    func removeRestoredRecords(_ ids: [String]) async throws {
        try await databaseQueue.maintenanceWrite { db in
            for id in ids { try db.execute(sql: "DELETE FROM provider_usage WHERE id = ?", arguments: [id]) }
        }
    }
}
