import Foundation
import os

public enum AgentCallError: Error, Equatable, Sendable {
    /// The connection failed: the agent is not registered, not running, or rejected us.
    case unavailable
    /// The agent did not reply in time.
    case timedOut
    /// The proxy did not conform to the interface (a programming error).
    case badProxy
    /// The agent answered with an error (including a protocol mismatch).
    case agent(AgentError)
    /// The reply could not be decoded.
    case badReply
}

extension AgentCallError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .unavailable: "the background agent is not running or not reachable"
        case .timedOut: "the background agent did not answer in time"
        case .badProxy: "internal error: unusable connection to the agent"
        case .agent(let error): error.description
        case .badReply: "the background agent sent a reply this program cannot read"
        }
    }
}

/// Something that answers agent requests: `AgentClient` over XPC, or a test double.
public protocol AgentRequesting: Sendable {
    func request(_ call: AgentCall, timeout: Duration) async throws(AgentCallError) -> AgentResponse
}

extension AgentClient: AgentRequesting {}

/// Calls the agent over XPC with a hard deadline.
///
/// Each call opens a connection and invalidates it afterwards. The hook relies on `timeout`
/// (`HookTiming.replyDeadline`) to never block Claude Code indefinitely: it finishes within
/// `HookTiming.limit` even when the agent does not answer.
public struct AgentClient: Sendable {
    private let makeConnection: @Sendable () -> NSXPCConnection

    public init(machServiceName: String) {
        makeConnection = { NSXPCConnection(machServiceName: machServiceName, options: []) }
    }

    /// For tests: connects to an in-process `NSXPCListener.anonymous()`.
    public init(endpoint: NSXPCListenerEndpoint) {
        let box = EndpointBox(endpoint: endpoint)
        makeConnection = { NSXPCConnection(listenerEndpoint: box.endpoint) }
    }

    public func ping(timeout: Duration) async throws(AgentCallError) -> String {
        try await call(timeout: timeout) { agent, reply in agent.ping(withReply: reply) }
    }

    /// Sends one request. An agent too old to know `call` closes the connection; if it still answers
    /// `ping`, that is reported as a protocol mismatch with its version, not as "not running".
    public func request(_ call: AgentCall, timeout: Duration) async throws(AgentCallError) -> AgentResponse {
        let data: Data
        do { data = try AgentProtocol.encode(AgentRequest(call)) } catch { throw .badReply }
        let replyData: Data
        do {
            replyData = try await self.call(timeout: timeout) { agent, reply in agent.call(data, withReply: reply) }
        } catch .unavailable {
            if let version = try? await ping(timeout: timeout) {
                throw .agent(.protocolMismatch(agent: 0, client: AgentProtocol.version, agentVersion: version))
            }
            throw .unavailable
        }
        let reply: AgentReply
        do { reply = try AgentProtocol.decode(AgentReply.self, from: replyData) } catch { throw .badReply }
        switch reply.result {
        case .success(let response): return response
        case .failure(let error): throw .agent(error)
        }
    }

    func call<T: Sendable>(
        timeout: Duration,
        _ body: @escaping (AgentXPCProtocol, @escaping @Sendable (T) -> Void) -> Void
    ) async throws(AgentCallError) -> T {
        let connection = makeConnection()
        connection.remoteObjectInterface = AgentXPCInterface.make()
        connection.resume()
        defer { connection.invalidate() }

        let result: Result<T, AgentCallError> = await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Result<T, AgentCallError>) -> Void = { result in
                let first = resumed.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: result) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout.dispatchInterval) {
                finish(.failure(.timedOut))
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                finish(.failure(.unavailable))
            }
            guard let agent = proxy as? AgentXPCProtocol else {
                finish(.failure(.badProxy))
                return
            }
            body(agent) { value in finish(.success(value)) }
        }
        return try result.get()
    }
}

/// `NSXPCListenerEndpoint` is not annotated `Sendable`. It is immutable once created and only handed
/// to `NSXPCConnection(listenerEndpoint:)`, so sharing it across threads is safe.
private struct EndpointBox: @unchecked Sendable {
    let endpoint: NSXPCListenerEndpoint
}

extension Duration {
    var dispatchInterval: DispatchTimeInterval {
        let (seconds, attoseconds) = components
        return .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
    }
}
