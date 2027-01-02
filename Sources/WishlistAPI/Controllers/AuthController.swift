//
//  AuthController.swift
//  WishlistAPI
//
//  Created by Tim Bausch on 2/23/26.
//

import Vapor
import Fluent
import JWT
import JWTKit
import SQLKit

struct RegisterRequest: Content {
    let email: String
    let password: String
    let displayName: String?
    /// Honeypot field for low-effort automated registrations. Real clients
    /// leave it empty; a filled value is rejected before account creation.
    let website: String?
    let acceptedTermsVersion: String?
    /// Required before a new account is created. Birthday collection happens
    /// later during onboarding for age-band and mature-content controls.
    let ageConfirmed: Bool?
}

struct LoginRequest: Content {
    let email: String
    let password: String
    let totpCode: String?
}

struct ForgotPasswordRequest: Content {
    let email: String
}

struct ResendEmailVerificationRequest: Content {
    let email: String
}

struct ResetPasswordRequest: Content {
    let token: String
    let password: String
}

struct GoogleLoginRequest: Content {
    let displayName: String?
    let idToken: String
    let acceptedTermsVersion: String?
    let ageConfirmed: Bool?
    let totpCode: String?
}

struct AppleSignInNonceResponse: Content {
    let nonce: String
}

struct AppleLoginRequest: Content {
    let identityToken: String
    /// The original server-issued value passed to `ASAuthorizationAppleIDRequest.nonce`.
    let nonce: String
    /// Apple only supplies this on an initial authorization. It is user-entered
    /// profile data, not a signed identity-token claim.
    let fullName: String?
    let acceptedTermsVersion: String?
    let ageConfirmed: Bool?
    let totpCode: String?
}

enum AppleSignInValidation {
    static let currentTermsVersion = "2026-09-10"
    static func requireRegistrationConsent(termsVersion: String?, ageConfirmed: Bool?) throws {
        guard termsVersion == currentTermsVersion, ageConfirmed == true else {
            throw Abort(.preconditionRequired, reason: "Apple account registration requires terms and age confirmation.")
        }
    }

    static func isValidNonce(_ nonce: String) -> Bool {
        nonce.count >= 32 && nonce.count <= 128
    }

    static func matchesTokenNonce(_ nonce: String, tokenNonce: String?) -> Bool {
        isValidNonce(nonce) && tokenNonce == nonce
    }

    static func verifiedEmail(from profile: AppleIdentityToken) -> String? {
        guard profile.emailVerified?.value == true,
              let email = profile.email?.trimmingCharacters(in: .whitespacesAndNewlines),
              email.contains("@")
        else { return nil }
        return email.lowercased()
    }
}

private struct GoogleTokenInfo: Decodable {
    let iss: String?
    let aud: String
    let sub: String
    let email: String
    let email_verified: GoogleBoolean?
    let name: String?
}

// Google has returned this tokeninfo field as both a JSON string (for example,
// "true") and a JSON boolean over time. Keep the verifier compatible with
// either representation so a provider response-format change cannot break
// sign-in after the app has already obtained a valid ID token.
private enum GoogleBoolean: Decodable {
    case value(Bool)

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .value(value)
        } else if let value = try? container.decode(String.self),
                  let parsed = Bool(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
            self = .value(parsed)
        } else {
            throw DecodingError.typeMismatch(
                GoogleBoolean.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Expected a Google boolean or string boolean.")
            )
        }
    }

    var isTrue: Bool {
        if case .value(let value) = self { return value }
        return false
    }
}

struct PasswordResetMessage: Content {
    let message: String
}

struct EmailVerificationPendingResponse: Content {
    let email: String
    let verificationRequired: Bool
}

struct EmailVerificationMessage: Content {
    let message: String
}

struct VerifyEmailRequest: Content {
    let token: String
}

private struct ResendEmailRequest: Content {
    let from: String
    let to: [String]
    let subject: String
    let html: String
}

struct TokenResponse: Content {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int
}

struct AuthController: RouteCollection {
    private static let accessTokenTTLSeconds: Int = 60 * 60 * 24 * 30 // 30 days
    private static let currentTermsVersion = AppleSignInValidation.currentTermsVersion
    private static let appleNonceTTL: TimeInterval = 10 * 60

