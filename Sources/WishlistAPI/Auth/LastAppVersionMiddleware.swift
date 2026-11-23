import Fluent
import Vapor

struct LastAppVersionMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        if let user = request.auth.get(User.self),
           let version = request.headers.first(name: "X-Hushful-App-Version"),
           version.utf8.count <= 32,
           version.wholeMatch(of: /[0-9]+(?:\.[0-9]+){0,2}/) != nil,
           version != user.lastAppVersion {
            do {
                try await User.query(on: request.db)
                    .filter(\.$id == user.requireID())
                    .set(\.$lastAppVersion, to: version)
                    .update()
            } catch {
                request.logger.warning("Could not record the Hushful app version: \(error)")
            }
        }
        return try await next.respond(to: request)
    }
}
