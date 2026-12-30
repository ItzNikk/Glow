import SwiftUI
import UIKit
import AVKit
import AVFoundation

/// Hosts AVPlayerLayer + Picture-in-Picture controller with strong reference retention,
/// optional automatic PiP on app exit, background audio detachment, and clean UI restoration.
struct VideoSurfaceView: UIViewRepresentable {
    let player: AVPlayer
    @Binding var togglePiPTrigger: Bool
    var videoGravity: AVLayerVideoGravity = .resizeAspect
    var autoPiPEnabled: Bool = false
    var backgroundAudioEnabled: Bool? = nil
    var onRestoreFromPiP: (() -> Void)? = nil
    var onPiPStateChange: ((Bool) -> Void)? = nil

    func makeUIView(context: Context) -> PlayerContainerUIView {
        let view = PlayerContainerUIView(
            player: player,
            autoPiPEnabled: autoPiPEnabled,
            backgroundAudioEnabled: backgroundAudioEnabled
        )
        view.playerLayer.videoGravity = videoGravity
        view.onRestoreFromPiP = onRestoreFromPiP
        view.onPiPStateChange = onPiPStateChange
        return view
    }

    func updateUIView(_ uiView: PlayerContainerUIView, context: Context) {
        uiView.setPlayer(player)
        uiView.playerLayer.videoGravity = videoGravity
        uiView.setAutoPiPEnabled(autoPiPEnabled)
        uiView.setBackgroundAudioEnabled(backgroundAudioEnabled)
        uiView.onRestoreFromPiP = onRestoreFromPiP
        uiView.onPiPStateChange = onPiPStateChange
        if togglePiPTrigger {
            DispatchQueue.main.async {
                uiView.togglePiP()
                togglePiPTrigger = false
            }
        }
    }

    static func dismantleUIView(_ uiView: PlayerContainerUIView, coordinator: ()) {
        uiView.invalidate()
    }

    final class PlayerContainerUIView: UIView, AVPictureInPictureControllerDelegate {
        private static var activePiPHosts: [ObjectIdentifier: PlayerContainerUIView] = [:]

        let playerLayer: AVPlayerLayer
        private weak var boundPlayer: AVPlayer?
        private var pipController: AVPictureInPictureController?
        private var resignObserver: NSObjectProtocol?
        private var backgroundObserver: NSObjectProtocol?
        private var foregroundObserver: NSObjectProtocol?
        private var activeObserver: NSObjectProtocol?
        private var autoPiPEnabled: Bool
        private var backgroundAudioOverride: Bool?
        private var detachedForBackground: Bool = false
        private var isInvalidated: Bool = false
        private(set) var isPiPActive: Bool = false
        var onRestoreFromPiP: (() -> Void)?
        var onPiPStateChange: ((Bool) -> Void)?

        private var effectiveBackgroundAudioEnabled: Bool {
            backgroundAudioOverride ?? LocalStore.shared.settings.backgroundAudioEnabled
        }

        init(player: AVPlayer, autoPiPEnabled: Bool, backgroundAudioEnabled: Bool? = nil) {
            self.boundPlayer = player
            self.playerLayer = AVPlayerLayer(player: player)
            self.autoPiPEnabled = autoPiPEnabled
            self.backgroundAudioOverride = backgroundAudioEnabled
            super.init(frame: .zero)
            backgroundColor = .black
            clipsToBounds = true
            layer.addSublayer(playerLayer)

            if AVPictureInPictureController.isPictureInPictureSupported() {
                let contentSource = AVPictureInPictureController.ContentSource(playerLayer: playerLayer)
                let controller = AVPictureInPictureController(contentSource: contentSource)
                controller.delegate = self
                controller.requiresLinearPlayback = false
                controller.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
                self.pipController = controller
            }

            // Fallback for SwiftUI fullScreenCover direct swipe-up where iOS sometimes skips
            // automatic inline PiP unless startPictureInPicture() is requested on resign.
            resignObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self,
                      !self.isInvalidated,
                      self.autoPiPEnabled,
                      let pip = self.pipController,
                      !pip.isPictureInPictureActive,
                      pip.isPictureInPicturePossible,
                      let activePlayer = self.boundPlayer ?? self.playerLayer.player,
                      activePlayer.rate > 0,
                      self.window != nil else { return }
                pip.startPictureInPicture()
            }

