import AgRoomCore
import Foundation

enum BrowserSecurityPatterns {
    static let sensitiveAttributes = #"pass(word|code)?|secret|token|otp|one-time|verification|credit|card|cc-|cvv|cvc|api[. _-]?key|密[码碼]|验证码|驗證碼"#
    static let sensitiveTypes = #"^(password|hidden|file)$"#
    static let credentialQueryNames: Set<String> = [
        "token", "key", "secret", "password", "code", "otp", "access_token", "api_key", "apikey", "api-key", "passcode"
    ]

    static func hasCredentials(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return true }
        return parts.queryItems?.contains { credentialQueryNames.contains($0.name.lowercased()) } == true
    }
}

enum BrowserURLNormalizer {
    static func normalize(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return URL(string: text.contains("://") ? text : "https://" + text)
    }
}

enum BrowserDOMScripts {
    static let sensitiveHelper = """
    function sensitive(el) {
        return /\(BrowserSecurityPatterns.sensitiveTypes)/i.test(el.type || '') ||
            /\(BrowserSecurityPatterns.sensitiveAttributes)/i.test(
                [el.type, el.name, el.id, el.autocomplete, el.placeholder, el.getAttribute('aria-label'),
                 ...Array.from(el.labels || [], label => label.textContent)].join(' '));
    }
    """

    static let redactionHelper = """
    \(sensitiveHelper)
    function redactedText(doc, limit) {
        const values = new Set();
        const maxUnits = 65536;
        let budget = maxUnits;
        for (const field of doc.querySelectorAll('input,textarea,select')) {
            const value = field.value;
            if (!value || value.length < 4 || values.has(value) || !sensitive(field)) continue;
            budget -= value.length;
            if (budget < 0 || values.size >= \(InteractionLimits.visited)) return '[redacted]';
            values.add(value);
        }
        // Keep enough lookahead to redact a value straddling the excerpt boundary.
        let body = (doc.body?.innerText || '').slice(0, limit + (maxUnits - budget));
        if (values.size) {
            const literals = Array.from(values).sort((a,b) => b.length - a.length)
                .map(v => v.replace(/[.*+?^$\\{\\}()|[\\]\\\\]/g, '\\\\$&'));
            body = body.replace(new RegExp(literals.join('|'), 'g'), '[redacted]');
        }
        return body.slice(0, limit);
    }
    """

    static let frameHelper = """
    function visitFrames(visit) {
        const crossOriginFrames = [];
        let remaining = \(InteractionLimits.visited), clipped = false;
        function walk(doc, label, depth) {
            if (depth > \(InteractionLimits.depth)) { clipped = true; return null; }
            const hit = visit(doc, label);
            if (hit) return hit;
            const frames = doc.querySelectorAll('iframe, frame');
            for (let i = 0; i < frames.length; i++) {
                if (--remaining < 0) { clipped = true; break; }
                const frame = frames[i], name = (label ? label + '.' : '') + (i + 1);
                let child;
                try { child = frame.contentDocument; } catch {}
                if (child) {
                    const found = walk(child, name, depth + 1);
                    if (found) return found;
                } else if (crossOriginFrames.length < 20 && frame.getAttribute('src')) {
                    try {
                        const src = new URL(frame.getAttribute('src'), doc.baseURI);
                        if (/^https?:$/.test(src.protocol)) crossOriginFrames.push(
                            'Frame ' + name + ' [CROSS-ORIGIN unreachable] src: ' + (src.origin + src.pathname).slice(0,600));
                    } catch {}
                }
            }
            return null;
        }
        const element = walk(document, '', 0);
        return {element, crossOriginFrames, clipped};
    }
    """

    static func findElement(_ id: Int) -> String {
        """
        \(frameHelper)
        const {element: el, crossOriginFrames} = visitFrames(doc => doc.querySelector('[data-ah-id="\(id)"]'));
        if (!el) return 'ERROR: element not found ' + crossOriginFrames.join(' | ');
        """
    }

    static let sleepSafetyCheck = """
    (() => {
        let visited = 0;
        function safe(doc, depth) {
            if (!doc || depth > \(InteractionLimits.depth) || doc.readyState !== 'complete' || doc.designMode === 'on'
                || doc.querySelector('[contenteditable]:not([contenteditable="false"]),canvas,object,embed')) return false;
            for (const el of doc.querySelectorAll('input,textarea,select,iframe,frame,video,audio')) {
                if (++visited > \(InteractionLimits.visited)) return false;
                if (el.matches('iframe,frame')) {
                    if (!safe(el.contentDocument, depth + 1)) return false;
                } else if (el.matches('video,audio')) {
                    if (!el.paused && !el.ended) return false;
                } else if (el === doc.activeElement) return false;
                else if (el.matches('select')) {
                    const options = Array.from(el.options);
                    if (el.multiple) {
                        if (options.some(o => o.selected !== o.defaultSelected)) return false;
                    } else {
                        const initial = options.filter(o => o.defaultSelected).pop()
                            || (el.size <= 1 ? options.find(o => !o.matches(':disabled')) : null);
                        if (el.selectedIndex !== (initial ? initial.index : -1)) return false;
                    }
                } else if (/^(checkbox|radio)$/.test(el.type)) {
                    if (el.checked !== el.defaultChecked) return false;
                } else if (el.value !== el.defaultValue) return false;
            }
            return true;
        }
        return String(safe(document, 0));
    })()
    """