    func boot(routes: any RoutesBuilder) throws {
        let auth = routes.grouped("auth")
        auth.post("register", use: register)
        auth.post("login", use: login)
        auth.post("verify-email", use: verifyEmail)
        auth.post("resend-verification", use: resendEmailVerification)
        auth.post("forgot-password", use: forgotPassword)
        auth.post("reset-password", use: resetPassword)
        auth.post("google", use: googleLogin)
        auth.post("apple", "nonce", use: appleNonce)
        auth.post("apple", use: appleLogin)
        auth.post("apple", "web", use: appleWebLogin)
    }

    func register(req: Request) async throws -> EmailVerificationPendingResponse {
        let body = try req.content.decode(RegisterRequest.self)
        guard body.website?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else {
            throw Abort(.badRequest, reason: "Unable to create account.")
        }
        let email = body.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let displayName = try requiredDisplayName(body.displayName)

        guard body.acceptedTermsVersion == Self.currentTermsVersion else {
            throw Abort(.badRequest, reason: "Accept the Terms of Use and Privacy Policy to create an account.")
        }
        guard body.ageConfirmed == true else {
            throw Abort(.badRequest, reason: "You must confirm that you are at least 13 years old to create a Hushful account.")
        }

        let clientKey = AuthRateLimitService.clientKey(req)
        // This broad request limit protects the lookup below. A stricter,
        // account-creation-only budget is applied only once we know this is a
        // genuinely new user, so normal verification retries are unaffected.
        try await AuthRateLimitService.enforce(req, scope: "register-ip:\(clientKey)", limit: 30, window: 15 * 60)
        try await AuthRateLimitService.enforce(req, scope: "register-email:\(email)", limit: 5, window: 60 * 60)

        guard email.contains("@"), body.password.count >= 8 else {
            throw Abort(.badRequest, reason: "Invalid email or password too short (min 8).")
        }

        let existing = try await User.query(on: req.db)
            .filter(\.$email == email)
            .first()

        if let existing {
            // Treat a repeat submission of an unfinished registration as a
            // resend, but only after proving the user still knows the password
            // chosen for that account. This avoids a confusing 409 if the first
            // verification email was missed.
            guard existing.emailVerifiedAt == nil,
                  try Bcrypt.verify(body.password, created: existing.passwordHash),
                  let userID = existing.id
            else {
                throw Abort(.conflict, reason: "Email already registered. Sign in instead, or request a verification link if you still need one.")
            }

            let recentCount = try await EmailVerificationToken.query(on: req.db)
                .filter(\.$user.$id == userID)
                .filter(\.$createdAt > Date().addingTimeInterval(-15 * 60))
                .count()
            if recentCount < 3 {
                do {
                    try await createAndSendEmailVerification(for: existing, req: req)
                } catch {
                    req.logger.error("Unable to resend email verification during registration: \(error)")
                }
            }
            return EmailVerificationPendingResponse(email: email, verificationRequired: true)
        }

        try await AuthRateLimitService.enforceNewAccountCreation(req)

        let hash = try Bcrypt.hash(body.password)
        let user = User(
            email: email,
            passwordHash: hash,
            displayName: displayName
        )
        user.termsAcceptedAt = Date()
        user.termsVersion = Self.currentTermsVersion
        user.ageConfirmedAt = Date()
        try await user.save(on: req.db)
        do {
            try await createAndSendEmailVerification(for: user, req: req)
        } catch {
            // Do not leave behind an account that cannot be signed into when the
            // email provider itself is unavailable during registration.
            try? await user.delete(on: req.db)
            throw error
        }

        await AccountRegistrationNotificationService.notify(user: user, req: req)
        return EmailVerificationPendingResponse(email: email, verificationRequired: true)
    }

