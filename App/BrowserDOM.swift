#if canImport(WebKit) && os(iOS)
import Foundation
import WebKit

/// Fixed JavaScript helpers executed exclusively inside an isolated
/// WKContentWorld via callAsyncJavaScript argument dictionaries. Never accepts
/// model-supplied script, never accesses cookies/storage, and never returns
/// editable or sensitive field values.
enum BrowserDOM {
    struct Binding {
        weak var browser: SaugerBrowser?
        weak var webView: WKWebView?
        let tabID: ObjectIdentifier
        let snapshotID: String
        let docToken: String
        let origin: String
        let path: String
        let issuedRefs: Set<Int>
    }

    struct ActionOutcome {
        let navigated: Bool
    }

    struct ScrollOutcome {
        let scrollY: Int
        let maxScrollY: Int
        let viewportHeight: Int
        let invalidated: Bool
    }

    @MainActor
    private static let contentWorld = WKContentWorld.world(name: "SaugerBrowserTools")

    @MainActor
    private static let componentWorld = WKContentWorld.world(name: "SaugerBrowserComponentScripts")

    private final class ScriptCallBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Any, Error>?
        private var timeoutTask: Task<Void, Never>?
        private var cancelled = false
        private var finished = false

        func attach(_ continuation: CheckedContinuation<Any, Error>) -> Bool {
            lock.lock()
            if cancelled || finished {
                finished = true
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return false
            }
            self.continuation = continuation
            lock.unlock()
            return true
        }

        func setTimeout(_ task: Task<Void, Never>) {
            lock.lock()
            if finished {
                lock.unlock()
                task.cancel()
                return
            }
            timeoutTask = task
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let active = continuation
            let timer = timeoutTask
            continuation = nil
            timeoutTask = nil
            finished = true
            lock.unlock()
            timer?.cancel()
            active?.resume(throwing: CancellationError())
        }

