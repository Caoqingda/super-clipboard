import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

enum QRCodeHelper {
    static func decode(_ image: CGImage) -> String {
        let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode, context: context, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let features = detector?.features(in: CIImage(cgImage: image)) ?? []
        return features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first ?? ""
    }
    static func generate(_ text: String) throws -> CGImage {
        guard !text.isEmpty, text.utf8.count <= 2953, let filter = CIFilter(name: "CIQRCodeGenerator") else {
            throw ClipError("文本太长或为空，无法生成二维码")
        }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let code = filter.outputImage else { throw ClipError("文字超出二维码容量") }
        let bounds = code.extent.insetBy(dx: -4, dy: -4)
        let padded = code.composited(over: CIImage(color: .white).cropped(to: bounds))
        let result = padded.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let image = CIContext(options: [.useSoftwareRenderer: true]).createCGImage(result, from: result.extent)
        else { throw ClipError("二维码生成失败") }
        return image
    }
    static func preview(_ text: String) throws -> CGImage {
        guard !text.isEmpty, text.utf8.count <= 2953, let executable = Bundle.main.executableURL else {
            throw ClipError("文本太长或为空，无法生成二维码")
        }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["--qr-worker"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw ClipError("文字超出二维码容量或无法生成二维码") }
        return image
    }
    static func png(_ image: CGImage) throws -> Data {
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil) else {
            throw ClipError("无法编码 PNG")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw ClipError("PNG 编码失败") }
        return buffer as Data
    }
}
