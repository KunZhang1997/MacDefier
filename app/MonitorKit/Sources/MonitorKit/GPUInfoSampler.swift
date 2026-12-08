// GPU sampler — IOPCIDevice models + IOAccelerator hardware info & PerformanceStatistics.
// Utilization path adapted from Stats GPU InfoReader (exelban/stats, MIT).

import Foundation
import IOKit

public final class GPUInfoSampler: Sampler<[GPUInfo]> {
    struct PCIDisplay: Equatable {
        var model: String
        var vendor: String?
        var pciToken: String
    }

    private struct StaticAccelMeta {
        let ioClass: String
        let model: String
        let vendor: String?
        let cores: Int?
    }

    private var cachedPCIModels: [PCIDisplay]?
    private var cachedAccelMeta: [UInt64: StaticAccelMeta] = [:]

    public override func read() {
        #if arch(arm64)
        // Apple Silicon uses integrated AGXAccelerator directly; IOPCIDevice never exposes display entries.
        var pciModels: [PCIDisplay] = []
        #else
        var pciModels = cachedPCIModels ?? []
        var refreshedPCIThisPass = false
        #endif

        var gpus: [GPUInfo] = []
        var seenEntryIDs = Set<UInt64>()
        var iterator: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            var usedPCI = Set<Int>()
            var index = 0
            while case let obj = IOIteratorNext(iterator), obj != 0 {
                defer {
                    IOObjectRelease(obj)
                    index += 1
                }
                var entryID: UInt64 = 0
                let hasID = IORegistryEntryGetRegistryEntryID(obj, &entryID) == KERN_SUCCESS
                if hasID { seenEntryIDs.insert(entryID) }

                if hasID, let meta = cachedAccelMeta[entryID] {
                    // Steady-state fast path: fetch ONLY PerformanceStatistics instead of copying entire IOKit dict.
                    guard let stats = IORegistryEntryCreateCFProperty(
                        obj, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0
                    )?.takeRetainedValue() as? [String: Any] else { continue }
                    let utilization = Self.parseNormalizedPercent(stats["Device Utilization %"])
                        ?? Self.parseNormalizedPercent(stats["GPU Activity(%)"])
                    let rendererUtilization = Self.parseNormalizedPercent(stats["Renderer Utilization %"])
                    let tilerUtilization = Self.parseNormalizedPercent(stats["Tiler Utilization %"])
                    let memoryAllocatedBytes = Self.parseNonNegativeBytes(stats["Alloc system memory"])
                        ?? Self.parseNonNegativeBytes(stats["vramUsedBytes"])
                    let memoryInUseBytes: Double? = stats["In use system memory"] != nil
                        ? Self.parseNonNegativeBytes(stats["In use system memory"])
                        : Self.parseNonNegativeBytes(stats["In use system memory (driver)"])
                    gpus.append(GPUInfo(
                        vendor: meta.vendor,
                        model: meta.model,
                        utilization: utilization,
                        cores: meta.cores,
                        rendererUtilization: rendererUtilization,
                        tilerUtilization: tilerUtilization,
                        memoryAllocatedBytes: memoryAllocatedBytes,
                        memoryInUseBytes: memoryInUseBytes
                    ))
                } else {
                    #if !arch(arm64)
                    // Refresh PCI display models whenever an unknown accelerator appears (e.g. hot-plugged eGPU).
                    if !refreshedPCIThisPass {
                        let loaded = fetchPCIDisplayModels()
                        cachedPCIModels = loaded
                        pciModels = loaded
                        refreshedPCIThisPass = true
                    }
                    #endif
                    var properties: Unmanaged<CFMutableDictionary>?
                    if IORegistryEntryCreateCFProperties(obj, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                       let dict = properties?.takeRetainedValue() as? [String: Any],
                       let info = Self.parseAccelerator(dict, pciModels: pciModels, usedPCI: &usedPCI, index: index) {
                        if hasID {
                            cachedAccelMeta[entryID] = StaticAccelMeta(
                                ioClass: (dict["IOClass"] as? String) ?? "GPU",
                                model: info.model,
                                vendor: info.vendor,
                                cores: info.cores
                            )
                        }
                        gpus.append(info)
                    }
                }
            }
        }

        if !cachedAccelMeta.isEmpty {
            cachedAccelMeta = cachedAccelMeta.filter { seenEntryIDs.contains($0.key) }
        }

        // Fallback: PCI display entries only (no util)
        if gpus.isEmpty {
            #if !arch(arm64)
            if cachedPCIModels == nil {
                let loaded = fetchPCIDisplayModels()
                cachedPCIModels = loaded
                pciModels = loaded
            }
            #endif
            for pci in pciModels {
                gpus.append(GPUInfo(vendor: pci.vendor, model: pci.model, utilization: nil, cores: nil))
            }
        }

        publish(gpus)
    }

