//
//  WishlistItemController.swift
//  WishlistAPI
//
//  Created by Tim Bausch on 2/24/26.
//

import Vapor
import Fluent

struct WishlistItemController: RouteCollection {

    struct CreateRequest: Content {
        var currencyCode: String? = nil
        let title: String
        let url: String?
        let price: Double?
        let salePrice: Double?
        let saleDiscountPercent: Double?
        let saleEndsAt: Date?
        let clearSale: Bool?
        let ownerNote: String?
        let quantity: Int?
        let linkedWishlistIDs: [UUID]?
        let itemType: String?
        let contributionGoal: Double?
    }

    struct UpdateRequest: Content {
        var currencyCode: String? = nil
        let title: String?
        let url: String?
        let price: Double?
        let salePrice: Double?
        let saleDiscountPercent: Double?
        let saleEndsAt: Date?
        let clearSale: Bool?
        let ownerNote: String?
        let quantity: Int?
        let linkedWishlistIDs: [UUID]?
        let itemType: String?
        let contributionGoal: Double?
    }

    struct SaleRequest: Content {
        let salePrice: Double?
        let saleDiscountPercent: Double?
        let saleEndsAt: Date?
    }

    struct ReorderRequest: Content { let ids: [UUID] }
    struct LinksResponse: Content { let wishlistIDs: [UUID] }

    func boot(routes: any RoutesBuilder) throws {
        // Owner-only endpoints (mounted under /wishlists)
        routes.get(":wishlistID", "items", use: listForWishlist)
        routes.get(":wishlistID", "mention-candidates", use: mentionCandidates)
        routes.post(":wishlistID", "items", use: createForWishlist)
        routes.put(":wishlistID", "items", "order", use: reorder)
        routes.get(":wishlistID", "items", ":itemID", "links", use: links)

        // Item-level endpoints under /wishlists
        routes.put(":wishlistID", "items", ":itemID", use: replace)
        routes.patch(":wishlistID", "items", ":itemID", use: update)
        routes.put(":wishlistID", "items", ":itemID", "sale", use: updateSale)
        routes.delete(":wishlistID", "items", ":itemID", use: delete)
    }

