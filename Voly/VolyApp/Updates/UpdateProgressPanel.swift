import AppKit

/// The small window shown while an update downloads and installs.
final class UpdateProgressPanel {
    private let panel: NSPanel
    private let label = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    var onCancel: () -> Void = {}

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 112),
            styleMask: [.titled], backing: .buffered, defer: true)
        panel.title = "Updating Voly"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false

        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.style = .bar
        cancelButton.target = self
        cancelButton.action = #selector(cancelSelected)
        cancelButton.keyEquivalent = "\u{1b}"

        let content = NSView(frame: panel.contentLayoutRect)
        for view in [label, bar, cancelButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            bar.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 10),
            bar.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: label.trailingAnchor),
            cancelButton.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 12),
            cancelButton.trailingAnchor.constraint(equalTo: label.trailingAnchor),
        ])
        panel.contentView = content
    }

    func show(_ text: String) {
        label.stringValue = text
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func setProgress(_ fraction: Double) {
        bar.isIndeterminate = false
        bar.doubleValue = min(max(fraction, 0), 1)
    }

    /// The last steps cannot be interrupted halfway.
    func showInstalling(_ text: String) {
        label.stringValue = text
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        cancelButton.isEnabled = false
    }

    func close() {
        panel.orderOut(nil)
    }

    @objc private func cancelSelected() { onCancel() }
}
