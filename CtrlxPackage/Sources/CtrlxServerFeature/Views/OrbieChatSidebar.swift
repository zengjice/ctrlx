import CtrlxCommon
import SwiftUI

struct OrbieChatSidebar: View {
    struct Item: Identifiable {
        let id: String
        let title: String
        var detail: String? = nil
        var isDisabled = false
    }

    let items: [Item]
    let selection: String
    let select: (String) -> Void
    var create: (() -> Void)? = nil
    var manage: (() -> Void)? = nil
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Find a conversation", text: $query).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("orbie-sidebar-search")
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(items.filter { query.isEmpty || $0.title.localizedStandardContains(query) || ($0.detail?.localizedStandardContains(query) ?? false) }) { item in
                        Button { select(item.id) } label: {
                            HStack(alignment: .top, spacing: 9) {
                                (item.id == "orbie" ? Symbols.sparkles : Symbols.arrowTriangleBranch).image
                                    .foregroundStyle(item.isDisabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(OrbieChatStyle.accent)).frame(width: 18)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2)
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
                                .background(item.id == selection ? OrbieChatStyle.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 12))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(item.id == selection ? .isSelected : [])
                        .accessibilityIdentifier("orbie-sidebar-\(item.id)")
                    }
                }
            }
            if let manage {
                Divider()
                if let create {
                    Button("Create Orbiter…", action: create).buttonStyle(.plain)
                }
                Button("Manage Orbiters…", action: manage).buttonStyle(.plain).padding(.vertical, 6)
            }
        }.padding(12).frame(width: 224).background(.quaternary.opacity(0.25))
            .accessibilityIdentifier("orbie-sidebar")
    }
}

/// A plain button keeps the complete identity label, which AppKit's Menu label flattens.
struct OrbieChatPicker: View {
    let items: [OrbieChatSidebar.Item]
    let selection: String
    let title: String
    let subtitle: String?
    let select: (String) -> Void
    var showBots: ((OrbiterManagerRoute.Page) -> Void)? = nil
    @State private var presented = false

    var body: some View {
        Button { presented.toggle() } label: {
            HStack(spacing: 6) {
                OrbieChatIdentity(title: title, subtitle: subtitle, isOrbiter: selection != "orbie")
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
                create: showBots.map { show in { presented = false
                    show(.create) } },
                manage: showBots.map { show in { presented = false
                    show(.directory) } }
            ).frame(height: 300)
        }
    }
}
