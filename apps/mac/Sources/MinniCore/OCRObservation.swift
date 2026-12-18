import Foundation
import CryptoKit

/// The capture side of the OCR observation contract is deliberately ephemeral.
/// It may carry Vision's returned strings while the store validates masking and
/// lineage, but it has no Codable conformance and is never written to disk.
public struct OCRObservationAcquisition: Sendable {
    public let fullText: String
    public let captureStartedMs: Int64
    public let captureCompletedMs: Int64
    public let request: OCRObservationRequestSettings
    public let captureImagePixelSize: OCRObservationPixelSize
    public let captureScope: OCRObservationCaptureScope
    public let regions: [OCRObservationRegionInput]

    public init(fullText: String, captureStartedMs: Int64, captureCompletedMs: Int64,
                request: OCRObservationRequestSettings,
                captureImagePixelSize: OCRObservationPixelSize,
                captureScope: OCRObservationCaptureScope,
                regions: [OCRObservationRegionInput]) {
        self.fullText = fullText
        self.captureStartedMs = captureStartedMs
        self.captureCompletedMs = captureCompletedMs
        self.request = request
        self.captureImagePixelSize = captureImagePixelSize
        self.captureScope = captureScope
        self.regions = regions
    }
}

public enum OCRObservationCaptureScope: String, Codable, Sendable {
    case fullWindow = "full-window"
    case checkedWebAreaRegions = "checked-web-area-regions"
}

public enum OCRObservationBoundary: String, Codable, Sendable {
    case fullWindow = "full-window"
    case checkedRegionInset = "checked-region-inset"
}

public struct OCRObservationPixelSize: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public struct OCRObservationRect: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct OCRObservationRequestSettings: Codable, Equatable, Sendable {
    public let engine: String
    public let revision: Int
    public let recognitionLevel: String
    public let usesLanguageCorrection: Bool
    public let automaticallyDetectsLanguage: Bool
    public let recognitionLanguages: [String]

    public init(engine: String = "apple-vision-text", revision: Int,
                recognitionLevel: String, usesLanguageCorrection: Bool,
                automaticallyDetectsLanguage: Bool, recognitionLanguages: [String]) {
        self.engine = engine
        self.revision = revision
        self.recognitionLevel = recognitionLevel
        self.usesLanguageCorrection = usesLanguageCorrection
        self.automaticallyDetectsLanguage = automaticallyDetectsLanguage
        self.recognitionLanguages = recognitionLanguages
    }
}

public struct OCRObservationTextInput: Sendable {
    public let ordinal: Int
    public let text: String
    public let boundingBox: OCRObservationRect?
    public let confidence: Double?

    public init(ordinal: Int, text: String, boundingBox: OCRObservationRect?, confidence: Double?) {
        self.ordinal = ordinal
        self.text = text
        self.boundingBox = boundingBox
        self.confidence = confidence
    }
}

public struct OCRObservationRegionInput: Sendable {
    public let ordinal: Int
    public let pixelSize: OCRObservationPixelSize
    public let sourceRectInCapturePixels: OCRObservationRect?
    public let boundary: OCRObservationBoundary
    public let candidateTexts: [String]
    public let textObservations: [OCRObservationTextInput]

    public init(ordinal: Int, pixelSize: OCRObservationPixelSize,
                sourceRectInCapturePixels: OCRObservationRect? = nil,
                boundary: OCRObservationBoundary,
                candidateTexts: [String], textObservations: [OCRObservationTextInput]) {
        self.ordinal = ordinal
        self.pixelSize = pixelSize
        self.sourceRectInCapturePixels = sourceRectInCapturePixels
        self.boundary = boundary
        self.candidateTexts = candidateTexts
        self.textObservations = textObservations
    }

    /// Convenience for a Vision region whose result is already one joined
    /// string. The empty string is retained as one candidate so crop joins
    /// remain byte-for-byte observable during validation.
    public init(ordinal: Int, pixelSize: OCRObservationPixelSize,
                sourceRectInCapturePixels: OCRObservationRect? = nil,
                boundary: OCRObservationBoundary, text: String,
                textObservations: [OCRObservationTextInput]) {
        self.init(ordinal: ordinal, pixelSize: pixelSize,
                  sourceRectInCapturePixels: sourceRectInCapturePixels,
                  boundary: boundary, candidateTexts: [text],
                  textObservations: textObservations)
    }
}

