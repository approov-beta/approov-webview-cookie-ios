//
// MIT License
//
// Copyright (c) 2016-present, Approov Ltd.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
// (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge,
// publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
// subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
// ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH
// THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

import Foundation
import Foundation
import WebKit
import Approov
@_spi(ApproovInternal) @_exported import ApproovWebViewCookie

/// Creates cookie publishers backed by the Approov SDK.
public enum ApproovWebViewCookie {
    public enum SDKError: Error, CustomStringConvertible {
        case initialization(String)
        public var description: String {
            switch self {
            case .initialization(let message): return "Approov initialization failed: \(message)"
            }
        }
    }

    /// Initialize the Approov SDK. Call once at startup, and only if nothing else in the app initializes Approov (a
    /// service layer such as ApproovURLSession already does it). Pass the development key only from debug builds.
    ///
    /// A repeat call with the same arguments does nothing and does not throw. If another layer has initialized the SDK
    /// with other arguments (a different config, update config or comment), the SDK refuses and this throws: let one
    /// place in the app initialize Approov.
    public static func initialize(config: String, developmentKey: String? = nil) throws {
        do { try Approov.initialize(config, updateConfig: "auto", comment: nil) }
        catch where isRepeatInitialization(error) {}
        catch { throw SDKError.initialization((error as NSError).localizedDescription) }
        if let developmentKey { Approov.setDevKey(developmentKey) }
    }

    /// A publisher for `dataStore` that puts an Approov Custom JWT in a cookie for `hosts`. One publisher per data store.
    ///
    /// - Parameters:
    ///   - dataStore: the data store of the WebViews you attach
    ///   - hosts: the hostnames that get the cookie, such as `"api.example.com"`, or `host:port`
    ///   - binding: the session the JWT is bound to, such as `.cookie("sess")`, or nil
    public static func publisher(dataStore: WKWebsiteDataStore = .default(), hosts: [String], binding: SessionBinding? = nil) -> ApproovCookiePublisher {
        publisher(dataStore: dataStore, configuration: ApproovCookieConfiguration(protectedHosts: hosts, binding: binding))
    }

    /// As `publisher(dataStore:hosts:binding:)`, with every option of `ApproovCookieConfiguration`.
    public static func publisher(dataStore: WKWebsiteDataStore = .default(), configuration: ApproovCookieConfiguration) -> ApproovCookiePublisher {
        ApproovCookiePublisher(dataStore: dataStore, configuration: configuration, provider: sdkJWTProvider())
    }

    /// Custom JWTs from the Approov SDK. Custom JWTs must be enabled for the account (`approov customjwt -setEnabled`)
    /// and signed with a key of their own (`approov customjwt -keySetKID`), so that a JWT taken from the WebView is not
    /// accepted by the app's native API. The test harness wraps it to record each fetch.
    @_spi(ApproovInternal) public static func sdkJWTProvider() -> (String) throws -> String {
        return { payload in
            let result = Approov.fetchCustomJWTAndWait(payload)
            if let error = customJWTError(for: result.status, arc: result.arc, reasons: result.rejectionReasons) { throw error }
            return result.token
        }
    }

    /// How a failed fetch is reported, or nil for success. The publisher keeps a JWT that is still valid through a
    /// `transientFetch` error and deletes it for anything else.
    static func customJWTError(for status: ApproovTokenFetchStatus, arc: String = "", reasons: String = "") -> Error? {
        switch status {
        case .success:
            return nil
        // MITM detected: an untrusted network or a captive portal is in the way of the Approov servers. The SDK treats
        // that as temporary too.
        case .noNetwork, .poorNetwork, .noApproovService, .mitmDetected:
            return ApproovCookieError.transientFetch(Approov.string(from: status))
        // A Custom JWT fetch that fails attestation returns no JWT, unlike an Approov token fetch.
        case .rejected:
            return ApproovCookieError.attestationRejected(arc: arc, reasons: reasons)
        default:
            return ApproovCookieError.fetchFailed(Approov.string(from: status))
        }
    }

    /// The SDK answers an identical repeat call with `NO` and no error, which Swift reports as this generic error.
    static func isRepeatInitialization(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "Foundation._GenericObjCError" && error.code == 0
    }
}
