import AppCore
import Synchronization

/// The apps each meeting is made of, looked up once when its session begins. A browser is found by who has the
/// microphone, which can change at any moment, so the recording, the video, the transcript and the stored description
/// must all be given the one answer.
public final class SessionMeetingApps: Sendable {
    public typealias Resolver = @Sendable (MeetingApp, _ chosen: String?) -> [CapturedApp]
    private let resolve: Resolver
    private let found = Mutex<[MeetingApp: [CapturedApp]]>([:])

    public init(resolve: @escaping Resolver) { self.resolve = resolve }

    /// A session of `app` begins: looks again, once.
    @discardableResult
    public func begin(_ app: MeetingApp, chosen: String?) -> [CapturedApp] {
        let apps = resolve(app, chosen)
        found.withLock { $0[app] = apps }
        return apps
    }

    /// The answer of the session, looked up now if none has begun. Empty for a browser that could not be told.
    public func apps(for app: MeetingApp, chosen: String?) -> [CapturedApp] {
        found.withLock { $0[app] } ?? begin(app, chosen: chosen)
    }
}