    func mentionCandidates(req: Request) async throws -> [SocialUserDTO] {
        let userID = try req.auth.require(User.self).requireID()
        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self),
              try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userID, on: req.db) else {
            throw Abort(.notFound)
        }
        if try await WishlistCollaborator.query(on: req.db)
            .filter(\.$wishlist.$id == wishlistID)
            .count() > 0 {
            return try await MentionService.collaborativeCandidates(for: wishlistID, excluding: userID, on: req.db)
        }
        return try await MentionService.candidates(for: wishlistID, excluding: userID, on: req.db)
    }

    func updateSale(req: Request) async throws -> WishlistItem {
        let actorID = try req.auth.require(User.self).requireID()
        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self),
              let itemID = req.parameters.get("itemID", as: UUID.self),
              try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: actorID, on: req.db),
              try await membership(itemID: itemID, wishlistID: wishlistID, on: req.db) != nil,
              let item = try await WishlistItem.find(itemID, on: req.db) else { throw Abort(.notFound) }
        let body = try req.content.decode(SaleRequest.self)
        let previousSale = item.activeSalePrice
        try applySale(item, price: item.price, salePrice: body.salePrice, discount: body.saleDiscountPercent, endsAt: body.saleEndsAt)
        try await item.save(on: req.db)
        if item.activeSalePrice != nil && item.activeSalePrice != previousSale {
            try await notifySale(item: item, actorID: actorID, req: req)
        } else if previousSale != nil, item.activeSalePrice == nil {
            try await SaleNotificationService.notify(item: item, actorID: actorID, title: "Sale removed",
                message: "The sale on \(item.title) has been removed", on: req.db, client: req.client, logger: req.logger)
        }
        return item
    }

    // PUT /wishlists/:wishlistID/items/:itemID
    // Replaces all owner-editable fields, allowing optional values to be cleared.
    func replace(req: Request) async throws -> WishlistItem {
        let user = try req.auth.require(User.self)
        let userId = try user.requireID()

        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self),
              let itemID = req.parameters.get("itemID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid wishlist or item ID.")
        }

        guard let item = try await WishlistItem.find(itemID, on: req.db),
              try await membership(itemID: itemID, wishlistID: wishlistID, on: req.db) != nil else {
            throw Abort(.notFound)
        }

        guard let wishlist = try await Wishlist.find(wishlistID, on: req.db),
              try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userId, on: req.db) else { throw Abort(.notFound) }

        let body = try req.content.decode(CreateRequest.self)
        let currency = try body.currencyCode.map { try CurrencyCode.validated($0) }
        let previousSale = item.activeSalePrice
        let previousOwnerNote = item.ownerNote
        let title = body.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            throw Abort(.badRequest, reason: "Title is required.")
        }
        try ContentSafetyService.validate(title, field: "item title")
        if let price = body.price, !price.isFinite || price < 0 {
            throw Abort(.badRequest, reason: "price cannot be negative.")
        }
        guard (body.quantity ?? 1) > 0 else { throw Abort(.badRequest, reason: "quantity must be at least 1.") }
        let itemType = try validatedType(body.itemType, url: body.url, goal: body.contributionGoal)
        if itemType == "cash_fund" { try ProAccessService.requirePro(user) }
        if let ownerNote = body.ownerNote { try ContentSafetyService.validate(ownerNote, field: "note") }
        try await validateOwnerNoteMentions(body.ownerNote ?? "", wishlist: wishlist, actorID: userId, on: req.db)

        if let currency { item.currencyCode = currency }
        item.itemType = itemType
        try applySale(item, price: body.price, salePrice: body.salePrice, discount: body.saleDiscountPercent, endsAt: body.saleEndsAt)
        item.title = title
        item.url = body.url?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        item.price = body.price
        item.ownerNote = body.ownerNote?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        item.quantity = body.quantity ?? 1
        item.itemType = itemType
        item.contributionGoal = itemType == "cash_fund" ? body.contributionGoal : nil
        try await item.save(on: req.db)
        if let linked = body.linkedWishlistIDs {
            try await syncMemberships(item: item, userID: userId, requestedIDs: Set(linked + [wishlistID]), on: req.db)
        }
        await notifyOwnerNoteMentions(body.ownerNote, previousText: previousOwnerNote, wishlist: wishlist, actor: user, req: req)
        let actorName = ActivityService.actorName(for: user)
        let saleChanged = item.activeSalePrice != nil && item.activeSalePrice != previousSale
        if saleChanged {
            try await notifySale(item: item, actorID: userId, req: req)
        } else {
            try await ActivityService.notifyRecipients(wishlistID: wishlistID, itemID: try item.requireID(), actorID: userId, kind: "wishlist_updated", title: "Shared wishlist updated", message: "\(actorName) updated an item in “\(wishlist.title)”. Tap to check it out.", on: req.db, client: req.client, logger: req.logger)
        }
        return item
    }

    // GET /wishlists/:wishlistID/items
    func listForWishlist(req: Request) async throws -> [WishlistItem] {
        let user = try req.auth.require(User.self)
        let userId = try user.requireID()

        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid wishlistID.")
        }

        // Ownership check
        guard try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userId, on: req.db) else { throw Abort(.notFound) }

        return try await WishlistItemMembership.query(on: req.db)
            .filter(\.$wishlist.$id == wishlistID)
            .sort(\.$position, .ascending)
            .with(\.$item)
            .all()
            .map(\.item)
    }

    // POST /wishlists/:wishlistID/items
    func createForWishlist(req: Request) async throws -> WishlistItem {
        let user = try req.auth.require(User.self)
        let userId = try user.requireID()

        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid wishlistID.")
        }

        // Ownership check
        guard let wishlist = try await Wishlist.find(wishlistID, on: req.db),
              try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userId, on: req.db) else { throw Abort(.notFound) }

        let body = try req.content.decode(CreateRequest.self)
        let currency = try body.currencyCode.map { try CurrencyCode.validated($0) }
        let title = body.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw Abort(.badRequest, reason: "Title is required.") }
        try ContentSafetyService.validate(title, field: "item title")

        if let price = body.price, !price.isFinite || price < 0 {
            throw Abort(.badRequest, reason: "price cannot be negative.")
        }
        guard (body.quantity ?? 1) > 0 else { throw Abort(.badRequest, reason: "quantity must be at least 1.") }
        let itemType = try validatedType(body.itemType, url: body.url, goal: body.contributionGoal)
        if itemType == "cash_fund" { try ProAccessService.requirePro(user) }
        if let ownerNote = body.ownerNote { try ContentSafetyService.validate(ownerNote, field: "note") }

        let item = WishlistItem(
            wishlistId: wishlistID,
            title: title,
            url: body.url,
            price: body.price,
            ownerNote: body.ownerNote,
            quantity: body.quantity ?? 1,
            itemType: itemType,
            contributionGoal: itemType == "cash_fund" ? body.contributionGoal : nil
        )
        if let currency { item.currencyCode = currency }
        try applySale(item, price: body.price, salePrice: body.salePrice, discount: body.saleDiscountPercent, endsAt: body.saleEndsAt)
        try await validateOwnerNoteMentions(body.ownerNote ?? "", wishlist: wishlist, actorID: userId, on: req.db)
        item.$inventoryOwner.id = wishlist.$owner.id
        try await item.save(on: req.db)
        try await syncMemberships(item: item, userID: userId, requestedIDs: Set((body.linkedWishlistIDs ?? []) + [wishlistID]), on: req.db)
        await notifyOwnerNoteMentions(body.ownerNote, wishlist: wishlist, actor: user, req: req)
        let actorName = ActivityService.actorName(for: user)
        if item.activeSalePrice != nil {
            try await notifySale(item: item, actorID: userId, req: req)
        } else {
            try await ActivityService.notifyRecipients(wishlistID: wishlistID, itemID: try item.requireID(), actorID: userId, kind: "wishlist_updated", title: "New wishlist item", message: "\(actorName) added a new item to “\(wishlist.title)”. Tap to check it out.", on: req.db, client: req.client, logger: req.logger)
        }
        return item
    }

    func reorder(req: Request) async throws -> HTTPStatus {
        let userID = try req.auth.require(User.self).requireID()
        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self),
              try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userID, on: req.db) else {
            throw Abort(.notFound)
        }
        let body = try req.content.decode(ReorderRequest.self)
        let memberships = try await WishlistItemMembership.query(on: req.db).filter(\.$wishlist.$id == wishlistID).all()
        let existingIDs = Set(memberships.map(\.$item.id))
        guard body.ids.count == existingIDs.count, Set(body.ids) == existingIDs else {
            throw Abort(.badRequest, reason: "The order must include each item exactly once.")
        }
        let byID = Dictionary(uniqueKeysWithValues: memberships.map { ($0.$item.id, $0) })
        for (position, id) in body.ids.enumerated() {
            guard let membership = byID[id] else { continue }
            membership.position = position
            try await membership.save(on: req.db)
        }
        return .noContent
    }

    func links(req: Request) async throws -> LinksResponse {
        let userID = try req.auth.require(User.self).requireID()
        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self),
              let itemID = req.parameters.get("itemID", as: UUID.self),
              try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userID, on: req.db),
              try await membership(itemID: itemID, wishlistID: wishlistID, on: req.db) != nil else { throw Abort(.notFound) }
        let memberships = try await WishlistItemMembership.query(on: req.db).filter(\.$item.$id == itemID).all()
        return .init(wishlistIDs: memberships.map(\.$wishlist.id))
    }

    // PATCH /wishlists/:wishlistID/items/:itemID
    func update(req: Request) async throws -> WishlistItem {
        let user = try req.auth.require(User.self)
        let userId = try user.requireID()

        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid wishlistID.")
        }

        guard let itemID = req.parameters.get("itemID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid itemID.")
        }

        guard let item = try await WishlistItem.find(itemID, on: req.db) else {
            throw Abort(.notFound)
        }

        // Ensure item belongs to the wishlist in the route
        guard try await membership(itemID: itemID, wishlistID: wishlistID, on: req.db) != nil else { throw Abort(.notFound) }

        // Ownership check via parent wishlist
        guard let wishlist = try await Wishlist.find(wishlistID, on: req.db),
              try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userId, on: req.db) else { throw Abort(.notFound) }

        let body = try req.content.decode(UpdateRequest.self)
        if (body.url ?? item.url) != item.url || body.itemType == "cash_fund" || (body.currencyCode ?? item.currencyCode) != item.currencyCode {
            item.trackedOffer = nil
        }
        if let code = body.currencyCode { item.currencyCode = try CurrencyCode.validated(code) }
        let previousSale = item.activeSalePrice
        let previousOwnerNote = item.ownerNote
        if body.itemType == "cash_fund" || item.itemType == "cash_fund" { try ProAccessService.requirePro(user) }

        if let title = body.title {
            let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { throw Abort(.badRequest, reason: "Title cannot be empty.") }
            try ContentSafetyService.validate(t, field: "item title")
            item.title = t
        }
        if let url = body.url { item.url = url }
        if let price = body.price {
            guard price.isFinite, price >= 0 else { throw Abort(.badRequest, reason: "price cannot be negative.") }
            item.price = price
        }
        if let note = body.ownerNote { item.ownerNote = note }
        if let quantity = body.quantity {
            guard quantity > 0 else { throw Abort(.badRequest, reason: "quantity must be at least 1.") }
            item.quantity = quantity
        }
        if body.itemType != nil || body.contributionGoal != nil {
            let type = try validatedType(body.itemType ?? item.itemType, url: body.url ?? item.url, goal: body.contributionGoal ?? item.contributionGoal)
            item.itemType = type
            item.contributionGoal = type == "cash_fund" ? (body.contributionGoal ?? item.contributionGoal) : nil
        }

        if body.clearSale == true || body.salePrice != nil || body.saleDiscountPercent != nil || body.saleEndsAt != nil {
            try applySale(item, price: item.price,
                          salePrice: body.clearSale == true ? nil : (body.saleDiscountPercent != nil ? nil : body.salePrice ?? item.salePrice),
                          discount: body.clearSale == true ? nil : (body.salePrice != nil ? nil : body.saleDiscountPercent ?? item.saleDiscountPercent),
                          endsAt: body.clearSale == true ? nil : body.saleEndsAt ?? item.saleEndsAt)
        } else {
            try applySale(item, price: item.price, salePrice: item.salePrice, discount: item.saleDiscountPercent, endsAt: item.saleEndsAt)
        }

        if let ownerNote = body.ownerNote {
            try await validateOwnerNoteMentions(ownerNote, wishlist: wishlist, actorID: userId, on: req.db)
        }

        try await item.save(on: req.db)
        if let linked = body.linkedWishlistIDs {
            try await syncMemberships(item: item, userID: userId, requestedIDs: Set(linked + [wishlistID]), on: req.db)
        }
        await notifyOwnerNoteMentions(body.ownerNote, previousText: previousOwnerNote, wishlist: wishlist, actor: user, req: req)
        let actorName = ActivityService.actorName(for: user)
        let saleChanged = item.activeSalePrice != nil && item.activeSalePrice != previousSale
        if saleChanged {
            try await notifySale(item: item, actorID: userId, req: req)
        } else {
            try await ActivityService.notifyRecipients(wishlistID: wishlistID, itemID: try item.requireID(), actorID: userId, kind: "wishlist_updated", title: "Shared wishlist updated", message: "\(actorName) updated an item in “\(wishlist.title)”. Tap to check it out.", on: req.db, client: req.client, logger: req.logger)
        }
        return item
    }

    // DELETE /wishlists/:wishlistID/items/:itemID
    func delete(req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self), userID = try user.requireID()
        let reason = try ItemDeletionRequest.read(from: req)
        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self),
              let itemID = req.parameters.get("itemID", as: UUID.self) else { throw Abort(.badRequest) }
        let result = try await req.db.transaction { db -> ([ItemDeletionNotificationService.Delivery], String) in
            try await ItemDeletionNotificationService.lockItem(itemID, on: db)
            guard let item = try await WishlistItem.find(itemID, on: db),
                  let current = try await membership(itemID: itemID, wishlistID: wishlistID, on: db),
                  let wishlist = try await Wishlist.find(wishlistID, on: db),
                  try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userID, on: db) else { throw Abort(.notFound) }
            try await ItemDeletionNotificationService.recordSelfPurchase(item: item, actor: user, fallbackCurrency: wishlist.currencyCode, request: reason, on: db)
            let memberships = try await WishlistItemMembership.query(on: db).filter(\.$item.$id == itemID).all()
            let remaining = memberships.filter { $0.$wishlist.id != wishlistID }
            var deliveries: [ItemDeletionNotificationService.Delivery] = []
            if remaining.isEmpty {
                deliveries = try await ItemDeletionNotificationService.record(item: item, actorID: userID,
                    reason: reason, permanentlyDeleted: false, on: db)
                item.$inventoryOwner.id = item.$inventoryOwner.id ?? wishlist.$owner.id
                item.$wishlist.id = nil
                try await item.save(on: db)
            } else if item.$wishlist.id == wishlistID {
                item.$wishlist.id = remaining[0].$wishlist.id
                try await item.save(on: db)
            }
            try await current.delete(on: db)
            return (deliveries, wishlist.title)
        }
        await ItemDeletionNotificationService.send(result.0, req: req)
        try await ActivityService.notifyRecipients(wishlistID: wishlistID, actorID: userID, kind: "wishlist_updated",
            title: "Shared wishlist updated", message: "\(ActivityService.actorName(for: user)) removed an item from “\(result.1)”. Tap to check it out.",
            on: req.db, client: req.client, logger: req.logger, excludingUserIDs: Set(result.0.map(\.userID)))
        return .noContent
    }

    private func notifySale(item: WishlistItem, actorID: UUID, req: Request) async throws {
        try await SaleNotificationService.notify(item: item, actorID: actorID,
            title: "Wishlist item on sale", message: "\(item.title) is on sale", on: req.db, client: req.client, logger: req.logger)
    }

    func applySale(_ item: WishlistItem, price: Double?, salePrice: Double?, discount: Double?, endsAt: Date?) throws {
        if salePrice != nil || discount != nil {
            guard item.itemType != "cash_fund", let price, price.isFinite, price > 0 else {
                throw Abort(.badRequest, reason: "A sale requires an original price greater than zero.")
            }
            guard !(salePrice != nil && discount != nil) else { throw Abort(.badRequest, reason: "Choose a sale price or discount percentage.") }
            if let salePrice, !salePrice.isFinite || salePrice < 0 || salePrice >= price {
                throw Abort(.badRequest, reason: "Sale price must be below the original price and at least zero.")
            }
            if let discount, !discount.isFinite || discount <= 0 || discount > 100 {
                throw Abort(.badRequest, reason: "Discount must be greater than zero and at most 100%.")
            }
        }
        if item.saleEndsAt != endsAt || (salePrice == nil && discount == nil) { item.saleReminderSentForEnd = nil }
        item.salePrice = salePrice
        item.saleDiscountPercent = discount
        item.saleEndsAt = salePrice != nil || discount != nil ? endsAt : nil
    }

    private func membership(itemID: UUID, wishlistID: UUID, on database: any Database) async throws -> WishlistItemMembership? {
        try await WishlistItemMembership.query(on: database)
            .filter(\.$item.$id == itemID)
            .filter(\.$wishlist.$id == wishlistID)
            .first()
    }

    func syncMemberships(item: WishlistItem, userID: UUID, requestedIDs: Set<UUID>, on database: any Database) async throws {
        for wishlistID in requestedIDs {
            guard try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userID, on: database) else {
                throw Abort(.forbidden, reason: "Items can only be linked to wishlists you can edit.")
            }
        }
        let itemID = try item.requireID()
        let existing = try await WishlistItemMembership.query(on: database).filter(\.$item.$id == itemID).all()
        let existingIDs = Set(existing.map(\.$wishlist.id))
        for membership in existing where !requestedIDs.contains(membership.$wishlist.id) { try await membership.delete(on: database) }
        for wishlistID in requestedIDs.subtracting(existingIDs) {
            let memberships = try await WishlistItemMembership.query(on: database).filter(\.$wishlist.$id == wishlistID).all()
            for membership in memberships { membership.position += 1; try await membership.save(on: database) }
            try await WishlistItemMembership(itemID: itemID, wishlistID: wishlistID, position: 0).save(on: database)
        }
    }

    func validatedType(_ value: String?, url: String?, goal: Double?) throws -> String {
        let type = value ?? "wish"
        guard type == "wish" || type == "cash_fund" else { throw Abort(.badRequest, reason: "Invalid item type.") }
        if let goal, goal <= 0 { throw Abort(.badRequest, reason: "Contribution goal must be greater than zero.") }
        if type == "cash_fund" {
            guard let value = url?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let parsed = URL(string: value), parsed.scheme?.lowercased() == "https" else {
                throw Abort(.badRequest, reason: "Cash funds require a valid HTTPS payment link.")
            }
        }
        return type
    }

    private func notifyOwnerNoteMentions(
        _ note: String?,
        previousText: String? = nil,
        wishlist: Wishlist,
        actor: User,
        req: Request
    ) async {
        guard let note else { return }
        do {
            try await MentionService.notifyNewMentions(
                in: note,
                previousText: previousText,
                wishlistID: try wishlist.requireID(),
                actorID: try actor.requireID(),
                actorName: actor.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Someone",
                context: "in an item note.",
                on: req.db,
                client: req.client,
                logger: req.logger
            )
        } catch {
            req.logger.warning("Item was saved, but note mention notifications could not be created: \(error)")
        }
    }

    private func validateOwnerNoteMentions(
        _ note: String,
        wishlist: Wishlist,
        actorID: UUID,
        on db: any Database
    ) async throws {
        try await MentionService.validateMentions(
            in: note,
            wishlistID: try wishlist.requireID(),
            actorID: actorID,
            on: db
        )
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
