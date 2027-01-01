import Foundation
import SystemTools
import WimSplit

public struct WimToolError: LocalizedError, CustomStringConvertible {
    public let message: String
    public var description: String { message }
    public var errorDescription: String? { message }
}

public struct WimTool: WimSplitting {
    let runner: ProcessRunner
    let imagexPath: String

    public init(runner: ProcessRunner, imagexPath: String) {
        self.runner = runner; self.imagexPath = imagexPath
    }

    /// Locate `wimlib-imagex` in the app. Returns nil if not found.
    ///
    /// Homebrew folders are writable by the user, so a release build must not run a tool from them.
    /// Only a debug build sets `allowHomebrew`.
    public static func locateImagex(bundledDir: String?, allowHomebrew: Bool = false) -> String? {
        var candidates: [String] = []
        if let d = bundledDir { candidates.append("\(d)/wimlib-imagex") }
        if allowHomebrew { candidates += ["/opt/homebrew/bin/wimlib-imagex", "/usr/local/bin/wimlib-imagex"] }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `wimlib-imagex split <wim> <out.swm> <chunkMB>`. Throws on non-zero exit.
    ///
    /// Splitting a Windows install.wim moves ~7 GB and takes minutes, so the tool's own progress
    /// output is parsed and forwarded to `progress` (0...1) as it arrives — without it the UI sits
    /// at 0% for the whole split and looks hung.
    public func split(wim: String, outFirstSWM: String, chunkMB: Int,
                      progress: (Double) -> Void = { _ in }) throws {
        let r = try runner.run(imagexPath, ["split", wim, outFirstSWM, String(chunkMB)]) { chunk in
            if let f = Self.splitFraction(chunk) { progress(f) }
        }
        if r.status != 0 {
            throw WimToolError(message: "wimlib-imagex split failed (\(r.status)): \(r.stderr)")
        }
    }

    /// Pull the fraction out of wimlib's meter, e.g.
    /// `Splitting WIM: 3126 MiB of 6894 MiB (45%) written, part 1 of 2`.
    /// A chunk can hold several \r-separated updates; the last one is the current state.
    static func splitFraction(_ chunk: String) -> Double? {
        let pattern = try? NSRegularExpression(pattern: "([0-9]+) MiB of ([0-9]+) MiB")
        guard let pattern else { return nil }
        let ns = chunk as NSString
        let matches = pattern.matches(in: chunk, range: NSRange(location: 0, length: ns.length))
        guard let m = matches.last,
              let done = Double(ns.substring(with: m.range(at: 1))),
              let total = Double(ns.substring(with: m.range(at: 2))), total > 0
        else { return nil }
        return min(done / total, 1)
    }

    public var name: String { "wimlib-imagex" }

    public func validatePart(at path: String) throws { try info(wim: path) }

    /// wimlib compresses resources that the source stores without compression, so its parts do not
    /// have the same bytes as the source. `verify` decompresses each resource and checks its SHA-1.
    /// `checkResources` makes sure that those SHA-1 values are the ones in the source image.
    public func verifyParts(_ parts: [String], source: String, onRead: (UInt64) -> Void) throws {
        guard let first = parts.first else { throw WimToolError(message: "There are no parts to check.") }
        try WimSplitter.checkResources(parts: parts, withSource: source)
        let size = parts.reduce(UInt64(0)) {
            $0 + (((try? FileManager.default.attributesOfItem(atPath: $1))?[.size] as? NSNumber)?.uint64Value ?? 0)
        }
        var reported: UInt64 = 0
        let pattern = (first as NSString).deletingPathExtension + "*.swm"
        let r = try runner.run(imagexPath, ["verify", first, "--ref=\(pattern)"]) { chunk in
            guard let fraction = Self.verifyFraction(chunk) else { return }
            let done = UInt64(fraction * Double(size))
            if done > reported { onRead(done - reported); reported = done }
        }
        if r.status != 0 {
            throw WimToolError(message: "The split Windows image on the USB is damaged (\(r.status)): \(r.stderr)")
        }
    }

    /// Read the percentage from `Verifying file data: 7 GiB of 15 GiB (46%) done`.
    static func verifyFraction(_ chunk: String) -> Double? {
        guard let line = chunk.split(whereSeparator: { $0 == "\r" || $0 == "\n" })
                .last(where: { $0.contains("Verifying file data") && $0.contains("%)") }),
              let start = line.lastIndex(of: "("), let end = line.lastIndex(of: "%"), start < end,
              let percent = Double(line[line.index(after: start)..<end]) else { return nil }
        return min(percent / 100, 1)
    }

    /// `wimlib-imagex info <wim>`. A WIM keeps its XML data and integrity table at the end of the
    /// file, so this reads back the tail of each part and fails on a truncated one — the cheap way
    /// to tell a complete part from one whose write was cut short.
    public func info(wim: String) throws {
        let r = try runner.run(imagexPath, ["info", wim])
        if r.status != 0 {
            throw WimToolError(message: "\((wim as NSString).lastPathComponent) is unreadable (\(r.status)): \(r.stderr)")
        }
    }
}
