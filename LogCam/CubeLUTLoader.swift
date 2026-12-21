import CoreImage
import Foundation
import simd

// MARK: - LUT Descriptor

struct LUTItem: Identifiable, Equatable {
    let id: String
    let name: String
    let dimension: Int
    let cubeData: Data
    let isBuiltIn: Bool
    let fileURL: URL?

    static func == (lhs: LUTItem, rhs: LUTItem) -> Bool {
        lhs.id == rhs.id && lhs.dimension == rhs.dimension
    }
}

// MARK: - LUT Error Types

enum CubeLUTError: LocalizedError {
    case invalidFile
    case missingDimension
    case unsupportedDimension(Int)
    case entryCountMismatch(expected: Int, found: Int)
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidFile:
            return "El archivo .cube no es válido o no se pudo leer."
        case .missingDimension:
            return "No se encontró LUT_3D_SIZE en el archivo .cube."
        case .unsupportedDimension(let size):
            return "Tamaño de LUT no soportado (\(size)). Usa 17, 32, 33 o 64."
        case .entryCountMismatch(let expected, let found):
            return "Datos RGB incompletos: se esperaban \(expected) filas y se encontraron \(found)."
        case .saveFailed(let reason):
            return "No se pudo guardar el LUT: \(reason)"
        }
    }
}

// MARK: - Cube LUT Loader & Persistent Manager

final class CubeLUTLoader: ObservableObject {
    static let supportedDimensions: Set<Int> = [17, 32, 33, 64]
    static let defaultBuiltInID = "builtin.applelog.rec709"

    @Published private(set) var availableLUTs: [LUTItem] = []
    @Published var selectedLUT: LUTItem?
    @Published var isLUTEnabled = true
    @Published private(set) var lastError: String?

    private let fileManager = FileManager.default
    let lutsDirectoryURL: URL

    init() {
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        lutsDirectoryURL = documentsURL.appendingPathComponent("LUTs", isDirectory: true)
        ensureDirectoryExists()
        reloadLUTs(selectDefaultIfNeeded: true)
    }

    // MARK: - Directory Management

    private func ensureDirectoryExists() {
        if !fileManager.fileExists(atPath: lutsDirectoryURL.path) {
            try? fileManager.createDirectory(at: lutsDirectoryURL, withIntermediateDirectories: true)
        }
    }

    func reloadLUTs(selectDefaultIfNeeded: Bool = false) {
        ensureDirectoryExists()

        var items: [LUTItem] = [Self.makeBuiltInLogToRec709LUT()]

        if let urls = try? fileManager.contentsOfDirectory(
            at: lutsDirectoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            let cubeURLs = urls
                .filter { $0.pathExtension.lowercased() == "cube" }
                .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }

            for url in cubeURLs {
                if let parsed = try? Self.parseCubeFile(at: url) {
                    items.append(parsed)
                }
            }
        }

        availableLUTs = items

