import Fluent
import FluentPostgresDriver
import JWT
import Vapor

public func configure(_ app: Application) async throws {

    // Browser clients authenticate with bearer/viewer tokens rather than cookies,
    // so the API can safely accept requests from the Hushful web app's origin.
    let corsConfiguration = CORSMiddleware.Configuration(
        allowedOrigin: .all,
        allowedMethods: [.GET, .POST, .PUT, .PATCH, .DELETE, .OPTIONS],
        allowedHeaders: [
            .accept,
            .authorization,
            .contentType,
            .origin,
            .xRequestedWith,
            HTTPHeaders.Name("X-Viewer-Token")
        ]
    )
    app.middleware.use(CORSMiddleware(configuration: corsConfiguration), at: .beginning)
    app.middleware.use(SecurityHeadersMiddleware(), at: .beginning)

    // MARK: Database

    if let databaseURL = Environment.get("DATABASE_URL"), !databaseURL.isEmpty {
        var configuration = try SQLPostgresConfiguration(url: databaseURL)

        // Railway's private network uses an internal hostname whose certificate
        // is not trusted by the container. Keep verified TLS for every external
        // database URL, but use Railway's isolated network transport internally.
        if URLComponents(string: databaseURL)?.host?.hasSuffix(".railway.internal") == true {
            configuration.coreConfiguration.tls = .disable
        }

        app.databases.use(.postgres(configuration: configuration), as: .psql)
    } else {
        let hostname = Environment.get("DATABASE_HOST")
            ?? Environment.get("PGHOST")
            ?? "localhost"
        let port = (Environment.get("DATABASE_PORT") ?? Environment.get("PGPORT"))
            .flatMap(Int.init) ?? SQLPostgresConfiguration.ianaPortNumber
        let username = Environment.get("DATABASE_USERNAME")
            ?? Environment.get("PGUSER")
            ?? "wishlist"
        let password = Environment.get("DATABASE_PASSWORD")
            ?? Environment.get("PGPASSWORD")
            ?? "wishlist"
        let database = Environment.get("DATABASE_NAME")
            ?? Environment.get("PGDATABASE")
            ?? "wishlist_dev"

        if app.environment == .production && hostname == "localhost" {
            app.logger.critical("DATABASE_URL, DATABASE_HOST, or PGHOST must be set in production.")
            throw Abort(.internalServerError, reason: "Server database is not configured.")
        }

        let configuration = SQLPostgresConfiguration(
            hostname: hostname,
            port: port,
            username: username,
            password: password,
            database: database,
            tls: .disable
        )
        app.databases.use(.postgres(configuration: configuration), as: .psql)
    }

    let secret: String
    if let configuredSecret = Environment.get("JWT_SECRET"), !configuredSecret.isEmpty {
        secret = configuredSecret
    } else if app.environment == .production {
        app.logger.critical("JWT_SECRET must be set in production.")
        throw Abort(.internalServerError, reason: "Server authentication is not configured.")
    } else {
        secret = "dev-only-change-me"
    }
    let key = HMACKey(from: secret)
    await app.jwt.keys.add(hmac: key, digestAlgorithm: .sha256)

    // Native Sign in with Apple identity tokens are signed by Apple and must
    // name this App ID in their audience claim. The JWT package fetches and
    // caches Apple's published signing keys when each token is verified.
    let configuredAppleClientID = Environment.get("APPLE_SIGN_IN_CLIENT_ID")?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    app.jwt.apple.applicationIdentifier = configuredAppleClientID?.isEmpty == false
        ? configuredAppleClientID
        : "com.bausch.hushful"

    app.migrations.add(CreateUser())
    app.migrations.add(AddDisplayNameToUser())
    app.migrations.add(AddUserDisplayNameSearch())
    app.migrations.add(AddSocialProfileFields())
    app.migrations.add(CreateWishlist())
    app.migrations.add(CreateWishlistItem())
    app.migrations.add(CreateWishlistShareLink())
    app.migrations.add(CreateWishlistViewer())
    app.migrations.add(CreateItemViewerState())
    app.migrations.add(AddItemQuantities())
    app.migrations.add(CreatePasswordResetToken())
    app.migrations.add(CreateAuthIdentity())
    app.migrations.add(CreateAppleSignInNonce())
    app.migrations.add(CreateSocialFeatures())
    app.migrations.add(AddUserAvatar())
    app.migrations.add(CreateActivityNotifications())
    app.migrations.add(AddFeedbackActivityDestination())
    app.migrations.add(AddSafetyReportActivityDestination())
    app.migrations.add(AddListAndItemCurrencies())
    app.migrations.add(AddActivityItemID())
    app.migrations.add(AddWishlistVisibility())
    app.migrations.add(MakeWishlistsPrivateByDefault())
    app.migrations.add(CreatePublicWishlistAccess())
    app.migrations.add(CreateUserPins())
    app.migrations.add(AddWishlistOrdering())
    // WishlistItemMemberships seeds WishlistItem models, so the item_type and
    // contribution_goal columns must exist before that migration queries items.
    app.migrations.add(AddCashFunds())
    app.migrations.add(CreateWishlistItemMemberships())
    app.migrations.add(CreateWishlistCollaborators())
    app.migrations.add(AddSharedListNotifications())
    app.migrations.add(AddItemSales())
    app.migrations.add(AddRecipientSales())
    app.migrations.add(AddItemInventory())
    app.migrations.add(AddSaleRemindersAndListPurpose())
    app.migrations.add(CreateWishlistItemImages())
    app.migrations.add(CreateWebMetrics())
    app.migrations.add(AddWishlistProFeatures())
    app.migrations.add(GrandfatherExistingUsersIntoPro())
    app.migrations.add(RevokeGrandfatheredProForPurchaseTesting())
    app.migrations.add(AddWishlistProductivityTools())
    app.migrations.add(CreatePushDevices())
    app.migrations.add(AddPushDevicePlatform())
    app.migrations.add(CreateRecurringOccasions())
    app.migrations.add(AddRecurringOccasionPerson())
    app.migrations.add(AddPrivacyOnboardingToUser())
    app.migrations.add(CreateWishlistDiscussionComments())
    app.migrations.add(CreateUserFeedback())
    app.migrations.add(AddShareNameToUserFeedback())
    app.migrations.add(AddPurchaseEvidenceToUserFeedback())
    app.migrations.add(AddPurchaseMetadataToUserFeedback())
    app.migrations.add(CreateAppleProPurchases())
    app.migrations.add(AddAppleProPurchaseEnvironment())
    app.migrations.add(CreateGooglePlayProPurchases())
    app.migrations.add(AddEmailVerification())
    app.migrations.add(CreateAuthRateLimitEvents())
    app.migrations.add(CreateUserReports())
    app.migrations.add(AddOnboardingState())
    app.migrations.add(AddBirthdayToUser())
    app.migrations.add(AddBirthdaySetupState())
    app.migrations.add(CreateProfileDetails())
    app.migrations.add(CreateProfileAttributeAudiences())
    app.migrations.add(AddAgeSafetyFields())
    app.migrations.add(AddBirthdayYearToUser())
    app.migrations.add(NormalizeBirthdaySetupState())
    app.migrations.add(AddExplicitMatureContentControls())
    app.migrations.add(AddAgeRestrictedListVisibilityPreference())
    app.migrations.add(AddAdultConfirmationToWishlistViewer())
    app.migrations.add(AddAuthenticationVersion())
    app.migrations.add(AddContentTargetsToUserReports())
    app.migrations.add(AddSafetyModerationFields())
    app.migrations.add(AddAdminSecurityControls())
    app.migrations.add(AddAdminTOTP())
    app.migrations.add(AddAgeEligibilityConfirmation())
    app.migrations.add(BackfillShareLinkExpiry())
    app.migrations.add(CreateAdminProGrants())
    app.migrations.add(RepairAdminProGrantUniqueness())
    app.migrations.add(AddFeedbackThreadFields())
    app.migrations.add(CreateUserFeedbackReplies())
    app.migrations.add(CreatePlanningMetadata())
    app.migrations.add(CreatePersonalGifts())
    app.migrations.add(CreateHushfulSwaps())
    app.migrations.add(AddSwapWishlists())
    app.migrations.add(AddClaimPriceSnapshot())

    // The first run happens shortly after startup, then once per day. This is
    // intentionally a service rather than a migration so newly abandoned
    // registrations are cleaned up continuously.
    UnverifiedAccountCleanupService.schedule(on: app)
    SaleReminderService.schedule(on: app)
    SwapReminderService.schedule(on: app)

    app.migrations.add(CreateUsageEvents())
    app.migrations.add(AddUsageLocationDetails())
    app.lifecycle.use(UsageRetentionLifecycle())

    app.migrations.add(CreateAnnouncements())
    app.migrations.add(AddAnnouncementDismissals())
    app.migrations.add(AddAnnouncementAudience())
    app.migrations.add(AddAnnouncementPushBody())
    app.migrations.add(AddAnnouncementReadState())
    app.migrations.add(AddLastAppVersion())
    app.migrations.add(AddLastAppBuild())
    app.migrations.add(CreateGiftBudgets())
    app.migrations.add(AddTrialDates())
    app.migrations.add(AddAnnouncementReactions())
    app.migrations.add(CreateFAQ())
    app.migrations.add(AddTrackedOffer())
    AnnouncementService.schedule(on: app)

    // MARK: Routes
    try routes(app)
    try usageAnalyticsRoutes(app)
}