public enum OCRObservationCoverage: String, Codable, Sendable {
    case complete
    case partialCardinalityCap = "partial-cardinality-cap"
    case partialInvalidValue = "partial-invalid-value"
}

public enum OCRObservationCollectorCoverage: String, Codable, Sendable {
    case complete
    case partialCardinalityCap = "partial-cardinality-cap"
    case partialJSONByteCap = "partial-json-byte-cap"
    case partialInvalidValue = "partial-invalid-value"
}

public struct StoredOCRObservationV1: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let channelName = "screen-ocr"
    public static let maxRegions = 32
    public static let maxTextObservations = 256
    public static let maxRecognitionLanguages = 16
    public static let maxRecognitionLanguageUTF8Bytes = 64
    public static let maxPayloadJSONBytes = 65_536

    public struct CaptureInterval: Codable, Equatable, Sendable {
        public let startedMs: Int64
        public let completedMs: Int64
    }

    public struct TextObservation: Codable, Equatable, Sendable {
        public let ordinal: Int
        public let boundingBox: OCRObservationRect
        public let coordinateSpace: String
        public let recognitionConfidence: Double?
        public let confidenceMeaning: String

        public init(ordinal: Int, boundingBox: OCRObservationRect,
                    recognitionConfidence: Double?) {
            self.ordinal = ordinal
            self.boundingBox = boundingBox
            self.coordinateSpace = "vision-normalized-lower-left-in-region"
            self.recognitionConfidence = recognitionConfidence
            self.confidenceMeaning = "vision-candidate-score"
        }
    }

    public struct Region: Codable, Equatable, Sendable {
        public let ordinal: Int
        public let pixelSize: OCRObservationPixelSize
        public let sourceRectInCapturePixels: OCRObservationRect?
        public let boundary: OCRObservationBoundary
        public let textObservations: [TextObservation]
        public let candidateCoverage: OCRObservationCoverage
        public let geometryCoverage: OCRObservationCoverage
        public let omittedObservationCount: Int
    }

    public let schemaVersion: Int
    public let channel: String
    /// This hash is storage-internal evidence for v1 lineage. It must not be
    /// copied into a recall response or any other consumer-facing wire shape.
    public let fullFormattedTextSHA256: String
    public let captureInterval: CaptureInterval
    public private(set) var request: OCRObservationRequestSettings
    public let captureImagePixelSize: OCRObservationPixelSize
    public let captureScope: OCRObservationCaptureScope
    public private(set) var regions: [Region]
    public private(set) var omittedRegionCount: Int
    public private(set) var omittedObservationCount: Int
    public private(set) var omittedRecognitionLanguageCount: Int
    public let sourceClipStatus: String
    public let sourceTextCompleteness: String
    public private(set) var collectorCoverage: OCRObservationCollectorCoverage
    public let identityScope: String
    public let timeMeaning: String
    public let storedTextScope: String
    public let textToObservationMapping: String

    public init(acquisition: OCRObservationAcquisition, maskedText: String) throws {
        let maskedAcquisition = TextMask.credentials(acquisition.fullText)
        let maskedExpected = TextMask.credentials(maskedText)
        guard maskedAcquisition == maskedExpected else {
            throw MinniError.invalid("OCR observation text differs from gated read after masking")
        }
        guard !acquisition.regions.isEmpty else {
            throw MinniError.invalid("OCR acquisition must contain at least one region")
        }
        let joined = acquisition.regions.flatMap(\.candidateTexts).joined(separator: "\n")
        guard TextMask.credentials(joined) == maskedAcquisition else {
            throw MinniError.invalid("OCR observation candidates differ from gated read after masking")
        }
        guard acquisition.captureStartedMs <= acquisition.captureCompletedMs else {
            throw MinniError.invalid("OCR capture interval is reversed")
        }
        guard acquisition.captureImagePixelSize.width > 0,
              acquisition.captureImagePixelSize.height > 0 else {
            throw MinniError.invalid("OCR capture image dimensions must be positive")
        }
        guard !acquisition.request.engine.isEmpty,
              !acquisition.request.recognitionLevel.isEmpty else {
            throw MinniError.invalid("OCR request settings are incomplete")
        }
        guard acquisition.request.engine == "apple-vision-text",
              acquisition.request.revision > 0,
              ["accurate", "fast"].contains(acquisition.request.recognitionLevel) else {
            throw MinniError.invalid("OCR request settings use an unsupported vocabulary")
        }

        let imageWidth = Double(acquisition.captureImagePixelSize.width)
        let imageHeight = Double(acquisition.captureImagePixelSize.height)
        if acquisition.captureScope == .fullWindow {
            guard acquisition.regions.count == 1,
                  acquisition.regions[0].pixelSize == acquisition.captureImagePixelSize else {
                throw MinniError.invalid("Full-window OCR must describe the captured image as one region")
            }
        }
        var regionOrdinals = Set<Int>()
        for (regionIndex, region) in acquisition.regions.enumerated() {
            guard region.ordinal == regionIndex,
                  regionOrdinals.insert(region.ordinal).inserted else {
                throw MinniError.invalid("OCR region ordinals must be unique")
            }
            guard region.pixelSize.width > 0, region.pixelSize.height > 0 else {
                throw MinniError.invalid("OCR region dimensions must be positive")
            }
            switch acquisition.captureScope {
            case .fullWindow:
                guard region.boundary == .fullWindow,
                      region.sourceRectInCapturePixels == nil,
                      region.pixelSize == acquisition.captureImagePixelSize else {
                    throw MinniError.invalid("Full-window OCR regions cannot claim a crop")
                }
            case .checkedWebAreaRegions:
                guard region.boundary == .checkedRegionInset,
                      region.sourceRectInCapturePixels != nil else {
                    throw MinniError.invalid("Checked-region OCR requires an in-image crop")
                }
            }
            if let rect = region.sourceRectInCapturePixels {
                guard Self.valid(rect), rect.width > 0, rect.height > 0,
                      rect.x >= 0, rect.y >= 0,
                      rect.x + rect.width <= imageWidth,
                      rect.y + rect.height <= imageHeight else {
                    throw MinniError.invalid("OCR crop rectangle is outside capture image")
                }
                guard abs(rect.width - Double(region.pixelSize.width)) <= 0.000001,
                      abs(rect.height - Double(region.pixelSize.height)) <= 0.000001 else {
                    throw MinniError.invalid("OCR crop dimensions differ from the captured region")
                }
            }
            let emptyCandidateSentinel = region.candidateTexts.count == 1 &&
                region.candidateTexts.first?.isEmpty == true &&
                region.textObservations.isEmpty
            guard emptyCandidateSentinel || region.candidateTexts.count == region.textObservations.count else {
                throw MinniError.invalid("OCR candidates and observations are not parallel")
            }
            var observationOrdinals = Set<Int>()
            for (observationIndex, observation) in region.textObservations.enumerated() {
                guard observation.ordinal == observationIndex,
                      observation.text == region.candidateTexts[observationIndex],
                      observation.ordinal >= 0,
                      observationOrdinals.insert(observation.ordinal).inserted else {
                    throw MinniError.invalid("OCR candidate and observation ordinals differ")
                }
            }
        }

        var retainedLanguages: [String] = []
        var omittedLanguages = 0
        var invalidLanguage = false
        var languageCardinalityCap = false
        for language in acquisition.request.recognitionLanguages {
            guard !language.isEmpty,
                  language.utf8.count <= Self.maxRecognitionLanguageUTF8Bytes else {
                omittedLanguages += 1
                invalidLanguage = true
                continue
            }
            guard retainedLanguages.count < Self.maxRecognitionLanguages else {
                omittedLanguages += 1
                languageCardinalityCap = true
                continue
            }
            retainedLanguages.append(language)
        }

        var collector: OCRObservationCollectorCoverage = invalidLanguage
            ? .partialInvalidValue
            : (languageCardinalityCap ? .partialCardinalityCap : .complete)
        let omittedRegions = max(0, acquisition.regions.count - Self.maxRegions)
        if omittedRegions > 0, collector != .partialInvalidValue { collector = .partialCardinalityCap }
        var omittedObservations = acquisition.regions.dropFirst(Self.maxRegions)
            .reduce(into: 0) { count, region in count += region.textObservations.count }
        var retainedObservationCount = 0
        var storedRegions: [Region] = []
        for region in acquisition.regions.prefix(Self.maxRegions) {
            let candidateCount = region.textObservations.count
            var retained: [TextObservation] = []
            var invalidValues = false
            var dropped = 0
            for observation in region.textObservations {
                guard retainedObservationCount < Self.maxTextObservations else {
                    dropped += 1
                    omittedObservations += 1
                    continue
                }
                guard let box = observation.boundingBox, Self.valid(box),
                      box.x >= 0, box.y >= 0, box.width >= 0, box.height >= 0,
                      box.x + box.width <= 1, box.y + box.height <= 1 else {
                    dropped += 1
                    omittedObservations += 1
                    invalidValues = true
                    continue
                }
                let confidence = observation.confidence
                guard confidence.map({ $0.isFinite && $0 >= 0 && $0 <= 1 }) ?? false else {
                    dropped += 1
                    omittedObservations += 1
                    invalidValues = true
                    continue
                }
                retained.append(TextObservation(ordinal: observation.ordinal,
                                                boundingBox: box,
                                                recognitionConfidence: confidence))
                retainedObservationCount += 1
            }
            if candidateCount > retained.count && !invalidValues {
                collector = collector == .partialInvalidValue ? collector : .partialCardinalityCap
            } else if invalidValues {
                collector = .partialInvalidValue
            }
            let candidateCoverage: OCRObservationCoverage = invalidValues
                ? .partialInvalidValue
                : (dropped > 0 ? .partialCardinalityCap : .complete)
            let geometryCoverage: OCRObservationCoverage = invalidValues
                ? .partialInvalidValue
                : (dropped > 0 ? .partialCardinalityCap : .complete)
            storedRegions.append(Region(ordinal: region.ordinal,
                                        pixelSize: region.pixelSize,
                                        sourceRectInCapturePixels: region.sourceRectInCapturePixels,
                                        boundary: region.boundary,
                                        textObservations: retained,
                                        candidateCoverage: candidateCoverage,
                                        geometryCoverage: geometryCoverage,
                                        omittedObservationCount: dropped))
        }
        if omittedObservations > 0 && collector == .complete { collector = .partialCardinalityCap }
        if omittedRegions > 0 { collector = collector == .partialInvalidValue ? collector : .partialCardinalityCap }

        let boundedRequest = OCRObservationRequestSettings(
            engine: acquisition.request.engine,
            revision: acquisition.request.revision,
            recognitionLevel: acquisition.request.recognitionLevel,
            usesLanguageCorrection: acquisition.request.usesLanguageCorrection,
            automaticallyDetectsLanguage: acquisition.request.automaticallyDetectsLanguage,
            recognitionLanguages: retainedLanguages)
        self.schemaVersion = Self.currentSchemaVersion
        self.channel = Self.channelName
        self.fullFormattedTextSHA256 = Self.sha256(maskedAcquisition)
        self.captureInterval = CaptureInterval(startedMs: acquisition.captureStartedMs,
                                                completedMs: acquisition.captureCompletedMs)
        self.request = boundedRequest
        self.captureImagePixelSize = acquisition.captureImagePixelSize
        self.captureScope = acquisition.captureScope
        self.regions = storedRegions
        self.omittedRegionCount = omittedRegions
        self.omittedObservationCount = omittedObservations
        self.omittedRecognitionLanguageCount = omittedLanguages
        self.sourceClipStatus = "unknown"
        self.sourceTextCompleteness = "unknown"
        self.collectorCoverage = collector
        self.identityScope = "none"
        self.timeMeaning = "local-capture-interval-not-message-sent-time"
        self.storedTextScope = "full-recognized-keyframe-or-novel-lines-delta"
        self.textToObservationMapping = "none"

        try trimToPayloadLimit()
        guard isSemanticallyValid else {
            throw MinniError.invalid("OCR observation metadata failed its storage validation")
        }
    }

    public func encodedPayload() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decodeSupported(_ data: Data) -> StoredOCRObservationV1? {
        guard let value = try? JSONDecoder().decode(Self.self, from: data),
              value.schemaVersion == currentSchemaVersion,
              value.channel == channelName,
              data.count <= maxPayloadJSONBytes,
              value.isSemanticallyValid else { return nil }
        return value
    }

    private var isSemanticallyValid: Bool {
        guard schemaVersion == Self.currentSchemaVersion,
              channel == Self.channelName,
              fullFormattedTextSHA256.count == 64,
              fullFormattedTextSHA256.unicodeScalars.allSatisfy({
                  guard $0.value >= 48 && $0.value <= 57 || $0.value >= 97 && $0.value <= 102 else { return false }
                  return true
              }),
              captureInterval.startedMs <= captureInterval.completedMs,
              request.engine == "apple-vision-text",
              request.revision > 0,
              ["accurate", "fast"].contains(request.recognitionLevel),
              request.recognitionLanguages.count <= Self.maxRecognitionLanguages,
              request.recognitionLanguages.allSatisfy({
                  !$0.isEmpty && $0.utf8.count <= Self.maxRecognitionLanguageUTF8Bytes
              }),
              captureImagePixelSize.width > 0,
              captureImagePixelSize.height > 0,
              regions.count <= Self.maxRegions,
              !regions.isEmpty,
              omittedRegionCount >= 0,
              omittedObservationCount >= 0,
              omittedRecognitionLanguageCount >= 0,
              sourceClipStatus == "unknown",
              sourceTextCompleteness == "unknown",
              identityScope == "none",
              timeMeaning == "local-capture-interval-not-message-sent-time",
              storedTextScope == "full-recognized-keyframe-or-novel-lines-delta",
              textToObservationMapping == "none" else { return false }

        var totalObservations = 0
        var localOmissions = 0
        var allRegionsComplete = true
        guard captureScope != .fullWindow || regions.count == 1 else { return false }
        for (regionIndex, region) in regions.enumerated() {
            guard region.ordinal == regionIndex,
                  region.pixelSize.width > 0,
                  region.pixelSize.height > 0,
                  region.omittedObservationCount >= 0,
                  region.textObservations.count <= Self.maxTextObservations else { return false }
            switch captureScope {
            case .fullWindow:
                guard region.boundary == .fullWindow,
                      region.sourceRectInCapturePixels == nil,
                      region.pixelSize == captureImagePixelSize else { return false }
            case .checkedWebAreaRegions:
                guard region.boundary == .checkedRegionInset,
                      let rect = region.sourceRectInCapturePixels,
                      Self.valid(rect), rect.width > 0, rect.height > 0,
                      rect.x >= 0, rect.y >= 0,
                      rect.x + rect.width <= Double(captureImagePixelSize.width),
                      rect.y + rect.height <= Double(captureImagePixelSize.height),
                      abs(rect.width - Double(region.pixelSize.width)) <= 0.000001,
                      abs(rect.height - Double(region.pixelSize.height)) <= 0.000001 else { return false }
            }
            var previousOrdinal: Int?
            for observation in region.textObservations {
                guard observation.ordinal >= 0,
                      previousOrdinal.map({ observation.ordinal > $0 }) ?? true,
                      Self.valid(observation.boundingBox),
                      observation.boundingBox.x >= 0,
                      observation.boundingBox.y >= 0,
                      observation.boundingBox.width >= 0,
                      observation.boundingBox.height >= 0,
                      observation.boundingBox.x + observation.boundingBox.width <= 1,
                      observation.boundingBox.y + observation.boundingBox.height <= 1,
                      observation.coordinateSpace == "vision-normalized-lower-left-in-region",
                      observation.confidenceMeaning == "vision-candidate-score",
                      observation.recognitionConfidence.map({ $0.isFinite && $0 >= 0 && $0 <= 1 }) ?? false else {
                    return false
                }
                previousOrdinal = observation.ordinal
            }
            totalObservations += region.textObservations.count
            localOmissions += region.omittedObservationCount
            if region.omittedObservationCount == 0 {
                guard region.candidateCoverage == .complete,
                      region.geometryCoverage == .complete else { return false }
            } else {
                guard region.candidateCoverage != .complete,
                      region.geometryCoverage != .complete else { return false }
                allRegionsComplete = false
            }
        }
        guard totalObservations <= Self.maxTextObservations else { return false }
        if omittedRegionCount == 0 {
            guard omittedObservationCount == localOmissions else { return false }
        } else {
            guard omittedObservationCount >= localOmissions else { return false }
        }
        switch collectorCoverage {
        case .complete:
            guard omittedRegionCount == 0,
                  omittedObservationCount == 0,
                  omittedRecognitionLanguageCount == 0,
                  allRegionsComplete else { return false }
        case .partialCardinalityCap, .partialJSONByteCap, .partialInvalidValue:
            guard omittedRegionCount > 0 || omittedObservationCount > 0 ||
                  omittedRecognitionLanguageCount > 0 || !allRegionsComplete else { return false }
        }
        return true
    }

    private mutating func trimToPayloadLimit() throws {
        while try encodedPayload().count > Self.maxPayloadJSONBytes {
            if let index = regions.lastIndex(where: { !$0.textObservations.isEmpty }) {
                var region = regions[index]
                region = Region(ordinal: region.ordinal,
                                pixelSize: region.pixelSize,
                                sourceRectInCapturePixels: region.sourceRectInCapturePixels,
                                boundary: region.boundary,
                                textObservations: Array(region.textObservations.dropLast()),
                                candidateCoverage: .partialCardinalityCap,
                                geometryCoverage: .partialCardinalityCap,
                                omittedObservationCount: region.omittedObservationCount + 1)
                regions[index] = region
                omittedObservationCount += 1
                collectorCoverage = .partialJSONByteCap
                continue
            }
            if !regions.isEmpty {
                omittedObservationCount += regions[regions.count - 1].textObservations.count
                regions.removeLast()
                omittedRegionCount += 1
                collectorCoverage = .partialJSONByteCap
                continue
            }
            if !request.recognitionLanguages.isEmpty {
                var languages = request.recognitionLanguages
                languages.removeLast()
                omittedRecognitionLanguageCount += 1
                request = OCRObservationRequestSettings(engine: request.engine,
                    revision: request.revision, recognitionLevel: request.recognitionLevel,
                    usesLanguageCorrection: request.usesLanguageCorrection,
                    automaticallyDetectsLanguage: request.automaticallyDetectsLanguage,
                    recognitionLanguages: languages)
                collectorCoverage = .partialJSONByteCap
                continue
            }
            throw MinniError.invalid("OCR observation metadata exceeds JSON byte cap")
        }
    }

    private static func valid(_ rect: OCRObservationRect) -> Bool {
        rect.x.isFinite && rect.y.isFinite && rect.width.isFinite && rect.height.isFinite
    }

    private static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// The only representation of a stored observation that raw recall may expose.
