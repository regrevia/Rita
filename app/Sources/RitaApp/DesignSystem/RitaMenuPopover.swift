import SwiftUI

/// Unified Liquid Glass Popover Menu system for Rita (macOS 26/27).
/// Rule: All inline dropdown lists (Agent picker, Model picker, Message Handoff, etc.)
/// MUST use `.popover(isPresented:, attachmentAnchor: .rect(.bounds), arrowEdge:)` with
/// `RitaMenuList` / `RitaMenuRow` instead of legacy AppKit `Menu` (`NSMenu`), ensuring:
/// 1. Exact anchoring directly adjacent to the trigger button (`.top` for bottom docks, `.bottom` for inline actions).
/// 2. Unified macOS 26/27 Liquid Glass surface & vibrancy.
/// 3. Uniform icon column (`RitaTokens.Icon.sm`), hover pill highlight, and spacing from `RitaTokens`.
struct RitaMenuList<Content: View>: View {
    let width: CGFloat
    @ViewBuilder let content: () -> Content

    init(width: CGFloat = RitaTokens.Layout.menuPopoverWidth, @ViewBuilder content: @escaping () -> Content) {
        self.width = width
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RitaTokens.Menu.rowSpacing) {
            content()
        }
        .padding(RitaTokens.Menu.outerPadding)
        .frame(width: width, alignment: .leading)
    }
}

struct RitaMenuSectionHeader: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, RitaTokens.Menu.rowHorizontalPadding)
            .padding(.top, 5)
            .padding(.bottom, 3)
    }
}

struct RitaMenuDivider: View {
    var body: some View {
        Divider()
            .opacity(0.45)
            .padding(.vertical, 3)
            .padding(.horizontal, 6)
    }
}

struct RitaMenuRow<Leading: View, Trailing: View>: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        title: String,
        isSelected: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.isSelected = isSelected
        self.action = action
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: RitaTokens.Space.sm) {
                leading()

                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: RitaTokens.Space.xs)

                trailing()

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, RitaTokens.Menu.rowHorizontalPadding)
            .padding(.vertical, RitaTokens.Menu.rowVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                (isHovered || isSelected)
                    ? Color.primary.opacity(isHovered ? 0.085 : 0.045)
                    : Color.clear,
                in: RoundedRectangle(cornerRadius: RitaTokens.Menu.rowCornerRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeInOut(duration: RitaTokens.Motion.hoverDuration)) {
                    isHovered = hovering
                }
            }
        }
    }
}

extension RitaMenuRow where Leading == EmptyView, Trailing == EmptyView {
    init(
        title: String,
        isSelected: Bool = false,
        action: @escaping () -> Void
    ) {
        self.init(title: title, isSelected: isSelected, action: action, leading: { EmptyView() }, trailing: { EmptyView() })
    }
}

extension RitaMenuRow where Trailing == EmptyView {
    init(
        title: String,
        isSelected: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder leading: @escaping () -> Leading
    ) {
        self.init(title: title, isSelected: isSelected, action: action, leading: leading, trailing: { EmptyView() })
    }
}
