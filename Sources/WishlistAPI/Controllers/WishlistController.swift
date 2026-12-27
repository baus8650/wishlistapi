//
//  WishlistController.swift
//  WishlistAPI
//
//  Created by Tim Bausch on 2/24/26.
//

import Vapor
import Fluent
import SQLKit

struct WishlistController: RouteCollection {

    struct Summary: Content {
        var giftRecipients: [GiftRecipient]? = nil
        var currencyCode: String? = nil
        let purpose: String
        let id: UUID
        let title: String
        let visibility: String
        let collaborationMode: String
        let isPrimaryOwner: Bool
        let isCollaborative: Bool
        let occasionDate: Date?
        let reminderEnabled: Bool
        let icon: String?
        let colorTheme: String?
        let isArchived: Bool
        let description: String?
        let customColorHex: String?
        let reminderDate: Date?
        let matureContentEnabled: Bool
    }

    struct CreateRequest: Content {
        var giftRecipients: [GiftRecipient]? = nil
        var currencyCode: String? = nil
        let purpose: String?
        let title: String
        let visibility: String?
        let collaborationMode: String?
        let matureContentEnabled: Bool?
    }

    struct UpdateRequest: Content {
        let title: String
    }

    struct ReorderRequest: Content {
        let ids: [UUID]
    }

    struct SettingsResponse: Content {
        var currencyCode: String? = nil
        let purpose: String
        let visibility: String
        let showPurchaserNames: Bool
        let allowMultiplePurchases: Bool
        let allowNotes: Bool
        let autoLockOnPurchase: Bool
        let occasionDate: Date?
        let reminderEnabled: Bool
        let icon: String?
        let colorTheme: String?
        let isArchived: Bool
        let description: String?
        let customColorHex: String?
        let reminderDate: Date?
        let matureContentEnabled: Bool
    }

    struct UpdateSettingsRequest: Content {
        var currencyCode: String? = nil
        let purpose: String?
        let visibility: String?
        let showPurchaserNames: Bool?
        let allowMultiplePurchases: Bool?
        let allowNotes: Bool?
        let autoLockOnPurchase: Bool?
        let occasionDate: Date?
        let clearOccasionDate: Bool?
        let reminderEnabled: Bool?
        let icon: String?
        let colorTheme: String?
        let isArchived: Bool?
        let description: String?
        let clearDescription: Bool?
        let customColorHex: String?
        let clearCustomColor: Bool?
        let reminderDate: Date?
        let clearReminderDate: Bool?
        let matureContentEnabled: Bool?
    }

    func boot(routes: any RoutesBuilder) throws {
        // This controller expects to be mounted under an authenticated/protected group.
        routes.get(use: index)
        routes.post(use: create)
        routes.put("order", use: reorder)
        routes.patch(":wishlistID", use: update)
        routes.get(":wishlistID", "settings", use: getSettings)
        routes.patch(":wishlistID", "settings", use: updateSettings)
        routes.post(":wishlistID", "duplicate", use: duplicate)
        routes.delete(":wishlistID", use: delete)
    }

    // The reorder payload must contain exactly the lists returned by the index.
    private func orderableLists(for user: User, on db: any Database) async throws -> [Wishlist] {
        let userId = try user.requireID()
        let collaboratorIDs = try await WishlistCollaborator.query(on: db)
            .filter(\.$user.$id == userId).all().map(\.$wishlist.id)
        let ownedIDs = try await Wishlist.query(on: db)
            .filter(\.$owner.$id == userId).all().compactMap(\.id)
        let visibleIDs = Array(Set(ownedIDs + collaboratorIDs))
        return try await Wishlist.query(on: db)
            .filter(\.$id ~~ visibleIDs)
            .filter(\.$swapID == nil)
            .sort(\.$position, .ascending)
            .sort(\.$createdAt, .descending)
            .all()
            .filter { !$0.matureContentEnabled || user.derivedAgeBand == "adult" }
    }

