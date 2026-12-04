import Fluent
import Vapor

final class GiftBudget: Model, @unchecked Sendable {
    static let schema = "gift_budgets"

    @ID(key: .id) var id: UUID?
    @Parent(key: "user_id") var user: User
    @Field(key: "details") var details: Details

    struct Details: Content {
        var title: String
        var amount: Double
        var currencyCode: String
        var startsAt: Date
        var endsBefore: Date
        var recipientKey: String?
        var recipientName: String?
    }

    init() {}
}
