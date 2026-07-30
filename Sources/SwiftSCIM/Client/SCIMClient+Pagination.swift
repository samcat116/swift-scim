import Foundation

extension SCIMClient {
    /// Walk a paginated SCIM list endpoint as an asynchronous sequence.
    ///
    /// Termination is deliberately defensive: SCIM servers are inconsistent
    /// about `totalResults` and `itemsPerPage`, so the walk stops when a page
    /// comes back empty, when the reported total has been reached, or when a
    /// page is shorter than requested — whichever happens first.
    func paginate<R: SCIMResource>(
        pageSize: Int,
        fetch: @escaping @Sendable (_ startIndex: Int, _ count: Int) async throws -> SCIMListResponse<R>
    ) -> AsyncThrowingStream<R, any Error> {
        let pageSize = max(1, pageSize)

        return AsyncThrowingStream { continuation in
            let task = Task {
                var startIndex = 1
                var delivered = 0

                do {
                    while !Task.isCancelled {
                        let page = try await fetch(startIndex, pageSize)
                        let resources = page.Resources

                        guard !resources.isEmpty else { break }

                        for resource in resources {
                            continuation.yield(resource)
                        }

                        delivered += resources.count
                        startIndex += resources.count

                        if delivered >= page.totalResults { break }
                        if resources.count < pageSize { break }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
