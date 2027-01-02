import Fluent
import Vapor

struct CreateFAQ: AsyncMigration {
    func prepare(on db: any Database) async throws {
        try await db.schema(FAQItem.schema)
            .id()
            .field("topic", .string, .required)
            .field("question", .string, .required)
            .field("answer", .string, .required)
            .field("created_at", .datetime)
            .create()
    }

    func revert(on db: any Database) async throws {
        try await db.schema(FAQItem.schema).delete()
    }
}

final class FAQItem: Model, @unchecked Sendable {
    static let schema = "faq_items"
    @ID(key: .id) var id: UUID?
    @Field(key: "topic") var topic: String
    @Field(key: "question") var question: String
    @Field(key: "answer") var answer: String
    @Timestamp(key: "created_at", on: .create) var createdAt: Date?
    init() {}
}

struct FAQInput: Content {
    let topic: String
    let question: String
    let answer: String

    func apply(to item: FAQItem) throws {
        let topic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...60).contains(topic.count), (1...160).contains(question.count),
              (1...3000).contains(answer.count) else {
            throw Abort(.badRequest, reason: "Enter a topic, question and answer within the character limits.")
        }
        item.topic = topic
        item.question = question
        item.answer = answer
    }
}

struct FAQEntry: Content {
    let id: UUID
    let topic: String
    let question: String
    let answer: String
}

struct FAQPage: Content {
    let canManage: Bool
    let items: [FAQEntry]
}

struct FAQController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        routes.get("faq", use: list)
        routes.post("admin", "faq", use: save)
        routes.put("admin", "faq", ":id", use: save)
        routes.delete("admin", "faq", ":id", use: remove)
    }

    func list(req: Request) async throws -> FAQPage {
        _ = try req.auth.require(User.self)
        let items = try await FAQItem.query(on: req.db).sort(\.$createdAt, .ascending).all()
        return try FAQPage(canManage: (try? AdminAccessService.require(req)) != nil,
            items: items.map { FAQEntry(id: try $0.requireID(), topic: $0.topic, question: $0.question, answer: $0.answer) })
    }

    func save(req: Request) async throws -> FAQPage {
        let admin = try AdminAccessService.require(req)
        let item = req.method == .POST ? FAQItem() : try await existing(req)
        try req.content.decode(FAQInput.self).apply(to: item)
        try await item.save(on: req.db)
        await AdminAuditService.record(req, adminID: try admin.requireID(), action: "save_faq", targetType: "faq", targetID: item.id)
        return try await list(req: req)
    }

    func remove(req: Request) async throws -> FAQPage {
        let admin = try AdminAccessService.require(req)
        let item = try await existing(req)
        try await item.delete(on: req.db)
        await AdminAuditService.record(req, adminID: try admin.requireID(), action: "delete_faq", targetType: "faq", targetID: item.id)
        return try await list(req: req)
    }

    private func existing(_ req: Request) async throws -> FAQItem {
        guard let id = req.parameters.get("id", as: UUID.self),
              let item = try await FAQItem.find(id, on: req.db) else { throw Abort(.notFound) }
        return item
    }
}
