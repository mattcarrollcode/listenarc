import Foundation

/// Versioned data contract shared by the app loader and offline parity runner.
struct AdModelConfig: Codable, Sendable {
    let schemaVersion: Int
    let modelVersion: String
    let experimental: Bool
    let gatePassed: Bool
    let failedCriteria: [String]
    let windowTokens: Int
    let strideTokens: Int
    var calibration: AdModelCalibration? = nil
    var episodeModelSHA256: String? = nil
}

extension AdModelConfig {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, modelVersion, experimental, gatePassed, failedCriteria
        case windowTokens, strideTokens, calibration, episodeModelSHA256
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        modelVersion = try container.decode(String.self, forKey: .modelVersion)
        experimental = try container.decode(Bool.self, forKey: .experimental)
        gatePassed = try container.decode(Bool.self, forKey: .gatePassed)
        failedCriteria = try container.decode([String].self, forKey: .failedCriteria)
        windowTokens = try container.decode(Int.self, forKey: .windowTokens)
        strideTokens = try container.decode(Int.self, forKey: .strideTokens)
        calibration = try container.decodeIfPresent(AdModelCalibration.self, forKey: .calibration)
        episodeModelSHA256 = try container.decodeIfPresent(String.self, forKey: .episodeModelSHA256)
    }
}
