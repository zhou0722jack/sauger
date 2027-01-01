import SwiftUI
import UIKit

extension LinuxTerminalTheme.RGB {
    var uiColor: UIColor {
        UIColor(
            red: CGFloat(red) / 255.0,
            green: CGFloat(green) / 255.0,
            blue: CGFloat(blue) / 255.0,
            alpha: 1.0
        )
    }

    var swiftUIColor: Color {
        Color(
            .sRGB,
            red: Double(red) / 255.0,
            green: Double(green) / 255.0,
            blue: Double(blue) / 255.0,
            opacity: 1.0
        )
    }
}

extension LinuxTerminalTheme {
    var backgroundUIColor: UIColor { background.uiColor }
    var scrollBackgroundUIColor: UIColor { scrollBackground.uiColor }
    var blankAreaBackgroundUIColor: UIColor { blankAreaBackground.uiColor }
    var foregroundUIColor: UIColor { foreground.uiColor }

    var backgroundColor: Color { background.swiftUIColor }
    var chromeBackgroundColor: Color { chromeBackground.swiftUIColor }
    var chromeDividerColor: Color { chromeDivider.swiftUIColor }
    var chromeForegroundColor: Color { chromeForeground.swiftUIColor }
    var chromeKeyBackgroundColor: Color { chromeKeyBackground.swiftUIColor }
    var chromeKeyBorderColor: Color { chromeKeyBorder.swiftUIColor }
    var noticeForegroundColor: Color { noticeForeground.swiftUIColor }
    var selectionBackgroundColor: Color { selectionBackground.swiftUIColor }
    var selectionForegroundColor: Color { selectionForeground.swiftUIColor }

    var scrollIndicatorStyle: UIScrollView.IndicatorStyle {
        usesDarkScrollIndicator ? .black : .white
    }

    var userInterfaceStyle: UIUserInterfaceStyle {
        prefersLightAppearance ? .light : .dark
    }

    var preferredColorScheme: ColorScheme {
        prefersLightAppearance ? .light : .dark
    }
}

extension LinuxTerminalSelectionOverlayState {
    var overlayAlignment: Alignment {
        preferredEdge == .top ? .topTrailing : .bottomTrailing
    }
}

struct LinuxTerminalSelectionBar: View {
    let theme: LinuxTerminalTheme
    let copy: () -> Void
    let clear: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: copy) {
                Label("复制", systemImage: "doc.on.doc")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.selectionForegroundColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(theme.selectionBackgroundColor, in: Capsule())
            }
            .accessibilityIdentifier("linux-copy-selection")
            Button(action: clear) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.chromeForegroundColor)
                    .frame(width: 28, height: 28)
                    .background(theme.chromeKeyBackgroundColor, in: Circle())
            }
            .accessibilityLabel("取消选区")
            .accessibilityIdentifier("linux-clear-selection")
        }
        .buttonStyle(.plain)
        .padding(4)
        .background(theme.chromeBackgroundColor, in: Capsule())
        .overlay(Capsule().stroke(theme.chromeKeyBorderColor, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.08), radius: 6, y: 2)
    }
}
