//
//  AudioSessionConfigurator.swift
//  PatreonTV
//
//  Configures the AVAudioSession for playback and keeps the HDMI output
//  channel count in sync with the source content. Without an explicit
//  preferred output channel count, tvOS defaults to the maximum supported by
//  the route (5.1/7.1 on most receivers), so stereo posts are sent as
//  multichannel LPCM ("Multi In" on the receiver) instead of 2.0.
//

import AVFoundation
import CoreMedia
import Foundation
import os.log

@MainActor
enum AudioSessionConfigurator {

    /// Patreon's HLS renditions and audio posts are stereo. Used until the
    /// asset's real track format is known, and whenever it can't be read.
    static let defaultChannels = 2

    private static let maxChannelsFloor = 2
    private static let log = Logger(subsystem: "com.patreontv.PatreonTV", category: "AudioSession")

    /// Configures the category/mode, activates the session, then applies the
    /// preferred output channel count. Apple requires the order: category and
    /// mode first, then activation, then the channel preference.
    static func activate(mode: AVAudioSession.Mode, preferredChannels: Int) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: mode)
            try session.setActive(true)
            try apply(preferredChannels, to: session)
            log.info(
                "Audio session active mode=\(String(describing: mode), privacy: .public) output=\(session.outputNumberOfChannels) preferred=\(preferredChannels)"
            )
        } catch {
            log.error("Audio session activation failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Updates the preferred output channel count on an already active session
    /// (for example once the asset's track format has loaded, or after a route
    /// change).
    static func updatePreferredChannels(_ channels: Int) {
        let session = AVAudioSession.sharedInstance()
        do {
            try apply(channels, to: session)
            log.info(
                "Audio output channels changed output=\(session.outputNumberOfChannels) preferred=\(channels)"
            )
        } catch {
            log.error(
                "Failed to set preferred audio channels (\(channels)): \(String(describing: error), privacy: .public)"
            )
        }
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

    private static func apply(_ channels: Int, to session: AVAudioSession) throws {
        let maximum = session.maximumOutputNumberOfChannels
        guard maximum > 0 else { return }
        // Mono is rendered as 2.0 on HDMI; never request fewer than stereo
        // when the route supports it.
        let minimum = min(maxChannelsFloor, maximum)
        let desired = min(max(channels, minimum), maximum)
        try session.setPreferredOutputNumberOfChannels(desired)
        try? session.setSupportsMultichannelContent(desired > 2)
    }
}
