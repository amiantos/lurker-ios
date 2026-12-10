// Copyright (c) 2026 Brad Root
// SPDX-License-Identifier: MPL-2.0

import Foundation

/// One buffer filed in a category: the same `{networkId, target, bufferId}` a favorite is, and
/// read the same way. `bufferId` is the identity and `target` a display hint that
/// `buffer-renamed` corrects.
public typealias CategoryEntry = FavoriteEntry

/// A custom category (lurker#1531): a named, ordered group of buffers from any network, listed
/// under Favorites and above the networks. A buffer filed in one is listed there INSTEAD of
/// under its network, and has one home: a category, Favorites or Friends, or its network.
///
/// The server owns all of it. `categories-changed` carries every category whole, in the connect
/// burst and after each change, and the store replaces what it held.
public struct BufferCategory: Equatable, Sendable, Identifiable {
    public let id: Int
    public var name: String
    /// Folded down to its header. A folded category still lists some rows: see `SidebarFold`.
    public var collapsed: Bool
    /// Its buffers, in the user's order. May be empty: an empty category keeps its header.
    public var buffers: [CategoryEntry]

    public init(id: Int, name: String, collapsed: Bool = false, buffers: [CategoryEntry] = []) {
        self.id = id
        self.name = name
        self.collapsed = collapsed
        self.buffers = buffers
    }

    /// The longest name a category takes, in UTF-16 units as the server and the web count
    /// them: an emoji is two.
    public static let nameMax = 64

    /// Whether the server will keep this name whole.
    public static func fits(_ name: String) -> Bool { name.utf16.count <= nameMax }

    /// A name as the server will store it: trimmed, with each run of whitespace made one space.
    /// Not cut to `nameMax`: a caller says so instead of shortening what was typed.
    public static func normalized(_ name: String) -> String {
        name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// The two built-in sections above the categories, which fold as a category does.
public enum SidebarSection: String, Sendable, CaseIterable {
    case friends
    case favorites
}

/// What `categories-changed` says about the built-in sections' folds. Nil is a frame that didn't
/// say (an older server, or a frame about something else), and leaves the fold as it is.
public struct SectionFolds: Equatable, Sendable {
    public var friends: Bool?
    public var favorites: Bool?

    public init(friends: Bool? = nil, favorites: Bool? = nil) {
        self.friends = friends
        self.favorites = favorites
    }

    public static let unstated = SectionFolds()
}

/// One change to the user's categories, as the socket takes it. Every one is answered with
/// `categories-changed` to every device, refused or not, and that frame is the only reply.
public enum CategoryWrite: Equatable, Sendable {
    /// Make a category, last in the list. With `placing`, that buffer is filed in it in the
    /// same step: the server mints the id, so the two can't be sent apart.
    case create(name: String, placing: BufferKey?)
    case rename(id: Int, name: String)
    /// Its buffers go back under their networks. None is closed.
    case delete(id: Int)
    /// Every category exactly once, in the new order. Any other set writes nothing.
    case reorder(ids: [Int])
    /// File a buffer last in a category, moving it out of any other. A nil `categoryId` takes
    /// it out of the one it is in.
    case place(BufferKey, categoryId: Int?)
    /// Every buffer in that category exactly once, in the new order.
    case reorderBuffers(categoryId: Int, bufferIds: [Int])
}

extension CategoryWrite {
    /// The socket message that asks for this change. `bufferId` is the id of the buffer being
    /// placed, when the store has learned one: it rides beside the name, as the web sends it.
    func verb(bufferId: Int? = nil) -> [String: Any] {
        // A buffer is addressed by name, with its id beside it.
        func address(_ key: BufferKey) -> [String: Any] {
            var out: [String: Any] = ["target": key.target]
            if let networkId = key.networkId { out["networkId"] = networkId }
            if let bufferId { out["bufferId"] = bufferId }
            return out
        }
        switch self {
        case .create(let name, let placing):
            var verb = placing.map(address) ?? [:]
            verb["type"] = "create-category"
            verb["name"] = name
            return verb
        case .rename(let id, let name):
            return ["type": "rename-category", "id": id, "name": name]
        case .delete(let id):
            return ["type": "delete-category", "id": id]
        case .reorder(let ids):
            return ["type": "reorder-categories", "ids": ids]
        case .place(let key, let categoryId):
            var verb = address(key)
            verb["type"] = "set-buffer-category"
            // An explicit null, which is what takes the buffer out: a missing field is no command.
            verb["categoryId"] = categoryId ?? NSNull()
            return verb
        case .reorderBuffers(let categoryId, let bufferIds):
            return ["type": "reorder-category-buffers", "categoryId": categoryId, "bufferIds": bufferIds]
        }
    }
}

/// The three fold messages, each its own verb on the wire.
enum FoldVerb {
    static func category(id: Int, collapsed: Bool) -> [String: Any] {
        ["type": "set-category-collapsed", "id": id, "collapsed": collapsed]
    }

    static func section(_ section: SidebarSection, collapsed: Bool) -> [String: Any] {
        ["type": "set-section-collapsed", "section": section.rawValue, "collapsed": collapsed]
    }

    static func network(id: Int, collapsed: Bool) -> [String: Any] {
        ["type": "set-network-collapsed", "networkId": id, "collapsed": collapsed]
    }
}

/// What a folded group still lists (lurker#1432): the buffer you are in, and any with a
/// highlight or unread lines, which stay one tap away. The web's `utils/networkFold.ts`, and
/// one rule for a folded network, category, Friends and Favorites alike.
public enum SidebarFold {
    /// `unread` is by the list's own rule, mutes applied, so a folded group lists exactly the
    /// rows an open one would colour.
    public static func listedWhenFolded(highlights: Int, unread: Bool, active: Bool) -> Bool {
        highlights > 0 || unread || active
    }
}
