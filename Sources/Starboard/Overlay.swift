import AppKit
import SwiftUI

struct SwitcherApp: Identifiable {
    let bundleID: String
    let name: String
    let icon: NSImage
    let running: Bool
    let assigned: Bool
    let frontmost: Bool
    var id: String { bundleID }
}

struct SwitcherRow: Identifiable {
    let key: Character
    let apps: [SwitcherApp]
    var id: Character { key }
}

struct SwitcherWindow: Identifiable {
    let number: Int
    let title: String
    let focused: Bool
    var id: Int { number }
}

struct SwitcherView: View {
    let rows: [SwitcherRow]
    let windows: [SwitcherWindow]

    private let keyFont = Font.system(size: 15, weight: .semibold, design: .rounded).monospaced()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(rows) { row in
                HStack(spacing: 8) {
                    Text(row.key.uppercased()).font(keyFont).frame(width: 22)
                    ForEach(row.apps) { app in
                        HStack(spacing: 6) {
                            Image(nsImage: app.icon).resizable().frame(width: 22, height: 22)
                            Text(app.name).foregroundStyle(app.running ? .primary : .secondary)
                            if app.assigned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(app.frontmost ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .opacity(app.running ? 1 : 0.6)
                    }
                }
            }
            if !windows.isEmpty {
                Divider().padding(.vertical, 4)
                ForEach(windows) { window in
                    HStack(spacing: 8) {
                        Text("\(window.number)").font(keyFont).frame(width: 22)
                        Text(window.title).lineLimit(1).truncationMode(.middle)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(window.focused ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .frame(maxWidth: 480, alignment: .leading)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Click-through panel showing the key map while right Command is held.
final class Overlay {
    private let panel: NSPanel
    private let host = NSHostingView(rootView: SwitcherView(rows: [], windows: []))
    private var pending: DispatchWorkItem?

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = host
        panel.animationBehavior = .none
    }

    /// Lays the view out once while hidden, so SwiftUI's first-render cost isn't paid on the first show.
    func prewarm(_ content: SwitcherView) {
        host.rootView = content
        _ = host.fittingSize
        host.layoutSubtreeIfNeeded()
    }

    /// Shows after `delay` unless hidden first, so quick switches never flash the panel.
    func show(after delay: TimeInterval, content: @escaping () -> SwitcherView) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.present(content()) }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func refresh(_ content: @autoclosure () -> SwitcherView) {
        if panel.isVisible { present(content()) } // skip the AX and icon lookups while hidden
    }

    func hide() {
        pending?.cancel()
        pending = nil
        panel.orderOut(nil)
    }

    private func present(_ content: SwitcherView) {
        guard !content.rows.isEmpty || !content.windows.isEmpty else { return hide() }
        host.rootView = content
        let size = host.fittingSize
        let mouse = NSEvent.mouseLocation
        guard let screen = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main) else { return }
        let frame = screen.visibleFrame
        panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2,
                              width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }
}