    func login(req: Request) async throws -> TokenResponse {
        let body = try req.content.decode(LoginRequest.self)
        let email = body.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try await AuthRateLimitService.enforce(req, scope: "login-ip:\(AuthRateLimitService.clientKey(req))", limit: 30, window: 15 * 60)
        try await AuthRateLimitService.enforce(req, scope: "login-email:\(email)", limit: 12, window: 15 * 60)

        guard let user = try await User.query(on: req.db)
            .filter(\.$email == email)
            .first()
        else {
            throw Abort(.unauthorized, reason: "Invalid credentials.")
        }

        guard try Bcrypt.verify(body.password, created: user.passwordHash) else {
            throw Abort(.unauthorized, reason: "Invalid credentials.")
        }

        guard user.emailVerifiedAt != nil else {
            throw Abort(.forbidden, reason: "Verify your email before signing in. You can request another verification link from the sign-in screen.")
        }

        let usedAdminMFA: Bool
        if user.adminTOTPEnabled && AdminAccessService.isAdmin(user) {
            guard let code = body.totpCode,
                  TOTPService.isValid(code: code, secret: user.adminTOTPSecret ?? "") || TOTPService.consumeRecoveryCode(code, from: user)
            else {
                throw Abort(.unauthorized, reason: "Admin verification required. Enter your authenticator code or a recovery code.")
            }
            usedAdminMFA = true
            try await user.save(on: req.db)
        } else {
            usedAdminMFA = false
        }

        return try await tokenResponse(for: user, req: req, adminMFA: usedAdminMFA)
    }

    func verifyEmail(req: Request) async throws -> TokenResponse {
        try await AuthRateLimitService.enforce(req, scope: "verify-ip:\(AuthRateLimitService.clientKey(req))", limit: 20, window: 15 * 60)
        let body = try req.content.decode(VerifyEmailRequest.self)
        let parts = body.token.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              let tokenID = UUID(uuidString: parts[0]),
              let verification = try await EmailVerificationToken.find(tokenID, on: req.db),
              verification.usedAt == nil,
              verification.expiresAt > Date(),
              try Bcrypt.verify(parts[1], created: verification.tokenHash)
        else {
            throw Abort(.badRequest, reason: "This verification link is invalid or has expired.")
        }

        let user = try await verification.$user.get(on: req.db)
        user.emailVerifiedAt = Date()
        try await user.save(on: req.db)
        verification.usedAt = Date()
        try await verification.save(on: req.db)

        return try await tokenResponse(for: user, req: req)
    }

    func resendEmailVerification(req: Request) async throws -> EmailVerificationMessage {
        try await AuthRateLimitService.enforce(req, scope: "resend-verification-ip:\(AuthRateLimitService.clientKey(req))", limit: 10, window: 15 * 60)
        let body = try req.content.decode(ResendEmailVerificationRequest.self)
        let email = body.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let genericMessage = "If that account still needs verification, a link is on its way."

        guard let user = try await User.query(on: req.db)
            .filter(\.$email == email)
            .first(),
              user.emailVerifiedAt == nil,
              let userID = user.id
        else {
            return EmailVerificationMessage(message: genericMessage)
        }

        let recentCount = try await EmailVerificationToken.query(on: req.db)
            .filter(\.$user.$id == userID)
            .filter(\.$createdAt > Date().addingTimeInterval(-15 * 60))
            .count()
        guard recentCount < 3 else {
            return EmailVerificationMessage(message: genericMessage)
        }

        do {
            try await createAndSendEmailVerification(for: user, req: req)
        } catch {
            // This endpoint deliberately remains non-enumerating. The user can
            // safely try again later without learning whether an email exists.
            req.logger.error("Unable to resend email verification: \(error)")
        }
        return EmailVerificationMessage(message: genericMessage)
    }

    func forgotPassword(req: Request) async throws -> PasswordResetMessage {
        try await AuthRateLimitService.enforce(req, scope: "forgot-password-ip:\(AuthRateLimitService.clientKey(req))", limit: 10, window: 15 * 60)
        let body = try req.content.decode(ForgotPasswordRequest.self)
        let email = body.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let genericMessage = "If an account exists for that email, a password reset link is on its way."

        guard let user = try await User.query(on: req.db)
            .filter(\.$email == email)
            .first(),
              let userID = user.id
        else {
            return PasswordResetMessage(message: genericMessage)
        }

        let recentCount = try await PasswordResetToken.query(on: req.db)
            .filter(\.$user.$id == userID)
            .filter(\.$createdAt > Date().addingTimeInterval(-15 * 60))
            .count()
        guard recentCount < 3 else {
            return PasswordResetMessage(message: genericMessage)
        }

        var generator = SystemRandomNumberGenerator()
        let secret = (0..<32).map { _ in
            String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
        }.joined()
        let reset = PasswordResetToken(
            userID: userID,
            tokenHash: try Bcrypt.hash(secret),
            expiresAt: Date().addingTimeInterval(30 * 60)
        )
        try await reset.save(on: req.db)
        guard let resetID = reset.id else {
            throw Abort(.internalServerError, reason: "Unable to create password reset request.")
        }

        do {
            try await sendPasswordResetEmail(to: user.email, token: "\(resetID.uuidString).\(secret)", req: req)
        } catch {
            req.logger.error("Unable to send password reset email: \(error)")
            try? await reset.delete(on: req.db)
        }

        return PasswordResetMessage(message: genericMessage)
    }

