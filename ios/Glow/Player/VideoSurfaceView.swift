import SwiftUI
import UIKit
import AVKit
import AVFoundation

/// Hosts AVPlayerLayer + Picture-in-Picture controller with strong reference retention,
/// optional automatic PiP on app exit, and clean UI restoration when returning from PiP.
struct VideoSurfaceView: UIViewRepresentable {
    let player: AVPlayer
    @Binding var togglePiPTrigger: Bool
    var videoGravity: AVLayerVideoGravity = .resizeAspect
    var autoPiPEnabled: Bool = false
    var onRestoreFromPiP: (() -> Void)? = nil

    func makeUIView(context: Context) -> PlayerContainerUIView {
        let view = PlayerContainerUIView(player: player, autoPiPEnabled: autoPiPEnabled)
        view.playerLayer.videoGravity = videoGravity
        view.onRestoreFromPiP = onRestoreFromPiP
        return view
    }

    func updateUIView(_ uiView: PlayerContainerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        uiView.playerLayer.videoGravity = videoGravity
        uiView.setAutoPiPEnabled(autoPiPEnabled)
        uiView.onRestoreFromPiP = onRestoreFromPiP
        if togglePiPTrigger {
            DispatchQueue.main.async {
                uiView.togglePiP()
                togglePiPTrigger = false
            }
        }
    }

    static func dismantleUIView(_ uiView: PlayerContainerUIView, coordinator: ()) {
        uiView.invalidate()
        if !uiView.isPiPActive {
            uiView.playerLayer.player = nil
        }
    }

    final class PlayerContainerUIView: UIView, AVPictureInPictureControllerDelegate {
        let playerLayer: AVPlayerLayer
        private var pipController: AVPictureInPictureController?
        private var resignObserver: NSObjectProtocol?
        private var autoPiPEnabled: Bool
        private(set) var isPiPActive: Bool = false
        var onRestoreFromPiP: (() -> Void)?

        init(player: AVPlayer, autoPiPEnabled: Bool) {
            self.playerLayer = AVPlayerLayer(player: player)
            self.autoPiPEnabled = autoPiPEnabled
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
                      self.autoPiPEnabled,
                      let pip = self.pipController,
                      !pip.isPictureInPictureActive,
                      pip.isPictureInPicturePossible,
                      let activePlayer = self.playerLayer.player,
                      activePlayer.rate > 0,
                      self.window != nil else { return }
                pip.startPictureInPicture()
            }
        }

        deinit {
            invalidate()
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

        func setAutoPiPEnabled(_ enabled: Bool) {
            autoPiPEnabled = enabled
            guard let pip = pipController else { return }
            if pip.canStartPictureInPictureAutomaticallyFromInline != enabled {
                pip.canStartPictureInPictureAutomaticallyFromInline = enabled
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
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
                self.resignObserver = nil
            }
        }

        // MARK: - AVPictureInPictureControllerDelegate

        func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            isPiPActive = true
        }

        func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            isPiPActive = false
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
        ) {
            DispatchQueue.main.async { [weak self] in
                self?.onRestoreFromPiP?()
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
