//
//  VideoProcessor.swift
//  live Wallpaper
//
//  Created by ahmed on 11/04/2025.
//

import AVFoundation
import Photos
import MobileCoreServices
import UIKit
import ImageIO  // Add ImageIO framework for metadata handling
import CoreServices  // Add CoreServices for UTType definitions

/// Enumeration of possible errors during video processing
enum VideoProcessingError: Error {
    /// No video track found in the asset
    case noVideoTrack
    /// Failed to create an export session
    case exportSessionCreationFailed
    /// Export operation failed with a specific reason
    case exportFailed(String)
    /// Failed to convert video to Live Photo format
    case livePhotoConversionFailed
    
    /// Human-readable error descriptions
    var localizedDescription: String {
        switch self {
        case .noVideoTrack:
            return "The selected video doesn't contain a video track"
        case .exportSessionCreationFailed:
            return "Failed to create export session"
        case .exportFailed(let reason):
            return "Export failed: \(reason)"
        case .livePhotoConversionFailed:
            return "Failed to convert video to Live Photo format"
        }
    }
}

/// Utility class for video processing operations
class VideoProcessor {
    /// Trims a video to a specific time range
    /// - Parameters:
    ///   - url: URL of the source video
    ///   - startTime: Start time in seconds for the trimmed segment
    ///   - endTime: End time in seconds for the trimmed segment
    ///   - completion: Completion handler with Result containing either the URL of the trimmed video or an error
    static func trimVideo(at url: URL, from startTime: Double, to endTime: Double, completion: @escaping (Result<URL, Error>) -> Void) {
        let asset = AVAsset(url: url)
        let duration = endTime - startTime
        
        // Create export session
        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            completion(.failure(VideoProcessingError.exportSessionCreationFailed))
            return
        }

        var sourceVideoTrack: AVAssetTrack?