    func resetPassword(req: Request) async throws -> PasswordResetMessage {
        try await AuthRateLimitService.enforce(req, scope: "reset-password-ip:\(AuthRateLimitService.clientKey(req))", limit: 10, window: 15 * 60)
        let body = try req.content.decode(ResetPasswordRequest.self)
        guard body.password.count >= 8 else {
            throw Abort(.badRequest, reason: "Password must be at least 8 characters.")
        }

        let parts = body.token.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              let tokenID = UUID(uuidString: parts[0]),
              let reset = try await PasswordResetToken.find(tokenID, on: req.db),
              reset.usedAt == nil,
              reset.expiresAt > Date(),
              try Bcrypt.verify(parts[1], created: reset.tokenHash)
        else {
            throw Abort(.badRequest, reason: "This reset link is invalid or has expired.")
        }

        let user = try await reset.$user.get(on: req.db)
        try await req.db.transaction { database in
            user.passwordHash = try Bcrypt.hash(body.password)
            user.authenticationVersion += 1
            try await user.save(on: database)
            try await PasswordResetToken.query(on: database)
                .filter(\.$user.$id == user.requireID())
                .filter(\.$usedAt == nil)
                .set(\.$usedAt, to: Date())
                .update()
        }

        return PasswordResetMessage(message: "Your password has been updated. You can now sign in.")
    }

