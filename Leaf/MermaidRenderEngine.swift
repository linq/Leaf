import AppKit
import CoreGraphics
import Foundation
import LeafCore
import WebKit

/// Resolved sRGB theme tokens passed to the Mermaid rendering engine.
/// Equality and hashing drive cache invalidation when Leaf's theme or system appearance changes.
struct MermaidThemeTokens: Equatable, Hashable, Sendable {
    let isDark: Bool
    let canvasBackgroundHex: String
    let foregroundHex: String
    let primaryColorHex: String
    let primaryBorderHex: String
    let secondaryColorHex: String
    let tertiaryColorHex: String
    let lineColorHex: String
    let accentHex: String
    let mutedHex: String

    static func from(palette: LeafThemePalette, appearance: NSAppearance) -> MermaidThemeTokens {
        var isDark = false
        var canvasBG = "#FFFFFF"
        var fg = "#333333"
        var primary = "#F8F8F8"
        var border = "#DFE2E5"
        var secondary = "#F3F4F6"
        var tertiary = "#FAFAFA"
        var line = "#777777"
        var accent = "#4183C4"
        var muted = "#777777"

        appearance.performAsCurrentDrawingAppearance {
            isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            canvasBG = Self.hexString(from: palette.canvasBackground)
            fg = Self.hexString(from: palette.primaryText)
            primary = Self.hexString(from: palette.codeBlockBackground)
            border = Self.hexString(from: palette.tableBorder)
            secondary = Self.hexString(from: palette.headerTintBackground, compositedOver: palette.canvasBackground)
            tertiary = Self.hexString(from: palette.codeBlockBackground)
            line = Self.hexString(from: palette.tertiaryText)
            accent = Self.hexString(from: palette.accent)
            muted = Self.hexString(from: palette.secondaryText)
        }

        return MermaidThemeTokens(
            isDark: isDark,
            canvasBackgroundHex: canvasBG,
            foregroundHex: fg,
            primaryColorHex: primary,
            primaryBorderHex: border,
            secondaryColorHex: secondary,
            tertiaryColorHex: tertiary,
            lineColorHex: line,
            accentHex: accent,
            mutedHex: muted
        )
    }

    private static func hexString(from color: NSColor, compositedOver background: NSColor? = nil) -> String {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        var r = srgb.redComponent
        var g = srgb.greenComponent
        var b = srgb.blueComponent
        let a = srgb.alphaComponent
        if a < 0.999, let bg = background?.usingColorSpace(.sRGB) {
            r = r * a + bg.redComponent * (1.0 - a)
            g = g * a + bg.greenComponent * (1.0 - a)
            b = b * a + bg.blueComponent * (1.0 - a)
        }
        let ri = Int((max(0, min(1, r)) * 255.0).rounded())
        let gi = Int((max(0, min(1, g)) * 255.0).rounded())
        let bi = Int((max(0, min(1, b)) * 255.0).rounded())
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }
}

struct MermaidRenderOutput: @unchecked Sendable {
    let image: CGImage
    let logicalSize: CGSize
    let svg: String
    let scale: CGFloat
    let theme: MermaidThemeTokens

    var estimatedBytes: Int {
        image.bytesPerRow * image.height + svg.utf8.count
    }
}

enum MermaidRenderError: LocalizedError, Equatable, Sendable {
    case emptySource
    case missingBundleResource
    case syntaxError(message: String, line: Int?)
    case renderFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptySource:
            return "Mermaid 内容为空"
        case .missingBundleResource:
            return "缺少内置 Mermaid 渲染资源"
        case .syntaxError(let message, let line):
            if let line {
                return "第 \(line) 行语法错误：\(message)"
            }
            return message
        case .renderFailed(let message):
            return message
        }
    }
}

@MainActor
protocol MermaidRendering: AnyObject {
    func render(
        source: String,
        theme: MermaidThemeTokens,
        scale: CGFloat,
        preferredWidth: CGFloat
    ) async throws -> MermaidRenderOutput

    func exportPNGData(
        from output: MermaidRenderOutput,
        backgroundColor: NSColor,
        padding: CGFloat
    ) -> Data?

    func sanitizedSVG(from rawSVG: String) -> String
}

/// Shared lazy offscreen WKWebView renderer for Mermaid diagrams.
/// - Zero WebKit allocation until the first Mermaid block actually renders.
/// - Serializes concurrent renders onto a single shared WebView and caches results in an LRU cache.
/// - Automatically tears down the WKWebView after an idle grace period so WebContent/Networking reclaim memory.
@MainActor
final class SharedWebKitMermaidRenderer: NSObject, MermaidRendering, WKNavigationDelegate {
    static let shared = SharedWebKitMermaidRenderer()

