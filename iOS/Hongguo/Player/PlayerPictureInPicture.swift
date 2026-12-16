import AVFoundation
import AVKit
import Combine

/// Bridges the player's `AVPlayerLayer` to an `AVPictureInPictureController`
/// so the drama keeps playing in a floating window when the app backgrounds
/// or the user taps the PiP control. Picture-in-Picture needs the `audio`
/// background mode (see Info.plist) and an active `.playback` audio session,
/// which `PlayerModel` already configures.
@MainActor
final class PictureInPictureController: NSObject, ObservableObject {
    /// True on hardware that supports PiP (all modern iPhones; false in some simulators).
    let isSupported = AVPictureInPictureController.isPictureInPictureSupported()
    /// True once the controller is ready to start — gates the PiP button.
    @Published private(set) var isPossible = false
    /// Reflects whether the floating window is currently showing.
    @Published private(set) var isActive = false

    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private weak var attachedLayer: AVPlayerLayer?

    /// Create (or rebind) the PiP controller for the layer the player renders into.
    /// Safe to call repeatedly; it only rebuilds when the layer actually changes.
    func attach(to layer: AVPlayerLayer) {
        guard isSupported, attachedLayer !== layer else { return }
        possibleObservation?.invalidate()
        guard let controller = AVPictureInPictureController(playerLayer: layer) else {
            self.controller = nil
            attachedLayer = nil
            isPossible = false
            return
        }
        controller.delegate = self
        // Float automatically when the user leaves the app mid-episode.
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        self.controller = controller
        attachedLayer = layer
        possibleObservation = controller.observe(\.isPictureInPicturePossible,
                                                  options: [.initial, .new]) { [weak self] controller, _ in
            let possible = controller.isPictureInPicturePossible
            Task { @MainActor [weak self] in self?.isPossible = possible }
        }
    }

    func toggle() {
        guard let controller else { return }
        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else {
            controller.startPictureInPicture()
        }
    }

    func detach() {
        possibleObservation?.invalidate()
        possibleObservation = nil
        controller?.delegate = nil
        controller = nil
        attachedLayer = nil
        isPossible = false
        isActive = false
    }
}

extension PictureInPictureController: AVPictureInPictureControllerDelegate {
    // AVKit delivers these on the main thread.
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { isActive = true }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { isActive = false }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated { isActive = false }
    }
}
