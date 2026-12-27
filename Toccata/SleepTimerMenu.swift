import SwiftUI
import ToccataCore

struct SleepTimerMenu: View {
    @Environment(MusicModel.self) private var music

    var compact = false

    // A native macOS submenu needs a stable label during menu tracking.
    // The standalone header control still shows the live countdown.
    private var showsCountdown: Bool {
        #if os(macOS)
        compact
        #else
        true
        #endif
    }

    private static let choices: [PlaybackSleepTimerChoice] = [
        .minutes(15), .minutes(30), .minutes(45), .minutes(60), .endOfTrack, .endOfAlbum, .endOfQueue
    ]

    var body: some View {
        Menu {
            ForEach(Self.choices, id: \.self) { choice in
                Button {
                    music.setSleepTimer(choice)
                } label: {
                    if music.sleepTimer.choice == choice {
                        Label { Text(title(for: choice)) } icon: { Image(systemName: "checkmark") }
                    } else {
                        Text(title(for: choice))
                    }
                }
            }
            if music.sleepTimer.choice != nil {
                Divider()
                Button("Cancel Sleep Timer", role: .destructive) { music.cancelSleepTimer() }
            }
        } label: {
            if let choice = music.sleepTimer.choice {
                if case .minutes = choice, showsCountdown {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let remaining = music.sleepTimer.remaining ?? .zero
                        let countdown = remaining.formatted(.time(pattern: .minuteSecond))
                        if compact {
                            HStack(spacing: 4) {
                                Image(systemName: "moon.zzz.fill")
                                Text(countdown).monospacedDigit()
                            }
                            .font(.subheadline)
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Sleep Timer · \(countdown)")
                        } else {
                            Label("Sleep Timer · \(countdown)", systemImage: "moon.zzz")
                        }
                    }
                } else if compact {
                    Image(systemName: "moon.zzz.fill")
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                        .help("Sleep Timer · \(title(for: choice))")
                        .accessibilityLabel("Sleep Timer · \(title(for: choice))")
                } else {
                    Label("Sleep Timer · \(title(for: choice))", systemImage: "moon.zzz")
                }
            } else {
                Label("Sleep Timer", systemImage: "moon.zzz")
            }
        }
    }

    private func title(for choice: PlaybackSleepTimerChoice) -> String {
        switch choice {
        case .minutes(let minutes): String(localized: "\(minutes) minutes")
        case .endOfTrack: String(localized: "End of Track")
        case .endOfAlbum: String(localized: "End of Album")
        case .endOfQueue: String(localized: "End of Queue")
        }
    }
}
