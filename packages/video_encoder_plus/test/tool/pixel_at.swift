// Prints the BGRA of pixel (x, y) of the first video frame of a file, as
// AVFoundation decodes it (alpha included): `swift pixel_at.swift f x y`.
import AVFoundation

let args = CommandLine.arguments
let url = URL(fileURLWithPath: args[1])
let x = Int(args[2])!
let y = Int(args[3])!
let asset = AVURLAsset(url: url)
let semaphore = DispatchSemaphore(value: 0)
var track: AVAssetTrack?
Task {
  track = try await asset.loadTracks(withMediaType: .video).first
  semaphore.signal()
}
semaphore.wait()
let reader = try AVAssetReader(asset: asset)
let output = AVAssetReaderTrackOutput(
  track: track!,
  outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
reader.add(output)
reader.startReading()
guard let sample = output.copyNextSampleBuffer(),
  let buffer = CMSampleBufferGetImageBuffer(sample)
else { fatalError("no frame") }
CVPixelBufferLockBaseAddress(buffer, .readOnly)
let row = CVPixelBufferGetBaseAddress(buffer)!.advanced(
  by: y * CVPixelBufferGetBytesPerRow(buffer))
let pixel = row.assumingMemoryBound(to: UInt8.self).advanced(by: x * 4)
print("\(pixel[0]) \(pixel[1]) \(pixel[2]) \(pixel[3])")
