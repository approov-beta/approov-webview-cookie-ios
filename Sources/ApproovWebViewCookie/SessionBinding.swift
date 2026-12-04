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

/// What a Custom JWT is bound to: the user's session, in a cookie or in a request header. A suffix of the session
/// value goes in the JWT's `bind` claim, and the backend accepts the JWT only with a session value that ends with it.
public struct SessionBinding {
    /// The cookie name, or the header name in lower case.
    let name: String
    let isHeader: Bool
    /// Header binding: the origins of the pages whose requests may bind the JWT.
    let pageOrigins: [String]

    /// Bind the JWT to the session cookie `name`.
    public static func cookie(_ name: String) -> SessionBinding {
        SessionBinding(name: name, isHeader: false, pageOrigins: [])
    }

    /// Bind the JWT to the request header `name`, such as `"Authorization"`.
    ///
    /// WKWebView does not show the app a request's headers, so a script in the page reads the header from `fetch` and
    /// asynchronous `XMLHttpRequest` calls and passes its suffix to the publisher. Only pages served from
    /// `pageOrigins`, such as `"https://shop.example.com"`, can do that: other pages could otherwise bind the JWT to a
    /// value of their choice.
    public static func header(_ name: String, pageOrigins: [String]) -> SessionBinding {
        // As the page's location.origin spells it: lower case, without the default port.
        let origins = pageOrigins.map { origin -> String in
            let lower = origin.lowercased()
            return lower.hasSuffix(":443") ? String(lower.dropLast(4)) : lower
        }
        return SessionBinding(name: name.lowercased(), isHeader: true, pageOrigins: origins)
    }
}