        func finish(_ result: Result<Any, Error>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let active = continuation
            let timer = timeoutTask
            continuation = nil
            timeoutTask = nil
            lock.unlock()
            timer?.cancel()
            active?.resume(with: result)
        }
    }

    @MainActor
    static func snapshot(
        in webView: WKWebView,
        snapshotID: String,
        docToken: String,
        expectedOrigin: String,
        expectedPath: String,
        offset: Int,
        timeout: Double
    ) async throws -> BrowserCommands.RawSnapshot {
        let arguments: [String: Any] = [
            "snapshotID": snapshotID,
            "docToken": docToken,
            "expectedOrigin": expectedOrigin,
            "expectedPath": expectedPath,
            "textOffset": offset,
            "maxTextChunkChars": BrowserCommands.maxTextChunkChars,
            "maxTextTotalChars": BrowserCommands.maxTextTotalChars,
            "maxElements": BrowserCommands.maxElements,
            "maxDOMNodes": BrowserCommands.maxDOMNodes,
            "maxTitleChars": BrowserCommands.maxTitleChars * 2,
            "maxLabelChars": BrowserCommands.maxLabelChars * 2
        ]
        let response = try await runScript(snapshotScript, arguments: arguments, in: webView, timeout: timeout)
        let elementsArray = response["elements"] as? [[String: Any]] ?? []
        var elements = [BrowserCommands.RawSnapshotElement]()
        elements.reserveCapacity(elementsArray.count)
        for item in elementsArray {
            guard let ref = intValue(item["ref"]),
                  let tag = item["tag"] as? String,
                  let role = item["role"] as? String else { continue }
            let label = item["label"] as? String ?? ""
            let type = item["type"] as? String
            let href = item["href"] as? String
            let inViewport = item["inViewport"] as? Bool ?? false
            let disabled = item["disabled"] as? Bool ?? false
            let optionCount = intValue(item["optionCount"])
            elements.append(BrowserCommands.RawSnapshotElement(
                ref: ref,
                tag: tag,
                role: role,
                type: type,
                label: label,
                href: href,
                inViewport: inViewport,
                disabled: disabled,
                optionCount: optionCount
            ))
        }
        return BrowserCommands.RawSnapshot(
            title: response["title"] as? String ?? "",
            pageVisible: response["pageVisible"] as? Bool ?? false,
            textTotal: intValue(response["textTotal"]) ?? 0,
            text: response["text"] as? String ?? "",
            nextOffset: intValue(response["nextOffset"]),
            textTruncatedByNodes: response["textTruncatedByNodes"] as? Bool ?? false,
            elements: elements,
            elementsTruncated: response["elementsTruncated"] as? Bool ?? false,
            redactedSensitiveFields: intValue(response["redactedSensitiveFields"]) ?? 0,
            redactedSensitiveActions: intValue(response["redactedSensitiveActions"]) ?? 0,
            scrollY: intValue(response["scrollY"]) ?? 0,
            maxScrollY: intValue(response["maxScrollY"]) ?? 0,
            viewportHeight: intValue(response["viewportHeight"]) ?? 0
        )
    }

    @MainActor
    static func click(
        in webView: WKWebView,
        binding: Binding,
        ref: Int,
        timeout: Double
    ) async throws -> ActionOutcome {
        let arguments: [String: Any] = [
            "snapshotID": binding.snapshotID,
            "docToken": binding.docToken,
            "expectedOrigin": binding.origin,
            "expectedPath": binding.path,
            "targetRef": ref
        ]
        let response = try await runScript(clickScript, arguments: arguments, in: webView, timeout: timeout)
        return ActionOutcome(navigated: response["navigated"] as? Bool ?? false)
    }

    @MainActor
    static func type(
        in webView: WKWebView,
        binding: Binding,
        ref: Int,
        text: String,
        timeout: Double
    ) async throws -> ActionOutcome {
        let arguments: [String: Any] = [
            "snapshotID": binding.snapshotID,
            "docToken": binding.docToken,
            "expectedOrigin": binding.origin,
            "expectedPath": binding.path,
            "targetRef": ref,
            "inputText": text
        ]
        let response = try await runScript(typeScript, arguments: arguments, in: webView, timeout: timeout)
        return ActionOutcome(navigated: response["navigated"] as? Bool ?? false)
    }

    @MainActor
    static func select(
        in webView: WKWebView,
        binding: Binding,
        ref: Int,
        value: String,
        timeout: Double
    ) async throws -> ActionOutcome {
        let arguments: [String: Any] = [
            "snapshotID": binding.snapshotID,
            "docToken": binding.docToken,
            "expectedOrigin": binding.origin,
            "expectedPath": binding.path,
            "targetRef": ref,
            "selectValue": value
        ]
        let response = try await runScript(selectScript, arguments: arguments, in: webView, timeout: timeout)
        return ActionOutcome(navigated: response["navigated"] as? Bool ?? false)
    }

    @MainActor
    static func press(
        in webView: WKWebView,
        binding: Binding,
        ref: Int,
        key: String,
        timeout: Double
    ) async throws -> ActionOutcome {
        let arguments: [String: Any] = [
            "snapshotID": binding.snapshotID,
            "docToken": binding.docToken,
            "expectedOrigin": binding.origin,
            "expectedPath": binding.path,
            "targetRef": ref,
            "pressKey": key
        ]
        let response = try await runScript(pressScript, arguments: arguments, in: webView, timeout: timeout)
        return ActionOutcome(navigated: response["navigated"] as? Bool ?? false)
    }

    @MainActor
    static func scroll(
        in webView: WKWebView,
        expectedOrigin: String,
        expectedPath: String,
        delta: Int,
        timeout: Double
    ) async throws -> ScrollOutcome {
        let arguments: [String: Any] = [
            "expectedOrigin": expectedOrigin,
            "expectedPath": expectedPath,
            "scrollDelta": delta
        ]
        let response = try await runScript(scrollScript, arguments: arguments, in: webView, timeout: timeout)
        return ScrollOutcome(
            scrollY: intValue(response["scrollY"]) ?? 0,
            maxScrollY: intValue(response["maxScrollY"]) ?? 0,
            viewportHeight: intValue(response["viewportHeight"]) ?? 0,
            invalidated: response["invalidated"] as? Bool ?? false
        )
    }

    @MainActor
    static func runComponentUserscript(
        _ script: String,
        expectedOrigin: String,
        expectedPath: String,
        in webView: WKWebView
    ) async {
        let arguments: [String: Any] = [
            "expectedOrigin": expectedOrigin,
            "expectedPath": expectedPath,
            "userCode": script
        ]
        let wrapper = #"""
        if (location.protocol !== 'https:' || location.origin !== expectedOrigin) {
            return { ok: false };
        }
        const fn = new Function(userCode);
        fn();
        return { ok: true };
        """#
        _ = try? await runScript(wrapper, arguments: arguments, in: webView, world: componentWorld, timeout: 5)
    }

    @MainActor
    static func runComponentTool(
        _ script: String,
        argumentsJSON: String,
        expectedOrigin: String,
        expectedPath: String,
        in webView: WKWebView,
        timeout: Double
    ) async throws -> String {
        let arguments: [String: Any] = [
            "expectedOrigin": expectedOrigin,
            "expectedPath": expectedPath,
            "toolCode": script,
            "toolArgsJSON": argumentsJSON
        ]
        let wrapper = #"""
        if (!document || !document.documentElement) {
            return { ok: false, error: '页面尚未就绪，请稍后重试' };
        }
        if (location.protocol !== 'https:' || location.origin !== expectedOrigin) {
            return { ok: false, error: '当前页面地址已变化或不在 HTTPS 白名单内' };
        }
        let parsedArgs = {};
        try {
            parsedArgs = JSON.parse(toolArgsJSON || '{}');
        } catch (_) {
            return { ok: false, error: '扩展工具参数 JSON 解析失败' };
        }
        try {
            const fn = new Function('args', 'return (async () => {\n' + toolCode + '\n})();');
            const out = await fn(parsedArgs);
            let text;
            if (typeof out === 'string') {
                text = out;
            } else if (out === undefined || out === null) {
                text = '';
            } else {
                text = JSON.stringify(out);
            }
            return { ok: true, output: String(text || '').slice(0, 16000) };
        } catch (err) {
            return { ok: false, error: '浏览器扩展执行异常：' + String(err && err.message ? err.message : err).slice(0, 200) };
        }
        """#
        let response = try await runScript(wrapper, arguments: arguments, in: webView, world: componentWorld, timeout: timeout)
        return response["output"] as? String ?? ""
    }

    @MainActor
    private static func runScript(
        _ body: String,
        arguments: [String: Any],
        in webView: WKWebView,
        world: WKContentWorld = contentWorld,
        timeout: Double
    ) async throws -> [String: Any] {
        try Task.checkCancellation()
        let box = ScriptCallBox()
        let nanoseconds = UInt64(max(1, timeout) * 1_000_000_000)
        let raw: Any = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard box.attach(continuation) else { return }
                let timer = Task {
                    do {
                        try await Task.sleep(nanoseconds: nanoseconds)
                        box.finish(.failure(Failure("浏览器操作超时，请稍后重试")))
                    } catch {
                        return
                    }
                }
                box.setTimeout(timer)
                webView.callAsyncJavaScript(
                    body,
                    arguments: arguments,
                    in: nil,
                    in: world
                ) { result in
                    switch result {
                    case .success(let value):
                        box.finish(.success(value))
                    case .failure(let error):
                        box.finish(.failure(Failure(mapWebKitError(error))))
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
        try Task.checkCancellation()
        guard let dict = raw as? [String: Any] else {
            throw Failure("浏览器返回了无效结果")
        }
        if let ok = dict["ok"] as? Bool, ok {
            return dict
        }
        let message = dict["error"] as? String ?? "浏览器操作失败，请重新读取 browser_snapshot"
        throw Failure(message)
    }

    private static func mapWebKitError(_ error: Error) -> String {
        if let failure = error as? Failure { return failure.errorDescription ?? "浏览器操作失败" }
        let nsError = error as NSError
        if nsError.domain == WKError.errorDomain {
            switch nsError.code {
            case WKError.webContentProcessTerminated.rawValue:
                return "网页进程已退出，请刷新页面"
            case WKError.javaScriptExceptionOccurred.rawValue:
                return "页面状态变化，脚本执行被中断，请重新读取 browser_snapshot"
            case WKError.javaScriptResultTypeIsUnsupported.rawValue:
                return "浏览器返回了不支持的数据格式"
            default:
                break
            }
        }
        return "浏览器操作失败：\(BrowserCommands.sanitizeSingleLine(error.localizedDescription, maxChars: 120))"
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let integer = value as? Int { return integer }
        guard let number = value as? NSNumber else { return nil }
        if String(cString: number.objCType) == "c" { return nil }
        return number.intValue
    }

    // MARK: - Isolated-World Fixed JavaScript

    private static let sharedHelpers = #"""
    const STATE_KEY = '__saugerBrowserStateV1';
    const LISTENERS_KEY = '__saugerBrowserListenersV1';
    const AUTO_BLOCK = new Set([
        'current-password', 'new-password', 'one-time-code', 'webauthn',
        'cc-name', 'cc-given-name', 'cc-additional-name', 'cc-family-name',
        'cc-number', 'cc-exp', 'cc-exp-month', 'cc-exp-year', 'cc-csc', 'cc-type',
        'transaction-currency', 'transaction-amount', 'iban', 'routing-number'
    ]);
    const AUTO_PREFIXES = new Set(['shipping', 'billing', 'home', 'work', 'mobile', 'fax', 'pager']);
    const ORDINARY_INPUT_TYPES = new Set(['text', 'search', 'email', 'url', 'tel', 'number']);
    const BUTTON_INPUT_TYPES = new Set(['submit', 'button', 'reset']);
    const SKIP_TEXT_TAGS = new Set([
        'SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'SVG', 'MATH',
        'IFRAME', 'OBJECT', 'EMBED', 'CANVAS', 'HEAD', 'META', 'LINK',
        'INPUT', 'TEXTAREA', 'SELECT', 'OPTION', 'OPTGROUP', 'DATALIST'
    ]);
    const BLOCK_TAGS = new Set([
        'P', 'DIV', 'LI', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6',
        'TR', 'BR', 'HR', 'SECTION', 'ARTICLE', 'HEADER', 'FOOTER',
        'NAV', 'MAIN', 'PRE', 'BLOCKQUOTE', 'DT', 'DD', 'TABLE', 'FORM'
    ]);
    const SENSITIVE_FIELD_RE = /\b(pass(word|wd|code|phrase)?|pwd|pin|secret|token|api key|access key|private key|auth code|recovery code|backup code|seed phrase|mnemonic|cipher|card (num(ber)?|no|holder|name|pan)|primary account|credit card|debit card|cc (num|number|exp|cvv|cvc|csc)|cvv2?|cvc2?|csc|expir(y|ation|e)|iban|swift|bic|routing (num(ber)?|no)|bank (acc(ount)?|num(ber)?|card)|account (num(ber)?|no)|wallet key|otp|2fa|mfa|totp|hotp|one time|verification code|verify code|sms code|security code|login code|captcha|recaptcha|hcaptcha|turnstile|ssn|social security|tax id|passport|driver licen[cs]e|national id|id card|digit \d+ (?:of )?\d+)\b|密码|口令|密钥|私钥|令牌|恢复码|助记词|安全码|卡号|银行卡|信用卡|借记卡|有效期|支付密码|转账金额|开户行|验证码|校验码|动态码|短信码|一次性|人机验证|图形验证|身份证|护照|社保号|纳税人识别号|第\s*\d+\s*位/i;
    const SENSITIVE_ACTION_RE = /\b(pay(\s+now)?|checkout|place\s+order|complete\s+purchase|buy\s+now|confirm\s+(payment|order|purchase|transfer|transaction|deletion|delete)|submit\s+payment|transfer(\s+now)?|send\s+money|wire\s+transfer|withdraw|authorize(\s+app|\s+access)?|approve(\s+request|\s+access|\s+transaction)?|grant\s+access|allow\s+access|delete\s+(account|repository|repo|project|organization|org|workspace|database|all\s+data)|close\s+account|deactivate\s+account|sign\s+transaction|connect\s+wallet|change\s+password|reset\s+password|disable\s+(2fa|mfa))\b|立即支付|确认支付|付款|提交订单|立即购买|确认下单|确认订单|转账|提现|确认转账|授权|允许访问|同意授权|批准|确认删除|注销账号|删除账号|删除账户|删除仓库|删除项目|签署|连接钱包|修改密码|重置密码|关闭双重验证|关闭两步验证|验证身份/i;
    const NUMBER_VALUE_RE = /^-?(\d+(\.\d*)?|\.\d+)$/;

    function normalizeClue(text) {
        return String(text || '')
            .replace(/([a-z0-9])([A-Z])/g, '$1 $2')
            .replace(/[_\-./:]+/g, ' ')
            .replace(/\s+/g, ' ')
            .toLowerCase();
    }

    function normalizePath(path) {
        const raw = typeof path === 'string' && path.length > 0 ? path : '/';
        return raw.replace(/%[0-9a-f]{2}/gi, (m) => m.toUpperCase());
    }

    function fail(message) {
        return { ok: false, error: message };
    }

    function getState() {
        return globalThis[STATE_KEY] || null;
    }

    function clearStateRefs(state) {
        if (!state) return;
        state.pageHidden = true;
        state.docToken = '';
        state.snapshotID = '';
        if (state.refs && typeof state.refs.clear === 'function') state.refs.clear();
    }

    function installLifecycleListeners() {
        if (globalThis[LISTENERS_KEY]) return;
        globalThis[LISTENERS_KEY] = true;
        const invalidate = () => clearStateRefs(getState());
        window.addEventListener('pagehide', invalidate, { capture: true });
        window.addEventListener('popstate', invalidate, { capture: true });
        window.addEventListener('hashchange', invalidate, { capture: true });
    }

    function verifyBase(expectedOrigin, expectedPath) {
        if (!document || !document.documentElement || !document.body) {
            return '页面尚未就绪，请稍后重试';
        }
        if (document.readyState === 'loading') {
            return '页面仍在加载，请稍后重试';
        }
        if (location.protocol !== 'https:') {
            return '只允许操作公开 HTTPS 页面';
        }
        if (location.origin !== expectedOrigin || normalizePath(location.pathname) !== expectedPath) {
            clearStateRefs(getState());
            return '页面地址已变化，请重新读取 browser_snapshot';
        }
        return null;
    }

    function isPageVisible() {
        return document.visibilityState === 'visible' && !document.hidden;
    }

    function hasDisabledAncestor(el) {
        let cur = el.parentElement;
        while (cur) {
            if (cur.tagName === 'FIELDSET' && cur.disabled) {
                const legend = cur.querySelector(':scope > legend');
                if (!legend || !legend.contains(el)) return true;
            }
            if (cur.getAttribute('aria-disabled') === 'true') return true;
            cur = cur.parentElement;
        }
        return false;
    }

    function isControlDisabled(el) {
        return Boolean(el.disabled || el.getAttribute('aria-disabled') === 'true' || hasDisabledAncestor(el));
    }

    function isClippedHidden(style) {
        const clip = style.clip || '';
        if (/rect\(\s*0(px)?\s*,\s*0(px)?\s*,\s*0(px)?\s*,\s*0(px)?\s*\)/i.test(clip)) return true;
        if (/rect\(\s*1px\s*,\s*1px\s*,\s*1px\s*,\s*1px\s*\)/i.test(clip)) return true;
        const clipPath = style.clipPath || '';
        if (/inset\(\s*(50|100)%/i.test(clipPath)) return true;
        return false;
    }

    function isNodeChainVisible(node, cache) {
        if (!node || node.nodeType !== 1) return false;
        if (cache.has(node)) return cache.get(node);
        if (node === document.documentElement) {
            const style = getComputedStyle(node);
            const ok = style.display !== 'none' && style.visibility !== 'hidden' && style.visibility !== 'collapse' && !node.hidden;
            cache.set(node, ok);
            return ok;
        }
        if (node.hidden || node.inert || node.hasAttribute('inert') || node.getAttribute('aria-hidden') === 'true') {
            cache.set(node, false);
            return false;
        }
        const style = getComputedStyle(node);
        if (style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse') {
            cache.set(node, false);
            return false;
        }
        const opacity = parseFloat(style.opacity);
        if ((!Number.isNaN(opacity) && opacity < 0.05) || isClippedHidden(style)) {
            cache.set(node, false);
            return false;
        }
        if (style.overflow === 'hidden' || style.overflow === 'clip') {
            const box = node.getBoundingClientRect();
            if (box && box.width <= 1 && box.height <= 1) {
                cache.set(node, false);
                return false;
            }
        }
        const parent = node.parentElement;
        const parentOk = parent ? isNodeChainVisible(parent, cache) : false;
        cache.set(node, parentOk);
        return parentOk;
    }

    function isElementVisible(el, cache) {
        if (!el || !el.isConnected || el.getRootNode() !== document) return false;
        if (!isNodeChainVisible(el, cache)) return false;
        const rect = el.getBoundingClientRect();
        if (!rect || rect.width < 2 || rect.height < 2) return false;
        if (rect.right + (window.scrollX || 0) < -10 || rect.bottom + (window.scrollY || 0) < -10) return false;
        return true;
    }

    function isInViewport(el) {
        const rect = el.getBoundingClientRect();
        return rect.bottom > 0 && rect.right > 0 && rect.top < (window.innerHeight || 0) && rect.left < (window.innerWidth || 0);
    }

    function readSafeElementText(el, limit) {
        if (!el || SKIP_TEXT_TAGS.has(el.tagName)) return '';
        const parts = [];
        let total = 0;
        const walker = document.createTreeWalker(el, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
            acceptNode(node) {
                if (node.nodeType === 1 && SKIP_TEXT_TAGS.has(node.tagName)) {
                    return NodeFilter.FILTER_REJECT;
                }
                return NodeFilter.FILTER_ACCEPT;
            }
        });
        while (total < limit) {
            const node = walker.nextNode();
            if (!node) break;
            if (node.nodeType !== 3) continue;
            const piece = String(node.nodeValue || '').replace(/\s+/g, ' ');
            if (!piece) continue;
            parts.push(piece);
            total += piece.length;
        }
        return parts.join('').replace(/\s+/g, ' ').trim().slice(0, limit);
    }

    function readLabelledBy(el) {
        const attr = el.getAttribute('aria-labelledby');
        if (!attr) return '';
        const parts = [];
        for (const id of attr.trim().split(/\s+/).slice(0, 4)) {
            const target = document.getElementById(id);
            const text = readSafeElementText(target, 80);
            if (text) parts.push(text);
        }
        return parts.join(' ').trim();
    }

    function readAssociatedLabels(el) {
        const parts = [];
        const list = el.labels;
        if (list && list.length > 0) {
            for (let i = 0; i < Math.min(list.length, 3); i++) {
                const text = readSafeElementText(list[i], 80);
                if (text) parts.push(text);
            }
        }
        return parts.join(' ').trim();
    }

    function getInputType(el) {
        if (el.tagName !== 'INPUT') return '';
        const raw = (el.getAttribute('type') || 'text').trim().toLowerCase();
        return raw || 'text';
    }

    function hasBlockedAutocomplete(el) {
        const ac = (el.getAttribute('autocomplete') || '').trim().toLowerCase();
        if (!ac) return false;
        for (const token of ac.split(/\s+/)) {
            if (!token || AUTO_PREFIXES.has(token) || token.startsWith('section-')) continue;
            if (AUTO_BLOCK.has(token)) return true;
        }
        return false;
    }

    function looksLikeOtpBoxGroup(el) {
        if (el.tagName !== 'INPUT') return false;
        if (el.maxLength !== 1) return false;
        const container = el.form || el.parentElement;
        if (!container) return false;
        const inputs = container.querySelectorAll('input');
        let singleCharCount = 0;
        for (let i = 0; i < Math.min(inputs.length, 24); i++) {
            const item = inputs[i];
            if (item.maxLength === 1 && getInputType(item) !== 'hidden') {
                singleCharCount++;
                if (singleCharCount >= 4) return true;
            }
        }
        return false;
    }

    function isSensitiveControl(el, depth) {
        if (!el || (depth || 0) > 2) return false;
        const tag = el.tagName;
        if (tag === 'LABEL' && el.control) {
            return isSensitiveControl(el.control, (depth || 0) + 1);
        }
        if (tag === 'INPUT') {
            const type = getInputType(el);
            if (type === 'password' || type === 'file' || type === 'hidden') return true;
        }
        if (hasBlockedAutocomplete(el)) return true;
        if (looksLikeOtpBoxGroup(el)) return true;
        const clues = normalizeClue([
            el.getAttribute('name') || '',
            el.getAttribute('id') || '',
            el.getAttribute('placeholder') || '',
            el.getAttribute('aria-label') || '',
            el.getAttribute('title') || '',
            el.getAttribute('data-testid') || '',
            readLabelledBy(el),
            readAssociatedLabels(el)
        ].join(' '));
        return SENSITIVE_FIELD_RE.test(clues);
    }

    function getButtonLikeText(el) {
        const tag = el.tagName;
        const aria = el.getAttribute('aria-label') || '';
        const labelled = readLabelledBy(el);
        const title = el.getAttribute('title') || '';
        let caption = '';
        if (tag === 'INPUT' && BUTTON_INPUT_TYPES.has(getInputType(el))) {
            caption = typeof el.value === 'string' ? el.value : '';
        } else if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') {
            caption = readSafeElementText(el, 240);
        }
        return (aria || labelled || caption || title).replace(/\s+/g, ' ').trim();
    }

    function getAllActionClues(el) {
        const tag = el.tagName;
        let caption = '';
        if (tag === 'INPUT' && BUTTON_INPUT_TYPES.has(getInputType(el))) {
            caption = typeof el.value === 'string' ? el.value : '';
        } else if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') {
            caption = readSafeElementText(el, 240);
        }
        return normalizeClue([
            el.getAttribute('aria-label') || '',
            readLabelledBy(el),
            readAssociatedLabels(el),
            el.getAttribute('title') || '',
            caption,
            el.getAttribute('name') || '',
            el.getAttribute('id') || '',
            el.getAttribute('data-testid') || ''
        ].join(' '));
    }

    function getControlLabel(el, maxLabelChars) {
        const tag = el.tagName;
        let text = '';
        if (tag === 'INPUT' && !BUTTON_INPUT_TYPES.has(getInputType(el))) {
            text = el.getAttribute('aria-label') || readLabelledBy(el) || readAssociatedLabels(el) || el.getAttribute('placeholder') || el.getAttribute('title') || '';
        } else if (tag === 'TEXTAREA' || tag === 'SELECT') {
            text = el.getAttribute('aria-label') || readLabelledBy(el) || readAssociatedLabels(el) || el.getAttribute('placeholder') || el.getAttribute('title') || '';
        } else {
            text = getButtonLikeText(el);
        }
        return String(text || '').replace(/\s+/g, ' ').trim().slice(0, maxLabelChars);
    }

    function isSensitiveAction(el) {
        const tag = el.tagName;
        const role = (el.getAttribute('role') || '').toLowerCase();
        const type = getInputType(el);
        const actionLike = tag === 'BUTTON' || tag === 'A' || role === 'button' || role === 'link' ||
            (tag === 'INPUT' && BUTTON_INPUT_TYPES.has(type));
        if (!actionLike) return false;
        return SENSITIVE_ACTION_RE.test(getAllActionClues(el));
    }

    function isSubmitControl(el) {
        const tag = el.tagName;
        if (tag === 'BUTTON') {
            const btnType = (el.getAttribute('type') || '').trim().toLowerCase();
            return btnType !== 'button' && btnType !== 'reset';
        }
        return tag === 'INPUT' && getInputType(el) === 'submit';
    }

    function formHasSensitiveContent(form) {
        if (!form || !form.elements) return false;
        if (form.elements.length > 200) return true;
        for (let i = 0; i < form.elements.length; i++) {
            const ctrl = form.elements[i];
            if (!ctrl || !ctrl.tagName) continue;
            if (ctrl.tagName === 'INPUT' && getInputType(ctrl) === 'hidden') continue;
            if (ctrl.tagName === 'INPUT' || ctrl.tagName === 'TEXTAREA' || ctrl.tagName === 'SELECT') {
                if (isSensitiveControl(ctrl, 0)) return true;
            }
            if (isSubmitControl(ctrl) && isSensitiveAction(ctrl)) return true;
        }
        return false;
    }

    function isOrdinaryEditable(el) {
        if (el.tagName === 'TEXTAREA') {
            return !el.readOnly && !isControlDisabled(el) && !isSensitiveControl(el, 0);
        }
        if (el.tagName === 'INPUT') {
            const type = getInputType(el);
            return ORDINARY_INPUT_TYPES.has(type) && !el.readOnly && !isControlDisabled(el) && !isSensitiveControl(el, 0);
        }
        return false;
    }

    function inferRole(el) {
        const explicit = (el.getAttribute('role') || '').trim().toLowerCase();
        if (explicit) return explicit;
        const tag = el.tagName;
        if (tag === 'A') return 'link';
        if (tag === 'BUTTON' || tag === 'SUMMARY') return 'button';
        if (tag === 'SELECT') return 'combobox';
        if (tag === 'TEXTAREA') return 'textbox';
        if (tag === 'INPUT') {
            const type = getInputType(el);
            if (type === 'search') return 'searchbox';
            if (type === 'checkbox') return 'checkbox';
            if (type === 'radio') return 'radio';
            if (BUTTON_INPUT_TYPES.has(type)) return 'button';
            return 'textbox';
        }
        return tag.toLowerCase();
    }

    function resolveSanitizedHref(el) {
        if (el.tagName !== 'A') return null;
        const raw = el.href;
        if (typeof raw !== 'string' || !raw.startsWith('https://')) return null;
        try {
            const parsed = new URL(raw);
            if (parsed.protocol !== 'https:' || parsed.username || parsed.password || parsed.port) return null;
            return parsed.origin + normalizePath(parsed.pathname);
        } catch (_) {
            return null;
        }
    }

    function resolveActionTarget(args) {
        const baseError = verifyBase(args.expectedOrigin, args.expectedPath);
        if (baseError) return { error: baseError };
        if (!isPageVisible()) {
            return { error: '浏览器页面当前不可见，已暂停交互操作' };
        }
        const state = getState();
        if (!state || state.pageHidden || state.document !== document) {
            return { error: '页面快照已失效，请重新读取 browser_snapshot' };
        }
        if (state.docToken !== args.docToken || state.snapshotID !== args.snapshotID) {
            return { error: '页面快照已过期，请重新读取 browser_snapshot' };
        }
        if (state.href !== location.href) {
            clearStateRefs(state);
            return { error: '页面地址已变化，请重新读取 browser_snapshot' };
        }
        const entry = state.refs.get(args.targetRef);
        if (!entry) {
            return { error: '未找到有效的元素编号，请重新读取 browser_snapshot' };
        }
        const el = entry.weak ? entry.weak.deref() : entry.el;
        if (!el || !el.isConnected || el.getRootNode() !== document) {
            state.refs.delete(args.targetRef);
            return { error: '目标元素已从页面移除，请重新读取 browser_snapshot' };
        }
        if (state.tokens.get(el) !== entry.token) {
            state.refs.delete(args.targetRef);
            return { error: '目标元素身份已变化，请重新读取 browser_snapshot' };
        }
        if (el.tagName !== entry.tag || getInputType(el) !== entry.type || (el.form || null) !== entry.form) {
            state.refs.delete(args.targetRef);
            return { error: '目标元素属性已变化，请重新读取 browser_snapshot' };
        }
        if (isSensitiveControl(el, 0)) {
            state.refs.delete(args.targetRef);
            return { error: '已阻止操作密码、支付、验证码或文件字段，请用户在浏览器中手动完成' };
        }
        const cache = new WeakMap();
        if (!isElementVisible(el, cache)) {
            return { error: '目标元素当前不可见，请滚动或重新读取 browser_snapshot' };
        }
        if (isControlDisabled(el)) {
            return { error: '目标元素当前处于禁用状态' };
        }
        return { state, el, cache };
    }

    function detectNavigationAfterAction(state, expectedOrigin, expectedPath) {
        if (state.pageHidden || state.href !== location.href ||
            location.origin !== expectedOrigin || normalizePath(location.pathname) !== expectedPath) {
            clearStateRefs(state);
            return true;
        }
        return false;
    }

    function readScrollMetrics() {
        const viewportHeight = Math.max(0, Math.round(window.innerHeight || 0));
        const scrollHeight = Math.max(0, Math.round((document.documentElement && document.documentElement.scrollHeight) || 0));
        return {
            scrollY: Math.max(0, Math.round(window.scrollY || 0)),
            maxScrollY: Math.max(0, scrollHeight - viewportHeight),
            viewportHeight
        };
    }

    function scrollInstantlyToView(el) {
        try {
            el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
        } catch (_) {
            el.scrollIntoView({ block: 'center', inline: 'nearest' });
        }
    }
    """#

    private static let snapshotScript = sharedHelpers + #"""
    const baseError = verifyBase(expectedOrigin, expectedPath);
    if (baseError) return fail(baseError);

    installLifecycleListeners();
    const state = {
        docToken: docToken,
        snapshotID: snapshotID,
        document: document,
        href: location.href,
        origin: expectedOrigin,
        path: expectedPath,
        pageHidden: false,
        refs: new Map(),
        tokens: new WeakMap(),
        nextRef: 1
    };
    globalThis[STATE_KEY] = state;

    const visCache = new WeakMap();
    const chunks = [];
    let textLength = 0;
    let visited = 0;
    let hitNodeLimit = false;
    let hitTextLimit = false;

    const filter = {
        acceptNode(node) {
            visited++;
            if (visited > maxDOMNodes) {
                hitNodeLimit = true;
                return NodeFilter.FILTER_REJECT;
            }
            if (node.nodeType === 1) {
                if (SKIP_TEXT_TAGS.has(node.tagName)) return NodeFilter.FILTER_REJECT;
                if (!isNodeChainVisible(node, visCache)) return NodeFilter.FILTER_REJECT;
                if (BLOCK_TAGS.has(node.tagName)) {
                    chunks.push('\n');
                    textLength += 1;
                }
                return NodeFilter.FILTER_ACCEPT;
            }
            if (node.nodeType === 3) {
                return NodeFilter.FILTER_ACCEPT;
            }
            return NodeFilter.FILTER_SKIP;
        }
    };

    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, filter);
    while (!hitNodeLimit && !hitTextLimit) {
        const node = walker.nextNode();
        if (!node) break;
        if (node.nodeType !== 3) continue;
        const parent = node.parentElement;
        if (!parent || !isNodeChainVisible(parent, visCache)) continue;
        const style = getComputedStyle(parent);
        const fontSize = parseFloat(style.fontSize);
        if (!Number.isNaN(fontSize) && fontSize < 1) continue;
        const bg = style.backgroundColor || '';
        if (bg && bg !== 'transparent' && bg !== 'rgba(0, 0, 0, 0)' && style.color === bg) continue;
        const piece = String(node.nodeValue || '').replace(/\s+/g, ' ');
        if (!piece) continue;
        if (piece === ' ') {
            const last = chunks.length > 0 ? chunks[chunks.length - 1] : '';
            if (!last || last.endsWith(' ') || last.endsWith('\n')) continue;
        }
        chunks.push(piece);
        textLength += piece.length;
        if (textLength >= maxTextTotalChars) {
            hitTextLimit = true;
            break;
        }
    }

    const combined = chunks.join('')
        .replace(/[ \t]+\n/g, '\n')
        .replace(/\n[ \t]+/g, '\n')
        .replace(/\n{3,}/g, '\n\n')
        .trim()
        .slice(0, maxTextTotalChars);

    const selector = 'a[href], button, input, textarea, select, summary, [role="button"], [role="link"], [role="checkbox"], [role="radio"], [role="tab"], [role="menuitem"], [role="switch"]';
    const candidates = document.querySelectorAll(selector);
    const elements = [];
    let elementsTruncated = false;
    let redactedSensitiveFields = 0;
    let redactedSensitiveActions = 0;

    for (let i = 0; i < candidates.length; i++) {
        const el = candidates[i];
        if (!el || el.tagName === 'INPUT' && getInputType(el) === 'hidden') continue;
        if (!isElementVisible(el, visCache)) continue;
        if (isSensitiveControl(el, 0)) {
            redactedSensitiveFields++;
            continue;
        }
        if (isSensitiveAction(el) || (isSubmitControl(el) && formHasSensitiveContent(el.form))) {
            redactedSensitiveActions++;
            continue;
        }
        if (elements.length >= maxElements) {
            elementsTruncated = true;
            break;
        }
        const ref = state.nextRef++;
        const token = snapshotID + ':' + ref + ':' + Math.random().toString(36).slice(2);
        state.tokens.set(el, token);
        const type = getInputType(el);
        state.refs.set(ref, {
            weak: typeof WeakRef === 'function' ? new WeakRef(el) : null,
            el: typeof WeakRef === 'function' ? null : el,
            token: token,
            tag: el.tagName,
            type: type,
            form: el.form || null
        });
        const item = {
            ref: ref,
            tag: el.tagName.toLowerCase(),
            role: inferRole(el),
            label: getControlLabel(el, maxLabelChars),
            inViewport: isInViewport(el),
            disabled: isControlDisabled(el)
        };
        if (el.tagName === 'INPUT' && type) item.type = type;
        const href = resolveSanitizedHref(el);
        if (href) item.href = href;
        if (el.tagName === 'SELECT') item.optionCount = el.options ? el.options.length : 0;
        elements.push(item);
    }

    const sliceEnd = textOffset + maxTextChunkChars;
    const metrics = readScrollMetrics();
    return {
        ok: true,
        title: String(document.title || '').slice(0, maxTitleChars),
        pageVisible: isPageVisible(),
        textTotal: combined.length,
        text: combined.slice(textOffset, sliceEnd),
        nextOffset: sliceEnd < combined.length ? sliceEnd : null,
        textTruncatedByNodes: hitNodeLimit || hitTextLimit,
        elements: elements,
        elementsTruncated: elementsTruncated,
        redactedSensitiveFields: redactedSensitiveFields,
        redactedSensitiveActions: redactedSensitiveActions,
        scrollY: metrics.scrollY,
        maxScrollY: metrics.maxScrollY,
        viewportHeight: metrics.viewportHeight
    };
    """#

    private static let clickScript = sharedHelpers + #"""
    const resolved = resolveActionTarget({ snapshotID, docToken, expectedOrigin, expectedPath, targetRef });
    if (resolved.error) return fail(resolved.error);
    const { state, el, cache } = resolved;

    if (isSensitiveAction(el)) {
        state.refs.delete(targetRef);
        return fail('涉及支付、授权或高危确认操作，请用户在浏览器中亲自完成');
    }
    if (isSubmitControl(el) && formHasSensitiveContent(el.form)) {
        return fail('该表单包含敏感字段或高危确认按钮，请用户在浏览器中手动提交');
    }

    scrollInstantlyToView(el);
    if (!isElementVisible(el, cache)) {
        return fail('滚动后目标元素不可见，请重新读取 browser_snapshot');
    }
    const rect = el.getBoundingClientRect();
    const cx = Math.max(1, Math.min((window.innerWidth || 1) - 1, rect.left + rect.width / 2));
    const cy = Math.max(1, Math.min((window.innerHeight || 1) - 1, rect.top + rect.height / 2));
    const hit = document.elementFromPoint(cx, cy);
    if (hit && hit !== el && !el.contains(hit) && !hit.contains(el) &&
        !(hit.tagName === 'LABEL' && hit.control === el)) {
        return fail('目标元素被其他浮层或内容遮挡，请关闭遮挡后重试');
    }

    if (typeof el.focus === 'function') {
        try { el.focus({ preventScroll: true }); } catch (_) {}
    }
    el.click();
    return {
        ok: true,
        navigated: detectNavigationAfterAction(state, expectedOrigin, expectedPath)
    };
    """#

    private static let typeScript = sharedHelpers + #"""
    const resolved = resolveActionTarget({ snapshotID, docToken, expectedOrigin, expectedPath, targetRef });
    if (resolved.error) return fail(resolved.error);
    const { state, el, cache } = resolved;

    if (el.isContentEditable) {
        return fail('暂不支持编辑富文本区域，请在浏览器中直接输入');
    }
    if (!isOrdinaryEditable(el)) {
        return fail('目标元素不是可编辑的普通输入框，或已被保护');
    }
    if (el.tagName === 'INPUT' && /[\r\n]/.test(inputText)) {
        return fail('单行输入框不允许包含换行符');
    }
    if (el.tagName === 'INPUT' && getInputType(el) === 'number' && inputText.length > 0 && !NUMBER_VALUE_RE.test(inputText)) {
        return fail('数字输入框仅接受有效的数字格式');
    }
    if (typeof el.maxLength === 'number' && el.maxLength > 0 && inputText.length > el.maxLength) {
        return fail('输入内容超过输入框长度限制');
    }

    scrollInstantlyToView(el);
    if (!isElementVisible(el, cache)) {
        return fail('滚动后目标输入框不可见，请重新读取 browser_snapshot');
    }
    try { el.focus({ preventScroll: true }); } catch (_) {}
    const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    const descriptor = Object.getOwnPropertyDescriptor(proto, 'value');
    if (descriptor && descriptor.set) {
        descriptor.set.call(el, inputText);
    } else {
        el.value = inputText;
    }
    try {
        el.dispatchEvent(new InputEvent('input', { bubbles: true, cancelable: false, data: inputText, inputType: 'insertText' }));
    } catch (_) {
        el.dispatchEvent(new Event('input', { bubbles: true, cancelable: false }));
    }
    el.dispatchEvent(new Event('change', { bubbles: true, cancelable: false }));
    return {
        ok: true,
        navigated: detectNavigationAfterAction(state, expectedOrigin, expectedPath)
    };
    """#

    private static let selectScript = sharedHelpers + #"""
    const resolved = resolveActionTarget({ snapshotID, docToken, expectedOrigin, expectedPath, targetRef });
    if (resolved.error) return fail(resolved.error);
    const { state, el, cache } = resolved;

    if (el.tagName !== 'SELECT') {
        return fail('目标元素不是下拉选择框');
    }
    if (el.multiple) {
        return fail('暂不支持多选下拉框，请在浏览器中手动选择');
    }
    const matches = [];
    for (let i = 0; i < el.options.length; i++) {
        const option = el.options[i];
        if (option.disabled) continue;
        if (option.parentElement && option.parentElement.tagName === 'OPTGROUP' && option.parentElement.disabled) continue;
        if (option.value === selectValue) matches.push(option);
    }
    if (matches.length === 0) {
        for (let i = 0; i < el.options.length; i++) {
            const option = el.options[i];
            if (option.disabled) continue;
            if (option.parentElement && option.parentElement.tagName === 'OPTGROUP' && option.parentElement.disabled) continue;
            if (String(option.textContent || '').trim() === selectValue) matches.push(option);
        }
    }
    if (matches.length === 0) return fail('未找到匹配的可用选项');
    if (matches.length > 1) return fail('匹配到多个相同选项，请在浏览器中手动选择');

    scrollInstantlyToView(el);
    if (!isElementVisible(el, cache)) {
        return fail('滚动后目标下拉框不可见，请重新读取 browser_snapshot');
    }
    try { el.focus({ preventScroll: true }); } catch (_) {}
    const descriptor = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value');
    if (descriptor && descriptor.set) {
        descriptor.set.call(el, matches[0].value);
    } else {
        el.value = matches[0].value;
    }
    el.dispatchEvent(new Event('input', { bubbles: true, cancelable: false }));
    el.dispatchEvent(new Event('change', { bubbles: true, cancelable: false }));
    return {
        ok: true,
        navigated: detectNavigationAfterAction(state, expectedOrigin, expectedPath)
    };
    """#

    private static let pressScript = sharedHelpers + #"""
    if (pressKey !== 'Enter') return fail('仅支持按键 Enter');
    const resolved = resolveActionTarget({ snapshotID, docToken, expectedOrigin, expectedPath, targetRef });
    if (resolved.error) return fail(resolved.error);
    const { state, el, cache } = resolved;

    if (el.tagName === 'TEXTAREA') {
        return fail('多行文本框不支持 Enter 提交，请点击对应提交按钮');
    }
    if (isSensitiveAction(el)) {
        state.refs.delete(targetRef);
        return fail('涉及支付、授权或高危确认操作，请用户在浏览器中亲自完成');
    }
    if (formHasSensitiveContent(el.form)) {
        return fail('该表单包含敏感字段或高危确认按钮，请用户在浏览器中手动提交');
    }

    scrollInstantlyToView(el);
    if (!isElementVisible(el, cache)) {
        return fail('滚动后目标元素不可见，请重新读取 browser_snapshot');
    }
    try { el.focus({ preventScroll: true }); } catch (_) {}
    const down = new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true });
    const allowDefault = el.dispatchEvent(down);
    el.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true }));
    if (allowDefault && el.form && el.tagName === 'INPUT' && ORDINARY_INPUT_TYPES.has(getInputType(el))) {
        if (!formHasSensitiveContent(el.form) && typeof el.form.requestSubmit === 'function') {
            try { el.form.requestSubmit(); } catch (_) {}
        }
    }
    return {
        ok: true,
        navigated: detectNavigationAfterAction(state, expectedOrigin, expectedPath)
    };
    """#

    private static let scrollScript = sharedHelpers + #"""
    const baseError = verifyBase(expectedOrigin, expectedPath);
    if (baseError) return fail(baseError);

    let invalidated = false;
    const state = getState();
    if (state && (state.pageHidden || state.href !== location.href || state.document !== document)) {
        clearStateRefs(state);
        invalidated = true;
    }

    try {
        window.scrollBy({ top: scrollDelta, left: 0, behavior: 'instant' });
    } catch (_) {
        window.scrollBy(0, scrollDelta);
    }
    const metrics = readScrollMetrics();
    return {
        ok: true,
        scrollY: metrics.scrollY,
        maxScrollY: metrics.maxScrollY,
        viewportHeight: metrics.viewportHeight,
        invalidated: invalidated
    };
    """#
}
#endif