    static func read(_ elementId: Int?, isolated: Bool = false) -> String {
        """
        (function() {
            if (window.__ahRefreshElements) window.__ahRefreshElements();
            const observed = new Map();
            \(isolated ? "" : "window.__ahReadElements = observed;")
            if (!window.__ahBrowserIdentities) {
                window.__ahBrowserIdentities = new WeakMap();
                window.__ahBrowserSequence = 0;
            }
            var observations = [];
            var requestedElement = \(elementId.map(String.init) ?? "null");
            function identity(node) {
                var state = window.__ahBrowserIdentities.get(node);
                if (!state) {
                    state = { identity: String(++window.__ahBrowserSequence) };
                    window.__ahBrowserIdentities.set(node, state);
                }
                return state;
            }
            \(redactionHelper)
            \(frameHelper)
            function fieldLabel(el) {
                var text = /^(input|textarea|select)$/i.test(el.tagName) ? '' : el.innerText;
                if (/^(button|submit|reset)$/.test(el.type || '')) text = el.value || text;
                return ((el.labels && el.labels.length ? el.labels[0].innerText : '') || el.getAttribute('aria-label') || el.placeholder || text || el.name || el.id || el.tagName).trim().replace(/\\s+/g, ' ').slice(0, 100);
            }
            // Signatures, including sensitive values, remain solely in the isolated world.
            // Native code receives opaque identities and redacted business facts, never HTML or credentials.
            function semanticAttributes(node) {
                return Array.from(node.attributes).filter(function(a) {
                    return ['class', 'style', 'data-ah-id', 'aria-expanded', 'aria-selected', 'tabindex'].indexOf(a.name) < 0;
                }).map(function(a) { return [a.name, a.value]; }).sort(function(a, b) { return a[0].localeCompare(b[0]); });
            }
            window.__ahBrowserState = function(el) {
                var doc = el.ownerDocument;
                var form = el.form || el.closest('form');
                if (form && form.elements.length > \(InteractionLimits.visited)) throw Error('form limit');
                var controls = form ? Array.from(form.elements) : [el];
                var ownValue = JSON.stringify([el.value, el.checked]);
                var formScope = form ? JSON.stringify([identity(form).identity, semanticAttributes(form), form.action, form.method, form.target, form.enctype]) : '';
                var scope = JSON.stringify([semanticAttributes(el), fieldLabel(el), doc.URL, doc.baseURI, formScope]);
                var signature = JSON.stringify([scope, controls.map(function(f) { return [semanticAttributes(f), f.value, f.checked]; })]);
                var state = identity(el);
                if (state.scope !== scope) {
                    state.scope = scope;
                    state.scopeIdentity = String(++window.__ahBrowserSequence);
                }
                if (state.signature !== signature) {
                    state.signature = signature;
                    state.fingerprint = String(++window.__ahBrowserSequence);
                }
                var formFields = [], remaining = 16000, truncated = false;
                if (form) controls.forEach(function(f) {
                    if (f.type === 'hidden') return;
                    var value = sensitive(f) ? '[redacted]' : (/checkbox|radio/.test(f.type) ? String(f.checked) : String(f.value || ''));
                    var label = fieldLabel(f);
                    if (formFields.length >= 50 || value.length + label.length > remaining) { truncated = true; return; }
                    remaining -= value.length + label.length;
                    formFields.push({ label: label, value: value });
                });
                var tag = el.tagName.toLowerCase(), type = (el.type || '').toLowerCase();
                var rawHref = (el.getAttribute('href') || '').trim();
                var navigationCandidate = tag === 'a' && rawHref !== '' && rawHref !== '#';
                if (rawHref.charAt(0) === '#') {
                    try { navigationCandidate = rawHref.length > 1 && !!doc.getElementById(decodeURIComponent(rawHref.slice(1))); }
                    catch (e) { navigationCandidate = false; }
                }
                var controlKind = null;
                var controlled = (el.getAttribute('aria-controls') || '').trim().split(/\\s+/).filter(Boolean);
                var role = (el.getAttribute('role') || '').toLowerCase();
                if (!form && ((tag === 'button' && (type === 'button' || type === 'submit')) || (tag === 'a' && rawHref === '#'))
                    && controlled.length && controlled.every(function(id) { return !!doc.getElementById(id); })
                    && (role === 'tab' || role === 'menuitem' || el.hasAttribute('aria-expanded'))) controlKind = 'control';
                // Legacy search forms often lack ARIA/type=search. Require both a named query
                // field and an exact search label, not button text alone. This remains a review
                // candidate, never proof that the remote endpoint is read-only.
                var actionMarkers = '[onclick], [onsubmit], [data-action], [data-method], [data-remote]';
                var legacyQuery = form && /^(search|query|find|查询|查詢|搜索|搜尋)$/i.test(fieldLabel(el).trim())
                    && controls.some(function(f) { return !f.matches(':disabled') && !f.readOnly && /^(text|search)$/.test(f.type || '')
                        && /^(q|query|search|keyword|keywords)$/i.test(f.name || ''); })
                    && !controls.some(function(f) { return !/^(text|search|date|number|select-one|submit|button)$/.test(f.type || ''); })
                    // A submitter can belong to a form outside its ancestor chain via form=ID.
                    && !el.closest(actionMarkers) && !form.closest(actionMarkers);
                if (form && (tag === 'button' || tag === 'input') && type === 'submit' && !el.matches(':disabled')
                    && form.method.toLowerCase() === 'get' && ['', '_self'].indexOf(form.target.toLowerCase()) >= 0
                    && !['formaction', 'formmethod', 'formtarget', 'formenctype'].some(function(a) { return el.hasAttribute(a); })
                    && (form.getAttribute('role') === 'search' || controls.some(function(f) { return f.type === 'search'; }) || legacyQuery)
                    && !controls.some(function(f) { return sensitive(f); })) controlKind = 'query';
                var formContract = form ? JSON.stringify([new URL(doc.URL).origin, new URL(doc.URL).pathname,
                    semanticAttributes(form), form.action, form.method, form.target,
                    controls.map(function(f) { return [f.name, f.tagName, f.type]; })]) : '';
                return { scope: scope, signature: signature, ownValue: ownValue, formScope: formScope, metadata: {
                    id: Number(el.getAttribute('data-ah-id')), identity: identity(doc).identity + ':' + state.identity,
                    fingerprint: state.fingerprint, scopeIdentity: state.scopeIdentity,
                    tag: tag, type: type, label: sensitive(el) ? '[redacted]' : fieldLabel(el),
                    href: tag === 'a' ? (el.href || '') : '',
                    target: el.getAttribute('target') || ((doc.querySelector('base[target]') || {}).target || ''),
                    frameURL: doc.URL, topFrame: doc === document,
                    hasClickHandler: !!el.closest('[onclick], [role="button"], [role="tab"], [aria-expanded], [aria-controls], [aria-haspopup], [download], [data-method], [data-action], [data-remote]'),
                    navigationCandidate: navigationCandidate,
                    sensitive: sensitive(el), editable: !el.matches(':disabled') && !el.readOnly && !sensitive(el)
                        && (tag === 'textarea' || tag === 'select' || (tag === 'input' && ['text', 'search', 'email', 'url', 'tel', 'number', 'date', 'datetime-local', 'month', 'time', 'week', ''].indexOf(type) >= 0)),
                    selectOptions: !sensitive(el) && tag === 'select' ? Array.from(el.options).slice(0, \(InteractionLimits.selectOptions)).map(function(o) { return o.value.slice(0, 200); }) : [],
                    formIdentity: form ? identity(doc).identity + ':' + identity(form).identity : '',
                    formFields: formFields, formTruncated: truncated,
                    controlKind: controlKind, formAction: form ? form.action : null, formContract: formContract, fieldName: el.name || '',
                    fillable: !sensitive(el) && (tag === 'textarea' || tag === 'select' || (tag === 'input' && ['text', 'search', 'email', 'url', 'tel', 'number', 'date', 'datetime-local', 'month', 'time', 'week', ''].indexOf(type) >= 0))
                }};
            };
            var lines = [], offset = 0;
            function append(line) {
                lines.push(line);
                offset += line.length + 1;
            }
            append('Title: ' + (document.title || '(untitled)'));
            append('URL: ' + location.origin + location.pathname + ' viewport=' + innerWidth + 'x' + innerHeight);

            var visited = 0, clipped = false;
            function describe(el) {
                if (!window.__ahTrustedIDs || window.__ahTrustedIDs.get(el) !== el.getAttribute('data-ah-id')) return null;
                if (requestedElement !== null && Number(el.getAttribute('data-ah-id')) !== requestedElement) return null;
                var rect = el.getBoundingClientRect();
                if (rect.width === 0 || rect.height === 0) return null;
                var tag = el.tagName.toLowerCase();
                var role = el.getAttribute('role') || '';
                var x = rect.x, y = rect.y, win = el.ownerDocument.defaultView;
                while (win !== window) {
                    var host = win.frameElement, parent = host.getBoundingClientRect();
                    x += parent.left + host.clientLeft; y += parent.top + host.clientTop; win = win.parent;
                }
                var box = [[x, y], [rect.width, rect.height]];
                var isSensitive = sensitive(el);
                var text = (isSensitive ? '[redacted]' : (el.innerText || el.value || el.placeholder || el.getAttribute('aria-label') || '')).trim().replace(/\\s+/g, ' ').slice(0, 60);
                var type = el.getAttribute('type') || '';
                var line = '[' + el.getAttribute('data-ah-id') + '] <' + tag + (type ? ' type=' + type : '') + (role ? ' role=' + role : '') + '> ' + text;
                // 只向模型披露处理器是否存在，避免带出脚本内容。
                var onclick = el.getAttribute('onclick') || '';
                if (onclick) line += ' [has click handler]';
                var href = el.getAttribute('href') || '';
                if (href && href.indexOf('javascript:') === 0) line += ' [script link]';
                var state = window.__ahBrowserState(el);
                // Duplicate IDs, including ones forged by the page, must never identify an action.
                var id = el.getAttribute('data-ah-id');
                if (observed.has(id)) {
                    observed.set(id, null);
                    return null;
                }
                observed.set(id, { element: el, state: state });
                state.metadata.bounds = box;
                line += ' box=' + JSON.stringify(box);
                observations.push({ end: offset + line.length, metadata: state.metadata });
                if (state.metadata.formIdentity) line += ' | form=' + state.metadata.formIdentity;
                if (state.metadata.controlKind) line += ' | candidate=' + state.metadata.controlKind + ' (requires policy review)';
                if (/^(input|textarea|select|button)$/.test(tag)) {
                    line += ' | disabled=' + String(el.disabled || el.matches(':disabled')) + ' | readonly=' + String(!!el.readOnly);
                }
                if (!state.metadata.sensitive && /^(input|textarea|select)$/.test(tag)) {
                    line += ' | name=' + JSON.stringify(String(el.name || '').slice(0, 120));
                    line += ' | value=' + String(el.value || '').slice(0, 200);
                    if (/checkbox|radio/.test(el.type || '')) line += ' | checked=' + String(el.checked);
                    if (tag === 'select') {
                        var optionLimit = requestedElement !== null ? 200 : 30;
                        line += ' | options=' + Array.from(el.options).slice(0, optionLimit).map(function(o) {
                            return JSON.stringify({value: o.value.slice(0, 200), label: o.text.slice(0, 200),
                                disabled: o.disabled || (o.parentElement.tagName === 'OPTGROUP' && o.parentElement.disabled)});
                        }).join(', ');
                        if (el.options.length > optionLimit) line += ' | options_truncated=true';
                    }
                }
                if (requestedElement !== null && state.metadata.formFields.length) {
                    line += '\\nForm state: ' + JSON.stringify(state.metadata.formFields);
                }
                return line;
            }

            function collectDoc(doc, label) {
                if (offset >= \(InteractionLimits.text)) { clipped = true; return; }
                var body = requestedElement === null ? redactedText(doc, 4001).trim() : '';
                if (body.length > 4000) body = body.slice(0, 4000) + '\\n...(truncated)';
                append(label ? ('--- Frame ' + label + ' Text ---') : '--- Page Text ---');
                append(body || '(empty)');
                append(label ? ('--- Frame ' + label + ' Elements ---') : '--- Interactive Elements (use data-ah-id to click/fill) ---');
                var nodes = doc.querySelectorAll('[data-ah-id]');
                var count = 0;
                for (var i = 0; i < nodes.length; i++) {
                    if (offset >= \(InteractionLimits.text) || ++visited > \(InteractionLimits.visited) || observations.length >= \(InteractionLimits.nodes)) { clipped = true; break; }
                    var line = describe(nodes[i]);
                    if (line) { append(line); count++; }
                }
                if (count === 0) append('(no tagged elements)');
            }

            const frames = visitFrames(collectDoc);
            const crossOriginFrames = frames.crossOriginFrames;
            clipped ||= frames.clipped;
            let prefixLength = 0;
            if (crossOriginFrames.length > 0) {
                var notice = ['--- Cross-Origin Frames (unreachable from this page) ---']
                    .concat(crossOriginFrames)
                    .concat(['Hint: use browser_open on a frame src above to load it as a top-level page, then read/click inside it directly.']);
                prefixLength = notice.join('\\n').length + 1;
                lines = notice.concat(lines);
            }
            var out = lines.join('\\n') + (clipped ? '\\n...(truncated)' : '');
            if (out.length > \(InteractionLimits.text)) out = out.slice(0, \(InteractionLimits.text)) + '\\n...(truncated)';
            var visible = observations.filter(function(o) {
                const id = String(o.metadata.id);
                if (prefixLength + o.end <= \(InteractionLimits.text) && observed.get(id)) return true;
                observed.delete(id);
                return false;
            }).map(function(o) { return o.metadata; });
            window.__ahQuiet?.watchRevision?.();
            return JSON.stringify({ text: out, elements: visible, revision: window.__ahQuiet?.count ?? 0 });
        })();
        """
    }

