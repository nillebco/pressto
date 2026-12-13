import CoreGraphics
import Foundation

/// A failure an agent should read as a plain sentence.
struct MCPError: Error, Equatable {
    let message: String
}

/// One control as an agent sees it. Pure data: built from the accessibility
/// tree by `MCPController`, encoded here, so redaction is unit-tested.
struct MCPElementInfo: Equatable {

    var role: String

    var subrole: String? = nil

    /// The name the palette would show ("Save", "Reply all").
    var label: String

    /// Where it lives ("button", "File › Export").
    var context: String = ""

    var value: String? = nil

    /// Cocoa screen coordinates.
    var frame: CGRect? = nil

    var enabled: Bool = true

    /// Set when the app answered the subrole query with an error (not just
    /// "none"): a text input then counts as secure, since a password field
    /// is only told apart by its subrole.
    var subroleUnreadable = false

    static let secureTextField = "AXSecureTextField"

    /// Roles a password can live in.
    static let textInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]

    static let maximumValueLength = 200

    /// Password fields: AppKit reports them as AXTextField with this subrole,
    /// some web engines as the role itself.
    var isSecure: Bool {
        subrole == Self.secureTextField || role == Self.secureTextField
            || (subroleUnreadable && Self.textInputRoles.contains(role))
    }

    /// The frame to act on: the one read just now when there is one, else the
    /// snapshot's (the window may have moved since `list_elements`).
    static func currentFrame(live: CGRect?, snapshot: CGRect?) -> CGRect? {
        if let live, !live.isEmpty {
            return live
        }
        return snapshot
    }

    /// The JSON an agent receives. A secure field never carries its value.
    func json(id: Int) -> [String: Any] {
        var object: [String: Any] = [
            "id": id,
            "role": role,
            "label": label,
            "enabled": enabled,
        ]
        if !context.isEmpty {
            object["context"] = context
        }
        if isSecure {
            object["secure"] = true
        } else if let value, !value.isEmpty {
            object["value"] = Self.truncated(value)
        }
        if let frame {
            object["frame"] = [
                "x": Int(frame.minX.rounded()),
                "y": Int(frame.minY.rounded()),
                "width": Int(frame.width.rounded()),
                "height": Int(frame.height.rounded()),
            ]
        }
        return object
    }

    static func truncated(_ value: String, to limit: Int = maximumValueLength) -> String {
        value.count <= limit ? value : String(value.prefix(limit)) + "…"
    }
}

/// The last few `list_elements` walks, so ids can be pressed afterwards.
///
/// An id is an index into its own snapshot; older snapshots are evicted
/// first, and asking for one then is an error rather than a guess. Snapshot
/// ids never repeat, not even across `removeAll`, so an id an agent cached
/// before MCP was switched off and on is unknown rather than remapped.
struct MCPSnapshotStore<Handle> {

    let capacity: Int

    private(set) var snapshots: [(id: Int, handles: [Handle])] = []

    private var nextID = 1

    init(capacity: Int = 5) {
        self.capacity = max(1, capacity)
    }

    mutating func insert(_ handles: [Handle]) -> Int {
        let id = nextID
        nextID += 1
        snapshots.append((id, handles))
        if snapshots.count > capacity {
            snapshots.removeFirst(snapshots.count - capacity)
        }
        return id
    }

    /// Forgets every snapshot but keeps counting, so old ids stay unknown.
    mutating func removeAll() {
        snapshots.removeAll()
    }

    func handle(snapshot: Int, id: Int) throws -> Handle {
        guard let entry = snapshots.first(where: { $0.id == snapshot }) else {
            throw MCPError(message: "Snapshot \(snapshot) is unknown or too old; call list_elements again.")
        }
        guard entry.handles.indices.contains(id) else {
            throw MCPError(message: "Snapshot \(snapshot) has no element \(id); ids run from 0 to \(entry.handles.count - 1).")
        }
        return entry.handles[id]
    }
}

/// How `press { query }` picks its target.
enum MCPQueryResolution<T> {
    case none
    case unique(T)
    /// Several elements fit equally well: hand them back, never guess.
    case ambiguous([T])
}

enum MCPQuery {

    /// Ranks with Pressto's `Fuzzy`. An exact (case- and accent-insensitive)
    /// match wins outright; otherwise the best score wins unless tied.
    static func resolve<T>(_ candidates: [T],
                           query: String,
                           maximumCandidates: Int = 10,
                           text: (T) -> String) -> MCPQueryResolution<T> {

        guard !Fuzzy.tokens(of: query).isEmpty else {
            return .none
        }

        let ranked = Fuzzy.rank(candidates, query: query, text: text)

        guard let best = ranked.first else {
            return .none
        }

        let folded = normalized(query)
        let exact = ranked.filter { normalized(text($0.element)) == folded }

        if exact.count == 1 {
            return .unique(exact[0].element)
        }
        if exact.count > 1 {
            return .ambiguous(exact.prefix(maximumCandidates).map { $0.element })
        }

        let tied = ranked.filter { abs($0.match.score - best.match.score) < 1e-9 }
        if tied.count == 1 {
            return .unique(best.element)
        }
        return .ambiguous(tied.prefix(maximumCandidates).map { $0.element })
    }

    private static func normalized(_ text: String) -> String {
        Fuzzy.tokens(of: text).joined(separator: " ")
    }
}

/// Lenient argument reading: agents send numbers as strings now and then.
enum MCPArguments {

    static func int(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let string as String:
            return Int(string.trimmingCharacters(in: .whitespaces))
        default:
            return nil
        }
    }

    static func string(_ value: Any?) -> String? {
        guard let string = value as? String else {
            return nil
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
