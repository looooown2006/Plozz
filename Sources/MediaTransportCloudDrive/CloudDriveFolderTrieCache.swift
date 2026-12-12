import Foundation

/// High-performance O(depth) folder-ID trie cache with O(1) subtree prefix invalidation
/// and O(1) LRU eviction, scoped per credential namespace.
///
/// Designed for ID-addressed cloud backends (Quark Pan, Google Drive, 123 Pan) so deep
/// folder browsing resolves cached paths in O(depth) without O(N) dictionary scans or
/// redundant ancestor API round-trips.
public actor CloudDriveFolderTrieCache {
    private final class TrieNode {
        let segment: String
        weak var parent: TrieNode?
        var children: [String: TrieNode] = [:]
        var folderID: String?
        var cachedAt: Date?
        var lruKey: String?

        init(segment: String, parent: TrieNode? = nil) {
            self.segment = segment
            self.parent = parent
        }
    }

    private final class LRUNode {
        let key: String
        let namespace: String
        let pathSegments: [String]
        weak var prev: LRUNode?
        var next: LRUNode?

        init(key: String, namespace: String, pathSegments: [String]) {
            self.key = key
            self.namespace = namespace
            self.pathSegments = pathSegments
        }
    }

    private var rootsByNamespace: [String: TrieNode] = [:]
    private var lruMap: [String: LRUNode] = [:]
    private var lruHead: LRUNode? // Most recently used
    private var lruTail: LRUNode? // Least recently used
    private let ttl: TimeInterval
    private let maxEntries: Int

    public init(ttl: TimeInterval = 180, maxEntries: Int = 2048) {
        self.ttl = max(5, ttl)
        self.maxEntries = max(32, maxEntries)
    }

    /// Number of active folder-ID entries currently cached.
    public var count: Int {
        lruMap.count
    }

    /// Resolves a cached folder ID in O(depth) time, returning `nil` on miss or TTL expiry.
    public func folderID(namespace: String, absolutePath: String, now: Date = Date()) -> String? {
        let segments = Self.splitPath(absolutePath)
        guard !segments.isEmpty else { return nil }
        guard var cursor = rootsByNamespace[namespace] else { return nil }

        for seg in segments {
            guard let next = cursor.children[seg] else { return nil }
            cursor = next
        }

        guard let id = cursor.folderID, let cachedAt = cursor.cachedAt else {
            return nil
        }

        if now.timeIntervalSince(cachedAt) > ttl {
            clearValue(on: cursor)
            pruneEmptyAncestors(from: cursor, namespace: namespace)
            return nil
        }

        if let key = cursor.lruKey, let lruNode = lruMap[key] {
            moveToHead(lruNode)
        }
        return id
    }

    /// Walks as deep as possible down the trie for `absolutePath`, returning the deepest cached
    /// ancestor's `(matchedSegmentCount, folderID)` in O(depth).
    public func deepestCachedPrefix(
        namespace: String,
        absolutePath: String,
        now: Date = Date()
    ) -> (matchedCount: Int, folderID: String)? {
        let segments = Self.splitPath(absolutePath)
        guard !segments.isEmpty, var cursor = rootsByNamespace[namespace] else { return nil }

        var best: (Int, String)?
        var bestNode: TrieNode?
        for (idx, seg) in segments.enumerated() {
            guard let next = cursor.children[seg] else { break }
            cursor = next
            if let id = cursor.folderID, let cachedAt = cursor.cachedAt {
                if now.timeIntervalSince(cachedAt) <= ttl {
                    best = (idx + 1, id)
                    bestNode = cursor
                } else {
                    clearValue(on: cursor)
                }
            }
        }
        if let bestNode, let key = bestNode.lruKey, let lruNode = lruMap[key] {
            moveToHead(lruNode)
        }
        return best
    }

    /// Inserts or updates a folder ID at `absolutePath` in O(depth) time with O(1) LRU upkeep.
    public func set(
        folderID: String,
        namespace: String,
        absolutePath: String,
        now: Date = Date()
    ) {
        let segments = Self.splitPath(absolutePath)
        guard !segments.isEmpty, !folderID.isEmpty else { return }

        let root = rootsByNamespace[namespace] ?? {
            let r = TrieNode(segment: "")
            rootsByNamespace[namespace] = r
            return r
        }()

        var cursor = root
        for seg in segments {
            if let existing = cursor.children[seg] {
                cursor = existing
            } else {
                let child = TrieNode(segment: seg, parent: cursor)
                cursor.children[seg] = child
                cursor = child
            }
        }

        let key = Self.makeLRUKey(namespace: namespace, segments: segments)
        cursor.folderID = folderID
        cursor.cachedAt = now
        cursor.lruKey = key

        if let existingLRU = lruMap[key] {
            moveToHead(existingLRU)
        } else {
            let node = LRUNode(key: key, namespace: namespace, pathSegments: segments)
            lruMap[key] = node
            attachAtHead(node)
            if lruMap.count > maxEntries {
                evictTail()
            }
        }
    }

    /// Batch-populates child folder IDs discovered during a directory listing in O(children).
    public func populateChildren(
        namespace: String,
        parentAbsolutePath: String,
        children: [(name: String, folderID: String)],
        now: Date = Date()
    ) {
        guard !children.isEmpty else { return }
        let parentSegments = Self.splitPath(parentAbsolutePath)
        let root = rootsByNamespace[namespace] ?? {
            let r = TrieNode(segment: "")
            rootsByNamespace[namespace] = r
            return r
        }()

        var parentNode = root
        for seg in parentSegments {
            if let existing = parentNode.children[seg] {
                parentNode = existing
            } else {
                let child = TrieNode(segment: seg, parent: parentNode)
                parentNode.children[seg] = child
                parentNode = child
            }
        }

        for item in children where !item.name.isEmpty && !item.folderID.isEmpty {
            let childNode: TrieNode
            if let existing = parentNode.children[item.name] {
                childNode = existing
            } else {
                let created = TrieNode(segment: item.name, parent: parentNode)
                parentNode.children[item.name] = created
                childNode = created
            }
            let fullSegments = parentSegments + [item.name]
            let key = Self.makeLRUKey(namespace: namespace, segments: fullSegments)
            childNode.folderID = item.folderID
            childNode.cachedAt = now
            childNode.lruKey = key

            if let existingLRU = lruMap[key] {
                moveToHead(existingLRU)
            } else {
                let lruNode = LRUNode(key: key, namespace: namespace, pathSegments: fullSegments)
                lruMap[key] = lruNode
                attachAtHead(lruNode)
                if lruMap.count > maxEntries {
                    evictTail()
                }
            }
        }
    }

    /// Invalidates `absolutePath` and its entire subtree in O(depth + invalidated_subtree_size),
    /// with O(1) detachment at the prefix node.
    public func invalidatePrefix(namespace: String, absolutePath: String) {
        let segments = Self.splitPath(absolutePath)
        if segments.isEmpty {
            invalidateNamespace(namespace)
            return
        }
        guard var cursor = rootsByNamespace[namespace] else { return }
        for seg in segments {
            guard let next = cursor.children[seg] else { return }
            cursor = next
        }

        // Detach subtree from parent in O(1)
        if let parent = cursor.parent {
            parent.children.removeValue(forKey: cursor.segment)
            pruneEmptyAncestors(from: parent, namespace: namespace)
        }
        removeLRUEntriesInSubtree(cursor)
    }

    /// Clears all cached entries for a given account namespace.
    public func invalidateNamespace(_ namespace: String) {
        guard let root = rootsByNamespace.removeValue(forKey: namespace) else { return }
        removeLRUEntriesInSubtree(root)
    }

    /// Clears all cached entries across all namespaces.
    public func removeAll() {
        rootsByNamespace.removeAll()
        lruMap.removeAll()
        lruHead = nil
        lruTail = nil
    }

    // MARK: - Internals

    private func removeLRUEntriesInSubtree(_ root: TrieNode) {
        var stack: [TrieNode] = [root]
        while let node = stack.popLast() {
            if let key = node.lruKey, let lruNode = lruMap.removeValue(forKey: key) {
                detachFromLRU(lruNode)
            }
            node.folderID = nil
            node.cachedAt = nil
            node.lruKey = nil
            if !node.children.isEmpty {
                stack.append(contentsOf: node.children.values)
                node.children.removeAll()
            }
        }
    }

    private func clearValue(on node: TrieNode) {
        if let key = node.lruKey, let lruNode = lruMap.removeValue(forKey: key) {
            detachFromLRU(lruNode)
        }
        node.folderID = nil
        node.cachedAt = nil
        node.lruKey = nil
    }

    private func pruneEmptyAncestors(from start: TrieNode, namespace: String) {
        var current: TrieNode? = start
        while let node = current, let parent = node.parent {
            guard node.folderID == nil, node.children.isEmpty else { break }
            parent.children.removeValue(forKey: node.segment)
            current = parent
        }
        if let root = rootsByNamespace[namespace], root.children.isEmpty, root.folderID == nil {
            rootsByNamespace.removeValue(forKey: namespace)
        }
    }

    private func attachAtHead(_ node: LRUNode) {
        node.prev = nil
        node.next = lruHead
        lruHead?.prev = node
        lruHead = node
        if lruTail == nil {
            lruTail = node
        }
    }

    private func detachFromLRU(_ node: LRUNode) {
        node.prev?.next = node.next
        node.next?.prev = node.prev
        if lruHead === node {
            lruHead = node.next
        }
        if lruTail === node {
            lruTail = node.prev
        }
        node.prev = nil
        node.next = nil
    }

    private func moveToHead(_ node: LRUNode) {
        guard lruHead !== node else { return }
        detachFromLRU(node)
        attachAtHead(node)
    }

    private func evictTail() {
        guard let victim = lruTail else { return }
        detachFromLRU(victim)
        lruMap.removeValue(forKey: victim.key)

        guard var cursor = rootsByNamespace[victim.namespace] else { return }
        for seg in victim.pathSegments {
            guard let next = cursor.children[seg] else { return }
            cursor = next
        }
        cursor.folderID = nil
        cursor.cachedAt = nil
        cursor.lruKey = nil
        pruneEmptyAncestors(from: cursor, namespace: victim.namespace)
    }

    private static func splitPath(_ path: String) -> [String] {
        path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .compactMap { seg -> String? in
                let s = String(seg)
                if s == "." || s == ".." || s.contains("\0") { return nil }
                return s
            }
    }

    private static func makeLRUKey(namespace: String, segments: [String]) -> String {
        "\(namespace)|/\(segments.joined(separator: "/"))"
    }
}