    static let fitToWidth = """
    (() => {
        const root = document.documentElement;
        root.style.zoom = '';
        const width = Math.max(root.scrollWidth, document.body?.scrollWidth || 0);
        if (width > 0 && innerWidth > 0) root.style.zoom = String(Math.max(0.25,Math.min(3,innerWidth / width)));
        return 'done';
    })()
    """

    static let elementTagging = """
    (function() {
        if (window.__ahTaggerInstalled) return;
        window.__ahTaggerInstalled = true;
        var counter = 0, visited = 0;
        var ids = window.__ahTrustedIDs = new WeakMap();
        var observed = new WeakSet();
        function tagDoc(doc) {
            try {
                var nodes = doc.querySelectorAll('a, button, input, select, textarea, [role="button"], [onclick]');
                for (var i = 0; i < nodes.length; i++) {
                    var el = nodes[i];
                    if (++visited > \(InteractionLimits.visited)) break;
                    if (!ids.has(el)) ids.set(el, String(++counter));
                    if (el.getAttribute('data-ah-id') !== ids.get(el)) el.setAttribute('data-ah-id', ids.get(el));
                }
            } catch (e) {}
        }
        function observeDoc(doc) {
            if (observed.has(doc)) return;
            try {
                observed.add(doc);
                var observer = new MutationObserver(scheduleTag);
                observer.observe(doc.documentElement, { childList: true, subtree: true });
                doc.addEventListener('load', scheduleTag, true);
            } catch (e) {}
        }
        function walk(doc, depth = 0) {
            if (depth === 0) visited = 0;
            if (depth > \(InteractionLimits.depth) || ++visited > \(InteractionLimits.visited)) return;
            tagDoc(doc);
            observeDoc(doc);
            var frames = doc.querySelectorAll('iframe, frame');
            for (var i = 0; i < frames.length; i++) {
                try {
                    var child = frames[i].contentDocument;
                    if (child) walk(child, depth+1);
                } catch (e) { /* 跨域 frame 不可达，跳过 */ }
            }
        }
        var pending = null;
        function scheduleTag() {
            if (pending) clearTimeout(pending);
            pending = setTimeout(function() { walk(document); }, \(InteractionLimits.tagDebounceMS));
        }
        window.__ahRefreshElements = function() { walk(document); };
        walk(document);
        // 子 frame 常晚于主文档加载：页面再次可见时补扫（老系统 frameset 场景）
        document.addEventListener('visibilitychange', function() { if (!document.hidden) scheduleTag(); });
    })();
    """

