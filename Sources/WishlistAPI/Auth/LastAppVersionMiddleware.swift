import Fluent
import Vapor

struct LastAppVersionMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        if let user = request.auth.get(User.self) {
            await recordClientVersion(for: user, request: request)
        }
        return try await next.respond(to: request)
    }

    private func recordClientVersion(for user: User, request: Request) async {
        let version = request.headers.first(name: "X-Hushful-App-Version")
            .flatMap { value in
                value.utf8.count <= 32 && value.wholeMatch(of: /[0-9]+(?:\.[0-9]+){0,2}/) != nil ? value : nil
            }
        // CFNetwork reports the bundle build number, which can repeat across releases.
        let build = request.headers.first(name: .userAgent)
            .flatMap { $0.prefixMatch(of: /Hushful(?:%20Mac)?\/([0-9]{1,10}(?:\.[0-9]{1,10}){0,2}) CFNetwork\//) }
            .map { String($0.output.1) }
        let newVersion = version.flatMap { $0 == user.lastAppVersion ? nil : $0 }
        let newBuild = build.flatMap { $0 == user.lastAppBuild ? nil : $0 }
        guard newVersion != nil || newBuild != nil else { return }

        do {
            let account = try User.query(on: request.db).filter(\.$id == user.requireID())
            if let newVersion { account.set(\.$lastAppVersion, to: newVersion) }
            if let newBuild { account.set(\.$lastAppBuild, to: newBuild) }
            try await account.update()
        } catch {
            request.logger.warning("Could not record the Hushful client version or build: \(error)")
        }
    }
}
