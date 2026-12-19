import Foundation
import LeafCore
import Observation
import SwiftUI

enum SidebarTab: String, CaseIterable, Hashable, Sendable {
    case workspace
    case outline

    var title: String {
        switch self {
        case .workspace: return "文档"
        case .outline: return "大纲"
        }
    }

    var systemImage: String {
        switch self {
        case .workspace: return "folder"
        case .outline: return "list.bullet.indent"
        }
    }
}

@MainActor
@Observable
final class SidebarViewModel {
    var activeTab: SidebarTab = .workspace
    let workspaceStore: WorkspaceTreeStore
    let appearanceStore: AppearanceSettingsStore
    var activeDocumentURL: URL?
    var outline: DocumentOutline = .empty
    var activeOutlineHeadingID: BlockID?
    var reduceMotionOverride: Bool?

    @ObservationIgnored
    var onOpenWorkspaceFolder: (() -> Void)?
    @ObservationIgnored
    var onSelectDocument: ((URL) -> Void)?
    @ObservationIgnored
    var onSelectOutlineItem: ((OutlineItem, Int) -> Void)?

    init(
        workspaceStore: WorkspaceTreeStore = WorkspaceTreeStore(),
        appearanceStore: AppearanceSettingsStore = .shared,
        activeDocumentURL: URL? = nil
    ) {
        self.workspaceStore = workspaceStore
        self.appearanceStore = appearanceStore
        self.activeDocumentURL = activeDocumentURL.map { WorkspaceDirectoryScanner.canonicalURL($0) }
    }

    func selectTab(_ tab: SidebarTab) {
        activeTab = tab
    }

    func updateActiveDocumentURL(_ url: URL?) {
        let canonical = url.map { WorkspaceDirectoryScanner.canonicalURL($0) }
        activeDocumentURL = canonical
        if let canonical {
            workspaceStore.expandAncestors(of: canonical)
        }
    }

    func syncOutline(_ newOutline: DocumentOutline, activeHeadingID: BlockID?) {
        if outline != newOutline {
            outline = newOutline
        }
        if let activeHeadingID, newOutline.items.contains(where: { $0.id == activeHeadingID }) {
            activeOutlineHeadingID = activeHeadingID
        } else if let current = activeOutlineHeadingID, newOutline.items.contains(where: { $0.id == current }) {
            // Keep existing active heading if it still exists and no explicit replacement was supplied.
        } else {
            activeOutlineHeadingID = newOutline.items.first?.id
        }
    }

    func setActiveOutlineHeadingID(_ headingID: BlockID?) {
        guard activeOutlineHeadingID != headingID else { return }
        activeOutlineHeadingID = headingID
    }

    func openWorkspaceFolder() {
        onOpenWorkspaceFolder?()
    }

    func selectDocument(at url: URL) {
        onSelectDocument?(WorkspaceDirectoryScanner.canonicalURL(url))
    }

    func selectOutlineItem(_ item: OutlineItem) {
        guard let index = outline.items.firstIndex(where: { $0.id == item.id }) else { return }
        activeOutlineHeadingID = item.id
        onSelectOutlineItem?(item, index)
    }

    func isActiveDocument(_ url: URL) -> Bool {
        guard let activeDocumentURL else { return false }
        return WorkspaceDirectoryScanner.canonicalURL(activeDocumentURL)
            == WorkspaceDirectoryScanner.canonicalURL(url)
    }
}

struct SidebarView: View {
    @Bindable var model: SidebarViewModel
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var reduceMotion: Bool {
        model.reduceMotionOverride ?? systemReduceMotion
    }

    private var palette: LeafThemePalette {
        model.appearanceStore.palette
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
                .padding(.top, 38)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)

            Divider()
                .opacity(0.5)

