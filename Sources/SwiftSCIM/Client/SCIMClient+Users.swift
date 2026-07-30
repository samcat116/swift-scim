import Foundation

// MARK: - User Operations
extension SCIMClient {

    /// Create a new user
    /// - Parameter user: The user to create
    /// - Returns: The created user with server-generated fields
    public func createUser(_ user: SCIMUser) async throws -> SCIMUser {
        return try await post(
            path: ["Users"],
            body: user,
            responseType: SCIMUser.self
        )
    }

    /// Get a user by ID
    /// - Parameter id: The user ID
    /// - Returns: The user if found
    public func getUser(id: String) async throws -> SCIMUser {
        return try await get(
            path: ["Users", id],
            responseType: SCIMUser.self
        )
    }

    /// Get users with optional query parameters
    /// - Parameter queryParameters: Query parameters for filtering, sorting, and pagination
    /// - Returns: List response containing users
    public func getUsers(queryParameters: SCIMQueryParameters? = nil) async throws -> SCIMListResponse<SCIMUser> {
        return try await get(
            path: ["Users"],
            queryParameters: queryParameters,
            responseType: SCIMListResponse<SCIMUser>.self
        )
    }

    /// Update a user completely (PUT)
    /// - Parameters:
    ///   - id: The user ID
    ///   - user: The updated user
    /// - Returns: The updated user
    public func updateUser(id: String, user: SCIMUser) async throws -> SCIMUser {
        var updatedUser = user
        // `id` is mutable, so aligning it with the path no longer requires
        // re-listing all 24 initialiser arguments — a copy that silently
        // dropped any field added later.
        updatedUser.id = id

        return try await put(
            path: ["Users", id],
            body: updatedUser,
            responseType: SCIMUser.self
        )
    }

    /// Partially update a user (PATCH)
    /// - Parameters:
    ///   - id: The user ID
    ///   - patchRequest: The patch operations to apply
    /// - Returns: The updated user
    public func patchUser(id: String, patchRequest: SCIMPatchRequest) async throws -> SCIMUser {
        if let updated = try await patch(
            path: ["Users", id],
            body: patchRequest,
            responseType: SCIMUser.self
        ) {
            return updated
        }
        // Server applied the patch but returned 204 No Content; fetch the current state
        return try await getUser(id: id)
    }

    /// Delete a user
    /// - Parameter id: The user ID
    public func deleteUser(id: String) async throws {
        try await delete(path: ["Users", id])
    }

    /// Search users with a filter
    /// - Parameter filter: The SCIM filter to apply
    /// - Returns: List response containing matching users
    public func searchUsers(filter: SCIMFilter) async throws -> SCIMListResponse<SCIMUser> {
        let queryParameters = SCIMQueryParameters(filter: filter)
        return try await getUsers(queryParameters: queryParameters)
    }

    /// Search users using the filter DSL
    /// - Parameter filterBuilder: The filter builder closure
    /// - Returns: List response containing matching users
    public func searchUsers(@SCIMFilterBuilder _ filterBuilder: () -> SCIMFilterExpression) async throws -> SCIMListResponse<SCIMUser> {
        let filter = SCIMFilter(filterBuilder().stringValue)
        return try await searchUsers(filter: filter)
    }

    /// Find users by username
    /// - Parameter userName: The username to search for
    /// - Returns: List response containing matching users
    public func findUsersByUsername(_ userName: String) async throws -> SCIMListResponse<SCIMUser> {
        return try await searchUsers {
            SCIMFilterDSL.eq("userName", userName)
        }
    }

    /// Find users by email
    /// - Parameter email: The email to search for
    /// - Returns: List response containing matching users
    public func findUsersByEmail(_ email: String) async throws -> SCIMListResponse<SCIMUser> {
        return try await searchUsers {
            SCIMFilterDSL.eq("emails.value", email)
        }
    }

    /// Find active users
    /// - Returns: List response containing active users
    public func findActiveUsers() async throws -> SCIMListResponse<SCIMUser> {
        return try await searchUsers {
            // `active` is a boolean attribute, so the literal must be unquoted.
            // This previously emitted `active eq "true"`, which is not valid
            // SCIM filter syntax (RFC 7644 §3.4.2.2).
            SCIMFilterDSL.eq("active", true)
        }
    }

    /// Get all users with pagination
    /// - Parameters:
    ///   - startIndex: The starting index (1-based)
    ///   - count: The number of results to return
    /// - Returns: List response containing users
    public func getAllUsers(startIndex: Int = 1, count: Int = 100) async throws -> SCIMListResponse<SCIMUser> {
        let queryParameters = SCIMQueryParameters(
            startIndex: startIndex,
            count: count
        )
        return try await getUsers(queryParameters: queryParameters)
    }

    /// Every user matching a filter, as an asynchronous sequence.
    ///
    /// Pages are fetched lazily as the sequence is consumed, so callers never
    /// hold more than one page in memory and no longer have to drive
    /// `startIndex`/`count` by hand.
    ///
    /// ```swift
    /// for try await user in client.users(matching: filter) {
    ///     try await process(user)
    /// }
    /// ```
    public func users(
        matching filter: SCIMFilter? = nil,
        pageSize: Int = 100
    ) -> AsyncThrowingStream<SCIMUser, any Error> {
        paginate(pageSize: pageSize) { startIndex, count in
            try await self.getUsers(
                queryParameters: SCIMQueryParameters(
                    filter: filter,
                    startIndex: startIndex,
                    count: count
                )
            )
        }
    }
}
