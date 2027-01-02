import ConceptCore
import Foundation

/// What one save changed inside a JSON file, piece by piece. Undo takes back exactly those pieces, and a save based on
/// an older file changes only the pieces its writer touched. Either way, a piece that no longer holds what it was
/// based on is a conflict, and is left alone.
struct JSONDelta: Codable, Equatable {
    /// One piece. `before` and `after` are empty where the piece didn't exist, which JSON's null can't say.
    struct Change: Codable, Equatable {
        /// A field is “.name”. An item of a list is “#id”, so it is found again after the list changed order.
        let path: [String]
        let before: [JSONValue]
        let after: [JSONValue]
        /// The order of a list's items, as their ids.
        var isOrder: Bool?

        /// The words on both sides, when this piece is text.
        var words: (before: String, after: String)? {
            guard isOrder != true, (before + after).allSatisfy({ $0.stringValue != nil }) else { return nil }
            return (before.first?.stringValue ?? "", after.first?.stringValue ?? "")
        }

        func overlaps(_ other: Self) -> Bool {
            zip(path, other.path).allSatisfy(==)
        }
    }

    private(set) var changes: [Change] = []

    var isEmpty: Bool {
        changes.isEmpty
    }

    init(from old: JSONValue?, to new: JSONValue?) {
        compare(old, new, at: [])
    }

    private mutating func compare(_ old: JSONValue?, _ new: JSONValue?, at path: [String]) {
        guard old != new else { return }
        if let before = old?.objectValue, let after = new?.objectValue {
            for key in before.keys + after.keys.filter({ before[$0] == nil }) {
                compare(before[key], after[key], at: path + ["." + key])
            }
            return
        }
        if let before = old?.arrayValue, let after = new?.arrayValue, let key = ListKey([before, after]) {
            let was = key.ids(before), now = key.ids(after)
            for id in was + now.filter({ !was.contains($0) }) {
                compare(key.item(id, in: before), key.item(id, in: after), at: path + ["#" + id])
            }
            if was != now {
                changes.append(.init(
                    path: path, before: [.array(was.map(JSONValue.string))], after: [.array(now.map(JSONValue.string))],
                    isOrder: true
                ))
            }
            return
        }
        changes.append(.init(path: path, before: [old].compactMap(\.self), after: [new].compactMap(\.self)))
    }

    /// The file with these changes made, or taken back. Nothing in the result may be used when there are conflicts,
    /// unless they were `forced`.
    func applied(
        to root: JSONValue?, takingBack: Bool = false, forced: Bool = false
    ) -> (value: JSONValue?, conflicts: [Change]) {
        var value = root, conflicts: [Change] = []
        for change in changes {
            let expected = takingBack ? change.after : change.before, wanted = takingBack ? change.before : change.after
            let made = Self.edit(value, at: change.path[...]) { current in
                if change.isOrder == true {
                    return Self.reorder(current, from: expected, to: wanted, forced: forced)
                }
                if [current].compactMap(\.self) == wanted { return .some(current) }
                return [current].compactMap(\.self) == expected || forced ? .some(wanted.first) : nil
            }
            if let made { value = made } else { conflicts.append(change) }
        }
        return (value, conflicts)
    }

    /// What is at a path now, for showing it beside what someone wanted there.
    static func value(at path: [String], in root: JSONValue?) -> JSONValue? {
        var found: JSONValue?
        _ = edit(root, at: path[...]) { found = $0; return .some($0) }
        return found
    }

    /// Nil from `change` refuses, and so does a path that leads nowhere.
    private static func edit(
        _ value: JSONValue?, at path: ArraySlice<String>, _ change: (JSONValue?) -> JSONValue??
    ) -> JSONValue?? {
        guard let step = path.first else { return change(value) }
        let name = String(step.dropFirst()), rest = path.dropFirst()
        if step.hasPrefix("."), var object = value?.objectValue {
            guard let edited = edit(object[name], at: rest, change) else { return nil }
            object[name] = edited
            return .some(.object(object))
        }
        guard step.hasPrefix("#"), var items = value?.arrayValue else { return nil }
        let index = ListKey([items]).flatMap { $0.ids(items).firstIndex(of: name) }
        guard let edited = edit(index.map { items[$0] }, at: rest, change) else { return nil }
        switch (index, edited) {
        case let (index?, edited?): items[index] = edited
        case let (index?, nil): items.remove(at: index)
        case let (nil, edited?): items.append(edited)
        case (nil, nil): break
        }
        return .some(.array(items))
    }

    /// Items someone else added stay after the item they followed. Items someone else moved are a conflict.
    private static func reorder(
        _ current: JSONValue?, from expected: [JSONValue], to wanted: [JSONValue], forced: Bool
    ) -> JSONValue?? {
        guard let items = current?.arrayValue else { return nil }
        guard !items.isEmpty else { return .some(current) }
        guard let key = ListKey([items]) else { return nil }
        let ids = key.ids(items)
        let from = names(expected), to = names(wanted)
        let shared = Set(from).intersection(to)
        let now = ids.filter(shared.contains)
        guard forced || now == from.filter(shared.contains) || now == to.filter(shared.contains) else { return nil }
        var order = to.filter(ids.contains)
        for (index, id) in ids.enumerated() where !order.contains(id) {
            let previous = index > 0 ? order.firstIndex(of: ids[index - 1]) : nil
            order.insert(id, at: previous.map { $0 + 1 } ?? 0)
        }
        return .some(.array(order.compactMap { key.item($0, in: items) }))
    }

    private static func names(_ order: [JSONValue]) -> [String] {
        order.first?.arrayValue?.compactMap(\.stringValue) ?? []
    }
}

/// The field that tells a list's items apart, when every item has one of its own.
private struct ListKey {
    private static let candidates = ["id", "assetID", "placementID", "slug", "entityID"]
    let name: String

    init?(_ lists: [[JSONValue]]) {
        guard lists.contains(where: { !$0.isEmpty }), let name = Self.candidates.first(where: { name in
            lists.allSatisfy { items in
                let ids = items.compactMap { $0.objectValue?[name]?.stringValue }
                return ids.count == items.count && Set(ids).count == ids.count
            }
        }) else { return nil }
        self.name = name
    }

    func ids(_ items: [JSONValue]) -> [String] {
        items.compactMap { $0.objectValue?[name]?.stringValue }
    }

    func item(_ id: String, in items: [JSONValue]) -> JSONValue? {
        items.first { $0.objectValue?[name]?.stringValue == id }
    }
}