    static let document = """
    (function() {
        var clone = document.documentElement.cloneNode(true);
        clone.querySelectorAll('script,style,noscript,form,input,textarea,select,iframe,frame').forEach(function(n) { n.remove(); });
        var html = clone.outerHTML;
        return JSON.stringify({ html: html.slice(0, 2097152), truncated: html.length > 2097152 });
    })();
    """

    static let quote = """
    (() => {
        \(BrowserDOMScripts.redactionHelper)
        const body = redactedText(document, 8000);
        return body;
    })()
    """

    static func click(elementId: Int, expected: BrowserElementSnapshot, px: String, py: String) -> String {
        """
        (function() {
            \(BrowserDOMScripts.findElement(elementId))
            var saved = window.__ahReadElements && window.__ahReadElements.get(String(\(elementId)));
            if (!saved || saved.element !== el) return 'ERROR: stale element; read the page again';
            var current = window.__ahBrowserState && window.__ahBrowserState(el);
            if (!current || current.metadata.fingerprint !== \(expected.fingerprint.jsEscapedLiteral)) return 'ERROR: element or form changed; read the page again';
            if (el.matches(':disabled')) return 'ERROR: element disabled';
            var px = \(px), py = \(py);
            if (px !== null) {
                var doc = document, hit = doc.elementFromPoint(px, py);
                while (hit && /^(IFRAME|FRAME)$/.test(hit.tagName) && hit.contentDocument) {
                    var r = hit.getBoundingClientRect(); px -= r.left + hit.clientLeft; py -= r.top + hit.clientTop;
                    doc = hit.contentDocument; hit = doc.elementFromPoint(px, py);
                }
                if (!hit || !el.contains(hit)) return 'ERROR: coordinate target changed';
            }
            var rect = el.getBoundingClientRect();
            if (rect.width === 0 || rect.height === 0) return 'ERROR: element not visible';
            if (\(expected.navigationURL != nil ? "true" : "false")) return 'NATIVE_NAVIGATION_READY';
            el.scrollIntoView({ block: 'center' });
            el.click();
            return 'Click dispatched. Verify the resulting page state with browser_read before claiming completion.';
        })();
        """
    }