            // Detach AVPlayerLayer when backgrounding without PiP so iOS keeps audio playing.
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, !self.isInvalidated else { return }
                let pipActive = self.isPiPActive || (self.pipController?.isPictureInPictureActive ?? false)
                guard !pipActive, self.effectiveBackgroundAudioEnabled else { return }
                self.detachedForBackground = true
                if self.playerLayer.player != nil {
                    self.playerLayer.player = nil
                }
            }

            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.reattachPlayerIfNeeded()
            }

            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.reattachPlayerIfNeeded()
            }
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }

        func setPlayer(_ player: AVPlayer) {
            boundPlayer = player
            if !detachedForBackground && playerLayer.player !== player {
                playerLayer.player = player
            }
        }

        func setAutoPiPEnabled(_ enabled: Bool) {
            autoPiPEnabled = enabled
            guard let pip = pipController else { return }
            if pip.canStartPictureInPictureAutomaticallyFromInline != enabled {
                pip.canStartPictureInPictureAutomaticallyFromInline = enabled
            }
        }

        func setBackgroundAudioEnabled(_ enabled: Bool?) {
            backgroundAudioOverride = enabled
        }

        private func reattachPlayerIfNeeded() {
            guard !isInvalidated, detachedForBackground else { return }
            detachedForBackground = false
            if playerLayer.player !== boundPlayer {
                playerLayer.player = boundPlayer
            }
        }

        static func stopForMusic(_ player: AVPlayer) {
            for host in Array(activePiPHosts.values) where host.boundPlayer === player {
                host.setAutoPiPEnabled(false)
                host.pipController?.stopPictureInPicture()
            }
        }

        func togglePiP() {
            guard let pip = pipController else { return }
            if pip.isPictureInPictureActive {
                pip.stopPictureInPicture()
            } else if pip.isPictureInPicturePossible {
                pip.startPictureInPicture()
            }
        }

        func invalidate() {
            isInvalidated = true
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
                self.resignObserver = nil
            }
            if let backgroundObserver {
                NotificationCenter.default.removeObserver(backgroundObserver)
                self.backgroundObserver = nil
            }
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
                self.foregroundObserver = nil
            }
            if let activeObserver {
                NotificationCenter.default.removeObserver(activeObserver)
                self.activeObserver = nil
            }

            let pipActive = isPiPActive || (pipController?.isPictureInPictureActive ?? false)
            if pipActive {
                Self.activePiPHosts[ObjectIdentifier(self)] = self
            } else {
                Self.activePiPHosts.removeValue(forKey: ObjectIdentifier(self))
                playerLayer.player = nil
                pipController?.delegate = nil
                pipController = nil
            }
        }

        private func notifyPiPState(_ active: Bool) {
            if boundPlayer === GlowPlayerManager.shared.player {
                GlowPlayerManager.shared.setPiPActive(active)
            }
            onPiPStateChange?(active)
        }

        // MARK: - AVPictureInPictureControllerDelegate

        func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            isPiPActive = true
            detachedForBackground = false
            Self.activePiPHosts[ObjectIdentifier(self)] = self
            notifyPiPState(true)
        }

        func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            isPiPActive = false
            Self.activePiPHosts.removeValue(forKey: ObjectIdentifier(self))
            notifyPiPState(false)
            if isInvalidated {
                playerLayer.player = nil
                pipController?.delegate = nil
                pipController = nil
            } else if playerLayer.player !== boundPlayer && !detachedForBackground {
                playerLayer.player = boundPlayer
            }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            failedToStartPictureInPictureWithError error: Error
        ) {
            isPiPActive = false
            Self.activePiPHosts.removeValue(forKey: ObjectIdentifier(self))
            notifyPiPState(false)
            if UIApplication.shared.applicationState == .background && effectiveBackgroundAudioEnabled {
                detachedForBackground = true
                playerLayer.player = nil
            }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
        ) {
            DispatchQueue.main.async { [weak self] in
                self?.reattachPlayerIfNeeded()
                if self?.boundPlayer !== GlowPlayerManager.shared.player || !GlowPlayerManager.shared.isAudioMode {
                    self?.onRestoreFromPiP?()
                }
                completionHandler(true)
            }
        }
    }
}

/// Native AirPlay route picker button.
struct AirPlayButton: UIViewRepresentable {
    var tintColor: UIColor = .white

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.activeTintColor = .systemIndigo
        picker.tintColor = tintColor
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tintColor
    }
}