    func googleLogin(req: Request) async throws -> TokenResponse {
        let body = try req.content.decode(GoogleLoginRequest.self)
        guard !body.idToken.isEmpty else {
            throw Abort(.badRequest, reason: "Missing Google identity token.")
        }
        // Limits repeated token-verification calls without affecting normal
        // returning-user sign-ins. New-account creation receives the stricter
        // budget below once this identity has been verified.
        try await AuthRateLimitService.enforce(
            req,
            scope: "google-ip:\(AuthRateLimitService.clientKey(req))",
            limit: 30,
            window: 15 * 60
        )

        let tokenInfoResponse = try await req.client.get(
            URI(string: "https://oauth2.googleapis.com/tokeninfo?id_token=\(body.idToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")")
        )
        guard tokenInfoResponse.status == .ok else {
            throw Abort(.unauthorized, reason: "Google sign-in could not be verified.")
        }
        let profile = try tokenInfoResponse.content.decode(GoogleTokenInfo.self)
        let allowedAudiences = [
            Environment.get("GOOGLE_WEB_CLIENT_ID"),
            Environment.get("GOOGLE_IOS_CLIENT_ID")
        ].compactMap { $0?.isEmpty == false ? $0 : nil }
        guard !allowedAudiences.isEmpty else {
            throw Abort(.internalServerError, reason: "Google sign-in is not configured.")
        }
        guard allowedAudiences.contains(profile.aud),
              profile.email_verified?.isTrue == true,
              profile.iss == "accounts.google.com" || profile.iss == "https://accounts.google.com"
        else {
            throw Abort(.unauthorized, reason: "Google sign-in could not be verified.")
        }

        let email = profile.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let user: User
        if let identity = try await AuthIdentity.query(on: req.db)
            .filter(\.$provider == "google")
            .filter(\.$providerSubject == profile.sub)
            .with(\.$user)
            .first() {
            user = identity.user
        } else {
            if let existingUser = try await User.query(on: req.db)
                .filter(\.$email == email)
                .first() {
                user = existingUser
            } else {
                guard body.acceptedTermsVersion == Self.currentTermsVersion else {
                    throw Abort(.badRequest, reason: "Accept the Terms of Use and Privacy Policy to create an account.")
                }
                guard body.ageConfirmed == true else {
                    throw Abort(.badRequest, reason: "You must confirm that you are at least 13 years old to create a Hushful account.")
                }
                // Existing Google users are never subject to the new-account
                // budget. This protects only the point at which a verified
                // Google identity becomes a new Hushful account.
                try await AuthRateLimitService.enforceNewAccountCreation(req)
                var generator = SystemRandomNumberGenerator()
                let randomPassword = (0..<32).map { _ in
                    String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
                }.joined()
                user = User(
                    email: email,
                    passwordHash: try Bcrypt.hash(randomPassword),
                    displayName: try requiredDisplayName(body.displayName ?? profile.name)
                )
                user.emailVerifiedAt = Date()
                user.termsAcceptedAt = Date()
                user.termsVersion = Self.currentTermsVersion
                user.ageConfirmedAt = Date()
                try await user.save(on: req.db)
                await AccountRegistrationNotificationService.notify(user: user, req: req)
            }

            let userID = try user.requireID()
            let identity = AuthIdentity(
                userID: userID,
                provider: "google",
                providerSubject: profile.sub
            )
            do {
                try await identity.save(on: req.db)
            } catch {
                // A concurrent login may have linked the same identity first.
                guard let linked = try await AuthIdentity.query(on: req.db)
                    .filter(\.$provider == "google")
                    .filter(\.$providerSubject == profile.sub)
                    .with(\.$user)
                    .first()
                else { throw error }
                if linked.user.emailVerifiedAt == nil {
                    linked.user.emailVerifiedAt = Date()
                    try await linked.user.save(on: req.db)
                }
                let usedAdminMFA = try await verifyAdminMFAIfNeeded(user: linked.user, code: body.totpCode, req: req)
                return try await tokenResponse(for: linked.user, req: req, adminMFA: usedAdminMFA)
            }
        }

        if user.emailVerifiedAt == nil {
            // Google has just asserted this address is verified. Linking that
            // identity may therefore safely complete verification for a legacy
            // password account using the same email.
            user.emailVerifiedAt = Date()
            try await user.save(on: req.db)
        }

        let usedAdminMFA = try await verifyAdminMFAIfNeeded(user: user, code: body.totpCode, req: req)
        return try await tokenResponse(for: user, req: req, adminMFA: usedAdminMFA)
    }

    /// Issues the short-lived challenge that is placed in the native Apple
    /// authorization request. Persisting only a digest avoids turning this
    /// table into a source of replayable credentials.
    func appleNonce(req: Request) async throws -> AppleSignInNonceResponse {
        try await AuthRateLimitService.enforce(
            req,
            scope: "apple-nonce-ip:\(AuthRateLimitService.clientKey(req))",
            limit: 12,
            window: 15 * 60
        )

        let now = Date()
        // The records are useful until their short expiry to reject replays.
        // Clean up expired rows opportunistically without a separate job.
        try await AppleSignInNonce.query(on: req.db)
            .filter(\.$expiresAt < now)
            .delete()

        let nonce = try Tokens.randomURLSafeToken()
        try await AppleSignInNonce(
            nonceHash: Tokens.sha256Hex(nonce),
            expiresAt: now.addingTimeInterval(Self.appleNonceTTL)
        ).save(on: req.db)

        return AppleSignInNonceResponse(nonce: nonce)
    }

    func appleLogin(req: Request) async throws -> TokenResponse {
        try await appleLogin(req: req, applicationIdentifier: nil)
    }

    /// Validates a browser-issued Apple identity token against the web Service
    /// ID. Keeping this separate from the native route means a token minted
    /// for one client cannot be replayed as credentials for the other.
    func appleWebLogin(req: Request) async throws -> TokenResponse {
        guard let serviceID = Environment.get("APPLE_WEB_SIGN_IN_CLIENT_ID")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !serviceID.isEmpty
        else {
            throw Abort(.serviceUnavailable, reason: "Sign in with Apple is not configured for the web yet.")
        }
        return try await appleLogin(req: req, applicationIdentifier: serviceID)
    }

