//
//  AudioSessionConfigurator.swift
//  PatreonTV
//
//  Keeps the playback audio session in stereo for Patreon's stereo content.
//
//  Two things are needed on tvOS:
//  1. The AVPlayerItem must not spatialize stereo audio. Its default
//     `allowedAudioSpatializationFormats` includes mono/stereo, which lets
//     AVPlayer render a synthetic multichannel layout. Over HDMI/Dolby MAT a
//     receiver then reports "Multi In" (5.1/7.1 PCM with silent surrounds)
//     even though the source only has two channels.
//  2. The session prefers two output channels (and not multichannel content).
//     AVKit owns the session on the native player path and may touch it when
//     playback starts, so callers re-apply this once the item is ready/playing
//     and on route changes.
//

import AVFoundation
import CoreMedia
import Foundation
import os.log

@MainActor
enum AudioSessionConfigurator {

    /// Patreon's HLS renditions and audio posts are stereo.
    static let defaultChannels = 2

    /// UserDefaults key shown in Settings for diagnosing receiver output.
    static let diagnosticsKey = "debug.audio.summary"

    private static let log = Logger(subsystem: "com.patreontv.PatreonTV", category: "AudioSession")
    private static var observedSourceChannels = 0
    private static var observedSpatialization = "off"

    /// Configures the category/mode, activates the session, then applies the
    /// stereo output preference. Apple requires category/mode first, then
    /// activation, then the channel preference.
    static func activate(mode: AVAudioSession.Mode) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: mode)
            try session.setActive(true)
        } catch {
            log.error("Audio session activation failed: \(String(describing: error), privacy: .public)")
            return
        }
        enforceStereoOutput()
    }

    /// Forces the session to prefer stereo (2.0) and disables multichannel
    /// content support. Safe to call repeatedly; writes only when the current
    /// value differs so AVKit/HDMI does not renegotiate needlessly.
    static func enforceStereoOutput() {
        let session = AVAudioSession.sharedInstance()
        let maximum = session.maximumOutputNumberOfChannels
        guard maximum > 0 else {
            publishDiagnostics()
            return
        }
        let desired = min(defaultChannels, maximum)

        if session.preferredOutputNumberOfChannels != desired {
            do {
                try session.setPreferredOutputNumberOfChannels(desired)
            } catch {
                log.error(
                    "Failed to set preferred audio channels (\(desired)): \(String(describing: error), privacy: .public)"
                )
            }
        }

        if session.supportsMultichannelContent {
            do {
                try session.setSupportsMultichannelContent(false)
            } catch {
                log.error(
                    "Failed to disable multichannel content: \(String(describing: error), privacy: .public)"
                )
            }
        }

        log.info(
            "Audio output stereo enforced preferred=\(desired) output=\(session.outputNumberOfChannels) max=\(maximum) spatial=\(observedSpatialization, privacy: .public)"
        )
        publishDiagnostics()
    }

    /// Records the source track channel count for diagnostics only. Patreon
    /// content is stereo; the output preference stays 2.0.
    static func updateSourceChannels(_ channels: Int) {
        observedSourceChannels = channels
        publishDiagnostics()
    }

    static func updateSpatialization(enabled: Bool) {
        observedSpatialization = enabled ? "on" : "off"
        publishDiagnostics()
    }

    /// Reads the channel count of the asset's first audio track. Returns
    /// `defaultChannels` when the asset has no readable audio format.
    static func channelCount(for asset: AVAsset) async -> Int {
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            for track in tracks {
                let descriptions = try await track.load(.formatDescriptions)
                for description in descriptions {
                    if let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                       stream.mChannelsPerFrame > 0 {
                        return Int(stream.mChannelsPerFrame)
                    }
                }
            }
        } catch {
            log.error(
                "Audio track probe failed, assuming \(defaultChannels) channels: \(String(describing: error), privacy: .public)"
            )
        }
        return defaultChannels
    }

    private static func publishDiagnostics() {
        let session = AVAudioSession.sharedInstance()
        let source = observedSourceChannels > 0 ? String(observedSourceChannels) : "?"
        let route = session.currentRoute.outputs
            .map(\.portType.rawValue)
            .joined(separator: "+")
        let summary = "Audio: src \(source) · pref \(session.preferredOutputNumberOfChannels) · out \(session.outputNumberOfChannels) · max \(session.maximumOutputNumberOfChannels) · spatial \(observedSpatialization) · route \(route.isEmpty ? "?" : route)"
        UserDefaults.standard.set(summary, forKey: diagnosticsKey)
    }
}
