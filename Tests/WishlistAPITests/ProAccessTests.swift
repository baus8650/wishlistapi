@testable import WishlistAPI
import AppStoreServerLibrary
import Foundation
import Testing
import Vapor

@Suite("Pro access")
struct ProAccessTests {
    @Test("Apple purchase verification accepts only production and sandbox")
    func supportedApplePurchaseEnvironments() {
        #expect(ProPurchaseController.supportedEnvironments == [.production, .sandbox])
        #expect(!ProPurchaseController.supportedEnvironments.contains(.xcode))
        #expect(!ProPurchaseController.supportedEnvironments.contains(.localTesting))
    }

    @Test("Apple purchase records retain their signed environment")
    func purchaseRecordEnvironment() {
        let record = AppleProPurchase(
            userID: UUID(),
            originalTransactionID: "123",
            signedAt: Date(),
            active: true,
            storeEnvironment: AppStoreEnvironment.sandbox.rawValue
        )
        #expect(record.storeEnvironment == "Sandbox")
    }

    @Test("Free accounts cannot use Pro features; entitled accounts can")
    func proGate() throws {
        let user = User(email: "test@example.com", passwordHash: "unused")
        #expect(throws: Abort.self) { try ProAccessService.requirePro(user) }
        user.hasLifetimePro = true
        try ProAccessService.requirePro(user)
    }

    @Test("Only account-bound lifetime Pro transactions can grant access")
    func purchaseValidation() throws {
        let now = Date()
        let valid = JWSTransactionDecodedPayload(originalTransactionId: "123", productId: "com.bausch.hushful.pro.lifetime", type: .nonConsumable, appAccountToken: UUID(), signedDate: now)
        try ProPurchaseController.validatePurchase(valid, now: now)
        var wrongProduct = valid
        wrongProduct.productId = "another.product"
        #expect(throws: Abort.self) { try ProPurchaseController.validatePurchase(wrongProduct, now: now) }
        var unbound = valid
        unbound.appAccountToken = nil
        #expect(throws: Abort.self) { try ProPurchaseController.validatePurchase(unbound, now: now) }
        var future = valid
        future.signedDate = now.addingTimeInterval(301)
        #expect(throws: Abort.self) { try ProPurchaseController.validatePurchase(future, now: now) }
        var noDate = valid
        noDate.signedDate = nil
        #expect(throws: Abort.self) { try ProPurchaseController.validatePurchase(noDate, now: now) }
    }
}

extension ProAccessTests {
    @Test("Trial expiry uses the original purchase and cannot grant lifetime access")
    func trialDates() throws {
        let now = Date()
        var tx = JWSTransactionDecodedPayload(originalTransactionId: "123", productId: ProPurchaseController.trialID, type: .nonConsumable, appAccountToken: UUID(), signedDate: now)
        tx.originalPurchaseDate = now.addingTimeInterval(-86400)
        let end = try ProPurchaseController.trialExpiry(tx, now: now)
        #expect(end == now.addingTimeInterval(6 * 86400))
        #expect(throws: Abort.self) { try ProPurchaseController.validatePurchase(tx) }
        let user = User(email: "test@example.com", passwordHash: "unused")
        user.trialEndsAt = end
        try ProAccessService.requirePro(user)
        user.trialEndsAt = now.addingTimeInterval(-10)
        #expect(throws: Abort.self) { try ProAccessService.requirePro(user) }
        user.hasLifetimePro = true
        try ProAccessService.requirePro(user)
        tx.revocationDate = now
        #expect(try ProPurchaseController.trialExpiry(tx, now: now) == now)
        tx.revocationDate = end.addingTimeInterval(86400)
        #expect(try ProPurchaseController.trialExpiry(tx, now: now) == end)
        tx.appAccountToken = nil
        #expect(throws: Abort.self) { try ProPurchaseController.trialExpiry(tx) }
    }
}
