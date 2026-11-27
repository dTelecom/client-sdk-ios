import SwiftUI
import UIKit

/// Measures a mounted remote tile in its own window. Scrolling can move it
/// without changing its layout size or causing a SwiftUI appearance transition.
struct RoomVideoViewport: UIViewRepresentable {
    let room: Room
    let publicationID: String
    @Environment(\.scenePhase) private var scenePhase

    init(room: Room, publicationID: String) {
        self.room = room
        self.publicationID = publicationID
    }

    func makeUIView(context: Context) -> ViewportView {
        let view = ViewportView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: ViewportView, context: Context) {
        view.configure(room: room, publicationID: publicationID, active: scenePhase == .active)
    }

    static func dismantleUIView(_ view: ViewportView, coordinator: Void) { view.detach() }

    final class ViewportView: UIView {
        private weak var room: Room?
        private var publicationID = ""
        private let id = UUID()
        private var sceneActive = false
        private var fallbackActive = false
        private var timer: Timer?
        private var lastSize: CGSize?

        func configure(room: Room, publicationID: String, active: Bool) {
            if self.room !== room || self.publicationID != publicationID {
                detach()
                self.room = room
                self.publicationID = publicationID
            }
            fallbackActive = active
            refresh()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: UIScene.willDeactivateNotification, object: nil)
            center.removeObserver(self, name: UIScene.didActivateNotification, object: nil)
            if let scene = window?.windowScene {
                sceneActive = scene.activationState == .foregroundActive
                center.addObserver(self, selector: #selector(deactivate), name: UIScene.willDeactivateNotification, object: scene)
                center.addObserver(self, selector: #selector(activate), name: UIScene.didActivateNotification, object: scene)
            }
            refresh()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            refresh()
        }

        @objc private func deactivate() { sceneActive = false; refresh() }
        @objc private func activate() { sceneActive = true; refresh() }

        private func refresh() {
            guard let room else { return }
            let active = window != nil && (window?.windowScene == nil ? fallbackActive : sceneActive)
            if active {
                if timer == nil {
                    let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                        Task { @MainActor [weak self] in self?.refresh() }
                    }
                    timer.tolerance = 0.1
                    RunLoop.main.add(timer, forMode: .common)
                    self.timer = timer
                }
            } else {
                timer?.invalidate()
                timer = nil
            }
            let size = active ? visibleSize() : .zero
            guard size != lastSize else { return }
            lastSize = size
            room.updateViewport(id: id, publicationID: publicationID, size: size)
        }

        private func visibleSize() -> CGSize {
            guard let window, !bounds.isEmpty else { return .zero }
            var rect = convert(bounds, to: window).intersection(window.bounds)
            var ancestor: UIView? = self
            while let view = ancestor {
                guard !view.isHidden, view.alpha > 0 else { return .zero }
                if view.clipsToBounds {
                    rect = rect.intersection(view.convert(view.bounds, to: window))
                }
                guard !rect.isEmpty else { return .zero }
                ancestor = view.superview
            }
            let scale = traitCollection.displayScale
            return CGSize(width: bounds.width * scale, height: bounds.height * scale)
        }

        func detach() {
            timer?.invalidate()
            timer = nil
            room?.updateViewport(id: id, publicationID: publicationID, size: nil)
            room = nil
            lastSize = nil
        }

        deinit { timer?.invalidate() }
    }
}