    static func evaluate(_ script: String) -> String {
        """
        (function() {
            \(BrowserDOMScripts.frameHelper)
            try {
                var result = eval(\(script.jsEscapedLiteral));
                if (result === undefined) return 'undefined';
                try {
                    var json = JSON.stringify(result);
                    return json === undefined ? String(result) : json;
                } catch (e) { return String(result); }
            } catch (e) {
                var msg = 'ERROR: ' + (e && e.message ? e.message : e);
                // 报错文本形态不可预测（各 WKWebView 版本/站点拦截器不同），只要有跨域 frame 就附提示
                var crossFrames = visitFrames(() => null).crossOriginFrames;
                if (crossFrames.length > 0) {
                    msg += ' (cross-origin frames unreachable — open one of these src URLs with browser_open first: ' + crossFrames.join(' | ') + ')';
                }
                return msg;
            }
        })();
        """
    }

    static func scrollTo(_ elementId: Int) -> String {
        """
        (function() {
            \(BrowserDOMScripts.findElement(elementId))
            el.scrollIntoView({ block: 'center' });
            return 'scrolled to element \(elementId)';
        })();
        """
    }

    static func scroll(direction: String, pages: Int) -> String {
        """
        (function() {
            var step = Math.max(window.innerHeight - 80, 200);
            for (var i = 0; i < \(pages); i++) {
                window.scrollBy({ top: \(direction == "up" ? "-" : "+")step, behavior: 'instant' });
            }
            return 'scrolled \(direction) \(pages) page(s)';
        })();
        """
    }