        // Add video track
        do {
            guard let videoTrack = asset.tracks(withMediaType: .video).first else {
                throw VideoProcessingError.noVideoTrack
            }
            sourceVideoTrack = videoTrack
            
            let timeRange = CMTimeRange(
                start: CMTime(seconds: startTime, preferredTimescale: 600),
                duration: CMTime(seconds: duration, preferredTimescale: 600)
            )
            
            try compositionTrack.insertTimeRange(timeRange, of: videoTrack, at: .zero)
            compositionTrack.preferredTransform = videoTrack.preferredTransform
            
            // Add audio track if available
            if let audioTrack = asset.tracks(withMediaType: .audio).first,
               let compositionAudioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try compositionAudioTrack.insertTimeRange(timeRange, of: audioTrack, at: .zero)
            }
        } catch {
            completion(.failure(error))
            return
        }

        guard let videoTrack = sourceVideoTrack else {
            completion(.failure(VideoProcessingError.noVideoTrack))
            return
        }
        
        // Create export session with MOV format (required for Live Photos)
        let tempDir = FileManager.default.temporaryDirectory
        let outputURL = tempDir.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        
        guard let exportSession = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            completion(.failure(VideoProcessingError.exportSessionCreationFailed))
            return
        }
        
        // Force a centered 9:16 crop sized to the largest possible portrait frame inside the source (keeps native res when above 1080x1920)
        let renderSize = targetRenderSize(for: videoTrack)
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: composition.duration)
        
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionTrack)
        let transform = aspectFillTransform(for: videoTrack, targetSize: renderSize)
        layerInstruction.setTransform(transform, at: .zero)
        instruction.layerInstructions = [layerInstruction]
        videoComposition.instructions = [instruction]
        
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .mov // Important for Live Photos
        exportSession.shouldOptimizeForNetworkUse = true
        exportSession.videoComposition = videoComposition
        
        exportSession.exportAsynchronously {
            DispatchQueue.main.async {
                switch exportSession.status {
                case .completed:
                    completion(.success(outputURL))
                case .failed:
                    if let error = exportSession.error {
                        completion(.failure(error))
                    } else {
                        completion(.failure(VideoProcessingError.exportFailed("Unknown error")))
                    }
                case .cancelled:
                    completion(.failure(VideoProcessingError.exportFailed("Export cancelled")))
                default:
                    completion(.failure(VideoProcessingError.exportFailed("Export ended with status: \(exportSession.status.rawValue)")))
                }
            }
        }
    }
    
    /// Converts a video to a format suitable for Live Wallpaper
    /// - Parameters:
    ///   - videoURL: URL of the source video
    ///   - completion: Completion handler with Result containing either the URL of the container directory or an error
    static func convertToLivePhoto(from videoURL: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        // Extract the first frame of the video for the still image
        let asset = AVAsset(url: videoURL)
        guard let videoTrack = asset.tracks(withMediaType: .video).first else {
            completion(.failure(VideoProcessingError.noVideoTrack))
            return
        }
        
        let targetSize = targetRenderSize(for: videoTrack)
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        imageGenerator.appliesPreferredTrackTransform = true
        
        do {
            // Get a frame from the beginning of the video
            let time = CMTime(seconds: 0.0, preferredTimescale: 600)
            let imageRef = try imageGenerator.copyCGImage(at: time, actualTime: nil)
            let rawImage = UIImage(cgImage: imageRef)
            let image = renderImage(rawImage, toFill: targetSize) ?? rawImage
            
            // Save the still image to a temporary location
            let tempDir = FileManager.default.temporaryDirectory
            let imagePath = tempDir.appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
            
            if let imageData = image.jpegData(compressionQuality: 0.95) {
                try imageData.write(to: imagePath)
                
                // Just return both the video and image URL as a dictionary for simplicity
                let container = tempDir.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
                
                // Copy files to the container
                let finalImagePath = container.appendingPathComponent("stillImage.jpg")
                let finalVideoPath = container.appendingPathComponent("video.mov")
                
                try FileManager.default.copyItem(at: imagePath, to: finalImagePath)
                try FileManager.default.copyItem(at: videoURL, to: finalVideoPath)
                
                completion(.success(container))
            } else {
                completion(.failure(VideoProcessingError.livePhotoConversionFailed))
            }
        } catch {
            completion(.failure(error))
        }
    }
    
    /// Calculate a centered aspect-fill transform so the video renders without letterboxing
    private static func aspectFillTransform(for track: AVAssetTrack, targetSize: CGSize) -> CGAffineTransform {
        let preferredTransform = track.preferredTransform
        let videoRect = CGRect(origin: .zero, size: track.naturalSize).applying(preferredTransform)
        let orientedSize = CGSize(width: abs(videoRect.width), height: abs(videoRect.height))
        
        let scale = max(targetSize.width / orientedSize.width, targetSize.height / orientedSize.height)
        let scaledSize = CGSize(width: orientedSize.width * scale, height: orientedSize.height * scale)
        
        let translateX = (targetSize.width - scaledSize.width) / 2.0
        let translateY = (targetSize.height - scaledSize.height) / 2.0
        
        // Normalize origin to zero before scaling/centering
        let normalizedTransform = preferredTransform.translatedBy(x: -videoRect.origin.x, y: -videoRect.origin.y)
        
        var finalTransform = normalizedTransform.concatenating(CGAffineTransform(scaleX: scale, y: scale))
        finalTransform = finalTransform.concatenating(CGAffineTransform(translationX: translateX, y: translateY))
        
        return finalTransform
    }
    
    /// Determine the largest 9:16 portrait frame that fits inside the source video (avoids downscaling when source is larger than 1080x1920)
    private static func targetRenderSize(for track: AVAssetTrack) -> CGSize {
        let orientedSize = orientedSize(for: track)
        guard orientedSize.width > 0, orientedSize.height > 0 else {
            return CGSize(width: 1080, height: 1920)
        }
        
        let widthBasedOnHeight = orientedSize.height * 9.0 / 16.0
        if widthBasedOnHeight <= orientedSize.width {
            return CGSize(width: widthBasedOnHeight, height: orientedSize.height)
        } else {
            let heightBasedOnWidth = orientedSize.width * 16.0 / 9.0
            return CGSize(width: orientedSize.width, height: heightBasedOnWidth)
        }
    }
    
    /// Compute the oriented size after applying the preferred transform
    private static func orientedSize(for track: AVAssetTrack) -> CGSize {
        let naturalSize = track.naturalSize
        let transform = track.preferredTransform
        let width = abs(naturalSize.width * transform.a) + abs(naturalSize.height * transform.c)
        let height = abs(naturalSize.width * transform.b) + abs(naturalSize.height * transform.d)
        return CGSize(width: width, height: height)
    }
    
    /// Center-crop and scale an image to the given size while keeping aspect ratio
    private static func renderImage(_ image: UIImage, toFill targetSize: CGSize) -> UIImage? {
        let scale = max(targetSize.width / image.size.width, targetSize.height / image.size.height)
        let scaledSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let origin = CGPoint(x: (targetSize.width - scaledSize.width) / 2.0,
                             y: (targetSize.height - scaledSize.height) / 2.0)
        
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = image.scale
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        
        return renderer.image { _ in
            image.draw(in: CGRect(origin: origin, size: scaledSize))
        }
    }
}
