import Foundation
import MFNCore

/// A bank logo for a badge (0.7.2). YAXI's logos are maskable, so a logo that is hard to see on a
/// light or dark background can be drawn in one colour on the bank's own.
public struct YAXILogo: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// YAXI's `-mask` file: a single-colour shape with its own margin. Fill it.
        case silhouette
        /// The regular logo, which is a single-colour shape itself (YAXI then has no `-mask` file),
        /// edge to edge. Fill it.
        case glyph
        /// The regular logo as it is: YAXI's list was not available.
        case colour
    }

    /// The bank's brand colour from YAXI's list, sRGB 0...1.
    public struct Colour: Sendable, Equatable {
        public var red: Double
        public var green: Double
        public var blue: Double

        /// `#rrggbb`.
        init?(hex: String) {
            let digits = hex.dropFirst()
            guard hex.first == "#", digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
            red = Double((value >> 16) & 0xFF) / 255
            green = Double((value >> 8) & 0xFF) / 255
            blue = Double(value & 0xFF) / 255
        }

        /// Relative luminance (WCAG).
        public var luminance: Double {
            func linear(_ channel: Double) -> Double {
                channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }

        /// The shape is white, as banks show their logo on their colour (Sparkasse, ING). Only where
        /// white would have less than 2:1 against the colour (yellow, pastel) it is black.
        public var isLight: Bool { 1.05 / (luminance + 0.05) < 2 }
    }

    public var png: Data
    public var kind: Kind
    public var colour: Colour?
}

