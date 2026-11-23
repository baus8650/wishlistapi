@testable import WishlistAPI
import Fluent
import Foundation
import Testing
import Vapor

@Suite("Shared list notes and item notification targets", .serialized)
struct SharedListNoteAndActivityTests {
    @Test func sharedNoteAndActivityTargetRoundTrip() async throws {
        let app = try await Application.make(.testing)
        do {
            try await configure(app)
            try await app.autoMigrate()
            let owner = User(email: "note-owner-\(UUID())@example.com", passwordHash: "unused")
            let recipient = User(email: "note-recipient-\(UUID())@example.com", passwordHash: "unused")
            try await owner.save(on: app.db)
            try await recipient.save(on: app.db)
            let wishlist = Wishlist(ownerUserId: try owner.requireID(), title: "Birthday")
            wishlist.descriptionText = "Please check sizes before ordering."
            try await wishlist.save(on: app.db)
            let viewer = WishlistViewer(wishlistId: try wishlist.requireID(), userId: try recipient.requireID())
            try await viewer.save(on: app.db)
            let req = Request(application: app, on: app.eventLoopGroup.next())
            req.auth.login(recipient)
            req.parameters.set("accountShareID", to: try viewer.requireID().uuidString)
            let shared = try await AccountShareController().settings(req: req)
            #expect(shared.description == wishlist.descriptionText)

            wishlist.descriptionText = nil
            try await wishlist.save(on: app.db)
            let cleared = try await AccountShareController().settings(req: req)
            #expect(cleared.description == nil)

            let itemID = UUID()
            try await ActivityService.create(userID: recipient.requireID(), actorID: owner.requireID(),
                wishlistID: wishlist.requireID(), itemID: itemID, kind: "wishlist_updated",
                title: "Updated", message: "An item changed", on: app.db)
            let activity = try await ActivityController().list(req: req)
            #expect(activity.count == 1)
            #expect(activity.first?.itemID == itemID)
            #expect(activity.first?.wishlistID == wishlist.id)
            // Older, list-only activity remains valid after the additive migration.
            try await ActivityService.create(userID: recipient.requireID(), wishlistID: wishlist.requireID(),
                kind: "wishlist_updated", title: "List updated", message: "A list changed", on: app.db)
            let all = try await ActivityController().list(req: req)
            #expect(all.count == 2)
            #expect(all.contains { $0.itemID == nil })
            // Feedback destinations are independent of wishlist and item destinations.
            let feedbackID = UUID()
            try await ActivityService.create(userID: recipient.requireID(), actorID: owner.requireID(),
                feedbackID: feedbackID, feedbackAdmin: false, kind: "feedback_reply",
                title: "Support replied", message: "A new reply", on: app.db)
            try await ActivityService.create(userID: recipient.requireID(), actorID: owner.requireID(),
                feedbackID: feedbackID, feedbackAdmin: true, kind: "feedback_submitted",
                title: "New feedback", message: "Feedback received", on: app.db)
            let feedbackActivity = try await ActivityController().list(req: req)
                .filter { $0.feedbackID == feedbackID }
            #expect(feedbackActivity.count == 2)
            #expect(feedbackActivity.contains { $0.feedbackAdmin == true })
            #expect(feedbackActivity.contains { $0.feedbackAdmin == false })
            #expect(feedbackActivity.allSatisfy { $0.wishlistID == nil && $0.itemID == nil })
            // Comments reach opted-in accounts, including link viewers without social access.
            let targets = try await CommentNotificationService.recipientIDs(
                wishlist: wishlist, actorID: owner.requireID(), on: app.db)
            #expect(targets == Set([try recipient.requireID()]))
            let selfTargets = try await CommentNotificationService.recipientIDs(
                wishlist: wishlist, actorID: recipient.requireID(), on: app.db)
            #expect(selfTargets.isEmpty)
            viewer.notificationsEnabled = false
            try await viewer.save(on: app.db)
            let mutedTargets = try await CommentNotificationService.recipientIDs(
                wishlist: wishlist, actorID: nil, on: app.db)
            #expect(mutedTargets.isEmpty)
            viewer.notificationsEnabled = true
            try await viewer.save(on: app.db)
            await CommentNotificationService.notify(wishlist: wishlist, actorID: try owner.requireID(),
                itemID: itemID, text: "Check the size", req: req)
            await CommentNotificationService.notify(wishlist: wishlist, actorID: try owner.requireID(),
                itemID: itemID, text: "Check the size", previousText: "Check the size", req: req)
            await CommentNotificationService.notify(wishlist: wishlist, actorID: nil,
                text: "A guest commented", req: req)
            let comments = try await ActivityNotification.query(on: app.db)
                .filter(\.$user.$id == recipient.requireID()).filter(\.$kind == "wishlist_comment").all()
            #expect(comments.count == 2)
            #expect(comments.contains { $0.itemID == itemID })
            #expect(comments.contains { $0.itemID == nil && $0.$actor.id == nil })
            // The owner receives both comment types without needing a viewer record.
            wishlist.collaborationMode = "gift_planning"
            try await wishlist.save(on: app.db)
            await CommentNotificationService.notify(wishlist: wishlist, actorID: try recipient.requireID(),
                itemID: itemID, text: "Item planning comment", req: req)
            await CommentNotificationService.notify(wishlist: wishlist, actorID: try recipient.requireID(),
                text: "Wishlist discussion comment", req: req)
            let ownerComments = try await ActivityNotification.query(on: app.db)
                .filter(\.$user.$id == owner.requireID()).filter(\.$kind == "wishlist_comment").all()
            #expect(ownerComments.count == 2)
            #expect(ownerComments.contains { $0.itemID == itemID })
            #expect(ownerComments.contains { $0.itemID == nil })
            let ownerViewer = WishlistViewer(wishlistId: try wishlist.requireID(), userId: try owner.requireID())
            ownerViewer.notificationsEnabled = false
            try await ownerViewer.save(on: app.db)
            let mutedOwnerTargets = try await CommentNotificationService.recipientIDs(
                wishlist: wishlist, actorID: recipient.requireID(), on: app.db)
            #expect(mutedOwnerTargets.isEmpty)
            owner.role = "admin"
            try await owner.save(on: app.db)
            await AccountRegistrationNotificationService.notify(user: recipient, req: req)
            let registrations = try await ActivityNotification.query(on: app.db)
                .filter(\.$user.$id == owner.requireID()).filter(\.$kind == "account_created").all()
            #expect(registrations.count == 1)
            #expect(registrations.first?.$actor.id == recipient.id)
            try await recipient.delete(on: app.db)
            try await owner.delete(on: app.db)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
