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
import WebKit

// WKWebView has no per-request call like Android's shouldInterceptRequest. A small script, added to every page and frame
// of an attached WebView, holds each fetch and asynchronous XMLHttpRequest to a protected host until the publisher has
// prepared the cookie. The request then goes out unchanged, whatever the publisher answered: the backend decides.
// With header binding the script also passes the suffix of the bound header's value, which native code cannot see.

extension ApproovCookiePublisher: WKScriptMessageHandlerWithReply {
    static let messageName = "approovCookiePrepare"

    /// Adds the script and its message handler to a content controller, once.
    @MainActor func installHook(in controller: WKUserContentController) {
        guard !controllers.contains(controller) else { return }
        precondition(!controller.userScripts.contains { $0.source.contains("__approovCookieHook") },
                     "This WKWebViewConfiguration already has the script of another ApproovCookiePublisher. Use one publisher per data store, and a new WKWebViewConfiguration for a new publisher.")
        controllers.add(controller)
        controller.addScriptMessageHandler(self, contentWorld: .page, name: Self.messageName)
        controller.addUserScript(WKUserScript(source: Self.hookScript(configuration), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    /// A message from the page script: `{url}` before a request, with `bind` when the request carries the bound header.
    /// The reply comes when the cookie is ready, with a hold ID for a bound request. `{release}` returns that hold.
    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                                      replyHandler: @escaping (Any?, String?) -> Void) {
        let body = message.body as? [String: Any]
        if let hold = body?["release"] as? String {
            releaseHold(hold)
            replyHandler(true, nil)
            return
        }
        guard let string = body?["url"] as? String, let url = Self.requestURL(string), isProtected(url) else {
            replyHandler(nil, "not a protected URL")
            return
        }
        var headerBinding: String?
        if let binding = configuration.binding, binding.isHeader {
            guard binding.pageOrigins.contains(Self.origin(of: message.frameInfo.securityOrigin)) else {
                replyHandler(nil, "page origin not allowed")
                return
            }
            if let value = body?["bind"] {
                guard let value = value as? String, Self.isHeaderBinding(value, suffixLength: configuration.bindingSuffixLength) else {
                    replyHandler(nil, "invalid binding")
                    return
                }
                headerBinding = value
            }
        }
        let hold = headerBinding == nil ? nil : UUID().uuidString
        prepare(for: url, headerBinding: headerBinding, hold: hold) { result in
            DispatchQueue.main.async {
                // Any script of the page can call this handler and read the reply, so it never carries the error: a rejected
                // attestation's ARC and reasons stay native (onStatus, log).
                if case .failure = result { replyHandler(nil, "not prepared"); return }
                replyHandler(hold.map { ["hold": $0] } ?? true, nil)
            }
        }
    }

    /// A frame's origin as `location.origin` spells it: lower case, without the default port.
    static func origin(of origin: WKSecurityOrigin) -> String {
        let defaultPort = origin.protocol == "https" ? 443 : origin.protocol == "http" ? 80 : 0
        let port = origin.port > 0 && origin.port != defaultPort ? ":\(origin.port)" : ""
        return "\(origin.protocol)://\(origin.host)\(port)".lowercased()
    }

    /// The page script. Settings: the protected hosts, and with header binding the header name, the page origins that
    /// may bind, and the suffix length.
    static func hookScript(_ configuration: ApproovCookieConfiguration) -> String {
        let header = configuration.binding.flatMap { $0.isHeader ? $0 : nil }
        let settings: [String: Any] = ["hosts": configuration.protectedHosts.map { $0.lowercased() }, "header": header?.name ?? "",
                                       "origins": header?.pageOrigins ?? [], "length": configuration.bindingSuffixLength]
        let json = (try? JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return #"""
        (() => {
          const config = \#(json);
          const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\#(messageName);
          // Header binding: only pages of the allowed origins may bind. Native code checks the origin again.
          if (!handler || window.__approovCookieHook || (config.header && !config.origins.includes(location.origin))) return;
          window.__approovCookieHook = true;
          // The request's URL if it goes to a protected host, else null. Resolved now, against the document's base, as the
          // browser resolves it. An entry is `host` (any port) or `host:port`; a URL leaves the default port out.
          const target = (input) => {
            try {
              const url = new URL(input, document.baseURI), host = url.hostname.toLowerCase();
              return url.protocol === 'https:' && (config.hosts.includes(host) || config.hosts.includes(host + ':' + (url.port || '443'))) ? url : null;
            } catch (e) { return null; }
          };
          // The bind claim for a header value, the same rule as the Android library: the last `length` characters, but
          // never more than half the value and never fewer than 8. The value includes any "Bearer " prefix. An empty
          // value, or several values joined with commas, gives none.
          const suffix = (value) => {
            if (!config.header || value === null || value === undefined) return null;
            value = String(value).replace(/^[ \t\n\r]+|[ \t\n\r]+$/g, '');     // as the browser trims a header value
            if (value === '' || value.includes(',')) return null;
            const count = Math.min(Math.max(8, config.length), Math.floor(value.length / 2));
            return count >= 8 ? value.slice(value.length - count) : null;
          };
          // Header binding: native code keeps the cookie on a header value while a request it prepared for that value is on
          // its way. The page returns the hold when the response arrives.
          const holds = new Set();
          const release = (hold) => { if (hold && holds.delete(hold)) try { handler.postMessage({ release: hold }).catch(() => {}); } catch (e) {} };
          window.addEventListener('pagehide', () => Array.from(holds).forEach(release));
          // Waits until native code has prepared the cookie, at most 15 s. Never fails: the request goes out either way.
          // Resolves to the hold for the request, or null.
          const prepare = (url, value) => new Promise(resolve => {
            let settled = false;
            const done = (reply) => {
              if (settled) return;
              settled = true;
              clearTimeout(timer);
              const hold = reply && reply.hold;
              if (hold) holds.add(hold);
              resolve(hold || null);
            };
            const timer = setTimeout(() => done(null), 15000);
            const message = { url: url.href }, bind = suffix(value);
            if (bind) message.bind = bind;
            try { handler.postMessage(message).then(done, () => done(null)); } catch (e) { done(null); }
          });

          const fetch = window.fetch;
          window.fetch = function (input, init) {
            const isRequest = typeof Request !== 'undefined' && input instanceof Request;
            const url = target(isRequest ? input.url : input);
            if (!url) return fetch.apply(this, arguments);
            let value = null;
            // The headers the request will have: those of `init` replace those of a Request object.
            if (config.header) try { value = new Headers(init && init.headers !== undefined ? init.headers : isRequest ? input.headers : undefined).get(config.header); } catch (e) {}
            // A keepalive fetch is often sent while the page unloads, and the page can be gone before native code
            // answers. Send it now, with the cookie in the store.
            if ((init && init.keepalive) || (isRequest && input.keepalive)) {
              prepare(url, value).then(release);
              return fetch.call(this, isRequest ? input : url.href, init);
            }
            return prepare(url, value).then(hold => {
              let sent;
              try { sent = fetch.call(this, isRequest ? input : url.href, init); } catch (e) { release(hold); throw e; }
              if (hold) sent.then(() => release(hold), () => release(hold));
              return sent;
            });
          };

          const proto = XMLHttpRequest.prototype;
          const open = proto.open, setRequestHeader = proto.setRequestHeader, send = proto.send, abort = proto.abort;
          const requests = new WeakMap();      // XMLHttpRequest -> { url, async, value, held, sent }
          proto.open = function (method, url, async) {
            requests.delete(this);             // a send() still waiting for native code is withdrawn
            const result = open.apply(this, arguments);
            requests.set(this, { url: target(url), async: arguments.length < 3 || !!async, value: null, held: null, sent: false });
            return result;
          };
          proto.setRequestHeader = function (name, value) {
            const result = setRequestHeader.apply(this, arguments);
            const request = requests.get(this);
            // A repeated header is joined with ", ", as the browser joins it. Such a value cannot bind.
            if (request && config.header && String(name).toLowerCase() === config.header) request.value = request.value === null ? String(value) : request.value + ', ' + value;
            return result;
          };
          proto.abort = function () {
            const request = requests.get(this), waiting = !!(request && request.held);
            if (waiting) request.held = null;
            const result = abort.apply(this, arguments);
            // The browser has not seen a send() that is still waiting, so it reports nothing: tell the page what it would have heard.
            if (waiting) { this.dispatchEvent(new ProgressEvent('abort')); this.dispatchEvent(new ProgressEvent('loadend')); }
            return result;
          };
          proto.send = function (body) {
            const request = requests.get(this);
            if (!request || !request.url || !request.async || request.sent) return send.apply(this, arguments);
            if (request.held) throw new DOMException('The request has been sent already.', 'InvalidStateError');
            const ticket = {};
            request.held = ticket;
            prepare(request.url, request.value).then(hold => {
              if (requests.get(this) !== request || request.held !== ticket) { release(hold); return; }
              request.held = null;
              request.sent = true;
              if (hold) {
                // The request has reached the server once its response headers arrive: return the hold then, not at the
                // end of a long download or long poll. loadend covers errors and aborts.
                this.addEventListener('readystatechange', () => { if (this.readyState >= 2) release(hold); });
                this.addEventListener('loadend', () => release(hold), { once: true });
              }
              try { send.call(this, body); } catch (e) { release(hold); }
            });
          };
        })();
        """#
    }
}