/// Bank logos from YAXI's logo service (`https://logos.yaxi.tech/banks/`, documented under "Bank
/// logos" at docs.yaxi.tech/integrations.html): `<logoId>-128.png`, `<logoId>-mask-128.png` and the
/// list of all logos with their brand colours, `manifest.json`. Only for banks the user reaches over
/// YAXI, which knows these banks anyway; approved by the human on 2026-11-25.
///
/// Like `BankIconStore`: ephemeral session without cookies, only this host (also on redirects),
/// a hard byte cap, PNG only (the list: JSON), cached on disk as plain public files and refreshed
/// after 30 days. A failure is no error: the UI keeps its monogram.
public actor YAXILogos {
    public static let host = "logos.yaxi.tech"
    static let maximumBytes = 512 * 1024
    static let maximumManifestBytes = 1024 * 1024
    static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    static let pixels = 128
    /// After the list could not be loaded it is not asked for again for this long.
    public static let manifestRetry: TimeInterval = 5 * 60

    /// What YAXI's list says about one logo.
    struct Entry: Sendable, Equatable {
        var colour: YAXILogo.Colour
        var hasMask: Bool
    }

    enum Variant: String, Sendable, CaseIterable {
        case regular = ""
        case mask = "-mask"
    }

    private let cacheDirectory: URL
    private let session: URLSession
    private var inFlight: [String: Task<Data?, Never>] = [:]
    private var manifest: [String: Entry]?
    private var manifestTask: Task<[String: Entry], Never>?
    private var manifestFailedAt: Date?

    public init(cacheDirectory: URL) {
        self.cacheDirectory = cacheDirectory
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        session = URLSession(configuration: configuration)
    }

    /// The URL of a logo; `nil` for an ID that is not a plain file name. The file name is built
    /// here, never taken from the list.
    static func url(for logoID: String, variant: Variant = .regular) -> URL? {
        guard isValid(logoID) else { return nil }
        return URL(string: "https://\(host)/banks/\(logoID)\(variant.rawValue)-\(pixels).png")
    }

    static let manifestURL = URL(string: "https://\(host)/banks/manifest.json")

    /// YAXI's list: `{"<logoId>": {"files": {"png-mask-128": …}, "primaryColor": "#rrggbb"}, …}`.
    /// Entries it cannot read are left out.
    static func entries(fromManifest data: Data) -> [String: Entry] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var entries: [String: Entry] = [:]
        for (logoID, value) in root where isValid(logoID) {
            guard let fields = value as? [String: Any], let files = fields["files"] as? [String: Any],
                  files["png-\(pixels)"] != nil,
                  let colour = (fields["primaryColor"] as? String).flatMap(YAXILogo.Colour.init(hex:)) else { continue }
            entries[logoID] = Entry(colour: colour, hasMask: files["png-mask-\(pixels)"] != nil)
        }
        return entries
    }

    static func isValid(_ logoID: String) -> Bool {
        !logoID.isEmpty && logoID.count <= 80 && logoID.first != "." && logoID.first != "_"
            && logoID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }
    }

    /// The logo of a bank for a badge, from the cache or the service. `keep`: written to the disk
    /// cache (only for banks the user connected; a search hit stays in memory, so the cache does not
    /// show which banks were looked at).
    public func logo(for logoID: String, keep: Bool) async -> YAXILogo? {
        guard Self.isValid(logoID) else { return nil }
        // The list covers all banks, so loading it says nothing about this one.
        if let entry = await entries()[logoID], let png = await png(for: logoID, variant: entry.hasMask ? .mask : .regular, keep: keep) {
            return YAXILogo(png: png, kind: entry.hasMask ? .silhouette : .glyph, colour: entry.colour)
        }
        return await png(for: logoID, variant: .regular, keep: keep).map { YAXILogo(png: $0, kind: .colour, colour: nil) }
    }

    private func entries() async -> [String: Entry] {
        if let manifest { return manifest }
        if let manifestTask { return await manifestTask.value }
        // Offline: not one attempt per logo.
        if let manifestFailedAt, Date().timeIntervalSince(manifestFailedAt) < Self.manifestRetry { return [:] }
        let task = Task { await self.loadManifest() }
        manifestTask = task
        let loaded = await task.value
        manifestTask = nil
        if loaded.isEmpty {
            manifestFailedAt = Date()
        } else {
            manifest = loaded
            manifestFailedAt = nil
        }
        return loaded
    }

    private func loadManifest() async -> [String: Entry] {
        let file = cacheDirectory.appendingPathComponent("yaxi-logos.json")
        let cached = (try? Data(contentsOf: file)).map(Self.entries(fromManifest:)) ?? [:]
        if !cached.isEmpty, Self.isFresh(file) { return cached }
        guard let url = Self.manifestURL, let data = await download(url, maximumBytes: Self.maximumManifestBytes) else { return cached }
        let fresh = Self.entries(fromManifest: data)
        guard !fresh.isEmpty else { return cached }
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            YAXIMapper.log.error("YAXI-Logoliste nicht gespeichert")
        }
        return fresh
    }

    private static func isFresh(_ file: URL) -> Bool {
        guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
        return Date().timeIntervalSince(modified) < maximumAge
    }

    private func png(for logoID: String, variant: Variant, keep: Bool) async -> Data? {
        guard let url = Self.url(for: logoID, variant: variant) else { return nil }
        let file = Self.file(for: logoID, variant: variant, in: cacheDirectory)
        let cached = try? Data(contentsOf: file)
        if let cached, Self.isFresh(file) { return cached }
        let name = file.lastPathComponent
        if let running = inFlight[name] { return await running.value }
        let task = Task { await self.download(url, maximumBytes: Self.maximumBytes).flatMap { Self.isPNG($0) ? $0 : nil } }
        inFlight[name] = task
        let fresh = await task.value
        inFlight[name] = nil
        guard let fresh else { return cached }
        guard keep else { return fresh }
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try fresh.write(to: file, options: .atomic)
            // The 64 px file of 0.7.0 and 0.7.1 is no longer read.
            try? FileManager.default.removeItem(at: Self.legacyFile(for: logoID, in: cacheDirectory))
        } catch {
            YAXIMapper.log.error("YAXI-Logo nicht gespeichert")
        }
        return fresh
    }

    /// "Bank entfernen": the logo of that bank leaves the cache.
    public func remove(_ logoID: String) {
        Self.remove(logoID, cacheDirectory: cacheDirectory)
    }

    /// File-only variant of `remove(_:)`: no instance, no URLSession.
    public static func remove(_ logoID: String, cacheDirectory: URL) {
        guard isValid(logoID) else { return }
        for variant in Variant.allCases {
            try? FileManager.default.removeItem(at: file(for: logoID, variant: variant, in: cacheDirectory))
        }
        try? FileManager.default.removeItem(at: legacyFile(for: logoID, in: cacheDirectory))
    }

    /// "@" cannot be part of a logo ID (`isValid`), so no ID's file can be another ID's mask.
    static func file(for logoID: String, variant: Variant, in cacheDirectory: URL) -> URL {
        cacheDirectory.appendingPathComponent("yaxi-\(logoID)@\(variant == .mask ? "mask-" : "")\(pixels).png")
    }

    /// The 64 px file of 0.7.0 and 0.7.1.
    static func legacyFile(for logoID: String, in cacheDirectory: URL) -> URL {
        cacheDirectory.appendingPathComponent("yaxi-\(logoID).png")
    }

    private func download(_ url: URL, maximumBytes: Int) async -> Data? {
        do {
            // Read only up to the cap: a bad answer is dropped, not buffered.
            let (bytes, response) = try await session.bytes(from: url, delegate: SameHostRedirectGuard())
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.url?.host() == Self.host, http.expectedContentLength <= Int64(maximumBytes) else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maximumBytes else { return nil }
                data.append(byte)
            }
            return data
        } catch {
            return nil
        }
    }

    static func isPNG(_ data: Data) -> Bool {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }
}

/// Redirects only within the logo host.
private final class SameHostRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        request.url?.scheme == "https" && request.url?.host() == YAXILogos.host ? request : nil
    }
}