    private struct CacheKey: Hashable {
        let source: String
        let theme: MermaidThemeTokens
        let scaleTenths: Int
        let ganttWidthBucket: Int
    }

    private struct CacheEntry {
        let output: MermaidRenderOutput
        let cost: Int
    }

    private let maxCacheEntries = 48
    private let maxCacheBytes = 24 * 1024 * 1024
    private let idleTeardownDelay: Duration
    private let bundleScriptURLProvider: () -> URL?

    private var cachedMermaidJS: String?
    private var webView: WKWebView?
    private var isWebViewReady = false
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var renderSequence: Int = 0

    // Serialized FIFO queue so only one render touches `#host` at a time.
    private var isExecutingJob = false
    private var pendingTurnContinuations: [CheckedContinuation<Void, Never>] = []
    private var idleTeardownTask: Task<Void, Never>?

    // LRU cache
    private var cache: [CacheKey: CacheEntry] = [:]
    private var lruOrder: [CacheKey] = []
    private var cacheBytes: Int = 0

    /// Exposed for diagnostics and tests.
    var hasActiveWebView: Bool { webView != nil }

    init(
        idleTeardownDelay: Duration = .seconds(8),
        bundleScriptURLProvider: @escaping () -> URL? = {
            Bundle.main.url(forResource: "mermaid.min", withExtension: "js")
        }
    ) {
        self.idleTeardownDelay = idleTeardownDelay
        self.bundleScriptURLProvider = bundleScriptURLProvider
        super.init()
    }

    func render(
        source: String,
        theme: MermaidThemeTokens,
        scale: CGFloat,
        preferredWidth: CGFloat
    ) async throws -> MermaidRenderOutput {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MermaidRenderError.emptySource
        }

        let effectiveScale = max(1.0, min(3.0, scale))
        let isGantt = Self.isGanttSource(trimmed)
        let ganttWidth = isGantt ? max(560, min(1200, Int((preferredWidth / 40.0).rounded() * 40.0))) : 0
        let key = CacheKey(
            source: trimmed,
            theme: theme,
            scaleTenths: Int((effectiveScale * 10.0).rounded()),
            ganttWidthBucket: ganttWidth
        )

        if let cached = cachedOutput(for: key) {
            return cached
        }

        await acquireRenderTurn()
        defer { releaseRenderTurn() }

        // Check cache again in case another queued request rendered the same diagram while waiting.
        if let cached = cachedOutput(for: key) {
            return cached
        }

        idleTeardownTask?.cancel()
        idleTeardownTask = nil

