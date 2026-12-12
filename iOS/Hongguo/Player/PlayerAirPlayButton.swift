import AVKit
import SwiftUI
import UIKit

/// Wraps `AVRoutePickerView` so the player can offer the system AirPlay
/// picker. It can't live inside a SwiftUI `Menu`, so it sits in the "更多"
/// sheet (and anywhere else a tappable AirPlay target is wanted).
struct AirPlayRoutePicker: UIViewRepresentable {
    var tint: UIColor = .white
    var activeTint: UIColor = UIColor(red: 0.21, green: 0.52, blue: 1.0, alpha: 1.0)

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = tint
        view.activeTintColor = activeTint
        view.prioritizesVideoDevices = true
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tint
        uiView.activeTintColor = activeTint
    }
}
