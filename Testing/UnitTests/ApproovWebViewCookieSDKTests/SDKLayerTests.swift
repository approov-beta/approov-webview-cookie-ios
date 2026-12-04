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
import XCTest
import Approov
@testable import ApproovWebViewCookieSDK

/// The mapping between the Approov SDK and the publisher. No test here talks to the Approov service.
final class SDKLayerTests: XCTestCase {
    private func isTransient(_ status: ApproovTokenFetchStatus) -> Bool {
        if case ApproovCookieError.transientFetch? = ApproovWebViewCookie.customJWTError(for: status) { return true }
        return false
    }

    /// The publisher keeps a valid JWT through a transient failure and deletes it for any other one.
    func testNetworkTroubleIncludingMITMDetectedKeepsTheCurrentJWT() {
        XCTAssertNil(ApproovWebViewCookie.customJWTError(for: .success))
        for status in [ApproovTokenFetchStatus.noNetwork, .poorNetwork, .noApproovService, .mitmDetected] {
            XCTAssertTrue(isTransient(status), Approov.string(from: status))
        }
        // A rejected Custom JWT fetch has no JWT. The SDK's ARC and rejection reasons go with the error.
        if case ApproovCookieError.attestationRejected(let arc, let reasons)? = ApproovWebViewCookie.customJWTError(for: .rejected, arc: "ARC1", reasons: "root") {
            XCTAssertEqual(arc, "ARC1"); XCTAssertEqual(reasons, "root")
        } else { XCTFail("rejected") }
        for status in [ApproovTokenFetchStatus.badURL, .disabled, .unknownURL, .unprotectedURL, .notInitialized, .badPayload, .internalError] {
            XCTAssertFalse(isTransient(status), Approov.string(from: status))
            // Any other status is reported with the SDK's name for it.
            if case ApproovCookieError.fetchFailed(let name)? = ApproovWebViewCookie.customJWTError(for: status) {
                XCTAssertEqual(name, Approov.string(from: status))
            } else { XCTFail(Approov.string(from: status)) }
        }
    }

    /// An identical repeat call makes the SDK return NO without an error. Swift reports that as a generic error,
    /// which `initialize` must not pass on.
    func testOnlyTheSDKsNoErrorAnswerCountsAsARepeatInitialization() {
        XCTAssertTrue(ApproovWebViewCookie.isRepeatInitialization(NSError(domain: "Foundation._GenericObjCError", code: 0)))
        XCTAssertFalse(ApproovWebViewCookie.isRepeatInitialization(NSError(domain: "com.criticalblue.Approov", code: 0,
            userInfo: [NSLocalizedDescriptionKey: "Approov SDK already initialized with a different configuration"])))
    }

    /// With a config the SDK cannot use, initialization still fails with the SDK's reason.
    func testInitializeReportsARealFailure() {
        XCTAssertThrowsError(try ApproovWebViewCookie.initialize(config: "")) { error in
            guard case ApproovWebViewCookie.SDKError.initialization = error else { return XCTFail("\(error)") }
        }
    }
}
