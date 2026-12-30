import Fluent

struct AddTrialDates: AsyncMigration {
    func prepare(on db: any Database) async throws {
        try await db.schema(User.schema).field("trial_ends_at", .datetime).field("trial_signed_at", .datetime).update()
    }
    func revert(on db: any Database) async throws {
        try await db.schema(User.schema).deleteField("trial_ends_at").deleteField("trial_signed_at").update()
    }
}