    // GET /wishlists
    func index(req: Request) async throws -> [Summary] {
        let user = try req.auth.require(User.self)
        let userId = try user.requireID()
        let lists = try await orderableLists(for: user, on: req.db)
        let visibleIDs = lists.compactMap(\.id)
        let ownedIDs = lists.filter { $0.$owner.id == userId }.compactMap(\.id)
        let collaborativeIDs = Set(try await WishlistCollaborator.query(on: req.db)
            .filter(\.$wishlist.$id ~~ visibleIDs).all().map(\.$wishlist.id))
        let recipientRecords = try await WishlistGiftRecipients.query(on: req.db)
            .filter(\.$wishlist.$id ~~ ownedIDs).all()
        let recipientsByList = Dictionary(uniqueKeysWithValues: recipientRecords.map { ($0.$wishlist.id, $0.recipients) })
        return try lists
            .map { list in
                var result = try summary(list, for: userId, isCollaborative: collaborativeIDs.contains(try list.requireID()))
                result.giftRecipients = recipientsByList[try list.requireID()]
                return result
            }
    }

    // POST /wishlists
    func create(req: Request) async throws -> Summary {
        let userId = try req.auth.require(User.self).requireID()
        return try await req.db.transaction { db in
            guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
            try await sql.raw("SELECT id FROM users WHERE id = \(bind: userId) FOR UPDATE").run()
            guard let user = try await User.find(userId, on: db) else { throw Abort(.unauthorized) }
            try await ProAccessService.requireListCapacity(user, on: db)
            let body = try req.content.decode(CreateRequest.self)

            let title = body.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else {
                throw Abort(.badRequest, reason: "Title is required.")
            }
            try ContentSafetyService.validate(title, field: "list title")

            // New lists are private unless the user explicitly chooses public.
            // This protects users who call the API without a visibility field too.
            let visibility = body.visibility ?? "private"
            guard ["public", "private"].contains(visibility) else {
                throw Abort(.badRequest, reason: "Visibility must be public or private.")
            }
            let wishlist = Wishlist(ownerUserId: userId, title: title)
            wishlist.currencyCode = try body.currencyCode.flatMap(CurrencyCode.validated)
            wishlist.visibility = visibility
            wishlist.purpose = try validatedPurpose(body.purpose ?? "for_others")
            if let mode = body.collaborationMode {
                guard ["our_wishlist", "gift_planning"].contains(mode) else { throw Abort(.badRequest, reason: "Invalid collaboration mode.") }
                wishlist.collaborationMode = mode
            }
            if body.matureContentEnabled == true {
                guard user.derivedAgeBand == "adult" else {
                    throw Abort(.badRequest, reason: "Only adult accounts can limit a list to adult viewers.")
                }
                wishlist.matureContentEnabled = true
            }
            let existing = try await Wishlist.query(on: db).filter(\.$owner.$id == userId).all()
            for item in existing {
                item.position += 1
                try await item.save(on: db)
            }
            let recipients = try await GiftRecipientsController.validated(body.giftRecipients ?? [], userID: userId, on: db)
            guard recipients.isEmpty || wishlist.purpose == "for_myself" || wishlist.collaborationMode == "gift_planning" else {
                throw Abort(.badRequest, reason: "Choose Gifts for others before adding gift recipients.")
            }
            try await wishlist.save(on: db)
            if !recipients.isEmpty {
                try await WishlistGiftRecipients(wishlistID: wishlist.requireID(), recipients: recipients).save(on: db)
            }
            var result = try summary(wishlist, for: userId, isCollaborative: false)
            result.giftRecipients = recipients
            return result
        }
    }

    func reorder(req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        let body = try req.content.decode(ReorderRequest.self)
        let wishlists = try await orderableLists(for: user, on: req.db)
        let existingIDs = Set(try wishlists.map { try $0.requireID() })
        guard body.ids.count == existingIDs.count, Set(body.ids) == existingIDs else {
            throw Abort(.badRequest, reason: "The order must include each wishlist exactly once.")
        }
        let byID = Dictionary(uniqueKeysWithValues: try wishlists.map { (try $0.requireID(), $0) })
        for (position, id) in body.ids.enumerated() {
            guard let wishlist = byID[id] else { continue }
            wishlist.position = position
            try await wishlist.save(on: req.db)
        }
        return .noContent
    }

