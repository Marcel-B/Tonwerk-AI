import AuthenticationServices
import SwiftUI
import TonwerkKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The server asks for a login (ADR-0007): the Identity Server's page, then the app.
struct SignInView: View {
    @Environment(AppModel.self) private var model
    @State private var signingIn = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "person.badge.key")
                .font(.system(size: 48))
                .foregroundStyle(.tint)
            Text("Anmelden")
                .font(.largeTitle.bold())
            Text("Dein Tonwerk-Server verlangt eine Anmeldung. Sie läuft über deinen Identity Server, wie im Portal.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420)
            if let reason = error ?? model.loginReason {
                Text(reason)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            Button(action: signIn) {
                if signingIn {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Anmelden")
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(signingIn)
            if let server = model.server {
                Text(server.host() ?? server.absoluteString)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button("Anderen Server verwenden") { model.disconnect() }
                .buttonStyle(.borderless)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func signIn() {
        guard !signingIn else { return }
        signingIn = true
        error = nil
        Task {
            do {
                try await model.signIn(with: WebAuthenticator())
            } catch OAuthError.cancelled {
                // Closed the sheet: nothing to say.
            } catch {
                self.error = error.localizedDescription
            }
            signingIn = false
        }
    }
}

extension AppModel {
    /// Why a new login is needed, when a refresh was turned away.
    var loginReason: String? {
        if case .required(let reason) = login { reason } else { nil }
    }
}

/// Who is signed in, and the way out; in the settings while the server asks for a login.
struct LoginSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if case .signedIn(let name) = model.login {
            Section("Anmeldung") {
                LabeledContent("Angemeldet als", value: name ?? "–")
                Button("Abmelden", role: .destructive) {
                    Task { await model.signOut() }
                }
            }
        }
    }
}

/// The login page in an `ASWebAuthenticationSession`, which shares the browser's cookies: signed in to the Identity
/// Server there already, the sheet closes by itself.
@MainActor
final class WebAuthenticator: NSObject, WebAuthenticating, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    nonisolated func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        try await start(url: url, callbackScheme: callbackScheme)
    }

    private func start(url: URL, callbackScheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { callback, error in
                if let callback {
                    continuation.resume(returning: callback)
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    continuation.resume(throwing: OAuthError.cancelled)
                } else {
                    continuation.resume(throwing: error ?? OAuthError.cancelled)
                }
            }
            session.presentationContextProvider = self
            self.session = session
            session.start()
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if os(iOS)
            UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
                ?? ASPresentationAnchor()
            #else
            NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
            #endif
        }
    }
}
