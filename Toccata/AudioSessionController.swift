import Foundation
import ToccataCore
#if os(iOS)
import AVFAudio
#elseif os(macOS)
import CoreAudio
#endif

/// Manages platform audio session activation, background playback, interruptions,
/// and live audio output route change notifications on iOS, iPadOS, and macOS.
@MainActor
final class AudioSessionController {
    var onRouteChangeEvent: ((AudioRouteChangeEvent) -> Void)?
    var onInterruptionBegan: (() -> Void)?
    var onInterruptionEnded: ((Bool) -> Void)?
    var onMediaServicesLost: (() -> Void)?
    var onMediaServicesReset: (() -> Void)?

    private(set) var currentRouteName: String = String(localized: "Default")
    private(set) var currentRouteKind: AudioRouteKind = .other

    #if os(iOS)
    private let activation = PlaybackSessionActivator()
    private var configurationGeneration: UInt64 = 0
    private var observers: [NSObjectProtocol] = []
    #elseif os(macOS)
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var currentDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    #endif

    init() {
        refreshCurrentRoute()
        startObserving()
    }

    isolated deinit {
        #if os(iOS)
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        #elseif os(macOS)
        if let listener = defaultDeviceListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                DispatchQueue.main,
                listener
            )
        }
        #endif
    }

    func activateForPlayback() async {
        #if os(iOS)
        await activation.activate(configurationGeneration: configurationGeneration)
        #endif
        refreshCurrentRoute()
    }

    /// Deactivates the audio session when playback has completely stopped (e.g. sign-out)
    /// so other apps may resume audio cleanly.
    func deactivateIfIdle() async {
        #if os(iOS)
        await activation.deactivate()
        #endif
    }

    func refreshCurrentRoute() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if let output = session.currentRoute.outputs.first {
            // The system can return its own language for built-in ports even
            // when the app has a different language. Preserve named devices.
            if output.portType == .builtInSpeaker {
                currentRouteName = String(localized: "Speaker")
            } else {
                currentRouteName = output.portName.isEmpty ? output.portType.rawValue : output.portName
            }
            currentRouteKind = Self.routeKind(for: output.portType)
        } else {
            currentRouteName = String(localized: "Device Speaker")
            currentRouteKind = .builtInSpeaker
        }
        #elseif os(macOS)
        let info = Self.macOSDefaultOutputDeviceInfo()
        currentDeviceID = info.deviceID
        currentRouteName = info.name ?? String(localized: "Mac Output")
        currentRouteKind = info.kind
        #endif
    }

    private func startObserving() {
        #if os(iOS)
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: session,
                queue: .main
            ) { [weak self] notification in
                guard let info = notification.userInfo,
                      let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                    return
                }
                let optionsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)

                // NotificationCenter delivers this observer on .main. Handle the
                // notification before a subsequent route change or interruption end.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch type {
                    case .began:
                        self.onInterruptionBegan?()
                    case .ended:
                        self.onInterruptionEnded?(shouldResume)
                    @unknown default:
                        break
                    }
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: session,
                queue: .main
            ) { [weak self] notification in
                let info = notification.userInfo
                let reasonRaw = info?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
                let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw)
                let previousRoute = info?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
                let previousKind = previousRoute?.outputs.first.map { Self.routeKind(for: $0.portType) }
                let oldUnavailable: Bool
                if reason == .oldDeviceUnavailable {
                    oldUnavailable = previousKind?.isExternalRemovableOutput ?? true
                } else {
                    oldUnavailable = false
                }

                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.refreshCurrentRoute()
                    let event = AudioRouteChangeEvent(
                        routeName: self.currentRouteName,
                        routeKind: self.currentRouteKind,
                        oldDeviceUnavailable: oldUnavailable,
                        previousRouteKind: previousKind
                    )
                    self.onRouteChangeEvent?(event)
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereLostNotification,
                object: session,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.configurationGeneration &+= 1
                    self.onMediaServicesLost?()
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: session,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.configurationGeneration &+= 1
                    self.onMediaServicesReset?()
                }
            }
        )
        #elseif os(macOS)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let previousDeviceID = self.currentDeviceID
                let previousKind = self.currentRouteKind
                self.refreshCurrentRoute()

                let oldUnavailable: Bool
                if previousDeviceID != AudioDeviceID(kAudioObjectUnknown),
                   previousDeviceID != self.currentDeviceID,
                   previousKind.isExternalRemovableOutput,
                   !Self.macOSDeviceIsAlive(previousDeviceID) {
                    oldUnavailable = true
                } else {
                    oldUnavailable = false
                }

                let event = AudioRouteChangeEvent(
                    routeName: self.currentRouteName,
                    routeKind: self.currentRouteKind,
                    oldDeviceUnavailable: oldUnavailable,
                    previousRouteKind: previousKind
                )
                self.onRouteChangeEvent?(event)
            }
        }
        defaultDeviceListener = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        #endif
    }

    #if os(iOS)
    nonisolated static func routeKind(for port: AVAudioSession.Port) -> AudioRouteKind {
        switch port {
        case .builtInSpeaker, .builtInReceiver:
            return .builtInSpeaker
        case .headphones, .lineOut:
            return .wiredHeadphones
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            return .bluetooth
        case .airPlay:
            return .airPlay
        case .carAudio:
            return .carAudio
        case .usbAudio:
            return .usb
        case .HDMI:
            return .hdmi
        default:
            return .other
        }
    }
    #elseif os(macOS)
    private static func macOSDefaultOutputDeviceInfo() -> (deviceID: AudioDeviceID, name: String?, kind: AudioRouteKind) {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddress,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return (AudioDeviceID(kAudioObjectUnknown), nil, .other)
        }

        let name = macOSDeviceName(for: deviceID)
        let kind = macOSRouteKind(for: deviceID)
        return (deviceID, name, kind)
    }

    private static func macOSDeviceName(for deviceID: AudioDeviceID) -> String? {
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedName: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let nameStatus = AudioObjectGetPropertyData(
            deviceID,
            &nameAddress,
            0,
            nil,
            &nameSize,
            &unmanagedName
        )
        guard nameStatus == noErr, let cfName = unmanagedName?.takeRetainedValue() else {
            return nil
        }
        return cfName as String
    }

    private static func macOSRouteKind(for deviceID: AudioDeviceID) -> AudioRouteKind {
        var transportType: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType)
        guard status == noErr else { return .other }
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn:
            return .builtInSpeaker
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeAirPlay:
            return .airPlay
        case kAudioDeviceTransportTypeUSB:
            return .usb
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return .hdmi
        default:
            return .other
        }
    }

    private static func macOSDeviceIsAlive(_ deviceID: AudioDeviceID) -> Bool {
        var isAlive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &isAlive)
        return status == noErr && isAlive != 0
    }
    #endif
}

#if os(iOS)
/// AVAudioSession activation can block on the system audio service. Serialize
/// activations off the main actor while keeping playback controls responsive.
private actor PlaybackSessionActivator {
    private var configuredGeneration: UInt64?

    func activate(configurationGeneration: UInt64) {
        guard !Task.isCancelled else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            if configuredGeneration != configurationGeneration {
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
                configuredGeneration = configurationGeneration
            }
            try session.setActive(true)
        } catch {
            // Fall back to the standard policy and let the engine surface a failed start.
            do {
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setActive(true)
                configuredGeneration = configurationGeneration
            } catch {
                configuredGeneration = nil
            }
        }
    }

    func deactivate() {
        let session = AVAudioSession.sharedInstance()
        _ = try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
}
#endif
