import SwiftUI
import UIKit

// MARK: - 设计系统（参考小浣熊阅读 DesignSystem 的「统一卡片 + 统一间距」思路）
//
// 只放少量全局常量与通用组件：卡片背景、圆角、间距、强调色、搜索入口、功能磁贴。
// 颜色全部取系统语义色（systemGroupedBackground / secondarySystemGroupedBackground），
// 自动适配深色模式；不引入自定义资产，保持原生观感。

enum LGDesign {
    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
    }

    enum Radius {
        static let small: CGFloat = 8
        static let card: CGFloat = 14
        static let tile: CGFloat = 16
    }

    /// 强调色：跟随 App 的 AccentColor（未设置时为系统蓝）
    static var accent: Color { Color.accentColor }

    /// 页面底色（分组背景，深浅模式自动切换）
    static var pageBackground: Color { Color(uiColor: .systemGroupedBackground) }

    /// 卡片底色（比页面底色高一层）
    static var cardBackground: Color { Color(uiColor: .secondarySystemGroupedBackground) }

    /// 卡片内次级填充（标签、图标底等）
    static var fill: Color { Color(uiColor: .tertiarySystemFill) }
}

// MARK: - 卡片修饰器

struct LGCardModifier: ViewModifier {
    var padding: CGFloat = LGDesign.Spacing.md
    var radius: CGFloat = LGDesign.Radius.card
    var highlighted: Bool = false

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(highlighted ? LGDesign.accent.opacity(0.15) : LGDesign.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(highlighted ? LGDesign.accent.opacity(0.6) : Color.primary.opacity(0.04),
                                  lineWidth: highlighted ? 1.5 : 0.5)
            )
            .shadow(color: Color.black.opacity(0.05), radius: 6, x: 0, y: 2)
    }
}

extension View {
    /// 统一卡片外观：圆角 + 卡片底色 + 极淡描边与阴影
    func lgCard(padding: CGFloat = LGDesign.Spacing.md,
                radius: CGFloat = LGDesign.Radius.card,
                highlighted: Bool = false) -> some View {
        modifier(LGCardModifier(padding: padding, radius: radius, highlighted: highlighted))
    }

    /// 底部标签栏毛玻璃（参考六阅：半透明磨砂底栏）。需加在每个 Tab 的根视图上。
    func lgFrostedTabBar() -> some View {
        self
            .toolbarBackground(.ultraThinMaterial, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
    }
}

// MARK: - 搜索入口（书架顶部）

/// 书架顶部的搜索框样式按钮：点按后弹出完整搜索页。
struct LGSearchEntry: View {
    var placeholder: String = "搜索书名 / 作者"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: LGDesign.Spacing.sm) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                Text(placeholder)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .font(.subheadline)
            .padding(.horizontal, LGDesign.Spacing.md)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: LGDesign.Radius.small + 2, style: .continuous)
                    .fill(LGDesign.fill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索书籍")
    }
}

// MARK: - 功能磁贴（我的页）

/// 「我的」页磁贴：彩色圆角图标 + 标题 + 可选副标题。
struct LGTile: View {
    let title: String
    let systemImage: String
    var tint: Color = LGDesign.accent
    var subtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: LGDesign.Spacing.sm) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tint.gradient)
                )
            Spacer(minLength: 0)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
        .lgCard(padding: LGDesign.Spacing.md, radius: LGDesign.Radius.tile)
        .contentShape(RoundedRectangle(cornerRadius: LGDesign.Radius.tile, style: .continuous))
    }
}

// MARK: - 小标签

/// 胶囊小标签（书源类型、书籍格式等）
struct LGTag: View {
    let text: String
    var tint: Color? = nil

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(tint ?? Color.secondary)
            .background(
                Capsule().fill((tint ?? Color.secondary).opacity(0.14))
            )
    }
}
