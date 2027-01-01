import AppKit
import Foundation
import LeafCore
import Observation
import SwiftUI

@MainActor
@Observable
final class UnusedAssetCleanupViewModel {
    private(set) var report: UnusedAssetAuditReport
    let availableScopes: [AssetAuditScope]
    var selectedScope: AssetAuditScope
    var selectedAssetURLs: Set<URL>
    var isLoadingScope: Bool = false
    var isTrashing: Bool = false

    @ObservationIgnored
    var onScopeChange: ((AssetAuditScope) -> Void)?
    @ObservationIgnored
    var onConfirmTrash: (([UnusedAssetCandidate]) -> Void)?
    @ObservationIgnored
    var onCancel: (() -> Void)?

    init(
        report: UnusedAssetAuditReport,
        availableScopes: [AssetAuditScope]
    ) {
        self.report = report
        self.availableScopes = availableScopes.isEmpty ? [report.scope] : availableScopes
        self.selectedScope = report.scope
        self.selectedAssetURLs = Set(report.unusedAssets.map(\.url))
    }

    var selectedAssets: [UnusedAssetCandidate] {
        report.unusedAssets.filter { selectedAssetURLs.contains($0.url) }
    }

    var selectedCount: Int {
        selectedAssets.count
    }

    var selectedTotalBytes: Int64 {
        selectedAssets.reduce(0) { $0 + $1.fileSizeBytes }
    }

    var isAllSelected: Bool {
        !report.unusedAssets.isEmpty && selectedAssetURLs.count == report.unusedAssets.count
    }

    func isSelected(_ asset: UnusedAssetCandidate) -> Bool {
        selectedAssetURLs.contains(asset.url)
    }

    func setSelected(_ selected: Bool, for asset: UnusedAssetCandidate) {
        if selected {
            selectedAssetURLs.insert(asset.url)
        } else {
            selectedAssetURLs.remove(asset.url)
        }
    }

    func toggleSelection(for asset: UnusedAssetCandidate) {
        setSelected(!isSelected(asset), for: asset)
    }

    func setAllSelected(_ selected: Bool) {
        if selected {
            selectedAssetURLs = Set(report.unusedAssets.map(\.url))
        } else {
            selectedAssetURLs.removeAll()
        }
    }

    func updateReport(_ newReport: UnusedAssetAuditReport) {
        report = newReport
        selectedScope = newReport.scope
        selectedAssetURLs = Set(newReport.unusedAssets.map(\.url))
        isLoadingScope = false
    }

    func requestScopeChange(_ newScope: AssetAuditScope) {
        guard newScope != selectedScope, !isTrashing else { return }
        selectedScope = newScope
        isLoadingScope = true
        onScopeChange?(newScope)
    }

    func confirmTrashSelected() {
        let targets = selectedAssets
        guard !targets.isEmpty, !isTrashing else { return }
        isTrashing = true
        onConfirmTrash?(targets)
    }

    func cancel() {
        guard !isTrashing else { return }
        onCancel?()
    }
}

/// Coordinates background unused-asset auditing, native sheet presentation, Trash execution,
/// and concise completion notices for a single Document window.
@MainActor
final class UnusedAssetCleanupCoordinator {
    private var auditTask: Task<Void, Never>?
    private var trashTask: Task<Void, Never>?

    private(set) var activeModel: UnusedAssetCleanupViewModel?
    private(set) var activeSheetWindow: NSWindow?
    private(set) var lastNotice: (title: String, message: String)?
    private(set) var lastTrashResult: AssetTrashResult?
    var suppressModalAlertsForTesting: Bool = false

    func teardown(hostWindow: NSWindow?) {
        auditTask?.cancel()
        auditTask = nil
        trashTask?.cancel()
        trashTask = nil
        dismissSheet(from: hostWindow)
    }

    func applyAppearance(_ appearance: NSAppearance?) {
        activeSheetWindow?.appearance = appearance
    }

