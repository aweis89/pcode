// MARK: - Injected JavaScript

extension PCodeInspectorBrowserStore {
    /// Page-world console and request metadata capture.
    /// Strips query strings, OAuth fragments, URL userinfo, and Bearer/Authorization tokens.
    /// On loopback pages, loopback requests also carry the full URL, headers and a capped body
    /// excerpt; Swift decides whether to use them (`PCodeBrowserDiagnostics.LocalDetails`).
    static let consoleHookJS = #"""
    (function() {
      if (window.__pcodeConsoleHooked) return;
      window.__pcodeConsoleHooked = true;
      var secretTokenRe = /\b(?:Bearer\s+[A-Za-z0-9._\-~+/]+=*|Basic\s+[A-Za-z0-9+/]+=*|sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AIza[0-9A-Za-z_-]{30,}|xox[baprs]-[A-Za-z0-9-]+)/gi;
      var sensitiveNames = {
        code:1, token:1, access_token:1, id_token:1, refresh_token:1, auth:1, key:1,
        sig:1, signature:1, password:1, passwd:1, pwd:1, pass:1, passcode:1, secret:1,
        reset:1, reset_token:1, otp:1, totp:1, mfa:1, '2fa':1, pin:1, jwt:1, session:1,
        sessionid:1, sid:1, jsessionid:1, phpsessid:1, code_verifier:1, magic:1,
        magic_link:1, credential:1, credentials:1, apikey:1, bearer:1, cookie:1,
        nonce:1, assertion:1, saml:1, ticket:1, grant:1, cvv:1, cvc:1
      };
      var sensitiveWords = {
        token:1, secret:1, password:1, passwd:1, pwd:1, passcode:1, otp:1, totp:1,
        mfa:1, '2fa':1, apikey:1, jwt:1, bearer:1, credential:1, credentials:1,
        signature:1, cookie:1, magic:1, reset:1, saml:1, jsessionid:1, phpsessid:1, verifier:1
      };
      var codePrefixes = {
        auth:1, authorization:1, verify:1, verification:1, security:1, otp:1, totp:1,
        mfa:1, '2fa':1, pass:1, login:1, confirm:1, confirmation:1, reset:1, access:1,
        secret:1, recovery:1, backup:1, challenge:1, invite:1, device:1, user:1,
        one:1, time:1, pin:1, email:1, sms:1
      };
      var keyPrefixes = {
        api:1, access:1, auth:1, secret:1, private:1, session:1, client:1, signing:1,
        master:1, encryption:1
      };
      function isSensitiveQueryKey(raw) {
        var decoded = String(raw || '');
        try { decoded = decodeURIComponent(decoded); } catch (_) {}
        var lower = decoded.toLowerCase();
        if (sensitiveNames[lower] || /_token$/.test(lower)) return true;
        var split = decoded.replace(/([A-Z]+)([A-Z][a-z])/g, '$1_$2').replace(/([a-z0-9])([A-Z])/g, '$1_$2');
        var words = split.toLowerCase().split(/[_\-.\[\]]+/).filter(Boolean);
        if (!words.length) return false;
        for (var i = 0; i < words.length; i++) if (sensitiveWords[words[i]]) return true;
        var last = words[words.length - 1];
        if (last === 'code') {
          for (var j = 0; j < words.length - 1; j++) if (codePrefixes[words[j]]) return true;
        }
        if (last === 'key') {
          for (var k = 0; k < words.length - 1; k++) if (keyPrefixes[words[k]]) return true;
        }
        if (last === 'id') {
          for (var m = 0; m < words.length - 1; m++) if (words[m] === 'session') return true;
        }
        return false;
      }
      function stripUrlFallback(raw) {
        var base = String(raw || '').split(/[?#]/)[0];
        base = base.replace(/^([a-z][a-z0-9+.-]*:\/\/)[^/?#]*@/i, '$1');
        return base.replace(/^[^/?#:]+:[^/?#@]*@/, '');
      }
      function scrubUrlParams(raw, depth) {
        if ((depth || 0) > 2) return stripUrlFallback(raw);
        try {
          var u = new URL(String(raw || ''), window.location.href);
          u.username = '';
          u.password = '';
          u.hash = '';
          var kept = [];
          u.searchParams.forEach(function(val, key) {
            if (isSensitiveQueryKey(key)) return;
            var outVal = /^https?:\/\//i.test(val) ? scrubUrlParams(val, (depth || 0) + 1) : val;
            kept.push(encodeURIComponent(key) + '=' + encodeURIComponent(outVal));
          });
          return u.origin + u.pathname + (kept.length ? '?' + kept.join('&') : '');
        } catch (_) {
          return stripUrlFallback(raw);
        }
      }
      function scrubText(s) {
        var text = String(s || '').replace(/https?:\/\/[^\s"'<>)\]]+/gi, function(m) {
          return scrubUrlParams(m);
        });
        text = text.replace(secretTokenRe, '[REDACTED_TOKEN]');
        text = text.replace(/([?&])([A-Za-z0-9_.\-%]+)=([^&#\s"'<>)\]]*)/g, function(m, sep, key) {
          return isSensitiveQueryKey(key) ? (sep + key + '=[REDACTED]') : m;
        });
        return text;
      }
      function scrubUrl(raw) {
        try {
          var u = new URL(String(raw || ''), window.location.href);
          return u.origin + u.pathname;
        } catch (_) {
          return String(raw || '').split(/[?#]/)[0];
        }
      }
      function emit(level, message) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pcodeConsole) {
            window.webkit.messageHandlers.pcodeConsole.postMessage({
              level: String(level || 'log'),
              message: scrubText(message)
            });
          }
        } catch (_) {}
      }
      function fmt(args) {
        return Array.prototype.slice.call(args).map(function(a) {
          if (typeof a === 'string') return a;
          if (a instanceof Error) return a.stack || a.message || String(a);
          try { return JSON.stringify(a); } catch (_) { return String(a); }
        }).join(' ');
      }
      ['log', 'info', 'warn', 'error'].forEach(function(level) {
        var orig = console[level];
        console[level] = function() {
          emit(level, fmt(arguments));
          if (orig) return orig.apply(console, arguments);
        };
      });
      window.addEventListener('error', function(e) {
        emit('error', (e.message || 'Script error') + (e.filename ? ' (' + scrubUrl(e.filename) + ':' + e.lineno + ')' : ''));
      });
      window.addEventListener('unhandledrejection', function(e) {
        var reason = e.reason;
        emit('error', 'Unhandled rejection: ' + (reason && reason.message ? reason.message : String(reason)));
      });
      function diagnostic(data) {
        try { window.webkit.messageHandlers.pcodeConsole.postMessage(data); } catch (_) {}
      }
      document.addEventListener('invalid', function(e) {
        var validity = e.target.validity;
        if (!validity) return;
        var reason = ['valueMissing', 'typeMismatch', 'patternMismatch', 'tooLong', 'tooShort',
                      'rangeUnderflow', 'rangeOverflow', 'stepMismatch', 'badInput', 'customError']
          .find(function(key) { return validity[key]; });
        if (reason) diagnostic({kind: 'validation', reason: reason});
      }, true);
      var unloading = false;
      window.addEventListener('pagehide', function() { unloading = true; });
      window.addEventListener('pageshow', function() { unloading = false; });
      function methodName(method) {
        if (typeof method !== 'string' || method.length > 7) return 'OTHER';
        var name = method.toUpperCase();
        return /^(GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)$/.test(name) ? name : 'OTHER';
      }
      // A route shape, not an address: never send hosts, dynamic path segments or queries.
      function route(input) {
        if (input === undefined || input === null) return '';
        try {
          var url = new URL(input instanceof Request ? input.url : input, document.baseURI);
          if (!/^https?:$/.test(url.protocol)) return '';
          return url.pathname.split('/').slice(1, 9).map(s =>
            /^(api|v1|v2|v3|graphql|auth|login|users|settings|profile|search|upload|download)$/.test(s) ? s : '*'
          ).join('/');
        } catch (_) { return ''; }
      }
      // Scrubbed origin + pathname for the local Console drawer (never passed to agent tools).
      function requestUrl(input) {
        if (input === undefined || input === null) return '';
        try {
          var url = new URL(input instanceof Request ? input.url : input, document.baseURI);
          if (!/^https?:$/.test(url.protocol)) return '';
          return url.origin + url.pathname;
        } catch (_) { return ''; }
      }
      // Local dev pages only: the full loopback URL, headers and a capped body excerpt. Swift
      // ignores these unless WebKit itself reports a loopback page and the target is loopback,
      // and redacts secrets there; this gate only avoids collecting them anywhere else.
      function isLoopbackHost(host) {
        host = String(host || '').toLowerCase();
        return host === 'localhost' || /\.localhost$/.test(host) || host === '[::1]' ||
          /^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(host);
      }
      var localDevPage = /^https?:$/.test(location.protocol) && isLoopbackHost(location.hostname);
      // Several times Swift's 2 KB cap: Swift scrubs secrets before cutting.
      var bodyLimit = 8192;
      function excerptOf(text) {
        if (text.length <= bodyLimit) return text;
        var end = bodyLimit, code = text.charCodeAt(end - 1);
        if (code >= 0xD800 && code <= 0xDBFF) end -= 1; // don't split a surrogate pair
        return text.slice(0, end);
      }
      function localTarget(input) {
        if (!localDevPage || input === undefined || input === null) return '';
        try {
          var url = new URL(input instanceof Request ? input.url : input, document.baseURI);
          if (!/^https?:$/.test(url.protocol) || !isLoopbackHost(url.hostname)) return '';
          url.username = '';
          url.password = '';
          url.hash = '';
          return url.href;
        } catch (_) { return ''; }
      }
      function headerPairs(headers) {
        var out = [];
        try {
          new Headers(headers || undefined).forEach(function(value, name) {
            if (out.length < 30) out.push([String(name), String(value)]);
          });
        } catch (_) {}
        return out;
      }
      function wantsBody(status, type) {
        type = String(type || '').toLowerCase();
        if (/^(image|audio|video|font)\/|octet-stream|pdf|zip|gzip|protobuf|wasm|msgpack|event-stream/.test(type)) return false;
        return status >= 400 || /^text\/|json|xml|javascript|graphql|x-www-form-urlencoded/.test(type);
      }
      // Reads a tee'd copy only up to the cap, so streams and huge bodies never stall the report.
      function readExcerpt(resp) {
        return new Promise(function(resolve) {
          var reader = null, text = '', bytes = 0, settled = false;
          function finish(result) {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            try { if (reader) reader.cancel(); } catch (_) {}
            resolve(result);
          }
          var timer = setTimeout(function() { finish(null); }, 1500);
          try {
            reader = resp.clone().body.getReader();
            var decoder = new TextDecoder();
            var pump = function() {
              reader.read().then(function(chunk) {
                if (chunk.done) {
                  text += decoder.decode();
                  return finish({text: excerptOf(text), truncated: text.length > bodyLimit});
                }
                bytes += chunk.value.byteLength;
                text += decoder.decode(chunk.value, {stream: true});
                if (bytes > bodyLimit * 2) return finish({text: excerptOf(text), truncated: true});
                pump();
              }, function() { finish(null); });
            };
            pump();
          } catch (_) { finish(null); }
        });
      }
      function xhrExtra(xhr, meta) {
        if (!meta.full) return null;
        try {
          // Redirected to a remote host: keep the strict metadata-only report.
          if (xhr.responseURL && !isLoopbackHost(new URL(xhr.responseURL).hostname)) return null;
        } catch (_) { return null; }
        var extra = {full: meta.full, reqHeaders: meta.reqHeaders || []};
        if (!xhr.status) return extra;
        try {
          extra.resHeaders = String(xhr.getAllResponseHeaders() || '').trim().split(/\r?\n/).slice(0, 30)
            .map(function(line) {
              var i = line.indexOf(':');
              return i > 0 ? [line.slice(0, i).trim(), line.slice(i + 1).trim()] : null;
            }).filter(Boolean);
          var type = xhr.getResponseHeader('content-type') || '';
          extra.contentType = type;
          if (wantsBody(xhr.status, type)) {
            var kind = xhr.responseType, text = null;
            var length = parseInt(xhr.getResponseHeader('content-length') || '0', 10) || 0;
            if (kind === '' || kind === 'text') text = xhr.responseText;
            // Re-serializing is the page's main-thread time: skip large payloads.
            else if (kind === 'json' && xhr.response != null && length <= 262144) text = JSON.stringify(xhr.response);
            if (typeof text === 'string' && text) {
              extra.body = excerptOf(text);
              extra.bodyTruncated = text.length > bodyLimit;
            }
          }
        } catch (_) {}
        return extra;
      }
      function completed(kind, method, status, start, opaque, path, redirected, aborted, url, extra) {
        var end = (extra && extra.end) || performance.now();
        var data = {kind: kind, method: method, status: status, opaque: !!opaque, aborted: !!aborted,
                    route: path || '', url: url || '', redirected: !!redirected,
                    ms: Math.min(3600000, Math.max(0, Math.round(end - start)))};
        if (extra) {
          ['full', 'reqHeaders', 'resHeaders', 'contentType', 'body', 'bodyTruncated'].forEach(function(key) {
            if (extra[key] !== undefined) data[key] = extra[key];
          });
        }
        diagnostic(data);
      }
      if (typeof window.fetch === 'function') {
        var origFetch = window.fetch;
        window.fetch = function(input, init) {
          var start = performance.now();
          var result = origFetch.apply(this, arguments);
          var method = 'OTHER', path = route(input), url = requestUrl(input), signal = null;
          var target = localTarget(input), reqHeaders = [];
          try {
            method = methodName((init && init.method) || (input instanceof Request && input.method) || 'GET');
            signal = (init && init.signal !== undefined) ? init.signal : (input instanceof Request ? input.signal : null);
            if (target) reqHeaders = headerPairs((init && init.headers) || (input instanceof Request ? input.headers : undefined));
          } catch (_) {}
          return result.then(function(resp) {
            var landed = target;
            if (target && resp.redirected) {
              try { landed = isLoopbackHost(new URL(resp.url).hostname) ? target : ''; } catch (_) { landed = ''; }
            }
            // Remote redirect targets keep the strict metadata-only report.
            if (!landed || resp.status === 0) {
              completed('fetch', method, resp.status, start, resp.status === 0, path, resp.redirected, false, url);
              return resp;
            }
            var type = '';
            try { type = resp.headers.get('content-type') || ''; } catch (_) {}
            var extra = {full: target, reqHeaders: reqHeaders, resHeaders: headerPairs(resp.headers),
                         contentType: type, end: performance.now()};
            var report = function() {
              try { completed('fetch', method, resp.status, start, false, path, resp.redirected, false, url, extra); } catch (_) {}
            };
            if (method === 'HEAD' || !wantsBody(resp.status, type)) {
              report();
            } else {
              readExcerpt(resp).then(function(excerpt) {
                if (excerpt) { extra.body = excerpt.text; extra.bodyTruncated = excerpt.truncated; }
                report();
              });
            }
            return resp;
          }, function(err) {
            var aborted = false;
            try {
              var errName = err && err.name;
              var timedOut = errName === 'TimeoutError';
              aborted = !timedOut && (unloading || errName === 'AbortError' || !!(signal && signal.aborted));
            } catch (_) {}
            completed('fetch', method, 0, start, false, path, false, aborted, url,
                      target ? {full: target, reqHeaders: reqHeaders} : null);
            throw err;
          });
        };
      }
      if (typeof XMLHttpRequest !== 'undefined') {
        var xhrState = new WeakMap();
        var origOpen = XMLHttpRequest.prototype.open;
        var origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method) {
          var prev = xhrState.get(this);
          if (prev && prev.cleanup) prev.cleanup();
          var result = origOpen.apply(this, arguments);
          xhrState.set(this, {method:methodName(method), path:route(arguments[1]), url:requestUrl(arguments[1]),
                              full:localTarget(arguments[1]), reqHeaders:[]});
          return result;
        };
        if (localDevPage) {
          var origSetRequestHeader = XMLHttpRequest.prototype.setRequestHeader;
          XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
            var result = origSetRequestHeader.apply(this, arguments);
            var meta = xhrState.get(this);
            if (meta && meta.full && meta.reqHeaders.length < 30) meta.reqHeaders.push([String(name), String(value)]);
            return result;
          };
        }
        XMLHttpRequest.prototype.send = function() {
          var xhr = this, meta = xhrState.get(xhr) || {method:'OTHER'}, start = performance.now();
          if (meta.cleanup) meta.cleanup();
          var aborted = false, finished = false;
          function cleanup() {
            xhr.removeEventListener('abort', onAbort);
            xhr.removeEventListener('loadend', done);
            if (meta.cleanup === cleanup) meta.cleanup = null;
          }
          function onAbort() { aborted = true; }
          function done() {
            // If an earlier request's `onload` reused this XHR (`open()` + `send()`), its
            // trailing `loadend` can fire while the new request is still in OPENED (readyState 1).
            if (finished || xhr.readyState !== 4) return;
            finished = true;
            cleanup();
            completed('xhr', meta.method, xhr.status, start, false, meta.path, false, xhr.status === 0 && (aborted || unloading), meta.url, xhrExtra(xhr, meta));
          }
          meta.cleanup = cleanup;
          xhr.addEventListener('abort', onAbort, {once: true});
          xhr.addEventListener('loadend', done);
          try { return origSend.apply(this, arguments); }
          catch (err) {
            if (!finished) {
              finished = true;
              cleanup();
              completed('xhr', meta.method, 0, start, false, meta.path, false, aborted || unloading, meta.url, xhrExtra(xhr, meta));
            }
            throw err;
          }
        };
      }
    })();
    """#
}
