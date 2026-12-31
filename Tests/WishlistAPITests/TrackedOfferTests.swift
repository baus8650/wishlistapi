@testable import WishlistAPI
import Foundation
import Testing

struct TrackedOfferTests {
    @Test func sharedResponseIncludesOnlyPublicReadingAndPreservesSavedPrice() throws {
        let item = WishlistItem(wishlistId: UUID(), title: "Book", price: 25)
        item.trackedOffer = TrackedOffer(price: 18, currency: "USD", available: false, checkedAt: Date())
        let row = RecipientShareController.ItemWithRecipientInfo(item: item, purchased: false,
            purchasedByMe: false, purchasedByOthers: false, purchasedQuantity: 0,
            purchasedQuantityByMe: 0, purchasedByNames: nil, notes: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let json = try JSONSerialization.jsonObject(with: encoder.encode(row)) as? [String: Any]
        let shared = try #require(json?["item"] as? [String: Any])
        let offer = try #require(shared["trackedOffer"] as? [String: Any])
        #expect(Set(offer.keys) == ["price", "currency", "available", "checkedAt"])
        #expect(offer["price"] as? Double == 18)
        #expect(offer["available"] as? Bool == false)
        #expect(shared["price"] as? Double == 25)
        item.trackedOffer = nil
        let cleared = try JSONSerialization.jsonObject(with: encoder.encode(item)) as? [String: Any]
        #expect(cleared?["trackedOffer"] as? [String: Any] == nil)
    }
}