    static let scrollSummary = """
    (function() {
        \(BrowserDOMScripts.sensitiveHelper)
        var lines = [];
        lines.push('Scroll position: ' + Math.round(window.scrollY) + ' / ' + Math.max(document.documentElement.scrollHeight, 0) + 'px (viewport ' + window.innerHeight + 'px)');
        if (window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 4) {
            lines.push('(at bottom of page)');
        }
        var nodes = document.querySelectorAll('[data-ah-id]');
        var visible = [];
        for (var i = 0; i < nodes.length && visible.length < 80; i++) {
            var el = nodes[i];
            var rect = el.getBoundingClientRect();
            if (rect.top >= 0 && rect.top < window.innerHeight && rect.width > 0) {
                var tag = el.tagName.toLowerCase();
                var type = el.getAttribute('type') || '';
                var text = (sensitive(el) ? '[redacted]' : (el.innerText || el.value || el.placeholder || el.getAttribute('aria-label') || '')).trim().replace(/\\s+/g, ' ').slice(0, 60);
                visible.push('[' + el.getAttribute('data-ah-id') + '] <' + tag + (type ? ' type=' + type : '') + '> ' + text);
            }
        }
        lines.push('--- Visible Interactive Elements ---');
        lines.push(visible.length ? visible.join('\\n') : '(none visible)');
        return lines.join('\\n');
    })();
    """

    static func prepareFillPlan(_ plan: BrowserInteractionArguments.Fill, planID: UUID, encoded: String) -> String {
        """
        (function() {
            var anchor = window.__ahReadElements && window.__ahReadElements.get(String(\(plan.anchor.id)));
            if (!anchor || !anchor.element.isConnected) return JSON.stringify({status:'error', message:'stale form'});
            var current = window.__ahBrowserState(anchor.element);
            if (current.metadata.fingerprint !== \(plan.anchor.fingerprint.jsEscapedLiteral)) return JSON.stringify({status:'error', message:'form changed before filling'});
            var form = anchor.element.form || anchor.element.closest('form');
            var steps = \(encoded);
            var used = new Set();
            for (var i = 0; i < steps.length; i++) {
                var step = steps[i];
                var saved = step.id ? window.__ahReadElements.get(step.id) : null;
                if (step.id && (!saved || !saved.element.isConnected || window.__ahBrowserState(saved.element).metadata.fingerprint !== step.fingerprint)) return JSON.stringify({status:'error', message:'stale field'});
                var el = saved && saved.element;
                if (el) {
                    if (used.has(el)) return JSON.stringify({status:'error', message:'duplicate field'});
                    used.add(el);
                    if (!step.wait) {
                        if (el.matches(':disabled') || el.readOnly) return JSON.stringify({status:'error', message:'field not ready'});
                        if (el.options && !Array.from(el.options).some(o => o.value === step.value && !o.matches(':disabled'))) return JSON.stringify({status:'error', message:'option not ready'});
                        var probe = el.cloneNode(true); probe.value = step.value;
                        if (probe.value !== step.value) return JSON.stringify({status:'error', message:'value cannot be represented'});
                    }
                }
                step.element = el;
                step.scope = saved && saved.state.scope;
                step.ownValue = saved && saved.state.ownValue;
            }
            window.__ahFillPlan = { id: \(planID.uuidString.jsEscapedLiteral), anchor: anchor.element,
                form: form, formScope: current.formScope, doc: anchor.element.ownerDocument,
                hidden: form ? JSON.stringify(Array.from(form.elements).filter(function(f) { return f.type === 'hidden'; }).map(function(f) { return [f.name, f.value]; })) : '',
                steps: steps, next: 0 };
            return JSON.stringify({status:'ready', message:''});
        })();
        """
    }

