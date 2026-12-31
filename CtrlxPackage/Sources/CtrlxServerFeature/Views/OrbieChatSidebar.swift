import CtrlxServerCore
import CtrlxServerRuntime
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

struct OrbieChatSidebar: View {
    struct HostItem: Identifiable, Equatable {
        let id: String
        let title: String
        let statusColor: Color
        let isLocal: Bool
    }

    struct Item: Identifiable {
        let id: String
        let title: String
        var detail: String? = nil
        var icon: String? = nil
        var isDisabled = false
    }

    let items: [Item]
    let selection: String
    let select: (String) -> Void
    var hosts: [HostItem] = []
    var selectedHostID: String? = nil
    var selectHost: ((String) -> Void)? = nil
    var create: (() -> Void)? = nil
    var manage: (() -> Void)? = nil
    var topTitlebarClearance: CGFloat = 0
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if hosts.count > 1, let selectHost {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Hosts")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(hosts) { host in
                                let isSelected = host.id == selectedHostID
                                Button { selectHost(host.id) } label: {
                                    HStack(spacing: 7) {
                                        Circle()
                                            .fill(host.statusColor)
                                            .frame(width: 7, height: 7)
                                        Text(host.title)
                                            .font(.caption.weight(isSelected ? .semibold : .regular))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: 0)
                                        if isSelected {
                                            Symbols.checkmark.image
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(OrbieChatStyle.accent)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(isSelected ? OrbieChatStyle.accent.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.ctrlxPressable(pressedScale: 0.98, showsHoverHighlight: true, cornerRadius: CtrlxCornerRadius.xs))
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                                .accessibilityIdentifier("orbie-host-\(host.id)")
                            }
                        }
                    }
                    .frame(maxHeight: hosts.count > 4 ? 124 : nil)
                    .fixedSize(horizontal: false, vertical: hosts.count <= 4)
                }
                Divider()
            }
            TextField("Find a conversation", text: $query).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("orbie-sidebar-search")
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(items.filter { query.isEmpty || $0.title.localizedStandardContains(query) || ($0.detail?.localizedStandardContains(query) ?? false) }) { item in
                        let isMain = item.id == OrbieChatWire.mainConversation
                        let resolved = isMain ? (icon: nil as String?, displayTitle: item.title) : OrbieChatIdentity.splitTitle(item.title, explicitIcon: item.icon)
                        Button { select(item.id) } label: {
                            HStack(alignment: .top, spacing: 9) {
                                Group {
                                    if let glyph = resolved.icon {
                                        Text(glyph)
                                            .font(.subheadline)
                                            .opacity(item.isDisabled ? 0.55 : 1)
                                    } else {
                                        (isMain ? Symbols.sparkles : Symbols.arrowTriangleBranch).image
                                            .foregroundStyle(item.isDisabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(OrbieChatStyle.accent))
                                    }
                                }
                                .frame(width: 18)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(resolved.displayTitle).font(.subheadline.weight(.medium)).lineLimit(2)
                                        if item.isDisabled {
                                            Text("Disabled")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.secondary.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    if let detail = item.detail {
                                        Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 0)
                            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(item.id == selection ? OrbieChatStyle.accent.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: CtrlxCornerRadius.sm, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.ctrlxPressable(pressedScale: 0.98, showsHoverHighlight: true, cornerRadius: CtrlxCornerRadius.sm))
                        .accessibilityAddTraits(item.id == selection ? .isSelected : [])
                        .accessibilityIdentifier("orbie-sidebar-\(item.id)")
                    }
                }
            }
            if create != nil || manage != nil {
                Divider()
                if let create {
                    Button("Create Orbiter…", action: create).buttonStyle(.plain)
                }
                if let manage {
                    Button("Manage Orbiters…", action: manage).buttonStyle(.plain).padding(.vertical, 6)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .padding(.top, 12 + topTitlebarClearance)
        .overlay(alignment: .top) {
            if topTitlebarClearance > 0 {
                FloatingPanelDragArea(allowsDoubleClickMaximize: true)
                    .frame(height: topTitlebarClearance)
                    .accessibilityIdentifier("orbie-sidebar-titlebar-drag")
            }
        }
        .frame(width: 224)
        .ctrlxSurface(.chromeBar)
        .accessibilityIdentifier("orbie-sidebar")
    }
}

/// A plain button keeps the complete identity label, which AppKit's Menu label flattens.
struct OrbieChatPicker: View {
    let items: [OrbieChatSidebar.Item]
    let selection: String
    let title: String
    let subtitle: String?
    var icon: String? = nil
    let select: (String) -> Void
    var hosts: [OrbieChatSidebar.HostItem] = []
    var selectedHostID: String? = nil
    var selectHost: ((String) -> Void)? = nil
    var showBots: ((OrbiterManagerRoute.Page) -> Void)? = nil
    @State private var presented = false

    var body: some View {
        Button { presented.toggle() } label: {
            HStack(spacing: 6) {
                OrbieChatIdentity(title: title, subtitle: subtitle, isOrbiter: selection != OrbieChatWire.mainConversation, icon: icon)
                Symbols.chevronDown.image.font(.caption2).foregroundStyle(.secondary)
            }.foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
        .help("Choose Orbie or Orbiter")
        .accessibilityLabel("Choose Orbie or Orbiter")
        .accessibilityIdentifier("orbie-conversation-picker")
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            OrbieChatSidebar(
                items: items,
                selection: selection,
                select: { id in
                    presented = false
                    select(id)
                },
                hosts: hosts,
                selectedHostID: selectedHostID,
                selectHost: selectHost.map { handler in { hostID in
                    presented = false
                    handler(hostID)
                } },
                create: showBots.map { show in { presented = false
                    show(.create) } },
                manage: showBots.map { show in { presented = false
                    show(.directory) } }
            ).frame(height: hosts.count > 1 ? 380 : 300)
        }
    }
}
