import Fluent
import Vapor

struct GiftBudgetController: RouteCollection {
    struct Budget: Content {
        let id: UUID
        let details: GiftBudget.Details

        init(_ budget: GiftBudget) throws {
            id = try budget.requireID()
            details = budget.details
        }
    }

    func boot(routes: any RoutesBuilder) throws {
        routes.get(use: index)
        routes.post(use: create)
        routes.put(":budgetID", use: update)
        routes.delete(":budgetID", use: delete)
    }

    private func index(req: Request) async throws -> [Budget] {
        let userID = try proUserID(req)
        return try await GiftBudget.query(on: req.db).filter(\.$user.$id == userID).all().map(Budget.init)
    }

    private func create(req: Request) async throws -> Budget {
        let budget = GiftBudget()
        budget.$user.id = try proUserID(req)
        return try await save(budget, req: req)
    }

    private func update(req: Request) async throws -> Budget {
        try await save(ownedBudget(req), req: req)
    }

    private func delete(req: Request) async throws -> HTTPStatus {
        let budget = try await ownedBudget(req)
        try await budget.delete(on: req.db)
        return .noContent
    }

    private func proUserID(_ req: Request) throws -> UUID {
        let user = try req.auth.require(User.self)
        try ProAccessService.requirePro(user)
        return try user.requireID()
    }

    private func ownedBudget(_ req: Request) async throws -> GiftBudget {
        let userID = try proUserID(req)
        guard let id = req.parameters.get("budgetID", as: UUID.self),
              let budget = try await GiftBudget.query(on: req.db)
                .filter(\.$id == id).filter(\.$user.$id == userID).first()
        else { throw Abort(.notFound) }
        return budget
    }

    private func save(_ budget: GiftBudget, req: Request) async throws -> Budget {
        var details = try req.content.decode(GiftBudget.Details.self)
        details.title = details.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard details.title.count <= 120 else {
            throw Abort(.badRequest, reason: "Enter a budget name of up to 120 characters.")
        }
        guard details.amount.isFinite, details.amount > 0, details.amount <= 1_000_000_000 else {
            throw Abort(.badRequest, reason: "Enter a budget above zero and up to 1,000,000,000.")
        }
        guard details.startsAt < details.endsBefore else {
            throw Abort(.badRequest, reason: "Choose a valid budget date range.")
        }
        guard let currency = try CurrencyCode.validated(details.currencyCode) else {
            throw Abort(.badRequest, reason: "Choose a supported currency code.")
        }
        details.currencyCode = currency
        if let key = details.recipientKey {
            guard !key.isEmpty, key.count <= 256,
                  let name = details.recipientName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, name.count <= 200 else {
                throw Abort(.badRequest, reason: "Choose a valid budget recipient.")
            }
            details.recipientName = name
        } else {
            guard !details.title.isEmpty else {
                throw Abort(.badRequest, reason: "Enter a budget name or choose a recipient.")
            }
            details.recipientName = nil
        }
        budget.details = details
        try await budget.save(on: req.db)
        return try Budget(budget)
    }
}