    static func fillStep(_ planID: UUID, index: Int) -> String {
        """
        (function() {
            var p = window.__ahFillPlan;
            if (!p || p.id !== \(planID.uuidString.jsEscapedLiteral) || p.next !== \(index)) return JSON.stringify({status:'error', message:'plan identity changed'});
            if ((p.form ? !p.form.isConnected : !p.anchor.isConnected) || p.anchor.ownerDocument !== p.doc) return JSON.stringify({status:'error', message:'form replaced'});
            if (window.__ahBrowserState(p.form || p.anchor).formScope !== p.formScope) return JSON.stringify({status:'error', message:'form destination changed'});
            if (p.form && JSON.stringify(Array.from(p.form.elements).filter(function(f) { return f.type === 'hidden'; }).map(function(f) { return [f.name, f.value]; })) !== p.hidden) return JSON.stringify({status:'error', message:'hidden business state changed'});
            var step = p.steps[p.next], el = step.element;
            if (el && !el.isConnected && step.wait && p.form) {
                var replacements = Array.from(p.form.elements).filter(function(f) {
                    return step.element.name ? f.name === step.element.name : (step.element.id && f.id === step.element.id);
                });
                if (!replacements.length) return JSON.stringify({status:'wait', message:'dependent field replacement'});
                if (replacements.length !== 1) return JSON.stringify({status:'error', message:'ambiguous replacement field'});
                el = replacements[0];
            }
            if (!el) {
                var matches = Array.from(p.form.elements).filter(function(f) { return f.name === step.name; });
                if (!matches.length) return JSON.stringify({status:'wait', message:'dependent field'});
                if (matches.length !== 1) return JSON.stringify({status:'error', message:'ambiguous deferred field'});
                el = matches[0];
            }
            if (!el.isConnected || el.ownerDocument !== p.doc || (el.form || el.closest('form')) !== p.form) return JSON.stringify({status:'error', message:'field replaced'});
            var current = window.__ahBrowserState(el);
            if (step.element && (current.scope !== step.scope || current.ownValue !== step.ownValue)) {
                // Explicitly deferred selects may change disabled/options state, never name/type/handler/destination.
                if (!step.wait || (current.ownValue !== step.ownValue && el.tagName !== 'SELECT')) return JSON.stringify({status:'error', message:'field changed'});
                var before = JSON.parse(step.scope), after = JSON.parse(current.scope);
                before[0] = before[0].filter(function(a) { return a[0] !== 'disabled'; });
                after[0] = after[0].filter(function(a) { return a[0] !== 'disabled'; });
                if (JSON.stringify(before) !== JSON.stringify(after)) return JSON.stringify({status:'error', message:'field contract changed'});
            }
            if (current.metadata.sensitive || !current.metadata.fillable) return JSON.stringify({status:'error', message:'sensitive or unsupported field'});
            if (el.matches(':disabled') || el.readOnly) return JSON.stringify({status:'wait', message:'field not ready'});
            var rect = el.getBoundingClientRect();
            if (!rect.width || !rect.height) return JSON.stringify({status:'wait', message:'field not visible'});
            if (el.tagName.toLowerCase() === 'select' && !Array.from(el.options).some(function(o) { return o.value === step.value && !o.matches(':disabled'); })) return JSON.stringify({status:'wait', message:'option not ready'});
            var tag = el.tagName.toLowerCase();
            // Check representability before dispatching any event for this field.
            var probe = el.cloneNode(true); probe.value = step.value;
            if (probe.value !== step.value) return JSON.stringify({status:'error', message:'value cannot be represented'});
            p.next++;
            if (tag === 'select') el.value = step.value;
            else {
                var proto = el.ownerDocument.defaultView[tag === 'textarea' ? 'HTMLTextAreaElement' : 'HTMLInputElement'].prototype;
                Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, step.value);
                el.dispatchEvent(new el.ownerDocument.defaultView.Event('input', { bubbles: true }));
            }
            el.dispatchEvent(new el.ownerDocument.defaultView.Event('change', { bubbles: true }));
            if (el.value !== step.value) return JSON.stringify({status:'dispatched_error', message:'value did not persist'});
            return JSON.stringify({status:'filled', message:''});
        })();
        """
    }

    static let elementCount = """
    (function() {
        \(BrowserDOMScripts.frameHelper)
        var total = 0;
        visitFrames(doc => { total += doc.querySelectorAll('[data-ah-id]').length; });
        return String(total);
    })();
    """

    static func finishFillPlan(_ id: UUID) -> String {
        """
        if (window.__ahFillPlan?.id === \(id.uuidString.jsEscapedLiteral)) window.__ahFillPlan = null;
        """
    }
}

extension BrowserStability {
    // Only counts cross worlds. No URL, headers, body, credentials or authorization
    // cross this signal. A broken or hostile signal can at most delay a bounded wait.
    static let networkListener = """
    (() => {
        try { if (top !== self && top.location.origin !== location.origin) return; } catch { return; }
        if (window.__ahNetwork) return;
        const state = window.__ahNetwork = { pending: 0 };
        document.addEventListener('__agroom_request_count', e => {
            const n = e.detail;
            if (Number.isSafeInteger(n) && n >= 0) {
                state.pending = n;
                if (top.__ahQuiet) top.__ahQuiet.busy();
            }
        }, true);
    })()
    """
    static let networkReporter = """
    (() => {
        try { if (top !== self && top.location.origin !== location.origin) return; } catch { return; }
        let pending = 0;
        const signal = () => document.dispatchEvent(new CustomEvent('__agroom_request_count', {detail:pending}));
        const begin = () => { pending++; signal(); let open=true; return () => {
            if (open) { open=false; pending--; signal(); }
        }; };
        const fetch = window.fetch;
        if (fetch) window.fetch = function(...args) {
            const end = begin();
            try { return Reflect.apply(fetch, this, args).then(
                value => { end(); return value; }, error => { end(); throw error; }); }
            catch (error) { end(); throw error; }
        };
        const send = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.send = function(...args) {
            const end = begin();
            this.addEventListener('loadend', end, {once:true});
            try { return Reflect.apply(send, this, args); }
            catch (error) { this.removeEventListener('loadend', end); end(); throw error; }
        };
    })()
    """