        let output = try await renderOnWebView(
            source: trimmed,
            theme: theme,
            scale: effectiveScale,
            ganttWidth: ganttWidth
        )
        storeInCache(output, for: key)
        return output
    }

    func exportPNGData(
        from output: MermaidRenderOutput,
        backgroundColor: NSColor,
        padding: CGFloat = 16
    ) -> Data? {
        let scale = max(1.0, output.scale)
        let totalW = output.logicalSize.width + padding * 2
        let totalH = output.logicalSize.height + padding * 2
        let pixelW = max(1, Int(ceil(totalW * scale)))
        let pixelH = max(1, Int(ceil(totalH * scale)))

        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }

        let resolvedBG = backgroundColor.usingColorSpace(.sRGB) ?? backgroundColor
        ctx.setFillColor(resolvedBG.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
        ctx.interpolationQuality = .high
        ctx.draw(
            output.image,
            in: CGRect(
                x: padding * scale,
                y: padding * scale,
                width: output.logicalSize.width * scale,
                height: output.logicalSize.height * scale
            )
        )

        guard let composited = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: composited)
        rep.size = NSSize(width: totalW, height: totalH)
        return rep.representation(using: .png, properties: [:])
    }

    func sanitizedSVG(from rawSVG: String) -> String {
        Self.sanitizeSVGString(rawSVG)
    }

    func teardownNow() {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        if let cont = readyContinuation {
            readyContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeAllUserScripts()
        webView?.removeFromSuperview()
        webView = nil
        isWebViewReady = false
    }

    func clearCache() {
        cache.removeAll()
        lruOrder.removeAll()
        cacheBytes = 0
    }

    // MARK: - Queue & Idle Teardown

    private func acquireRenderTurn() async {
        if !isExecutingJob {
            isExecutingJob = true
            return
        }
        await withCheckedContinuation { continuation in
            pendingTurnContinuations.append(continuation)
        }
    }

    private func releaseRenderTurn() {
        if !pendingTurnContinuations.isEmpty {
            let next = pendingTurnContinuations.removeFirst()
            next.resume()
            return
        }
        isExecutingJob = false
        scheduleIdleTeardown()
    }

    private func scheduleIdleTeardown() {
        idleTeardownTask?.cancel()
        let delay = idleTeardownDelay
        idleTeardownTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !self.isExecutingJob, self.pendingTurnContinuations.isEmpty else { return }
            self.teardownNow()
        }
    }

    // MARK: - Cache

    private func cachedOutput(for key: CacheKey) -> MermaidRenderOutput? {
        guard let entry = cache[key] else { return nil }
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(key)
        return entry.output
    }

    private func storeInCache(_ output: MermaidRenderOutput, for key: CacheKey) {
        let cost = output.estimatedBytes
        if let existing = cache.removeValue(forKey: key) {
            cacheBytes = max(0, cacheBytes - existing.cost)
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
            }
        }
        cache[key] = CacheEntry(output: output, cost: cost)
        lruOrder.append(key)
        cacheBytes += cost

        while (cache.count > maxCacheEntries || cacheBytes > maxCacheBytes) && lruOrder.count > 1 {
            let evictedKey = lruOrder.removeFirst()
            if let removed = cache.removeValue(forKey: evictedKey) {
                cacheBytes = max(0, cacheBytes - removed.cost)
            }
        }
    }

    // MARK: - WKWebView Lifecycle & Execution

    private func loadMermaidScript() throws -> String {
        if let cachedMermaidJS {
            return cachedMermaidJS
        }
        guard let url = bundleScriptURLProvider(),
              let script = try? String(contentsOf: url, encoding: .utf8),
              !script.isEmpty else {
            throw MermaidRenderError.missingBundleResource
        }
        cachedMermaidJS = script
        return script
    }

    private func ensureWebViewLoaded() async throws -> WKWebView {
        if let webView, isWebViewReady {
            return webView
        }

        let mermaidJS = try loadMermaidScript()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.suppressesIncrementalRendering = false

        let script = WKUserScript(
            source: mermaidJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(script)

        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), configuration: config)
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")
        self.webView = wv
        self.isWebViewReady = false

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.readyContinuation = continuation
            wv.loadHTMLString(Self.bootstrapHTML, baseURL: nil)
        }

        return wv
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        isWebViewReady = true
        let cont = readyContinuation
        readyContinuation = nil
        cont?.resume()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        isWebViewReady = false
        let cont = readyContinuation
        readyContinuation = nil
        cont?.resume(throwing: MermaidRenderError.renderFailed(error.localizedDescription))
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.navigationType == .other,
           navigationAction.request.url?.absoluteString == "about:blank" {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    private func renderOnWebView(
        source: String,
        theme: MermaidThemeTokens,
        scale: CGFloat,
        ganttWidth: Int
    ) async throws -> MermaidRenderOutput {
        let wv = try await ensureWebViewLoaded()
        renderSequence &+= 1
        let diagramID = "leaf_mmd_\(renderSequence)"

        let cfg: [String: Any] = [
            "isDark": theme.isDark,
            "background": theme.canvasBackgroundHex,
            "foreground": theme.foregroundHex,
            "primaryColor": theme.primaryColorHex,
            "primaryBorder": theme.primaryBorderHex,
            "secondaryColor": theme.secondaryColorHex,
            "tertiaryColor": theme.tertiaryColorHex,
            "lineColor": theme.lineColorHex,
            "accent": theme.accentHex,
            "muted": theme.mutedHex,
            "ganttWidth": ganttWidth
        ]

        let rawResult = try await wv.callAsyncJavaScript(
            "return await window.__leafRenderMermaid(id, source, cfg);",
            arguments: ["id": diagramID, "source": source, "cfg": cfg],
            in: nil,
            contentWorld: .page
        )

        guard let dict = rawResult as? [String: Any] else {
            throw MermaidRenderError.renderFailed("Mermaid 渲染返回结果无效")
        }

        let ok = (dict["ok"] as? Bool) ?? false
        if !ok {
            let rawMessage = (dict["message"] as? String) ?? "Mermaid 语法解析失败"
            let (cleanMessage, lineNumber) = Self.parseErrorDetails(from: rawMessage)
            throw MermaidRenderError.syntaxError(message: cleanMessage, line: lineNumber)
        }

        guard let rawSVG = dict["svg"] as? String,
              let measuredWidth = dict["width"] as? Double,
              let measuredHeight = dict["height"] as? Double else {
            throw MermaidRenderError.renderFailed("无法读取 Mermaid 渲染尺寸")
        }

        let logicalWidth = max(1, CGFloat(ceil(measuredWidth)))
        let logicalHeight = max(1, CGFloat(ceil(measuredHeight)))

        // Guard against extreme canvas dimensions exceeding CoreGraphics/GPU texture limits.
        let maxPixelDimension: CGFloat = 4096
        let maxDimension = max(logicalWidth, logicalHeight)
        let snapshotScale = max(1.0, min(scale, maxPixelDimension / max(1, maxDimension)))

        wv.setFrameSize(NSSize(width: max(logicalWidth + 24, 480), height: max(logicalHeight + 24, 240)))

        let snapConfig = WKSnapshotConfiguration()
        snapConfig.rect = CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight)
        snapConfig.snapshotWidth = NSNumber(value: Double(logicalWidth * snapshotScale))

        let snapshotImage = try await wv.takeSnapshot(configuration: snapConfig)
        guard let cgImage = snapshotImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw MermaidRenderError.renderFailed("无法生成 Mermaid 渲染快照")
        }

        let cleanSVG = Self.sanitizeSVGString(rawSVG)
        return MermaidRenderOutput(
            image: cgImage,
            logicalSize: CGSize(width: logicalWidth, height: logicalHeight),
            svg: cleanSVG,
            scale: snapshotScale,
            theme: theme
        )
    }

    // MARK: - Helpers

    private static func isGanttSource(_ source: String) -> Bool {
        for rawLine in source.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("%%") { continue }
            return trimmed.lowercased().hasPrefix("gantt")
        }
        return false
    }

    internal static func parseErrorDetails(from rawMessage: String) -> (message: String, line: Int?) {
        let normalized = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        var extractedLine: Int?
        if let range = normalized.range(of: #"line\s+(\d+)"#, options: [.regularExpression, .caseInsensitive]) {
            let match = String(normalized[range])
            let digits = match.filter(\.isNumber)
            extractedLine = Int(digits)
        }
        let firstLine = normalized
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? "Mermaid 语法错误"
        let compact = firstLine.count > 160 ? String(firstLine.prefix(160)) + "…" : firstLine
        return (compact, extractedLine)
    }

    /// Strips script tags, inline event handlers, and `javascript:` URIs from exported SVG strings.
    internal static func sanitizeSVGString(_ raw: String) -> String {
        var result = raw
        let patterns: [(String, String)] = [
            (#"<script\b[^>]*>[\s\S]*?</script>"#, ""),
            (#"\son[a-z]+\s*=\s*"[^"]*""#, ""),
            (#"\son[a-z]+\s*=\s*'[^']*'"#, ""),
            (#"(xlink:href|href)\s*=\s*"\s*javascript:[^"]*""#, #"$1="\#""#),
            (#"(xlink:href|href)\s*=\s*'\s*javascript:[^']*'"#, #"$1='\#''"#)
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let nsRange = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, options: [], range: nsRange, withTemplate: replacement)
            }
        }
        return result
    }

    private static let bootstrapHTML: String = """
    <!doctype html>
    <html>
    <head>
    <meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:;">
    <style>
      html, body {
        margin: 0;
        padding: 0;
        background: transparent;
        overflow: hidden;
        font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Hiragino Sans GB", "Helvetica Neue", sans-serif;
      }
      #host {
        display: inline-block;
        padding: 0;
        margin: 0;
        background: transparent;
      }
      #host svg {
        display: block;
        max-width: none !important;
        background: transparent !important;
      }
    </style>
    </head>
    <body>
    <div id="host"></div>
    <script>
      window.__leafRenderMermaid = async function(id, source, cfg) {
        const host = document.getElementById('host');
        host.innerHTML = '';
        host.style.width = cfg.ganttWidth > 0 ? (cfg.ganttWidth + 'px') : '';
        try {
          const hasInitDirective = /^\\s*%%\\{init\\s*:/m.test(source);
          const initConfig = {
            startOnLoad: false,
            securityLevel: 'strict',
            suppressErrorRendering: true,
            fontFamily: '-apple-system, BlinkMacSystemFont, "PingFang SC", "Hiragino Sans GB", "Helvetica Neue", sans-serif',
            flowchart: { htmlLabels: true, useMaxWidth: false },
            sequence: { useMaxWidth: false },
            gantt: { useMaxWidth: cfg.ganttWidth > 0 },
            journey: { useMaxWidth: false },
            class: { useMaxWidth: false },
            state: { useMaxWidth: false },
            er: { useMaxWidth: false },
            pie: { useMaxWidth: false },
            mindmap: { useMaxWidth: false },
            gitGraph: { useMaxWidth: false },
            timeline: { useMaxWidth: false }
          };
          if (!hasInitDirective) {
            initConfig.theme = 'base';
            initConfig.darkMode = cfg.isDark;
            initConfig.themeVariables = {
              darkMode: cfg.isDark,
              background: 'transparent',
              mainBkg: cfg.primaryColor,
              primaryColor: cfg.primaryColor,
              primaryTextColor: cfg.foreground,
              primaryBorderColor: cfg.primaryBorder,
              secondaryColor: cfg.secondaryColor,
              secondaryTextColor: cfg.foreground,
              secondaryBorderColor: cfg.primaryBorder,
              tertiaryColor: cfg.tertiaryColor,
              tertiaryTextColor: cfg.foreground,
              tertiaryBorderColor: cfg.primaryBorder,
              lineColor: cfg.lineColor,
              textColor: cfg.foreground,
              nodeBorder: cfg.primaryBorder,
              clusterBkg: cfg.secondaryColor,
              clusterBorder: cfg.primaryBorder,
              edgeLabelBackground: cfg.background,
              actorBkg: cfg.primaryColor,
              actorBorder: cfg.primaryBorder,
              actorTextColor: cfg.foreground,
              actorLineColor: cfg.lineColor,
              signalColor: cfg.lineColor,
              signalTextColor: cfg.foreground,
              labelBoxBkgColor: cfg.primaryColor,
              labelBoxBorderColor: cfg.primaryBorder,
              labelTextColor: cfg.foreground,
              loopTextColor: cfg.foreground,
              noteBkgColor: cfg.secondaryColor,
              noteTextColor: cfg.foreground,
              noteBorderColor: cfg.primaryBorder,
              sectionBkgColor: cfg.secondaryColor,
              altSectionBkgColor: cfg.primaryColor,
              gridColor: cfg.primaryBorder,
              taskBkgColor: cfg.accent,
              taskTextColor: cfg.isDark ? '#181926' : '#FFFFFF',
              taskBorderColor: cfg.accent,
              activeTaskBkgColor: cfg.accent,
              activeTaskBorderColor: cfg.foreground,
              doneTaskBkgColor: cfg.isDark ? '#494D64' : '#D0D7DE',
              doneTaskBorderColor: cfg.primaryBorder,
              pie1: cfg.accent,
              pie2: cfg.isDark ? '#A6DA95' : '#2DA44E',
              pie3: cfg.isDark ? '#F5A97F' : '#D97706',
              pie4: cfg.isDark ? '#C6A0F6' : '#8250DF',
              pie5: cfg.isDark ? '#8BD5CA' : '#0EA5E9',
              pie6: cfg.isDark ? '#EED49F' : '#CA8A04',
              pieTitleTextColor: cfg.foreground,
              pieSectionTextColor: cfg.isDark ? '#181926' : '#FFFFFF',
              pieLegendTextColor: cfg.foreground,
              pieStrokeColor: cfg.background,
              cScale0: cfg.isDark ? '#363A4F' : '#EBF4FF',
              cScale1: cfg.isDark ? '#3B4261' : '#ECFDF5',
              cScale2: cfg.isDark ? '#433858' : '#FEF3C7',
              cScale3: cfg.isDark ? '#344752' : '#F3E8FF',
              cScale4: cfg.isDark ? '#493B47' : '#FCE7F3',
              cScale5: cfg.isDark ? '#3D4652' : '#E0F2FE',
              cScaleLabel0: cfg.foreground,
              cScaleLabel1: cfg.foreground,
              cScaleLabel2: cfg.foreground,
              cScaleLabel3: cfg.foreground,
              cScaleLabel4: cfg.foreground,
              cScaleLabel5: cfg.foreground,
              fontFamily: '-apple-system, BlinkMacSystemFont, "PingFang SC", "Hiragino Sans GB", "Helvetica Neue", sans-serif',
              fontSize: '14px'
            };
          }
          mermaid.initialize(initConfig);
          const result = await mermaid.render(id, source);
          host.innerHTML = result.svg;
          const svgEl = host.querySelector('svg');
          if (!svgEl) {
            return { ok: false, message: '未生成有效的 SVG 图表' };
          }
          const rect = svgEl.getBoundingClientRect();
          const width = Math.max(1, Math.ceil(rect.width));
          const height = Math.max(1, Math.ceil(rect.height));
          return { ok: true, svg: result.svg, width, height };
        } catch (err) {
          const msg = (err && (err.str || err.message)) ? String(err.str || err.message) : String(err);
          return { ok: false, message: msg };
        }
      };
    </script>
    </body>
    </html>
    """
}
