import AVFoundation
import UIKit

final class SoundCues: @unchecked Sendable {
    enum Cue: String, CaseIterable {
        case start
        case stop
        case cancel
        case error
    }

    private let audioQueue = DispatchQueue(label: "ca.gth.vokel.sounds", qos: .userInitiated)
    private var players: [Cue: AVAudioPlayer] = [:]

    init() {
        audioQueue.async { [weak self] in
            var loaded: [Cue: AVAudioPlayer] = [:]
            for cue in Cue.allCases {
                guard let url = Bundle.main.url(forResource: cue.rawValue, withExtension: "wav", subdirectory: "sounds"),
                      let player = try? AVAudioPlayer(contentsOf: url) else {
                    continue
                }
                player.volume = 0.65
                player.prepareToPlay()
                loaded[cue] = player
            }
            self?.players = loaded
        }
    }

    @MainActor
    func play(_ cue: Cue, soundEnabled: Bool, hapticsEnabled: Bool) {
        if soundEnabled {
            audioQueue.async { [weak self] in
                guard let player = self?.players[cue] else { return }
                player.currentTime = 0
                player.play()
            }
        }
        if hapticsEnabled {
            switch cue {
            case .start:
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            case .stop:
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            case .cancel:
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case .error:
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    @MainActor
    func notifySuccess(hapticsEnabled: Bool) {
        guard hapticsEnabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}
