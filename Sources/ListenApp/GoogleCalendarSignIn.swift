import AppKit
import AuthenticationServices
import Foundation
import ListenCore
import Network

/// Google Desktop clients redirect to a short-lived, loopback-only HTTP listener.
@MainActor
final class GoogleCalendarSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var listener: NWListener?
    private var browser: ASWebAuthenticationSession?
    private var result: CheckedContinuation<(URL, GoogleCalendarAuthorization), any Error>?
    private var deadline: Task<Void, Never>?
    private var authorization: GoogleCalendarAuthorization?

    func authorize(with client: GoogleCalendarClient) async throws -> (URL, GoogleCalendarAuthorization) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            result = continuation
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready: self.openBrowser(client: client)
                    case .failed(let error): self.finish(.failure(error))
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, self.result != nil else { connection.cancel(); return }
                    connection.start(queue: .main)
                    self.receive(connection, accumulated: Data())
                }
            }
            listener.start(queue: .main)
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(180)) } catch { return }
                self?.finish(.failure(URLError(.timedOut)))
            }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.mainWindow ?? ASPresentationAnchor()
    }

    private func openBrowser(client: GoogleCalendarClient) {
        guard let port = listener?.port, browser == nil,
              let redirect = URL(string: "http://127.0.0.1:\(port.rawValue)/oauth") else {
            finish(.failure(GoogleCalendarError.invalidCallback))
            return
        }
        let authorization = client.authorization(redirectURI: redirect)
        self.authorization = authorization
        // The loopback listener receives the HTTP redirect. The session supplies browser UI and cancellation.
        let session = ASWebAuthenticationSession(url: authorization.url, callback: .customScheme("listen-auth")) {
            [weak self] _, error in
            Task { @MainActor in self?.finish(.failure(error ?? GoogleCalendarError.invalidCallback)) }
        }
        session.presentationContextProvider = self
        browser = session
        if !session.start() { finish(.failure(GoogleCalendarError.invalidCallback)) }
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        let limit = 8_192
        guard accumulated.count < limit else { connection.cancel(); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: limit - accumulated.count) {
            [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self, self.result != nil, error == nil else { connection.cancel(); return }
                let bytes = accumulated + (data ?? Data())
                if bytes.range(of: Data("\r\n\r\n".utf8)) != nil {
                    self.respond(connection, request: String(decoding: bytes, as: UTF8.self))
                } else if !isComplete {
                    self.receive(connection, accumulated: bytes)
                } else {
                    connection.cancel()
                }
            }
        }
    }

    private func respond(_ connection: NWConnection, request: String) {
        let tokens = request.split(separator: "\r\n", maxSplits: 1).first?.split(separator: " ") ?? []
        guard tokens.count == 3, tokens[0] == "GET", tokens[1].hasPrefix("/oauth?"),
              let authorization, let port = authorization.redirectURI.port,
              let callback = URL(string: "http://127.0.0.1:\(port)\(tokens[1])") else {
            reply(connection, status: "400 Bad Request", text: "Invalid callback.")
            return
        }
        do {
            _ = try authorization.code(from: callback)
            reply(connection, status: "200 OK", text: "You can return to Listen.") { [weak self] in
                self?.finish(.success((callback, authorization)))
            }
        } catch GoogleCalendarError.accessDenied {
            reply(connection, status: "200 OK", text: "Calendar access was declined.") { [weak self] in
                self?.finish(.failure(GoogleCalendarError.accessDenied))
            }
        } catch {
            reply(connection, status: "400 Bad Request", text: "Invalid callback.")
        }
    }

    private func reply(_ connection: NWConnection, status: String, text: String,
                       completion: (@MainActor @Sendable () -> Void)? = nil) {
        let reply = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\nContent-Length: \(text.utf8.count)\r\n\r\n\(text)"
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in
            connection.cancel()
            Task { @MainActor in completion?() }
        })
    }

    private func finish(_ outcome: Result<(URL, GoogleCalendarAuthorization), any Error>) {
        guard let result else { return }
        self.result = nil
        deadline?.cancel()
        deadline = nil
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        authorization = nil
        result.resume(with: outcome)
    }
}
