import Foundation

public enum BoundedWorkQueue {
    public struct WorkItem<Output: Sendable>: Sendable {
        public let priority: Int
        public let order: Int
        public let run: @Sendable () async -> (
            items: [Output],
            followUps: [WorkItem<Output>]
        )

        public init(
            priority: Int,
            order: Int,
            run: @escaping @Sendable () async -> (
                items: [Output],
                followUps: [WorkItem<Output>]
            )
        ) {
            self.priority = priority
            self.order = order
            self.run = run
        }

        public static func catching(
            priority: Int,
            order: Int,
            run: @escaping @Sendable () async throws -> (
                items: [Output],
                followUps: [WorkItem<Output>]
            )
        ) -> Self {
            Self(priority: priority, order: order) {
                do {
                    return try await run()
                } catch {
                    return ([], [])
                }
            }
        }
    }

    public static func run<Output: Sendable>(
        maxConcurrency: Int = 4,
        initial: [WorkItem<Output>],
        shouldStop: (([Output]) -> Bool)? = nil
    ) async -> [Output] {
        guard maxConcurrency > 0, !initial.isEmpty, !Task.isCancelled else {
            return []
        }

        let result = await withTaskGroup(
            of: Completion<Output>.self,
            returning: [Output].self
        ) { group in
            var pending = PendingHeap<Output>()
            for work in initial {
                pending.insert(work)
            }

            var inFlight = 0
            var resultsBySubmission: [[Output]] = []

            while true {
                while inFlight < maxConcurrency, !Task.isCancelled,
                      let work = pending.removeFirst() {
                    let submissionIndex = resultsBySubmission.count
                    let added = group.addTaskUnlessCancelled {
                        guard !Task.isCancelled else {
                            return Completion<Output>(
                                submissionIndex: submissionIndex,
                                items: [],
                                followUps: []
                            )
                        }
                        let output = await work.run()
                        return Completion(
                            submissionIndex: submissionIndex,
                            items: output.items,
                            followUps: output.followUps
                        )
                    }

                    guard added else {
                        group.cancelAll()
                        return []
                    }

                    resultsBySubmission.append([])
                    inFlight += 1
                }

                guard !Task.isCancelled else {
                    group.cancelAll()
                    return []
                }

                guard inFlight > 0, let completion = await group.next() else {
                    return resultsBySubmission.flatMap { $0 }
                }

                guard !Task.isCancelled else {
                    group.cancelAll()
                    return []
                }

                inFlight -= 1
                resultsBySubmission[completion.submissionIndex] = completion.items
                if let shouldStop, shouldStop(resultsBySubmission.flatMap { $0 }) {
                    // R3-01: Stop dispatching unneeded follow-ups once the caller's budget is satisfied.
                    group.cancelAll()
                    return resultsBySubmission.flatMap { $0 }
                }
                for work in completion.followUps {
                    pending.insert(work)
                }
            }
        }

        return Task.isCancelled ? [] : result
    }

    public static func run<Output: Sendable>(
        maxConcurrency: Int = 4,
        initialTasks: [@Sendable () async -> [Output]]
    ) async -> [Output] {
        let work = initialTasks.enumerated().map { entry in
            let (index, operation) = entry
            return WorkItem<Output>(priority: 0, order: index) {
                (await operation(), [])
            }
        }
        return await run(maxConcurrency: maxConcurrency, initial: work)
    }

    private struct Completion<Output: Sendable>: Sendable {
        let submissionIndex: Int
        let items: [Output]
        let followUps: [WorkItem<Output>]
    }

    private struct PendingHeap<Output: Sendable> {
        private struct Entry {
            let work: WorkItem<Output>
            let insertionIndex: Int

            func precedes(_ other: Self) -> Bool {
                if work.priority != other.work.priority {
                    return work.priority < other.work.priority
                }
                if work.order != other.work.order {
                    return work.order < other.work.order
                }
                return insertionIndex < other.insertionIndex
            }
        }

        private var entries: [Entry] = []
        private var nextInsertionIndex = 0

        mutating func insert(_ work: WorkItem<Output>) {
            entries.append(Entry(work: work, insertionIndex: nextInsertionIndex))
            nextInsertionIndex += 1

            var index = entries.count - 1
            while index > 0 {
                let parent = (index - 1) / 2
                guard entries[index].precedes(entries[parent]) else { break }
                entries.swapAt(index, parent)
                index = parent
            }
        }

        mutating func removeFirst() -> WorkItem<Output>? {
            guard !entries.isEmpty else { return nil }
            if entries.count == 1 { return entries.removeLast().work }

            let first = entries[0].work
            let last = entries.removeLast()
            entries[0] = last

            var index = 0
            while index < entries.count / 2 {
                let left = index * 2 + 1
                let right = left + 1
                var child = left

                if right < entries.count, entries[right].precedes(entries[left]) {
                    child = right
                }
                guard entries[child].precedes(entries[index]) else { break }
                entries.swapAt(index, child)
                index = child
            }

            return first
        }
    }
}
