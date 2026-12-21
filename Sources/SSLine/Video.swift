import AppKit
import AVFoundation
import SwiftUI

/// Screen recordings hang on the line next to the screenshots.
enum Video {
    private static let extensions: Set<String> = ["mov", "mp4", "m4v"]

    static func isVideo(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    /// Upright size and length, read from the file's header.
    static func info(_ url: URL) async -> (size: CGSize, duration: Double)? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform),
              let duration = try? await asset.load(.duration).seconds, duration > 0 else { return nil }
        let size = natural.applying(transform)
        guard size.width != 0, size.height != 0 else { return nil }
        return (CGSize(width: abs(size.width), height: abs(size.height)), duration)
    }

    static func poster(_ url: URL, maxPixels: Int) async -> NSImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixels, height: maxPixels)
        guard let cg = try? await generator.image(at: .zero).image else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    static func timecode(_ seconds: Double) -> String {
        let s = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// The frame under the pointer, shown over the card's poster while hovering.
/// A paused player does the seeking: it keeps its decoder warm between
/// seeks, so frames come much faster than decoding each one from scratch.
struct VideoScrub: NSViewRepresentable {
    let url: URL
    let seconds: Double
    /// How far off a frame may be. One point of card width is enough, and on
    /// long recordings it lets the player stop at a nearby keyframe.
    let tolerance: Double

    func makeNSView(context: Context) -> ScrubView { ScrubView(url: url) }

    func updateNSView(_ view: ScrubView, context: Context) {
        view.seek(to: seconds, tolerance: tolerance)
    }
}

final class ScrubView: NSView {
    private let player: AVPlayer
    private var target = 0.0
    private var tolerance = 0.0
    private var seeking = false

    init(url: URL) {
        player = AVPlayer(url: url)
        player.isMuted = true
        super.init(frame: .zero)
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resize
        self.layer = layer
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Only one seek runs at a time. The pointer moves faster than frames
    /// decode, so when a seek ends it goes straight to where the pointer is
    /// now and skips everything in between.
    func seek(to seconds: Double, tolerance: Double) {
        target = seconds
        self.tolerance = tolerance
        guard !seeking else { return }
        seeking = true
        let slack = CMTime(seconds: tolerance, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: slack, toleranceAfter: slack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.seeking = false
                if self.target != seconds { self.seek(to: self.target, tolerance: self.tolerance) }
            }
        }
    }
}
