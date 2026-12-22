import ArgumentParser
import CoreImage
import Foundation

struct ConfigureCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "configure",
        abstract: "Save the relay's address and token.",
        discussion: "The token is read from standard input, to keep it out of the shell history."
    )

    @Argument(help: "Address of the relay.") var url: String

    func run() async throws {
        if isatty(STDIN_FILENO) != 0 {
            FileHandle.standardError.write(Data("Token: ".utf8))
        }
        let config = try Config(url: url, token: readLine() ?? "")
        _ = try await Relay(config: config).operations(pendingOnly: true)
        try config.save()
        print("Saved to \(Config.fileURL.path)")
    }
}

struct PairCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pair",
        abstract: "Show a QR code that sets up the app.",
        discussion: "The code contains the token, so don't share it."
    )

    func run() async throws {
        print(try qrCode(for: Config.load().pairingLink))
        print("Scan this with the phone's camera and open it in Aidoku.")
    }
}

/// Renders a QR code with half blocks, black on white whatever the terminal's colors are.
func qrCode(for text: String) throws -> String {
    guard
        let filter = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(text.utf8), "inputCorrectionLevel": "L"]),
        let output = filter.outputImage,
        let image = CIContext().createCGImage(output, from: output.extent)
    else { throw CommandError("could not create the QR code") }

    let (width, height, margin) = (image.width, image.height, 2)
    var pixels = [UInt8](repeating: 255, count: width * height)
    pixels.withUnsafeMutableBytes { buffer in
        let context = CGContext(
            data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    func isDark(_ x: Int, _ y: Int) -> Bool {
        (0..<width).contains(x) && (0..<height).contains(y) && pixels[y * width + x] < 128
    }

    return stride(from: -margin, to: height + margin, by: 2).map { y in
        let line = (-margin..<width + margin).map { x in
            switch (isDark(x, y), isDark(x, y + 1)) {
                case (true, true): "█"
                case (true, false): "▀"
                case (false, true): "▄"
                case (false, false): " "
            }
        }.joined()
        return "\u{1B}[30;107m\(line)\u{1B}[0m"
    }.joined(separator: "\n")
}