    static func parseAccelerator(
        _ accelerator: [String: Any],
        pciModels: [PCIDisplay] = [],
        usedPCI: inout Set<Int>,
        index: Int
    ) -> GPUInfo? {
        guard let stats = accelerator["PerformanceStatistics"] as? [String: Any] else { return nil }
        let ioClass = (accelerator["IOClass"] as? String) ?? "GPU"

        let utilization = parseNormalizedPercent(stats["Device Utilization %"])
            ?? parseNormalizedPercent(stats["GPU Activity(%)"])
        let rendererUtilization = parseNormalizedPercent(stats["Renderer Utilization %"])
        let tilerUtilization = parseNormalizedPercent(stats["Tiler Utilization %"])
        let memoryAllocatedBytes = parseNonNegativeBytes(stats["Alloc system memory"])
            ?? parseNonNegativeBytes(stats["vramUsedBytes"])
        let memoryInUseBytes: Double? = {
            if stats["In use system memory"] != nil {
                return parseNonNegativeBytes(stats["In use system memory"])
            }
            return parseNonNegativeBytes(stats["In use system memory (driver)"])
        }()

        // Apple Silicon exposes the binned active core count in `gpu-core-count`.
        // Do NOT fall back to GPUConfigurationVariable.num_cores (that is the unbinned die size).
        let cores = parsePositiveInt(accelerator["gpu-core-count"])

        var model = parseModelString(accelerator["model"])
            ?? parseModelString(stats["model"])
            ?? ""
        var vendor = parseVendor(fromVendorID: accelerator["vendor-id"] as? Data)

        let accMatch = (
            (accelerator["IOPCIMatch"] as? String)
                ?? (accelerator["IOPCIPrimaryMatch"] as? String)
                ?? ""
        ).lowercased()

        for (i, pci) in pciModels.enumerated() where !usedPCI.contains(i) {
            if !pci.pciToken.isEmpty, accMatch.contains(pci.pciToken) {
                if model.isEmpty { model = pci.model }
                if vendor == nil { vendor = pci.vendor }
                usedPCI.insert(i)
                break
            }
        }

        if model.isEmpty {
            if ioClass.lowercased().contains("agx") {
                model = "Apple GPU"
                if vendor == nil { vendor = "Apple" }
            } else if ioClass.lowercased().contains("amd") {
                model = "AMD Graphics"
                if vendor == nil { vendor = "AMD" }
            } else if ioClass.lowercased().contains("intel") {
                model = "Intel Graphics"
                if vendor == nil { vendor = "Intel" }
            } else {
                model = "GPU #\(index + 1)"
            }
        }

        if vendor == nil {
            let lowerModel = model.lowercased()
            let lowerClass = ioClass.lowercased()
            if lowerClass.contains("agx") || lowerModel.hasPrefix("apple") {
                vendor = "Apple"
            } else if lowerClass.contains("amd") || lowerModel.contains("radeon") || lowerModel.contains("amd") {
                vendor = "AMD"
            } else if lowerClass.contains("intel") || lowerModel.contains("intel") {
                vendor = "Intel"
            }
        }
        #if arch(arm64)
        if vendor == nil { vendor = "Apple" }
        #endif

        return GPUInfo(
            vendor: vendor,
            model: model,
            utilization: utilization,
            cores: cores,
            rendererUtilization: rendererUtilization,
            tilerUtilization: tilerUtilization,
            memoryAllocatedBytes: memoryAllocatedBytes,
            memoryInUseBytes: memoryInUseBytes
        )
    }

    static func parseNormalizedPercent(_ raw: Any?) -> Double? {
        guard let num = numericValue(raw), num.isFinite else { return nil }
        let clamped = min(100, max(0, num))
        return clamped / 100.0
    }

    static func parseNonNegativeBytes(_ raw: Any?) -> Double? {
        guard let num = numericValue(raw), num.isFinite, num >= 0 else { return nil }
        return num
    }

    static func parsePositiveInt(_ raw: Any?) -> Int? {
        if let num = numericValue(raw), num.isFinite {
            let intVal = Int(num.rounded(.towardZero))
            return intVal > 0 ? intVal : nil
        }
        if let data = raw as? Data, data.count == 4 {
            let val = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            let intVal = Int(UInt32(littleEndian: val))
            return intVal > 0 ? intVal : nil
        }
        return nil
    }

    private static func numericValue(_ raw: Any?) -> Double? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber {
            // Reject CFBoolean (NSNumber wraps Bool as CFBoolean on Foundation).
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            return num.doubleValue
        }
        return nil
    }

    private static func parseModelString(_ raw: Any?) -> String? {
        if let str = raw as? String {
            let trimmed = str.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let data = raw as? Data, let str = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) {
            let trimmed = str.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private static func parseVendor(fromVendorID vendorID: Data?) -> String? {
        guard let vendorID, vendorID.count >= 2 else { return nil }
        if vendorID.starts(with: [0x86, 0x80]) { return "Intel" }
        if vendorID.starts(with: [0x02, 0x10]) { return "AMD" }
        if vendorID.starts(with: [0x6B, 0x10]) || vendorID.starts(with: [0x02, 0x00]) { return "Apple" }
        return nil
    }

    private func fetchPCIDisplayModels() -> [PCIDisplay] {
        guard let list = fetchIOService("IOPCIDevice") else { return [] }
        let displays = list.filter { ($0["IOName"] as? String) == "display" }
        var out: [PCIDisplay] = []
        for dict in displays {
            guard let model = Self.parseModelString(dict["model"]) else { continue }
            var vendor = Self.parseVendor(fromVendorID: dict["vendor-id"] as? Data)
            #if arch(arm64)
            if vendor == nil { vendor = "Apple" }
            #endif

            var pciToken = ""
            if let deviceID = dict["device-id"] as? Data, let vendorID = dict["vendor-id"] as? Data,
               deviceID.count >= 2, vendorID.count >= 2 {
                pciToken = String(
                    format: "%02hhx%02hhx%02hhx%02hhx",
                    deviceID[1], deviceID[0], vendorID[1], vendorID[0]
                ).lowercased()
            }
            out.append(PCIDisplay(model: model, vendor: vendor, pciToken: pciToken))
        }
        return out
    }

    private func fetchIOService(_ name: String) -> [NSDictionary]? {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &iterator)
        guard result == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var list: [NSDictionary] = []
        var obj = IOIteratorNext(iterator)
        while obj != 0 {
            var properties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(obj, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let props = properties?.takeRetainedValue() as NSDictionary? {
                list.append(props)
            }
            IOObjectRelease(obj)
            obj = IOIteratorNext(iterator)
        }
        return list.isEmpty ? nil : list
    }
}