        if selectDefaultIfNeeded || selectedLUT == nil {
            selectedLUT = items.first
        } else if let current = selectedLUT {
            selectedLUT = items.first(where: { $0.id == current.id }) ?? items.first
        }
    }

    // MARK: - Import & Delete User .cube Files

    @discardableResult
    func importCubeFile(from sourceURL: URL) -> LUTItem? {
        let didStartAccessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            // Validate before copying
            _ = try Self.parseCubeFile(at: sourceURL)

            ensureDirectoryExists()
            let sanitizedName = sourceURL.lastPathComponent
            let destinationURL = uniqueDestinationURL(for: sanitizedName)
            try fileManager.copyItem(at: sourceURL, to: destinationURL)

            let savedLUT = try Self.parseCubeFile(at: destinationURL)
            reloadLUTs(selectDefaultIfNeeded: false)
            selectedLUT = savedLUT
            isLUTEnabled = true
            lastError = nil
            return savedLUT
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func deleteLUT(_ item: LUTItem) {
        guard !item.isBuiltIn, let url = item.fileURL else { return }
        try? fileManager.removeItem(at: url)
        reloadLUTs(selectDefaultIfNeeded: true)
    }

    private func uniqueDestinationURL(for filename: String) -> URL {
        let candidate = lutsDirectoryURL.appendingPathComponent(filename)
        if !fileManager.fileExists(atPath: candidate.path) {
            return candidate
        }
        let stem = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var index = 1
        while true {
            let nextURL = lutsDirectoryURL.appendingPathComponent("\(stem)_\(index).\(ext)")
            if !fileManager.fileExists(atPath: nextURL.path) {
                return nextURL
            }
            index += 1
        }
    }

    // MARK: - Core Parser (.cube -> RGBA Float32 Data for CIColorCubeWithColorSpace)

    static func parseCubeFile(at url: URL) throws -> LUTItem {
        let content: String
        if let utf8 = try? String(contentsOf: url, encoding: .utf8) {
            content = utf8
        } else if let ascii = try? String(contentsOf: url, encoding: .ascii) {
            content = ascii
        } else {
            throw CubeLUTError.invalidFile
        }
        return try parseCubeString(
            content,
            fallbackName: url.deletingPathExtension().lastPathComponent,
            id: "file.\(url.lastPathComponent)",
            fileURL: url
        )
    }

    static func parseCubeString(
        _ content: String,
        fallbackName: String,
        id: String,
        fileURL: URL? = nil
    ) throws -> LUTItem {
        var title = fallbackName
        var dimension: Int?
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var rgbValues: [Float] = []

        let lines = content.components(separatedBy: .newlines)
        rgbValues.reserveCapacity(33 * 33 * 33 * 4)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }

            if line.uppercased().hasPrefix("TITLE") {
                let parts = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                let cleaned = parts.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if !cleaned.isEmpty {
                    title = cleaned
                }
                continue
            }

            if line.uppercased().hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 2, let parsedSize = Int(parts[1]) {
                    guard supportedDimensions.contains(parsedSize) else {
                        throw CubeLUTError.unsupportedDimension(parsedSize)
                    }
                    dimension = parsedSize
                    rgbValues.removeAll(keepingCapacity: true)
                    rgbValues.reserveCapacity(parsedSize * parsedSize * parsedSize * 4)
                }
                continue
            }

            if line.uppercased().hasPrefix("DOMAIN_MIN") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 4,
                   let r = Float(parts[1]),
                   let g = Float(parts[2]),
                   let b = Float(parts[3]) {
                    domainMin = SIMD3<Float>(r, g, b)
                }
                continue
            }

            if line.uppercased().hasPrefix("DOMAIN_MAX") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 4,
                   let r = Float(parts[1]),
                   let g = Float(parts[2]),
                   let b = Float(parts[3]) {
                    domainMax = SIMD3<Float>(r, g, b)
                }
                continue
            }

            if line.uppercased().hasPrefix("LUT_1D_SIZE") {
                throw CubeLUTError.invalidFile
            }

            let tokens = line.split(whereSeparator: { $0.isWhitespace })
            guard tokens.count >= 3,
                  let rRaw = Float(tokens[0]),
                  let gRaw = Float(tokens[1]),
                  let bRaw = Float(tokens[2]) else {
                continue
            }

            // .cube output table entries are display/working-referred RGB values; clamp safely to [0, 1]
            let r = min(max(rRaw, 0.0), 1.0)
            let g = min(max(gRaw, 0.0), 1.0)
            let b = min(max(bRaw, 0.0), 1.0)

            // CIColorCubeWithColorSpace expects premultiplied RGBA Float32 in R-fastest -> G -> B order
            rgbValues.append(r)
            rgbValues.append(g)
            rgbValues.append(b)
            rgbValues.append(1.0)
        }

        guard let size = dimension else {
            throw CubeLUTError.missingDimension
        }

        let expectedEntries = size * size * size
        let actualEntries = rgbValues.count / 4
        guard actualEntries == expectedEntries else {
            throw CubeLUTError.entryCountMismatch(expected: expectedEntries, found: actualEntries)
        }

        let data = rgbValues.withUnsafeBufferPointer { buffer in
            Data(buffer: buffer)
        }

        return LUTItem(
            id: id,
            name: title,
            dimension: size,
            cubeData: data,
            isBuiltIn: false,
            fileURL: fileURL
        )
    }

    // MARK: - Built-in Lightweight Default LUT (Apple Log -> Rec.709)

    static func makeBuiltInLogToRec709LUT() -> LUTItem {
        let size = 33
        var values = [Float]()
        values.reserveCapacity(size * size * size * 4)

        // Official Apple Log inverse curve constants
        let r0: Float = -0.05641088
        let rt: Float = 0.01
        let c: Float = 47.28711236
        let beta: Float = 0.00964052
        let gamma: Float = 0.08550479
        let delta: Float = 0.69336945
        let pt: Float = c * (rt - r0) * (rt - r0)

        func appleLogToLinear(_ p: Float) -> Float {
            if p >= pt {
                return max(pow(2.0, (p - delta) / gamma) - beta, 0.0)
            } else if p > 0.0 {
                return max(sqrt(p / c) + r0, 0.0)
            } else {
                return 0.0
            }
        }

        // Gentle filmic shoulder so diffuse highlights roll off smoothly in Rec.709 preview
        func toneMapAndEncodeRec709(_ linear: Float) -> Float {
            let x = max(linear, 0.0)
            let mapped = x / (x + 0.85) * 1.85
            let clamped = min(max(mapped, 0.0), 1.0)
            if clamped < 0.018 {
                return 4.5 * clamped
            } else {
                return 1.099 * pow(clamped, 0.45) - 0.099
            }
        }

        let invMax = 1.0 / Float(size - 1)
        for bIndex in 0..<size {
            let b = Float(bIndex) * invMax
            for gIndex in 0..<size {
                let g = Float(gIndex) * invMax
                for rIndex in 0..<size {
                    let r = Float(rIndex) * invMax

                    let linR = appleLogToLinear(r)
                    let linG = appleLogToLinear(g)
                    let linB = appleLogToLinear(b)

                    values.append(toneMapAndEncodeRec709(linR))
                    values.append(toneMapAndEncodeRec709(linG))
                    values.append(toneMapAndEncodeRec709(linB))
                    values.append(1.0)
                }
            }
        }

        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        return LUTItem(
            id: defaultBuiltInID,
            name: "Log → Rec.709",
            dimension: size,
            cubeData: data,
            isBuiltIn: true,
            fileURL: nil
        )
    }
}
