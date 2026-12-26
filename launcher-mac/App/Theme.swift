// SPDX-FileCopyrightText: Copyright 2026 satperm
// SPDX-License-Identifier: GPL-2.0-or-later
// The launcher's look, after the game's menus: its own key art behind dark panels with thin gold edges, serif titles.
// The art and the logo are the player's copy's (`sce_sys/pic0.png`, `pic2.png`), read at run time: the app carries none.
import AppKit
import ImageIO
import SwiftUI

enum Souls {
    static let gold = Color(red: 0.83, green: 0.71, blue: 0.48)
    static let ember = Color(red: 0.95, green: 0.56, blue: 0.24)
    static let ink = Color(red: 0.045, green: 0.05, blue: 0.062)
    static let stone = Color(red: 0.13, green: 0.13, blue: 0.14)
    static func serif(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font { .system(size: size, weight: weight, design: .serif) }
}

/// The pictures of the player's game folder, decoded small and off the main thread.
@MainActor
final class GameArt: ObservableObject {
    @Published private(set) var backdrop: NSImage?
    @Published private(set) var logo: NSImage?
    private var folder: URL?

    func load(_ game: URL?) {
        guard game != folder else { return }
        folder = game
        backdrop = nil; logo = nil
        guard let game else { return }
        Task.detached(priority: .userInitiated) {
            let dir = GameArtFolder.find(game)
            let art = Self.read(dir, ["pic0.png", "pic1.png"], 2560).map { NSImage(cgImage: $0, size: .zero) }
            let logo = Self.read(dir, ["pic2.png"], 2560).flatMap(Self.trimmed).map { NSImage(cgImage: $0, size: .zero) }
            await MainActor.run {
                guard self.folder == game else { return }
                withAnimation(.easeOut(duration: 0.5)) { self.backdrop = art; self.logo = logo }
            }
        }
    }

    nonisolated private static func read(_ dir: URL, _ names: [String], _ size: Int) -> CGImage? {
        for n in names {
            guard let s = CGImageSourceCreateWithURL(dir.appendingPathComponent(n) as CFURL, nil) else { continue }
            let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: size,
                                      kCGImageSourceShouldCacheImmediately: true]
            if let i = CGImageSourceCreateThumbnailAtIndex(s, 0, o as CFDictionary) { return i }
        }
        return nil
    }

    /// The part of the picture that is not transparent; nil where all of it is, or none of it.
    nonisolated static func trimmed(_ image: CGImage) -> CGImage? {
        let (w, h) = (image.width, image.height)
        var alpha = [UInt8](repeating: 0, count: w * h)
        let drawn = alpha.withUnsafeMutableBytes { p -> Bool in
            guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var (x0, x1, y0, y1) = (w, -1, h, -1)
        for y in 0..<h {
            for x in 0..<w where alpha[y * w + x] > 24 { x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
        }
        guard x1 > x0, y1 > y0, x1 - x0 < w - 1 || y1 - y0 < h - 1 else { return nil }
        return image.cropping(to: CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1))
    }
}

/// The key art over the whole window, darker towards the controls; the plain night sky's colours without a game folder.
struct Backdrop: View {
    let image: NSImage?

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.12, green: 0.14, blue: 0.17), Souls.ink], startPoint: .top, endPoint: .bottom)
            if let image {
                GeometryReader { g in
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                        .frame(width: g.size.width, height: g.size.height, alignment: .top).clipped()
                }
                .transition(.opacity)
            }
            LinearGradient(stops: [.init(color: .black.opacity(0.30), location: 0), .init(color: .black.opacity(0.10), location: 0.16),
                                   .init(color: Souls.ink.opacity(0.62), location: 0.42), .init(color: Souls.ink.opacity(0.92), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// A thin gold line that fades at both ends, a small diamond in its middle.
struct GoldRule: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [.clear, Souls.gold.opacity(0.7), .clear], startPoint: .leading, endPoint: .trailing).frame(height: 1)
            Rectangle().fill(Souls.gold).frame(width: 5, height: 5).rotationEffect(.degrees(45))
        }
        .frame(height: 7)
        .accessibilityHidden(true)
    }
}

