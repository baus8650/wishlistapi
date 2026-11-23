@testable import WishlistAPI
import Fluent
import Testing
import VaporTesting

@Suite("API smoke tests", .serialized)
struct WishlistAPITests {
    private func withApp(revertMigrations: Bool = true, _ test: (Application) async throws -> ()) async throws {
        let app = try await Application.make(.testing)
        do {
            try await configure(app)
            try await app.autoMigrate()
            try await test(app)
            if revertMigrations { try await app.autoRevert() }
        } catch {
            if revertMigrations { try? await app.autoRevert() }
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Hello route is available")
    func helloRoute() async throws {
        try await withApp { app in
            try await app.testing().test(.GET, "hello", afterResponse: { response async in
                #expect(response.status == .ok)
                #expect(response.body.string == "Hello, world!")
            })
        }
    }

    @Test("Health route is available")
    func healthRoute() async throws {
        try await withApp { app in
            try await app.testing().test(.GET, "health", afterResponse: { response async in
                #expect(response.status == .ok)
            })
        }
    }

    @Test("User public response never exposes the password hash")
    func publicUserShape() async throws {
        let user = User(email: "test@example.com", passwordHash: "not-returned")
        let response = user.toPublic()
        #expect(response.email == "test@example.com")
        #expect(response.onboardingVersion == nil)
    }

    @Test("Account directory exposes usage and active store purchases to admins")
    func accountDirectoryUsage() async throws {
        try await withApp(revertMigrations: false) { app in
            let password = "correct-horse-battery-staple"
            let hash = try Bcrypt.hash(password)
            let admin = User(email: "directory-admin-\(UUID().uuidString.lowercased())@example.com", passwordHash: hash)
            admin.role = "admin"
            admin.emailVerifiedAt = Date()
            try await admin.save(on: app.db)
            let member = User(email: "directory-member-\(UUID().uuidString.lowercased())@example.com", passwordHash: hash)
            member.emailVerifiedAt = Date()
            member.birthdayMonth = 2
            member.birthdayDay = 29
            member.birthdayYear = 2000
            try await member.save(on: app.db)

            let playBuyer = User(email: "directory-play-\(UUID().uuidString.lowercased())@example.com", passwordHash: hash)
            try await playBuyer.save(on: app.db)
            try await AppleProPurchase(userID: member.requireID(), originalTransactionID: UUID().uuidString,
                signedAt: Date(), active: true, storeEnvironment: "Production").save(on: app.db)
            try await AppleProPurchase(userID: admin.requireID(), originalTransactionID: UUID().uuidString,
                signedAt: Date(), active: true, storeEnvironment: "Sandbox").save(on: app.db)
            try await AppleProPurchase(userID: admin.requireID(), originalTransactionID: UUID().uuidString,
                signedAt: Date(), active: false, storeEnvironment: "Production").save(on: app.db)
            try await GooglePlayProPurchase(userID: playBuyer.requireID(), purchaseToken: UUID().uuidString,
                productID: "hushful_pro_lifetime", orderID: nil, purchasedAt: Date(), active: true, acknowledged: true).save(on: app.db)

            let first = Wishlist(ownerUserId: try member.requireID(), title: "First")
            let second = Wishlist(ownerUserId: try member.requireID(), title: "Second")
            try await first.save(on: app.db)
            try await second.save(on: app.db)
            let item = WishlistItem(wishlistId: try first.requireID(), title: "One item")
            try await item.save(on: app.db)
            for list in [first, second] {
                try await WishlistItemMembership(itemID: item.requireID(), wishlistID: list.requireID()).save(on: app.db)
            }

            func authorization(for user: User) async throws -> String {
                let response = try await app.testing().sendRequest(.POST, "v1/auth/login", beforeRequest: { request in
                    try request.content.encode(LoginRequest(email: user.email, password: password, totpCode: nil), as: .json)
                })
                #expect(response.status == .ok)
                return "Bearer \(try response.content.decode(TokenResponse.self).accessToken)"
            }

            let memberAuthorization = try await authorization(for: member)
            let legacyLists = try await app.testing().sendRequest(.GET, "v1/wishlists", headers: [
                "Authorization": memberAuthorization,
                "User-Agent": "Hushful%20Mac/2 CFNetwork/1568.200.51 Darwin/24.1.0"
            ])
            #expect(legacyLists.status == .ok)
            let legacyAccount = try #require(try await User.find(member.requireID(), on: app.db))
            #expect(legacyAccount.lastAppBuild == "2")
            #expect(legacyAccount.lastAppVersion == nil)
            let lists = try await app.testing().sendRequest(.GET, "v1/wishlists", headers: [
                "Authorization": memberAuthorization, "X-Hushful-App-Version": "1.7.2"
            ])
            #expect(lists.status == .ok)
            let me = try await app.testing().sendRequest(.GET, "v1/me", headers: [
                "Authorization": memberAuthorization, "X-Hushful-App-Version": "invalid"
            ])
            #expect(me.status == .ok)
            #expect(!me.body.string.contains("lastAppVersion"))
            let denied = try await app.testing().sendRequest(.GET, "v1/metrics/accounts", headers: [
                "Authorization": memberAuthorization
            ])
            #expect(denied.status == .forbidden)
            let directory = try await app.testing().sendRequest(.GET, "v1/metrics/accounts", headers: [
                "Authorization": try await authorization(for: admin)
            ])
            #expect(directory.status == .ok)
            let accounts = try directory.content.decode([WebMetricsController.AccountDirectoryEntry].self)
            let entry = try #require(accounts.first { $0.id == member.id })
            #expect(entry.birthdayYear == 2000 && entry.birthdayMonth == 2 && entry.birthdayDay == 29)
            #expect(entry.lastAppVersion == "1.7.2")
            #expect(entry.lastAppBuild == "2")
            #expect(entry.listItemCount == 1)
            #expect(entry.hasActiveProPurchase)
            #expect(accounts.first { $0.id == playBuyer.id }?.hasActiveProPurchase == true)
            #expect(accounts.first { $0.id == admin.id }?.hasActiveProPurchase == false)
            #expect(accounts.first { $0.id == admin.id }?.listItemCount == 0)
            #expect(!me.body.string.contains("birthdayYear"))
            #expect(accounts.first { $0.id == playBuyer.id }?.birthdayYear == nil)
            try await member.delete(on: app.db)
            try await playBuyer.delete(on: app.db)
            try await admin.delete(on: app.db)
        }
    }

    @Test("Dismissing a report leaves the reported account and content untouched")
    func dismissReportOnlyResolvesTheReport() async throws {
        try await withApp { app in
            let admin = User(
                email: "moderator@example.com",
                passwordHash: try Bcrypt.hash("correct-horse-battery-staple")
            )
            admin.role = "admin"
            admin.emailVerifiedAt = Date()
            try await admin.save(on: app.db)
            let adminID = try admin.requireID()

            let reportedUser = User(
                email: "reported@example.com",
                passwordHash: try Bcrypt.hash("correct-horse-battery-staple")
            )
            try await reportedUser.save(on: app.db)
            let reportedUserID = try reportedUser.requireID()

            let wishlist = Wishlist(
                ownerUserId: reportedUserID,
                title: "Keep this list"
            )
            try await wishlist.save(on: app.db)
            let wishlistID = try wishlist.requireID()

            let report = UserReport(
                reporterID: adminID,
                reportedID: reportedUserID,
                reason: "other",
                details: "This report should be dismissed.",
                targetType: "wishlist",
                targetID: wishlistID
            )
            try await report.save(on: app.db)
            let reportID = try report.requireID()

            let loginResponse = try await app.testing().sendRequest(
                .POST,
                "v1/auth/login",
                beforeRequest: { request in
                    try request.content.encode(
                        LoginRequest(
                            email: admin.email,
                            password: "correct-horse-battery-staple",
                            totpCode: nil
                        ),
                        as: .json
                    )
                }
            )
            #expect(loginResponse.status == .ok)
            let token = try loginResponse.content.decode(TokenResponse.self).accessToken

            let dismissalResponse = try await app.testing().sendRequest(
                .POST,
                "v1/admin/reports/\(reportID)/dismiss",
                headers: ["Authorization": "Bearer \(token)"]
            )
            #expect(dismissalResponse.status == .noContent)

            guard let dismissedReport = try await UserReport.find(reportID, on: app.db) else {
                Issue.record("Dismissed report was not found.")
                return
            }
            #expect(dismissedReport.status == "dismissed")
            #expect(dismissedReport.resolvedAt != nil)
            #expect(dismissedReport.$moderator.id == adminID)

            let refreshedReportedUser = try await User.find(reportedUserID, on: app.db)
            #expect(refreshedReportedUser?.suspendedAt == nil)
            let survivingWishlist = try await Wishlist.find(wishlistID, on: app.db)
            #expect(survivingWishlist != nil)
        }
    }

    @Test("Manual Pro grants can be revoked and granted again")
    func manualProGrantHistory() async throws {
        try await withApp { app in
            let admin = User(
                email: "pro-admin@example.com",
                passwordHash: try Bcrypt.hash("correct-horse-battery-staple")
            )
            admin.role = "admin"
            admin.emailVerifiedAt = Date()
            try await admin.save(on: app.db)

            let user = User(
                email: "pro-review-account@example.com",
                passwordHash: try Bcrypt.hash("correct-horse-battery-staple")
            )
            user.emailVerifiedAt = Date()
            try await user.save(on: app.db)
            let userID = try user.requireID()

            let loginResponse = try await app.testing().sendRequest(
                .POST,
                "v1/auth/login",
                beforeRequest: { request in
                    try request.content.encode(
                        LoginRequest(
                            email: admin.email,
                            password: "correct-horse-battery-staple",
                            totpCode: nil
                        ),
                        as: .json
                    )
                }
            )
            #expect(loginResponse.status == .ok)
            let token = try loginResponse.content.decode(TokenResponse.self).accessToken
            let headers: HTTPHeaders = ["Authorization": "Bearer \(token)"]

            let firstGrantResponse = try await app.testing().sendRequest(
                .POST,
                "v1/admin/pro/grants",
                headers: headers,
                beforeRequest: { request in
                    try request.content.encode(
                        AdminProController.GrantRequest(
                            userID: userID,
                            reason: "App Review Pro test grant"
                        ),
                        as: .json
                    )
                }
            )
            #expect(firstGrantResponse.status == .ok)
            let firstGrant = try firstGrantResponse.content.decode(AdminProController.GrantResponse.self)

            let revokeResponse = try await app.testing().sendRequest(
                .POST,
                "v1/admin/pro/grants/\(firstGrant.id)/revoke",
                headers: headers
            )
            #expect(revokeResponse.status == .ok)
            let revokedGrant = try revokeResponse.content.decode(AdminProController.GrantResponse.self)
            #expect(!revokedGrant.active)
            let revokedUser = try await User.find(userID, on: app.db)
            #expect(revokedUser?.hasLifetimePro == false)

            let secondGrantResponse = try await app.testing().sendRequest(
                .POST,
                "v1/admin/pro/grants",
                headers: headers,
                beforeRequest: { request in
                    try request.content.encode(
                        AdminProController.GrantRequest(
                            userID: userID,
                            reason: "App Review Pro test grant again"
                        ),
                        as: .json
                    )
                }
            )
            #expect(secondGrantResponse.status == .ok)
            let secondGrant = try secondGrantResponse.content.decode(AdminProController.GrantResponse.self)
            #expect(secondGrant.active)
            #expect(secondGrant.id != firstGrant.id)
            let regrantedUser = try await User.find(userID, on: app.db)
            #expect(regrantedUser?.hasLifetimePro == true)

            let grants = try await AdminProGrant.query(on: app.db)
                .filter(\.$user.$id == userID)
                .all()
            #expect(grants.count == 2)
            #expect(grants.filter { $0.active }.count == 1)
        }
    }
}