    private func appleLogin(req: Request, applicationIdentifier: String?) async throws -> TokenResponse {
        let body = try req.content.decode(AppleLoginRequest.self)
        guard !body.identityToken.isEmpty, body.identityToken.count <= 12_000,
              AppleSignInValidation.isValidNonce(body.nonce)
        else {
            throw Abort(.badRequest, reason: "Invalid Apple sign-in response.")
        }
        try await AuthRateLimitService.enforce(
            req,
            scope: "apple-ip:\(AuthRateLimitService.clientKey(req))",
            limit: 30,
            window: 15 * 60
        )

        let profile: AppleIdentityToken
        do {
            // Vapor's Apple helper verifies Apple's ES256 signature against its
            // JWKS and validates issuer, this app's configured audience, and
            // expiry before exposing the claims below.
            profile = try await req.jwt.apple.verify(body.identityToken, applicationIdentifier: applicationIdentifier)
        } catch {
            req.logger.notice("Apple identity-token verification failed: \(error)")
            throw Abort(.unauthorized, reason: "Apple sign-in could not be verified.")
        }

        // A signed token is only usable for the server-issued, one-time
        // request that initiated it. This is deliberately checked before the
        // nonce is consumed so a transient malformed provider response does
        // not strand the user with no retry.
        guard AppleSignInValidation.matchesTokenNonce(body.nonce, tokenNonce: profile.nonce) else {
            throw Abort(.unauthorized, reason: "Apple sign-in could not be verified.")
        }

        // Onboarding can retry this credential, but only while its original
        // challenge is unused and unexpired. Final exchanges consume it under lock.
        guard let challenge = try await AppleSignInNonce.query(on: req.db)
            .filter(\.$nonceHash == Tokens.sha256Hex(body.nonce)).first(),
              challenge.usedAt == nil, challenge.expiresAt > Date() else {
            throw Abort(.unauthorized, reason: "This Apple sign-in request has expired. Please try again.")
        }

        let subject = profile.subject.value
        guard !subject.isEmpty, subject.count <= 512 else {
            throw Abort(.unauthorized, reason: "Apple sign-in could not be verified.")
        }

        var user: User
        if let identity = try await AuthIdentity.query(on: req.db)
            .filter(\.$provider == "apple")
            .filter(\.$providerSubject == subject)
            .with(\.$user)
            .first() {
            // The opaque, team-scoped Apple subject is the durable account
            // identifier. Later Apple responses may omit profile information.
            try await consumeAppleNonce(body.nonce, req: req)
            user = identity.user
        } else {
            guard let email = AppleSignInValidation.verifiedEmail(from: profile)
            else {
                // Managed Apple Accounts can omit email. We cannot safely
                // create a Hushful account without one, but an already-linked
                // subject above remains able to sign in without it.
                throw Abort(.unprocessableEntity, reason: "Apple did not share a verified email address. Use another sign-in method or an Apple Account with an email address.")
            }
            if let existingUser = try await User.query(on: req.db)
                .filter(\.$email == email)
                .first() {
                // Only a token whose signature, issuer, audience, expiry,
                // nonce, and verified-email claim have all passed may link to
                // a legacy email/password account. The provider subject is
                // then stored, so future sign-ins do not depend on email.
                try await consumeAppleNonce(body.nonce, req: req)
                user = existingUser
            } else {
                // Keep the one-time challenge available while the native client
                // presents onboarding. No user or identity exists until consent.
                try AppleSignInValidation.requireRegistrationConsent(
                    termsVersion: body.acceptedTermsVersion, ageConfirmed: body.ageConfirmed
                )
                let displayName = try requiredDisplayName(body.fullName)
                try await consumeAppleNonce(body.nonce, req: req)
                try await AuthRateLimitService.enforceNewAccountCreation(req)
                user = User(
                    email: email,
                    passwordHash: try Bcrypt.hash(Tokens.randomURLSafeToken()),
                    displayName: displayName
                )
                user.emailVerifiedAt = Date()
                user.termsAcceptedAt = Date()
                user.termsVersion = Self.currentTermsVersion
                user.ageConfirmedAt = Date()
                do {
                    try await user.save(on: req.db)
                    await AccountRegistrationNotificationService.notify(user: user, req: req)
                } catch {
                    // The unique email constraint arbitrates simultaneous first
                    // sign-ins (including other providers); reuse its winner.
                    guard let existing = try await User.query(on: req.db)
                        .filter(\.$email == email).first() else { throw error }
                    user = existing
                }
            }

            let identity = AuthIdentity(
                userID: try user.requireID(),
                provider: "apple",
                providerSubject: subject
            )
            do {
                try await identity.save(on: req.db)
            } catch {
                // A duplicate request can race while attaching the same Apple
                // subject. Resolve to the already-linked account instead of
                // creating a second identity or granting another session.
                guard let linked = try await AuthIdentity.query(on: req.db)
                    .filter(\.$provider == "apple")
                    .filter(\.$providerSubject == subject)
                    .with(\.$user)
                    .first()
                else { throw error }
                user = linked.user
            }
        }

        if user.emailVerifiedAt == nil {
            // Apple has asserted this address as verified. This can safely
            // complete verification for a linked legacy password account.
            user.emailVerifiedAt = Date()
            try await user.save(on: req.db)
        }

        let usedAdminMFA = try await verifyAdminMFAIfNeeded(user: user, code: body.totpCode, req: req)
        return try await tokenResponse(for: user, req: req, adminMFA: usedAdminMFA)
    }