    func startAudit(
        hostWindow: NSWindow?,
        appearance: NSAppearance?,
        session: EditorSession,
        documentURL: URL?,
        workspaceURL: URL?
    ) {
        let availableScopes = UnusedAssetAuditService.availableScopes(
            documentURL: documentURL,
            workspaceURL: workspaceURL
        )
        guard let defaultScope = availableScopes.first else {
            presentNotice(
                title: "请先保存文档",
                message: "新建文档尚未保存到磁盘，请先保存文档或打开一个 Workspace 后再检查未引用图片。",
                hostWindow: hostWindow
            )
            return
        }

        runAudit(
            scope: defaultScope,
            session: session,
            documentURL: documentURL
        ) { [weak self, weak hostWindow] report in
            guard let self else { return }
            if !report.unreadableDocumentURLs.isEmpty {
                self.presentNotice(
                    title: "部分文档无法读取",
                    message: "有 \(report.unreadableDocumentURLs.count) 篇文档无法读取，为避免误删已暂停清理当前范围。",
                    hostWindow: hostWindow
                )
            } else if report.isEmpty && availableScopes.count == 1 {
                self.presentNotice(
                    title: "未发现未引用图片",
                    message: "已检查 \(report.scannedDocumentCount) 篇文档与 \(report.scannedAssetFolderCount) 个 assets 目录，所有资源均已被引用或目录为空。",
                    hostWindow: hostWindow
                )
            } else {
                self.presentSheet(
                    report: report,
                    availableScopes: availableScopes,
                    hostWindow: hostWindow,
                    appearance: appearance,
                    session: session,
                    documentURL: documentURL
                )
            }
        }
    }

    func dismissSheet(from hostWindow: NSWindow?) {
        if let sheetWindow = activeSheetWindow {
            if let hostWindow, sheetWindow.sheetParent === hostWindow {
                hostWindow.endSheet(sheetWindow)
            }
            sheetWindow.orderOut(nil)
            sheetWindow.close()
        }
        activeSheetWindow = nil
        activeModel = nil
    }

    private func runAudit(
        scope: AssetAuditScope,
        session: EditorSession,
        documentURL: URL?,
        onComplete: @escaping @MainActor (UnusedAssetAuditReport) -> Void
    ) {
        let snapshots = UnusedAssetAuditService.captureOpenDocumentSnapshots(
            additionalSession: session,
            additionalDocumentURL: documentURL
        )
        auditTask?.cancel()
        auditTask = Task { @MainActor [weak self] in
            let report = await Task.detached(priority: .userInitiated) {
                UnusedAssetAuditService.audit(scope: scope, openDocuments: snapshots)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.auditTask = nil
            onComplete(report)
        }
    }

    private func presentSheet(
        report: UnusedAssetAuditReport,
        availableScopes: [AssetAuditScope],
        hostWindow: NSWindow?,
        appearance: NSAppearance?,
        session: EditorSession,
        documentURL: URL?
    ) {
        dismissSheet(from: hostWindow)

        let model = UnusedAssetCleanupViewModel(
            report: report,
            availableScopes: availableScopes
        )
        model.onScopeChange = { [weak self, weak model] newScope in
            guard let self, let model else { return }
            self.runAudit(
                scope: newScope,
                session: session,
                documentURL: documentURL
            ) { [weak model] refreshed in
                model?.updateReport(refreshed)
            }
        }
        model.onConfirmTrash = { [weak self, weak hostWindow] selectedAssets in
            guard let self else { return }
            self.trashTask?.cancel()
            self.trashTask = Task { @MainActor [weak self, weak hostWindow] in
                let result = await Task.detached(priority: .userInitiated) {
                    UnusedAssetAuditService.trashAssets(selectedAssets)
                }.value
                guard let self else { return }
                self.trashTask = nil
                self.lastTrashResult = result
                self.dismissSheet(from: hostWindow)
                self.presentTrashResult(result, hostWindow: hostWindow)
            }
        }
        model.onCancel = { [weak self, weak hostWindow] in
            self?.auditTask?.cancel()
            self?.auditTask = nil
            self?.dismissSheet(from: hostWindow)
        }

        activeModel = model

        let hostingController = NSHostingController(rootView: UnusedAssetCleanupSheetView(model: model))
        let sheetWindow = NSWindow(contentViewController: hostingController)
        sheetWindow.styleMask = [.titled, .closable]
        sheetWindow.title = "未引用图片"
        sheetWindow.appearance = appearance
        sheetWindow.isReleasedWhenClosed = false
        activeSheetWindow = sheetWindow

        if !suppressModalAlertsForTesting, let hostWindow {
            hostWindow.beginSheet(sheetWindow)
        }
    }

    private func presentTrashResult(_ result: AssetTrashResult, hostWindow: NSWindow?) {
        let sizeText = UnusedAssetAuditService.formatByteCount(result.reclaimedBytes)
        if result.failures.isEmpty {
            presentNotice(
                title: "已将 \(result.trashedCount) 个未引用文件移入废纸篓",
                message: "共释放 \(sizeText)。如需恢复，可在废纸篓中放回原处。",
                hostWindow: hostWindow
            )
        } else {
            let failureDetails = result.failures
                .prefix(8)
                .map { "\($0.asset.relativePath)：\($0.errorDescription)" }
                .joined(separator: "\n")
            let suffix = result.failures.count > 8
                ? "\n…以及另外 \(result.failures.count - 8) 项失败"
                : ""
            presentNotice(
                title: "已移入废纸篓 \(result.trashedCount) 个文件，\(result.failures.count) 个失败",
                message: "已释放 \(sizeText)。失败明细：\n\(failureDetails)\(suffix)",
                hostWindow: hostWindow
            )
        }
    }

    private func presentNotice(title: String, message: String, hostWindow: NSWindow?) {
        lastNotice = (title: title, message: message)
        guard !suppressModalAlertsForTesting else { return }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        if let hostWindow {
            alert.beginSheetModal(for: hostWindow)
        } else {
            alert.runModal()
        }
    }
}

struct UnusedAssetCleanupSheetView: View {
    @Bindable var model: UnusedAssetCleanupViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection

            listSection

            footerSection
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 16)
        .frame(width: 520, height: 420)
    }

    private var headerSection: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("未引用图片")
                    .font(.system(size: 15, weight: .semibold))

                Text(summaryText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Spacer()

            if model.availableScopes.count > 1 {
                Picker("", selection: Binding(
                    get: { model.selectedScope },
                    set: { model.requestScopeChange($0) }
                )) {
                    ForEach(model.availableScopes, id: \.self) { scope in
                        Text(scope.displayTitle).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 210)
                .disabled(model.isTrashing)
            }
        }
    }

    private var summaryText: String {
        if model.isLoadingScope {
            return "正在扫描…"
        }
        if !model.report.unreadableDocumentURLs.isEmpty {
            return "有 \(model.report.unreadableDocumentURLs.count) 篇文档无法读取，已暂停清理"
        }
        if model.report.isEmpty {
            return "已检查 \(model.report.scannedDocumentCount) 篇文档"
        }
        return "\(model.report.unusedAssets.count) 个文件 · \(UnusedAssetAuditService.formatByteCount(model.report.totalReclaimableBytes))"
    }

    private var listSection: some View {
        Group {
            if model.isLoadingScope {
                VStack {
                    Spacer()
                    ProgressView()
                        .controlSize(.regular)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.report.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("没有未引用的图片")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.report.unusedAssets) { asset in
                            assetRow(asset)
                            if asset.id != model.report.unusedAssets.last?.id {
                                Divider()
                                    .padding(.leading, 34)
                                    .opacity(0.45)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
        )
    }

    private func assetRow(_ asset: UnusedAssetCandidate) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { model.isSelected(asset) },
                set: { model.setSelected($0, for: asset) }
            )) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(model.isTrashing)

            Image(systemName: "photo")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                Text(asset.fileName)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(asset.relativePath)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            Text(UnusedAssetAuditService.formatByteCount(asset.fileSizeBytes))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture {
            if !model.isTrashing {
                model.toggleSelection(for: asset)
            }
        }
    }

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button(model.isAllSelected ? "取消全选" : "全选") {
                model.setAllSelected(!model.isAllSelected)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .disabled(model.report.isEmpty || model.isLoadingScope || model.isTrashing)

            Spacer()

            Button("取消") {
                model.cancel()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(model.isTrashing)

            Button(trashButtonTitle) {
                model.confirmTrashSelected()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(model.selectedCount == 0 || model.isLoadingScope || model.isTrashing)
        }
    }

    private var trashButtonTitle: String {
        if model.isTrashing {
            return "正在移入废纸篓…"
        }
        if model.selectedCount > 0 {
            return "移入废纸篓 (\(model.selectedCount))"
        }
        return "移入废纸篓"
    }
}
