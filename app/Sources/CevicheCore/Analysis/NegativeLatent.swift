import Foundation

/// What a Convert Negative latent image keeps: the scans in order, which are left out, and every scan's choices as
/// converting would take them, so the tool reopens on the same framing and conversion. A roll's inversions are kept
/// as measured, not the pixel samples they were measured on; they stand until something they were measured from
/// changes, which measures the roll again.
public struct NegativeLatent: Codable, Equatable, Sendable {
    /// The measurement saved inversions come from. Inversions saved by another one are measured again on opening.
    public static let currentAnalysis = 1
    public var analysisVersion = NegativeLatent.currentAnalysis

    /// One scan, in the order the tool shows them.
    public struct Frame: Codable, Equatable, Sendable {
        public var assetID: String
        public var excluded = false
        /// Nil for a scan never measured or looked at: the frame is found on it as before.
        public var frame: FrameQuad?
        /// The corners were moved by hand rather than found.
        public var frameSet = false
        public var film: NegativeFilm?
        /// The film was chosen by hand rather than suggested by the base.
        public var filmSet = false
        public var orientation = NegativeOrientation()
        /// Film base picked on unexposed film, at an exposure of 1.
        public var base: SIMD3<Float>?
        /// The scan's inversion from its roll, as last measured.
        public var inversion: NegativeInversion?
        /// Its film base didn't match its roll's, so it was converted on its own.
        public var apart = false
        public init(assetID: String) { self.assetID = assetID }
    }
    public var frames: [Frame]
    /// Balanced as rolls rather than each scan on its own.
    public var roll: Bool
    /// The scans that begin a roll; nil keeps every scan to convert in one.
    public var rollStarts: [String]?
    public var rollsDecided: Bool
    public var proposedRolls: [[String]]
    /// The paper colour negatives are printed on; nil inverts them.
    public var print: NegativePrint?
    /// The scan the tool showed, by position.
    public var shown = 0

    public init(frames: [Frame], roll: Bool, rollStarts: [String]?, rollsDecided: Bool, proposedRolls: [[String]], print: NegativePrint?, shown: Int) {
        self.frames = frames; self.roll = roll; self.rollStarts = rollStarts; self.rollsDecided = rollsDecided
        self.proposedRolls = proposedRolls; self.print = print; self.shown = shown
    }

    /// The scans to convert, in order.
    public var included: [String] { frames.filter { !$0.excluded }.map(\.assetID) }
    /// Whether the saved inversions can be used as they are: measured by this version, for every scan in a roll.
    public var hasRollInversions: Bool {
        roll && frames.count > 1 && frames.allSatisfy { $0.excluded || $0.inversion != nil }
    }

    /// Checks the payload against the latent image's sources, in their order. Inversions from another measurement
    /// version are dropped, to be measured again; everything chosen by hand stays.
    public func validated(sources: [String]) throws -> Self {
        guard frames.map(\.assetID) == sources, !sources.isEmpty, !included.isEmpty, (0..<frames.count).contains(shown),
              frames.allSatisfy({ ($0.frame?.isValid ?? true) && ($0.base.map { $0.min() > 0 && $0.max().isFinite } ?? true) && ($0.inversion?.isValid ?? true) })
        else { throw LatentImage.invalid() }
        let ids = Set(sources), kept = Set(included)
        guard rollStarts.map({ Set($0).isSubset(of: kept) && !$0.contains(included[0]) }) ?? true,
              proposedRolls.allSatisfy({ Set($0).isSubset(of: ids) }) else { throw LatentImage.invalid() }
        guard analysisVersion != Self.currentAnalysis else { return self }
        var current = self
        current.analysisVersion = Self.currentAnalysis
        for i in current.frames.indices { current.frames[i].inversion = nil; current.frames[i].apart = false }
        return current
    }

    /// Every scan's choices as converting takes them.
    public var choices: [String: NegativeChoice] {
        var all: [String: NegativeChoice] = [:]
        for frame in frames {
            all[frame.assetID] = NegativeChoice(frame: frame.frame, film: frame.film, orientation: frame.orientation, base: frame.base,
                                                inversion: roll ? frame.inversion : nil, print: print)
        }
        return all
    }
}

extension LatentImage {
    public static let negative = "negative"
    /// A Convert Negative session on its scans, `width` × `height` the picture it shows.
    public init(id: String = UUID().uuidString, catalogID: String, sources: [Source], negative: NegativeLatent, width: Int, height: Int) throws {
        self.init(type: Self.negative, id: id, catalogID: catalogID, sources: sources, settings: try JSONEncoder().encode(negative),
                  analysisID: "", width: width, height: height, alignedAllSky: false, alignedStrokes: [])
    }
    public func negativeSettings() throws -> NegativeLatent {
        guard type == Self.negative else { throw Self.invalid() }
        return try JSONDecoder().decode(NegativeLatent.self, from: settings).validated(sources: sources.map(\.assetID))
    }
}