    // The isolated observer sees completed resources, DOM activity, document readiness and
    // scrolls. Silence is a readiness signal, never proof of a successful site operation.
    static let probe = readinessProbe(approval: false)
    static let approvalProbe = readinessProbe(approval: true)

    private static func readinessProbe(approval: Bool) -> String {
        """
        (() => {
            if (\(approval ? "true" : "false") && !window.__ahQuiet?.stop) return 'expired';
            // Readiness ignores animation churn. Approval is invalidated on the first DOM change.
            const state = window.__ahQuiet ??= {count: 0, activity: 0};
            if (!state.stop) {
                const busy = state.busy = () => { state.count++; state.activity++; };
                const changes = new MutationObserver(busy);
                changes.observe(document, {subtree:true, childList:true,
                    attributeFilter:['src','href','value','checked','disabled','readonly','selected','hidden']});
                // One mutation is enough to invalidate an approval or a capture. Only arm this
                // broader observer when actually taking a snapshot, never on each readiness poll.
                const revision = new MutationObserver(() => {
                    state.count++;
                    revision.disconnect();
                });
                state.watchRevision = () => revision.observe(document,
                    {subtree:true, attributes:true, characterData:true, childList:true});
                let resources;
                try { resources = new PerformanceObserver(busy); resources.observe({entryTypes:['resource']}); } catch {}
                window.addEventListener('scroll', busy, true);
                window.addEventListener('load', busy, true);
                state.stop = () => {
                    changes.disconnect();
                    revision.disconnect();
                    state.watchRevision = null;
                    resources?.disconnect();
                    window.removeEventListener('scroll', busy, true);
                    window.removeEventListener('load', busy, true);
                    window.removeEventListener('pagehide', state.stop);
                    clearTimeout(state.timer);
                    state.stop = null;
                    busy(); // Observations cannot be reused across an unobserved interval.
                };
                window.addEventListener('pagehide', state.stop);
            }
            clearTimeout(state.timer);
            state.timer = setTimeout(state.stop, 30000);
            let visited = 0;
            function idle(win, depth) {
                if (++visited > \(InteractionLimits.visited) || depth > \(InteractionLimits.depth)) return false;
                if (win.__ahNetwork && win.__ahNetwork.pending !== 0) return false;
                for (let i = 0; i < win.frames.length; i++) {
                    try { let child = win.frames[i]; if (child.document && !idle(child, depth+1)) return false; } catch {}
                }
                return true;
            }
            return document.readyState === 'complete' && idle(window, 0) ? String(\(approval ? "state.count" : "state.activity")) : 'loading';
        })()
        """
    }

    static let privacy = """
    (() => {
        \(BrowserDOMScripts.sensitiveHelper)
        let masks = [], count = 0;
        function walk(doc, x, y, depth) {
            if (depth > \(InteractionLimits.depth)) throw Error();
            for (const e of doc.querySelectorAll('input, textarea, select, iframe, frame, [contenteditable], [autocomplete]')) {
                if (++count > \(InteractionLimits.visited)) throw Error();
                let b = e.getBoundingClientRect();
                if (!b.width || !b.height) continue;
                let ox = x + b.x, oy = y + b.y;
                if (/^(IFRAME|FRAME)$/.test(e.tagName) && e.contentDocument && doc.defaultView.getComputedStyle(e).transform === "none") {
                    walk(e.contentDocument, ox + e.clientLeft, oy + e.clientTop, depth+1);
                } else if (/^(IFRAME|FRAME)$/.test(e.tagName) || sensitive(e)) {
                    masks.push([[ox,oy],[b.width,b.height]]);
                }
            }
        }
        walk(document,0,0,0);
        window.__ahQuiet?.watchRevision?.();
        return JSON.stringify({viewport:[[0,0],[innerWidth,innerHeight]], masks, revision:window.__ahQuiet?.count ?? 0});
    })()
    """
}

private extension String {
    /// 将宿主字符串编码为 JavaScript 字符串字面量。
    var jsEscapedLiteral: String {
        // JSON string encoding handles all control characters and quote combinations.
        let data = try? JSONEncoder().encode(self)
        return String(data: data ?? Data(), encoding: .utf8)?
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029") ?? "\"\""
    }
}
