import Fluent

struct AddAnnouncementReactions: AsyncMigration {
    func prepare(on db: any Database) async throws {
        try await db.schema(Announcement.schema).field("reactions_enabled", .bool).update()
        try await db.schema(AnnouncementDelivery.schema).field("reaction", .string).update()
    }

    func revert(on db: any Database) async throws {
        try await db.schema(AnnouncementDelivery.schema).deleteField("reaction").update()
        try await db.schema(Announcement.schema).deleteField("reactions_enabled").update()
    }
}