/// Keep this as a separate, explicit DTO: encoding `StoredOCRObservationV1`
/// and removing a field would make future storage additions accidental wire
/// fields. In particular, the storage-only full-text hash is absent here.
struct OCRObservationRecallMetadata: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let channel: String
    let captureInterval: StoredOCRObservationV1.CaptureInterval
    let request: OCRObservationRequestSettings
    let captureImagePixelSize: OCRObservationPixelSize
    let captureScope: OCRObservationCaptureScope
    let regions: [StoredOCRObservationV1.Region]
    let omittedRegionCount: Int
    let omittedObservationCount: Int
    let omittedRecognitionLanguageCount: Int
    let sourceClipStatus: String
    let sourceTextCompleteness: String
    let collectorCoverage: OCRObservationCollectorCoverage
    let identityScope: String
    let timeMeaning: String
    let storedTextScope: String
    let textToObservationMapping: String

    init(stored: StoredOCRObservationV1) {
        schemaVersion = stored.schemaVersion
        channel = stored.channel
        captureInterval = stored.captureInterval
        request = stored.request
        captureImagePixelSize = stored.captureImagePixelSize
        captureScope = stored.captureScope
        regions = stored.regions
        omittedRegionCount = stored.omittedRegionCount
        omittedObservationCount = stored.omittedObservationCount
        omittedRecognitionLanguageCount = stored.omittedRecognitionLanguageCount
        sourceClipStatus = stored.sourceClipStatus
        sourceTextCompleteness = stored.sourceTextCompleteness
        collectorCoverage = stored.collectorCoverage
        identityScope = stored.identityScope
        timeMeaning = stored.timeMeaning
        storedTextScope = stored.storedTextScope
        textToObservationMapping = stored.textToObservationMapping
    }

    /// Encode this DTO itself, never the storage sidecar followed by key removal.
    func jsonObject() -> [String: Any]? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }
}

extension StoredOCRObservationV1 {
    var recallMetadata: OCRObservationRecallMetadata {
        OCRObservationRecallMetadata(stored: self)
    }
}
