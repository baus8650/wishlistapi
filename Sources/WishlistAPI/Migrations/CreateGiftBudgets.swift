import Fluent

struct CreateGiftBudgets: AsyncMigration {
    func prepare(on db: any Database) async throws {
        try await db.schema(GiftBudget.schema).id()
            .field("user_id", .uuid, .required, .references("users", "id", onDelete: .cascade))
            .field("details", .json, .required)
            .create()
    }

    func revert(on db: any Database) async throws {
        try await db.schema(GiftBudget.schema).delete()
    }
}