/// Dark stone with a gold edge; `prominent`: Play, lit from within. Sizes by `controlSize`.
struct SoulsButton: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, prominent: prominent) }

    private struct Face: View {
        let configuration: Configuration
        let prominent: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.controlSize) private var size
        @State private var hover = false

        private var font: Font {
            switch size {
            case .mini, .small: Souls.serif(11.5, .medium)
            case .large, .extraLarge: Souls.serif(17)
            default: Souls.serif(13, .medium)
            }
        }
        private var pad: (CGFloat, CGFloat) {
            switch size {
            case .mini, .small: (9, 3.5)
            case .large, .extraLarge: (20, 9)
            default: (12, 6)
            }
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 4)
            let lit = hover && enabled
            configuration.label
                .font(font)
                .foregroundStyle(prominent ? Color(red: 1, green: 0.95, blue: 0.84) : lit ? Color(red: 1, green: 0.93, blue: 0.78) : Color(red: 0.90, green: 0.86, blue: 0.78))
                .lineLimit(1)
                .padding(.horizontal, pad.0).padding(.vertical, pad.1)
                .background {
                    shape.fill(LinearGradient(colors: prominent ? [Color(red: 0.62, green: 0.36, blue: 0.13), Color(red: 0.32, green: 0.15, blue: 0.06)]
                                                                : [Color(white: 0.20).opacity(0.85), Color(white: 0.09).opacity(0.85)], startPoint: .top, endPoint: .bottom))
                }
                .overlay { shape.strokeBorder(Souls.gold.opacity(prominent ? 0.95 : lit ? 0.9 : 0.45), lineWidth: 1) }
                .overlay { if prominent { RoundedRectangle(cornerRadius: 2.5).strokeBorder(Souls.gold.opacity(0.35), lineWidth: 1).padding(3) } }
                .shadow(color: Souls.ember.opacity(lit ? 0.55 : prominent && enabled ? 0.30 : 0), radius: lit ? 9 : 6)
                .brightness(configuration.isPressed ? -0.08 : lit ? 0.04 : 0)
                .opacity(enabled ? 1 : 0.42)
                .contentShape(shape)
                .onHover { hover = $0 }
                .animation(.easeOut(duration: 0.12), value: hover)
        }
    }
}

/// The pages' names in a row, the chosen one gold and underlined.
struct SoulsTabs<T: Hashable>: View {
    let items: [(T, String)]
    @Binding var selection: T
    @State private var hover: T?

    var body: some View {
        HStack(spacing: 30) {
            ForEach(items, id: \.0) { value, name in
                let on = value == selection
                Button { selection = value } label: {
                    VStack(spacing: 5) {
                        Text(name).font(Souls.serif(15.5, on ? .semibold : .regular))
                            .foregroundStyle(on ? Souls.gold : Color.white.opacity(hover == value ? 0.95 : 0.72))
                            .shadow(color: .black.opacity(0.9), radius: 3)
                        LinearGradient(colors: [.clear, Souls.gold, .clear], startPoint: .leading, endPoint: .trailing).frame(height: 1.5).opacity(on ? 1 : 0)
                    }
                    .fixedSize().contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hover = $0 ? value : hover == value ? nil : hover }
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

extension View {
    /// A panel of settings over the art.
    func soulsPanel() -> some View {
        scrollContentBackground(.hidden)
            .background { RoundedRectangle(cornerRadius: 8).fill(Souls.ink.opacity(0.66)) }
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Souls.gold.opacity(0.28), lineWidth: 1) }
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// The look for a whole window or sheet: dark, gold controls, the game's buttons.
    func soulsLook() -> some View {
        buttonStyle(SoulsButton()).tint(Souls.gold).environment(\.colorScheme, .dark).preferredColorScheme(.dark)
    }

    func soulsSheet() -> some View {
        soulsLook().background { LinearGradient(colors: [Souls.stone, Souls.ink], startPoint: .top, endPoint: .bottom).ignoresSafeArea() }
    }
}