            switch model.activeTab {
            case .workspace:
                workspaceDocumentsView
            case .outline:
                outlineListView
            }
        }
        .tint(Color(nsColor: palette.accent))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Picker("", selection: $model.activeTab) {
                ForEach(SidebarTab.allCases, id: \.self) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if model.activeTab == .workspace {
                Button(action: model.openWorkspaceFolder) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 13, weight: .regular))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color(nsColor: palette.secondaryText))
                .help("打开 Workspace 文件夹…")
            }
        }
    }

    @ViewBuilder
    private var workspaceDocumentsView: some View {
        if model.workspaceStore.rootURL == nil {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "folder")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(Color(nsColor: palette.tertiaryText))
                Button("打开文件夹…") {
                    model.openWorkspaceFolder()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 16)
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: palette.secondaryText))
                    Text(model.workspaceStore.workspaceName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(nsColor: palette.secondaryText))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                if model.workspaceStore.nodes.isEmpty {
                    VStack {
                        Spacer()
                        Text("暂无 Markdown 文档")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(nsColor: palette.tertiaryText))
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(model.workspaceStore.nodes) { node in
                                WorkspaceTreeNodeRow(
                                    node: node,
                                    depth: 0,
                                    model: model,
                                    reduceMotion: reduceMotion
                                )
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 12)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var outlineListView: some View {
        if model.outline.isEmpty {
            VStack {
                Spacer()
                Text("暂无标题")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(nsColor: palette.tertiaryText))
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.outline.items) { item in
                            OutlineItemRow(
                                item: item,
                                isActive: model.activeOutlineHeadingID == item.id,
                                palette: palette,
                                onSelect: { model.selectOutlineItem(item) }
                            )
                            .id(item.id)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
                .onChange(of: model.activeOutlineHeadingID) { _, newValue in
                    guard let newValue else { return }
                    if reduceMotion {
                        proxy.scrollTo(newValue, anchor: .center)
                    } else {
                        withAnimation(.easeOut(duration: LeafMotion.standardDuration)) {
                            proxy.scrollTo(newValue, anchor: .center)
                        }
                    }
                }
            }
        }
    }
}

private struct WorkspaceTreeNodeRow: View {
    let node: WorkspaceNode
    let depth: Int
    @Bindable var model: SidebarViewModel
    let reduceMotion: Bool

    var body: some View {
        switch node.kind {
        case .folder(let children):
            let expanded = model.workspaceStore.isFolderExpanded(node.url)
            let palette = model.appearanceStore.palette
            Button {
                if reduceMotion {
                    model.workspaceStore.toggleFolderExpanded(node.url)
                } else {
                    withAnimation(.easeOut(duration: LeafMotion.standardDuration)) {
                        model.workspaceStore.toggleFolderExpanded(node.url)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color(nsColor: palette.tertiaryText))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 12, height: 12)
                    Image(systemName: expanded ? "folder.fill" : "folder")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: palette.secondaryText))
                    Text(node.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: palette.primaryText))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.leading, CGFloat(depth) * 14 + 6)
                .padding(.trailing, 8)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                ForEach(children) { child in
                    WorkspaceTreeNodeRow(
                        node: child,
                        depth: depth + 1,
                        model: model,
                        reduceMotion: reduceMotion
                    )
                }
            }

        case .document:
            let isActive = model.isActiveDocument(node.url)
            let palette = model.appearanceStore.palette
            let accent = Color(nsColor: palette.accent)
            let primary = Color(nsColor: palette.primaryText)
            let secondary = Color(nsColor: palette.secondaryText)
            Button {
                model.selectDocument(at: node.url)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11.5))
                        .foregroundStyle(isActive ? accent : secondary)
                    Text(node.name)
                        .font(.system(size: 12.5, weight: isActive ? .semibold : .regular))
                        .foregroundStyle(isActive ? primary : primary.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.leading, CGFloat(depth) * 14 + 18)
                .padding(.trailing, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isActive ? accent.opacity(0.16) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

private struct OutlineItemRow: View {
    let item: OutlineItem
    let isActive: Bool
    let palette: LeafThemePalette
    let onSelect: () -> Void

    var body: some View {
        let accent = Color(nsColor: palette.accent)
        Button(action: onSelect) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(isActive ? accent : Color.clear)
                    .frame(width: 2, height: 14)

                Text(item.title.isEmpty ? "无标题" : item.title)
                    .font(fontForHeading)
                    .foregroundStyle(foregroundForHeading)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)
            }
            .padding(.leading, CGFloat(item.depth) * 12 + 4)
            .padding(.trailing, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isActive ? accent.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var fontForHeading: Font {
        let size: CGFloat = item.level == 1 ? 13 : (item.level == 2 ? 12.5 : 12)
        let weight: Font.Weight
        if isActive {
            weight = .semibold
        } else if item.level == 1 {
            weight = .medium
        } else {
            weight = .regular
        }
        return .system(size: size, weight: weight)
    }

    private var foregroundForHeading: Color {
        let primary = Color(nsColor: palette.primaryText)
        let secondary = Color(nsColor: palette.secondaryText)
        if item.title.isEmpty {
            return secondary.opacity(0.6)
        }
        if isActive {
            return primary
        }
        return item.level <= 2 ? primary.opacity(0.88) : secondary
    }
}
