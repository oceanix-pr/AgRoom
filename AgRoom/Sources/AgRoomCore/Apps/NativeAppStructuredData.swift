import Foundation

/// A state data source has explicit scalar columns and stable row IDs. It never interprets paths or expressions.
public enum NativeAppStructuredData {
    public static func validate(_ table: HostDataTable, columns: [String: NativeAppValue.ValueType]) throws {
        try table.validate()
        for row in table.rows {
            for (key, type) in columns {
                let value: NativeAppValue?
                switch key {
                case "id": value = .string(row.id)
                case "title": value = .string(row.title)
                case "content": value = .string(row.content)
                default: value = row.fields[key]
                }
                guard value?.valueType == type else { throw NativeAppError(.invalidDefinition, path: key) }
            }
        }
    }

    public static func table(_ value: NativeAppValue, columns: [String: NativeAppValue.ValueType]) throws -> HostDataTable {
        guard let rows = value.array, value.isBounded, columns.count <= 32,
              ["id", "title", "content"].allSatisfy({ columns[$0] == nil || columns[$0] == .string }) else { throw NativeAppError(.invalidDefinition) }
        let result = try rows.map { entry -> HostDataRow in
            guard let fields = entry.object, case .string(let id) = fields["id"], !id.isEmpty,
                  ["title", "content"].allSatisfy({ fields[$0] == nil || fields[$0]?.valueType == .string }),
                  fields.keys.allSatisfy({ ["id", "title", "content"].contains($0) || columns[$0] != nil }),
                  columns.allSatisfy({ fields[$0.key]?.valueType == $0.value }) else { throw NativeAppError(.invalidDefinition) }
            return HostDataRow(id: id, title: fields["title"]?.string ?? id, content: fields["content"]?.string ?? "",
                               fields: fields.filter { columns[$0.key] != nil })
        }
        let table = HostDataTable(columns: columns.keys.sorted(), rows: result)
        try table.validate()
        return table
    }

    public static func validateTree(_ table: HostDataTable, parentKey: String) throws {
        try table.validate()
        let rows = Dictionary(uniqueKeysWithValues: table.rows.map { ($0.id, $0) })
        for row in table.rows {
            var seen: Set<String> = [row.id]
            var parent = row.fields[parentKey]?.string ?? ""
            while !parent.isEmpty {
                guard seen.insert(parent).inserted, let ancestor = rows[parent], seen.count <= 16 else {
                    throw NativeAppError(.invalidDefinition, path: parentKey)
                }
                parent = ancestor.fields[parentKey]?.string ?? ""
            }
        }
    }

    /// Search keeps the path to each match, so filtering cannot create orphaned children.
    public static func includingAncestors(in table: HostDataTable, matching ids: Set<String>, parentKey: String) throws -> [HostDataRow] {
        try validateTree(table, parentKey: parentKey)
        let rows = Dictionary(uniqueKeysWithValues: table.rows.map { ($0.id, $0) })
        var included = ids
        for id in ids {
            var parent = rows[id]?.fields[parentKey]?.string ?? ""
            while !parent.isEmpty, let row = rows[parent] {
                included.insert(parent)
                parent = row.fields[parentKey]?.string ?? ""
            }
        }
        return table.rows.filter { included.contains($0.id) }
    }

    public static func editing(_ value: NativeAppValue, rowID: String, column: String, replacement: NativeAppValue) throws -> NativeAppValue {
        guard var rows = value.array,
              let index = rows.firstIndex(where: { $0.object?["id"] == .string(rowID) }),
              var row = rows[index].object, column != "id",
              row[column]?.valueType == replacement.valueType || (["title", "content"].contains(column) && replacement.valueType == .string) else {
            throw NativeAppError(.conflict)
        }
        row[column] = replacement
        rows[index] = .object(row)
        let result = NativeAppValue.array(rows)
        guard result.isBounded else { throw NativeAppError(.tooLarge) }
        return result
    }
}
