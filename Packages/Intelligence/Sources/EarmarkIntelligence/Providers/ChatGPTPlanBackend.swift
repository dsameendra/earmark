import AppCore
import Foundation

/// The user's ChatGPT plan through Sign in with ChatGPT: the OpenAI Responses backend with the access token as the bearer, at the
/// host OpenAI documents for it. A fresh token is asked for at the start of every call, so a long summary of several parts survives
/// the token's expiry (the refresh is single-flight inside `ChatGPTAuth`).
struct ChatGPTPlanBackend: TextBackend {
    let model: String
    let auth: ChatGPTAuth
    let host: String
    let exchange: HTTPExchange
    let meter: UsageMeter

    func deltas(_ request: TextRequest) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try Self.refuseImages(request, provider: .chatGPTPlan)
                    let token = try await auth.accessToken()
                    let inner = OpenAIBackend(
                        model: model, key: token, exchange: exchange, meter: meter, host: host, outputCap: nil)
                    for try await piece in inner.deltas(request) { continuation.yield(piece) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