    private func consumeAppleNonce(_ nonce: String, req: Request) async throws {
        let nonceHash = Tokens.sha256Hex(nonce)
        try await req.db.transaction { database in
            // PostgreSQL row locking serializes two concurrent uses of the
            // same nonce. The second request re-reads `used_at` after the
            // first transaction commits and is rejected below.
            guard let sql = database as? any SQLDatabase else {
                throw Abort(.internalServerError, reason: "Apple sign-in requires PostgreSQL.")
            }
            try await sql.raw("SELECT id FROM apple_sign_in_nonces WHERE nonce_hash = \(bind: nonceHash) FOR UPDATE").run()

            guard let storedNonce = try await AppleSignInNonce.query(on: database)
                .filter(\.$nonceHash == nonceHash)
                .first(),
                  storedNonce.usedAt == nil,
                  storedNonce.expiresAt > Date()
            else {
                throw Abort(.unauthorized, reason: "This Apple sign-in request has expired. Please try again.")
            }

            storedNonce.usedAt = Date()
            try await storedNonce.save(on: database)
        }
    }

    private func verifyAdminMFAIfNeeded(user: User, code: String?, req: Request) async throws -> Bool {
        guard user.adminTOTPEnabled && AdminAccessService.isAdmin(user) else { return false }
        guard let code,
              TOTPService.isValid(code: code, secret: user.adminTOTPSecret ?? "") || TOTPService.consumeRecoveryCode(code, from: user)
        else {
            throw Abort(.unauthorized, reason: "Admin verification required. Enter your authenticator code or a recovery code.")
        }
        try await user.save(on: req.db)
        return true
    }

    private func createAndSendEmailVerification(for user: User, req: Request) async throws {
        let userID = try user.requireID()
        var generator = SystemRandomNumberGenerator()
        let secret = (0..<32).map { _ in
            String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
        }.joined()
        let verification = EmailVerificationToken(
            userID: userID,
            tokenHash: try Bcrypt.hash(secret),
            expiresAt: Date().addingTimeInterval(24 * 60 * 60)
        )
        try await verification.save(on: req.db)
        guard let verificationID = verification.id else {
            throw Abort(.internalServerError, reason: "Unable to create email verification request.")
        }

        do {
            try await sendEmailVerification(
                to: user.email,
                token: "\(verificationID.uuidString).\(secret)",
                req: req
            )
        } catch {
            try? await verification.delete(on: req.db)
            throw error
        }
    }

