//
//  TPPNetworkExecutor+TokenRequest.swift
//  Palace
//
//  The token request behind sign-in and background token refresh, kept out of
//  TPPNetworkExecutor.swift to hold that file under its size ceiling.
//

import Foundation
@preconcurrency import PalaceAuth
import PalaceLogging
import PalaceNetwork

extension TPPNetworkExecutor {

    func executeTokenRefresh(username: String, password: String, tokenURL: URL, accountId: String? = nil, completion: @escaping (Result<TokenResponse, Error>) -> Void) {
        // The sign-in token exchange: the account may hold no card yet, so the
        // token is stored unconditionally.
        requestToken(username: username, password: password, tokenURL: tokenURL,
                     accountId: accountId, onlyIfStoredBarcodeMatches: false, completion: completion)
    }

    /// Requests a token and stores it on the account. With
    /// `onlyIfStoredBarcodeMatches`, it is stored only while the account still
    /// holds that card.
    func requestToken(username: String,
                              password: String,
                              tokenURL: URL,
                              accountId: String?,
                              onlyIfStoredBarcodeMatches: Bool,
                              completion: @escaping (Result<TokenResponse, Error>) -> Void) {
        guard !username.isEmpty else {
            // An empty password is valid: some libraries sign in with a barcode only.
            // Only guard against empty username.
            Log.error(#file, "Cannot request token with empty username")
            let error = NSError(domain: TPPErrorLogger.clientDomain, code: TPPErrorCode.invalidCredentials.rawValue,
                                userInfo: [NSLocalizedDescriptionKey: "Cannot request token with empty username"])
            completion(.failure(error))
            return
        }

        let session = self.transport.urlSession
        // Box the non-`Sendable` completion so it can cross the `@Sendable` Task
        // boundary below; invoked exactly once.
        let completionBox = CompletionBox(completion)
        Task {
            let tokenRequest = TokenRequest(url: tokenURL, username: username, password: password,
                                            userAgent: self.clientIdentity.userAgent)
            let result = await tokenRequest.execute(session: session)

            switch result {
            case .success(let tokenResponse):
                await self.tokenCoordinator.recordSuccess(account: accountId ?? self.accountsManager.currentAccountId ?? "")
                let targetAccount = self.accountsManager.userAccount(for: accountId ?? self.accountsManager.currentAccountId ?? "")
                let stored: Bool
                if onlyIfStoredBarcodeMatches {
                    stored = targetAccount.setRefreshedAuthToken(
                        tokenResponse.accessToken,
                        barcode: username,
                        pin: password,
                        expirationDate: tokenResponse.expirationDate
                    )
                } else {
                    targetAccount.setAuthToken(
                        tokenResponse.accessToken,
                        barcode: username,
                        pin: password,
                        expirationDate: tokenResponse.expirationDate
                    )
                    stored = true
                }
                guard stored else {
                    Log.info(#file, "Token refresh answered after the account's credentials changed; not storing it")
                    completionBox.call(.failure(NSError(
                        domain: TPPErrorLogger.clientDomain,
                        code: TPPErrorCode.invalidCredentials.rawValue,
                        userInfo: [NSLocalizedDescriptionKey: "Credentials changed during token refresh"])))
                    return
                }
                targetAccount.markLoggedIn()
                completionBox.call(.success(tokenResponse))
            case .failure(let error):
                completionBox.call(.failure(error))
            }
        }
    }
}