    // PATCH /wishlists/:wishlistID
    func update(req: Request) async throws -> Summary {
        let user = try req.auth.require(User.self)
        let userId = try user.requireID()
        let body = try req.content.decode(UpdateRequest.self)

        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid wishlistID.")
        }

        guard let wishlist = try await Wishlist.find(wishlistID, on: req.db),
              try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userId, on: req.db) else {
            throw Abort(.notFound)
        }

        let title = body.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            throw Abort(.badRequest, reason: "Title is required.")
        }
        try ContentSafetyService.validate(title, field: "list title")

        wishlist.title = title
        try await wishlist.save(on: req.db)
        let actorName = ActivityService.actorName(for: user)
        try await ActivityService.notifyRecipients(wishlistID: wishlistID, actorID: userId, kind: "wishlist_updated", title: "Shared wishlist updated", message: "\(actorName) renamed “\(title)”. Tap to check it out.", on: req.db, client: req.client, logger: req.logger)
        let isCollaborative = try await WishlistCollaborator.query(on: req.db)
            .filter(\.$wishlist.$id == wishlistID).first() != nil
        return try summary(wishlist, for: userId, isCollaborative: isCollaborative)
    }

    // DELETE /wishlists/:wishlistID
    func delete(req: Request) async throws -> HTTPStatus {
        let user = try req.auth.require(User.self)
        let userId = try user.requireID()

        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid wishlistID.")
        }

        guard let wishlist = try await Wishlist.query(on: req.db)
            .filter(\.$id == wishlistID)
            .filter(\.$owner.$id == userId) // ownership enforcement
            .first()
        else {
            throw Abort(.notFound)
        }

        // Preserve canonical items that are also linked to another wishlist.
        let primaryItems = try await WishlistItem.query(on: req.db).filter(\.$wishlist.$id == wishlistID).all()
        for item in primaryItems {
            let itemID = try item.requireID()
            if let replacement = try await WishlistItemMembership.query(on: req.db)
                .filter(\.$item.$id == itemID)
                .filter(\.$wishlist.$id != wishlistID)
                .first() {
                item.$wishlist.id = replacement.$wishlist.id
            } else {
                item.$wishlist.id = nil
            }
            item.$inventoryOwner.id = item.$inventoryOwner.id ?? userId
            try await item.save(on: req.db)
        }
        try await wishlist.delete(on: req.db)
        return .noContent
    }

    // GET /wishlists/:wishlistID/settings
    func getSettings(req: Request) async throws -> SettingsResponse {
        let user = try req.auth.require(User.self)
        let userId = try user.requireID()

        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid wishlistID.")
        }

        guard let wishlist = try await Wishlist.find(wishlistID, on: req.db),
              try await WishlistPermissionService.canEdit(wishlistID: wishlistID, userID: userId, on: req.db) else { throw Abort(.notFound) }
        guard !wishlist.matureContentEnabled || user.derivedAgeBand == "adult" else {
            throw Abort(.forbidden, reason: "This list is not available to your account.")
        }

        return .init(
            currencyCode: wishlist.currencyCode,
            purpose: wishlist.purpose,
            visibility: wishlist.visibility,
            showPurchaserNames: wishlist.showPurchaserNames,
            allowMultiplePurchases: wishlist.allowMultiplePurchases,
            allowNotes: wishlist.allowNotes,
            autoLockOnPurchase: wishlist.autoLockOnPurchase,
            occasionDate: wishlist.occasionDate,
            reminderEnabled: wishlist.reminderEnabled,
            icon: wishlist.icon,
            colorTheme: wishlist.colorTheme,
            isArchived: wishlist.isArchived
            , description: wishlist.descriptionText, customColorHex: wishlist.customColorHex,
            reminderDate: wishlist.reminderDate,
            matureContentEnabled: wishlist.matureContentEnabled
        )
    }

    // PATCH /wishlists/:wishlistID/settings
    func updateSettings(req: Request) async throws -> SettingsResponse {
        let user = try req.auth.require(User.self)
        let userId = try user.requireID()

        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Invalid wishlistID.")
        }

        let body = try req.content.decode(UpdateSettingsRequest.self)

        guard let wishlist = try await Wishlist.query(on: req.db)
            .filter(\.$id == wishlistID)
            .filter(\.$owner.$id == userId)
            .first()
        else { throw Abort(.notFound) }

        if wishlist.swapID != nil {
            guard body.visibility == nil || body.visibility == "private",
                  body.purpose == nil || body.purpose == "for_others",
                  body.matureContentEnabled != true else {
                throw Abort(.forbidden, reason: "Swap wishlists stay private and are shared only inside their swap.")
            }
        }
        let changesProSettings = [
            body.occasionDate != nil,
            body.clearOccasionDate == true,
            body.reminderEnabled != nil,
            body.icon != nil,
            body.colorTheme != nil,
            body.isArchived != nil,
            body.customColorHex != nil,
            body.clearCustomColor == true,
            body.reminderDate != nil,
            body.clearReminderDate == true
        ].contains(true)
        if changesProSettings { try ProAccessService.requirePro(user) }

        if let code = body.currencyCode { wishlist.currencyCode = try CurrencyCode.validated(code) }
        if let purpose = body.purpose { wishlist.purpose = try validatedPurpose(purpose) }
        if let v = body.showPurchaserNames { wishlist.showPurchaserNames = v }
        if let v = body.allowMultiplePurchases { wishlist.allowMultiplePurchases = v }
        if let v = body.allowNotes { wishlist.allowNotes = v }
        if let v = body.autoLockOnPurchase { wishlist.autoLockOnPurchase = v }
        if body.clearOccasionDate == true { wishlist.occasionDate = nil }
        else if let date = body.occasionDate { wishlist.occasionDate = date }
        if let value = body.reminderEnabled { wishlist.reminderEnabled = value }
        if let value = body.icon { wishlist.icon = value.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        if let value = body.colorTheme { wishlist.colorTheme = value.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        if let value = body.isArchived { wishlist.isArchived = value }
        if body.clearDescription == true { wishlist.descriptionText = nil }
        else if let value = body.description { wishlist.descriptionText = value.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        if body.clearCustomColor == true { wishlist.customColorHex = nil }
        else if let value = body.customColorHex {
            let normalized = value.trimmingCharacters(in: CharacterSet(charactersIn: "#")).uppercased()
            guard normalized.range(of: "^[0-9A-F]{6}$", options: .regularExpression) != nil else {
                throw Abort(.badRequest, reason: "Custom color must be a six-digit hex color.")
            }
            wishlist.customColorHex = normalized
        }
        if body.clearReminderDate == true { wishlist.reminderDate = nil }
        else if let date = body.reminderDate { wishlist.reminderDate = date }
        if let matureContentEnabled = body.matureContentEnabled {
            if matureContentEnabled && user.derivedAgeBand != "adult" {
                throw Abort(.badRequest, reason: "Only adult accounts can limit a list to adult viewers.")
            }
            if matureContentEnabled {
                let collaborators = try await WishlistCollaborator.query(on: req.db)
                    .filter(\.$wishlist.$id == wishlistID).with(\.$user).all()
                guard collaborators.allSatisfy({ $0.user.derivedAgeBand == "adult" }) else {
                    throw Abort(.conflict, reason: "Remove collaborators without an adult age range before limiting this list to adults.")
                }
            }
            wishlist.matureContentEnabled = matureContentEnabled
        }
        if let visibility = body.visibility {
            guard ["private", "public"].contains(visibility) else {
                throw Abort(.badRequest, reason: "Visibility must be private or public.")
            }
            if wishlist.visibility == "public", visibility == "private" {
                try await revokePublicAccess(wishlistID: wishlistID, on: req.db)
            }
            wishlist.visibility = visibility
        }

        try await wishlist.save(on: req.db)
        try await AudienceService.sync(wishlistID: wishlistID, on: req.db)
        try await ProfileAccessService.revokeIneligibleWishlistAccess(wishlistID: wishlistID, on: req.db)

        return .init(
            currencyCode: wishlist.currencyCode,
            purpose: wishlist.purpose,
            visibility: wishlist.visibility,
            showPurchaserNames: wishlist.showPurchaserNames,
            allowMultiplePurchases: wishlist.allowMultiplePurchases,
            allowNotes: wishlist.allowNotes,
            autoLockOnPurchase: wishlist.autoLockOnPurchase,
            occasionDate: wishlist.occasionDate,
            reminderEnabled: wishlist.reminderEnabled,
            icon: wishlist.icon,
            colorTheme: wishlist.colorTheme,
            isArchived: wishlist.isArchived
            , description: wishlist.descriptionText, customColorHex: wishlist.customColorHex,
            reminderDate: wishlist.reminderDate,
            matureContentEnabled: wishlist.matureContentEnabled
        )
    }

    func duplicate(req: Request) async throws -> Summary {
        try ProAccessService.requirePro(req.auth.require(User.self))
        let userID = try req.auth.require(User.self).requireID()
        guard let wishlistID = req.parameters.get("wishlistID", as: UUID.self),
              let source = try await Wishlist.query(on: req.db).filter(\.$id == wishlistID).filter(\.$owner.$id == userID).first()
        else { throw Abort(.notFound) }

        let copy = Wishlist(ownerUserId: userID, title: "\(source.title) Copy", visibility: source.visibility)
        copy.currencyCode = source.currencyCode
        copy.descriptionText = source.descriptionText
        copy.icon = source.icon
        copy.colorTheme = source.colorTheme
        copy.customColorHex = source.customColorHex
        copy.collaborationMode = source.collaborationMode
        copy.matureContentEnabled = source.matureContentEnabled
        copy.purpose = source.purpose
        try await copy.save(on: req.db)

        let memberships = try await WishlistItemMembership.query(on: req.db)
            .filter(\.$wishlist.$id == wishlistID).sort(\.$position, .ascending).with(\.$item).all()
        for (position, membership) in memberships.enumerated() {
            let sourceItem = membership.item
            let item = WishlistItem(wishlistId: try copy.requireID(), title: sourceItem.title, url: sourceItem.url,
                                    price: sourceItem.price, ownerNote: sourceItem.ownerNote, quantity: sourceItem.quantity,
                                    itemType: sourceItem.itemType, contributionGoal: sourceItem.contributionGoal)
            item.currencyCode = sourceItem.currencyCode
            item.$inventoryOwner.id = userID
            item.salePrice = sourceItem.salePrice
            item.saleDiscountPercent = sourceItem.saleDiscountPercent
            item.saleEndsAt = sourceItem.saleEndsAt
            try await item.save(on: req.db)
            let link = WishlistItemMembership(itemID: try item.requireID(), wishlistID: try copy.requireID(), position: position)
            try await link.save(on: req.db)
        }
        return try summary(copy, for: userID, isCollaborative: false)
    }

    private func revokePublicAccess(wishlistID: UUID, on db: any Database) async throws {
        let accesses = try await PublicWishlistAccess.query(on: db)
            .filter(\.$wishlist.$id == wishlistID).all()
        for access in accesses {
            let viewerID = access.$viewer.id
            try await access.delete(on: db)
            let isExplicitlyShared = try await SocialWishlistAccess.query(on: db)
                .filter(\.$viewer.$id == viewerID).first() != nil
            if !isExplicitlyShared,
               let viewer = try await WishlistViewer.find(viewerID, on: db) {
                try await viewer.delete(on: db)
            }
        }
    }

    func validatedPurpose(_ purpose: String) throws -> String {
        guard ["for_myself", "for_others"].contains(purpose) else { throw Abort(.badRequest, reason: "Choose Gifts for me or Gifts for others.") }
        return purpose
    }

    func summary(_ wishlist: Wishlist, for userID: UUID, isCollaborative: Bool) throws -> Summary {
        .init(currencyCode: wishlist.currencyCode, purpose: wishlist.purpose, id: try wishlist.requireID(), title: wishlist.title, visibility: wishlist.visibility,
              collaborationMode: wishlist.collaborationMode, isPrimaryOwner: wishlist.$owner.id == userID,
              isCollaborative: isCollaborative, occasionDate: wishlist.occasionDate,
              reminderEnabled: wishlist.reminderEnabled, icon: wishlist.icon,
              colorTheme: wishlist.colorTheme, isArchived: wishlist.isArchived,
              description: wishlist.descriptionText, customColorHex: wishlist.customColorHex,
              reminderDate: wishlist.reminderDate,
              matureContentEnabled: wishlist.matureContentEnabled)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