    private func sendEmailVerification(to email: String, token: String, req: Request) async throws {
        guard let webAppURL = Environment.get("WEB_APP_URL"), !webAppURL.isEmpty else {
            throw Abort(.internalServerError, reason: "Email verification is not configured.")
        }
        let verificationURL = "\(webAppURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/?verifyEmailToken=\(token)"

        guard let apiKey = Environment.get("RESEND_API_KEY"), !apiKey.isEmpty,
              let from = Environment.get("EMAIL_VERIFICATION_FROM_EMAIL") ?? Environment.get("PASSWORD_RESET_FROM_EMAIL"), !from.isEmpty
        else {
            if req.application.environment != .production {
                req.logger.notice("Email verification link for \(email): \(verificationURL)")
                return
            }
            throw Abort(.internalServerError, reason: "Email verification is not configured.")
        }

        let payload = ResendEmailRequest(
            from: from,
            to: [email],
            subject: "Verify your Hushful email",
            html: """
            <div style="font-family:Arial,sans-serif;color:#302b34;line-height:1.6;max-width:560px;margin:auto">
              <h1 style="color:#786a82">Verify your Hushful email</h1>
              <p>Thanks for joining Hushful. Confirm your email to finish creating your account.</p>
              <p><a href="\(verificationURL)" style="display:inline-block;background:#786a82;color:white;text-decoration:none;padding:12px 20px;border-radius:999px">Verify email</a></p>
              <p>This link expires in 24 hours and can only be used once.</p>
              <p>If you didn't create this account, you can safely ignore this email.</p>
            </div>
            """
        )

        let response = try await req.client.post(URI(string: "https://api.resend.com/emails")) { request in
            request.headers.bearerAuthorization = BearerAuthorization(token: apiKey)
            request.headers.contentType = .json
            try request.content.encode(payload)
        }
        guard response.status.code >= 200, response.status.code < 300 else {
            throw Abort(.badGateway, reason: "Email provider rejected the verification email.")
        }
    }

    private func sendPasswordResetEmail(to email: String, token: String, req: Request) async throws {
        guard let apiKey = Environment.get("RESEND_API_KEY"), !apiKey.isEmpty,
              let from = Environment.get("PASSWORD_RESET_FROM_EMAIL"), !from.isEmpty,
              let webAppURL = Environment.get("WEB_APP_URL"), !webAppURL.isEmpty
        else {
            throw Abort(.internalServerError, reason: "Password reset email is not configured.")
        }

        let resetURL = "\(webAppURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/?resetToken=\(token)"
        let payload = ResendEmailRequest(
            from: from,
            to: [email],
            subject: "Reset your Hushful password",
            html: """
            <div style="font-family:Arial,sans-serif;color:#302b34;line-height:1.6;max-width:560px;margin:auto">
              <h1 style="color:#786a82">Reset your Hushful password</h1>
              <p>We received a request to reset your password.</p>
              <p><a href="\(resetURL)" style="display:inline-block;background:#786a82;color:white;text-decoration:none;padding:12px 20px;border-radius:999px">Choose a new password</a></p>
              <p>This link expires in 30 minutes and can only be used once.</p>
              <p>If you didn't request this, you can safely ignore this email.</p>
            </div>
            """
        )

        let response = try await req.client.post(URI(string: "https://api.resend.com/emails")) { request in
            request.headers.bearerAuthorization = BearerAuthorization(token: apiKey)
            request.headers.contentType = .json
            try request.content.encode(payload)
        }
        guard response.status.code >= 200, response.status.code < 300 else {
            throw Abort(.badGateway, reason: "Email provider rejected the reset email.")
        }
    }

    private func tokenResponse(for user: User, req: Request, adminMFA: Bool = false) async throws -> TokenResponse {
        let userID = try user.requireID()
        let exp = ExpirationClaim(value: Date().addingTimeInterval(TimeInterval(Self.accessTokenTTLSeconds)))
        let payload = AccessTokenPayload(sub: .init(value: userID.uuidString), exp: exp, ver: user.authenticationVersion, adminMFA: adminMFA)
        return TokenResponse(
            accessToken: try await req.jwt.sign(payload),
            tokenType: "Bearer",
            expiresIn: Self.accessTokenTTLSeconds
        )
    }
}


func requiredDisplayName(_ value: String?) throws -> String {
    let name = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !name.isEmpty, name.count <= 80,
          name.unicodeScalars.contains(where: { !$0.properties.isDefaultIgnorableCodePoint && !CharacterSet.controlCharacters.contains($0) }) else {
        throw Abort(.badRequest, reason: "Display name must be 1–80 characters.")
    }
    try ContentSafetyService.validate(name, field: "display name")
    return name
}
