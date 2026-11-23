import Fluent

struct AddLastAppVersion: AsyncMigration {
    func prepare(on db: any Database) async throws {
        try await db.schema(User.schema).field("last_app_version", .string).update()
    }

    func revert(on db: any Database) async throws {
        try await db.schema(User.schema).deleteField("last_app_version").update()
    }
}
