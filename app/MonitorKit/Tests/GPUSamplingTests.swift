import Foundation
import XCTest
@testable import MonitorKit

final class GPUSamplingTests: XCTestCase {
    func testParseAppleSiliconAcceleratorReadsModelCoreCountAndDetails() {
        let dict: [String: Any] = [
            "IOClass": "AGXAcceleratorG13X",
            "model": "Apple M1 Max",
            "vendor-id": Data([0x6B, 0x10, 0x00, 0x00]),
            "gpu-core-count": 24,
            // Unbinned die count must NOT override binned gpu-core-count.
            "GPUConfigurationVariable": ["num_cores": 32],
            "PerformanceStatistics": [
                "Device Utilization %": 50,
                "Renderer Utilization %": 49,
                "Tiler Utilization %": 50,
                "Alloc system memory": 4_399_104_000,
                "In use system memory": 899_596_288,
                "In use system memory (driver)": 0,
            ],
        ]
        var usedPCI = Set<Int>()
        let gpu = GPUInfoSampler.parseAccelerator(dict, pciModels: [], usedPCI: &usedPCI, index: 0)

        XCTAssertNotNil(gpu)
        XCTAssertEqual(gpu?.model, "Apple M1 Max")
        XCTAssertEqual(gpu?.vendor, "Apple")
        XCTAssertEqual(gpu?.cores, 24)
        XCTAssertEqual(gpu?.utilization ?? -1, 0.50, accuracy: 0.0001)
        XCTAssertEqual(gpu?.rendererUtilization ?? -1, 0.49, accuracy: 0.0001)
        XCTAssertEqual(gpu?.tilerUtilization ?? -1, 0.50, accuracy: 0.0001)
        XCTAssertEqual(gpu?.memoryAllocatedBytes ?? -1, 4_399_104_000, accuracy: 1)
        XCTAssertEqual(gpu?.memoryInUseBytes ?? -1, 899_596_288, accuracy: 1)
    }

    func testParseAcceleratorHandlesDataCoreCountAndClampsInvalidStats() {
        let dict: [String: Any] = [
            "IOClass": "AGXAcceleratorG14G",
            "gpu-core-count": Data([16, 0, 0, 0]),
            "PerformanceStatistics": [
                "Device Utilization %": 135,
                "Renderer Utilization %": -10,
                "Tiler Utilization %": true,
                "Alloc system memory": -100,
                "In use system memory (driver)": 128_000_000,
            ],
        ]
        var usedPCI = Set<Int>()
        let gpu = GPUInfoSampler.parseAccelerator(dict, pciModels: [], usedPCI: &usedPCI, index: 0)

        XCTAssertEqual(gpu?.model, "Apple GPU")
        XCTAssertEqual(gpu?.vendor, "Apple")
        XCTAssertEqual(gpu?.cores, 16)
        XCTAssertEqual(gpu?.utilization, 1.0)
        XCTAssertEqual(gpu?.rendererUtilization, 0.0)
        XCTAssertNil(gpu?.tilerUtilization, "CFBoolean must be rejected as numeric percentage")
        XCTAssertNil(gpu?.memoryAllocatedBytes, "Negative byte counts must be rejected")
        XCTAssertEqual(gpu?.memoryInUseBytes, 128_000_000)
    }

    func testMissingCoreCountRemainsNilAndLegacyJSONDecodes() throws {
        let dict: [String: Any] = [
            "IOClass": "AGXAccelerator",
            "GPUConfigurationVariable": ["num_cores": 32],
            "PerformanceStatistics": ["Device Utilization %": 12],
        ]
        var usedPCI = Set<Int>()
        let gpu = GPUInfoSampler.parseAccelerator(dict, pciModels: [], usedPCI: &usedPCI, index: 0)
        XCTAssertNil(gpu?.cores, "Must not infer cores from unbinned die config")

        let legacyJSON = #"{"vendor":"Apple","model":"Apple GPU","utilization":0.25}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(GPUInfo.self, from: legacyJSON)
        XCTAssertEqual(decoded.model, "Apple GPU")
        XCTAssertEqual(decoded.utilization, 0.25)
        XCTAssertNil(decoded.cores)
        XCTAssertNil(decoded.rendererUtilization)
        XCTAssertNil(decoded.memoryInUseBytes)
    }

    func testHostSummaryFormatsGPUCoreLabelWithoutDuplicatingGenericName() {
        let summaryWithModel = HostSummary.read(gpus: [GPUInfo(vendor: "Apple", model: "Apple M1 Max", cores: 24)])
        XCTAssertEqual(summaryWithModel.gpuCoreLabel, "Apple M1 Max (24)")

        let summaryGeneric = HostSummary.read(gpus: [GPUInfo(vendor: "Apple", model: "Apple GPU", cores: 10)])
        XCTAssertEqual(summaryGeneric.gpuCoreLabel, "10")

        let summaryNoCores = HostSummary.read(gpus: [GPUInfo(vendor: "AMD", model: "AMD Radeon Pro 5500M", cores: nil)])
        XCTAssertEqual(summaryNoCores.gpuCoreLabel, "AMD Radeon Pro 5500M")
    }

    func testParseUserClientCreatorAndAccumulatedGPUTime() {
        let ws = GPUProcessSampler.parseUserClientCreator("pid 164, WindowServer")
        XCTAssertEqual(ws?.pid, 164)
        XCTAssertEqual(ws?.name, "WindowServer")

        let helper = GPUProcessSampler.parseUserClientCreator("  pid 16751, Antigravity Help  ")
        XCTAssertEqual(helper?.pid, 16751)
        XCTAssertEqual(helper?.name, "Antigravity Help")

        XCTAssertNil(GPUProcessSampler.parseUserClientCreator(""))
        XCTAssertNil(GPUProcessSampler.parseUserClientCreator("pid 0, kernel"))
        XCTAssertNil(GPUProcessSampler.parseUserClientCreator("WindowServer"))

        let props: [String: Any] = [
            "AppUsage": [
                ["API": "Metal", "accumulatedGPUTime": 1_500_000_000],
                ["API": "Metal", "accumulatedGPUTime": 500_000_000],
                ["API": "Metal", "accumulatedGPUTime": true],
                ["API": "Metal", "accumulatedGPUTime": -10],
            ],
        ]
        XCTAssertEqual(GPUProcessSampler.parseAccumulatedGPUTimeNs(from: props), 2_000_000_000)
        XCTAssertEqual(GPUProcessSampler.parseAccumulatedGPUTimeNs(from: [:]), 0)
    }

    func testComputePerPIDGPUDeltaAndAppFamilyAggregation() {
        let t0: UInt64 = 100_000_000_000
        let t1: UInt64 = 102_000_000_000 // 2.0s wall window

        let baseline = GPUProcessSampler.ClientsSnapshot(
            timestampNs: t0,
            acceleratorCount: 1,
            clients: [
                // WindowServer has two user clients
                1: .init(entryID: 1, pid: 164, creatorName: "WindowServer", accumulatedGPUTimeNs: 10_000_000_000),
                2: .init(entryID: 2, pid: 164, creatorName: "WindowServer", accumulatedGPUTimeNs: 0),
                // Antigravity GPU helper
                3: .init(entryID: 3, pid: 16751, creatorName: "Antigravity Help", accumulatedGPUTimeNs: 5_000_000_000),
                // Second Antigravity helper
                4: .init(entryID: 4, pid: 16752, creatorName: "Antigravity Help", accumulatedGPUTimeNs: 1_000_000_000),
                // Idle Chrome GPU helper with significant history
                5: .init(entryID: 5, pid: 72340, creatorName: "Google Chrome He", accumulatedGPUTimeNs: 8_000_000_000),
                // Dormant widget with 0 GPU time (must be filtered out)
                6: .init(entryID: 6, pid: 90001, creatorName: "DormantWidget", accumulatedGPUTimeNs: 0),
                // Counter reset edge case (cur < prev -> 0 delta, no underflow)
                7: .init(entryID: 7, pid: 90002, creatorName: "ResetApp", accumulatedGPUTimeNs: 500_000_000),
            ]
        )

        let latest = GPUProcessSampler.ClientsSnapshot(
            timestampNs: t1,
            acceleratorCount: 1,
            clients: [
                // +0.6s over 2.0s -> 30.0%
                1: .init(entryID: 1, pid: 164, creatorName: "WindowServer", accumulatedGPUTimeNs: 10_500_000_000),
                2: .init(entryID: 2, pid: 164, creatorName: "WindowServer", accumulatedGPUTimeNs: 100_000_000),
                // +0.4s over 2.0s -> 20.0%
                3: .init(entryID: 3, pid: 16751, creatorName: "Antigravity Help", accumulatedGPUTimeNs: 5_400_000_000),
                // +0.1s over 2.0s -> 5.0%
                4: .init(entryID: 4, pid: 16752, creatorName: "Antigravity Help", accumulatedGPUTimeNs: 1_100_000_000),
                // +0s, cumulative 8s -> 0%
                5: .init(entryID: 5, pid: 72340, creatorName: "Google Chrome He", accumulatedGPUTimeNs: 8_000_000_000),
                6: .init(entryID: 6, pid: 90001, creatorName: "DormantWidget", accumulatedGPUTimeNs: 0),
                7: .init(entryID: 7, pid: 90002, creatorName: "ResetApp", accumulatedGPUTimeNs: 200_000_000),
            ]
        )

        let stats = GPUProcessSampler.computePerPIDUsage(baseline: baseline, latest: latest)
        XCTAssertFalse(stats.contains(where: { $0.pid == 90001 }), "Dormant 0ns clients should be excluded")
        XCTAssertEqual(stats.first?.pid, 164)
        XCTAssertEqual(stats.first?.usage ?? -1, 30.0, accuracy: 0.01)
        XCTAssertEqual(stats.first(where: { $0.pid == 90002 })?.usage, 0.0)

        let now = Date()
        let snap = GPUProcessSampler.buildSnapshot(
            stats: stats,
            processLimit: 10,
            familyLimit: 10,
            sampledAt: now
        ) { pid, creator in
            switch pid {
            case 164:
                return .init(name: "WindowServer", ownerName: "WindowServer", appPath: nil,
                             isSystemService: true, identity: nil, familyRootPID: nil, familyRootIdentity: nil)
            case 16751, 16752:
                return .init(name: "Antigravity Helper", ownerName: "Antigravity",
                             appPath: "/Applications/Antigravity.app", isSystemService: false,
                             identity: nil, familyRootPID: 16746, familyRootIdentity: nil)
            case 72340:
                return .init(name: "Google Chrome Helper", ownerName: "Google Chrome",
                             appPath: "/Applications/Google Chrome.app", isSystemService: false,
                             identity: nil, familyRootPID: 72241, familyRootIdentity: nil)
            default:
                return .init(name: creator, ownerName: creator, appPath: nil,
                             isSystemService: false, identity: nil, familyRootPID: nil, familyRootIdentity: nil)
            }
        }

        XCTAssertEqual(snap.processes.map(\.pid), [164, 16751, 16752, 72340, 90002])
        XCTAssertEqual(snap.families.first?.name, "WindowServer")
        XCTAssertEqual(snap.families.first?.usage ?? -1, 30.0, accuracy: 0.01)

        let agyFamily = snap.families.first(where: { $0.name == "Antigravity" })
        XCTAssertEqual(agyFamily?.processCount, 2)
        XCTAssertEqual(agyFamily?.usage ?? -1, 25.0, accuracy: 0.01)
        XCTAssertEqual(agyFamily?.accumulatedSeconds ?? -1, 6.5, accuracy: 0.01)
        XCTAssertEqual(agyFamily?.rootPID, 16746)
    }

    func testMonitorSnapshotTopGPUFreshnessAndRestartBehavior() {
        let now = Date()
        var snapshot = MonitorSnapshot(
            gpus: [GPUInfo(vendor: "Apple", model: "Apple M1 Max", utilization: 0.5, cores: 24, rendererUtilization: 0.49)],
            topGPU: [GPUProcessUsage(pid: 164, name: "WindowServer", usage: 16.5, accumulatedSeconds: 100)],
            gpuFamilies: [GPUAppFamilyUsage(id: "sys:WindowServer", name: "WindowServer", processCount: 1, usage: 16.5, accumulatedSeconds: 100, rootPID: 164, isSystemService: true)],
            gpusSampledAt: now,
            topGPUSampledAt: now
        )
        XCTAssertTrue(snapshot.gpusAreFresh(at: now))
        XCTAssertTrue(snapshot.topGPUIsFresh(at: now))

        snapshot.topGPU[0].usage = .nan
        XCTAssertFalse(snapshot.topGPUIsFresh(at: now))

        snapshot.topGPU[0].usage = 16.5
        snapshot.prepareForSamplingRestart([.topGPU])
        XCTAssertTrue(snapshot.topGPU.isEmpty)
        XCTAssertTrue(snapshot.gpuFamilies.isEmpty)
        XCTAssertFalse(snapshot.topGPUIsFresh(at: now))
        XCTAssertTrue(snapshot.gpusAreFresh(at: now), "Restarting topGPU must not clear device GPU info")
    }

    func testLiveGPUInfoSamplerReadsHostGPUModelAndDetails() throws {
        let published = expectation(description: "live GPUInfoSampler output")
        var observed: GPUInfo?
        let sampler = GPUInfoSampler(interval: 60) { gpus in
            guard let gpus else { return }
            observed = gpus.first
            published.fulfill()
        }
        defer { sampler.stop() }
        sampler.start()
        wait(for: [published], timeout: 5)

        guard let primary = observed else {
            throw XCTSkip("No GPU enumerated on this host environment")
        }
        XCTAssertFalse(primary.model.isEmpty)
        if primary.model.hasPrefix("Apple M") {
            XCTAssertEqual(primary.vendor, "Apple")
            XCTAssertGreaterThan(primary.cores ?? 0, 0)
        }
        if let util = primary.utilization {
            XCTAssertTrue((0...1).contains(util))
        }
        if let renderer = primary.rendererUtilization {
            XCTAssertTrue((0...1).contains(renderer))
        }
        if let tiler = primary.tilerUtilization {
            XCTAssertTrue((0...1).contains(tiler))
        }
        print("[Live GPUInfo] model=\(primary.model) vendor=\(primary.vendor ?? "-") cores=\(primary.cores.map(String.init) ?? "-") util=\(primary.utilization ?? -1) renderer=\(primary.rendererUtilization ?? -1) tiler=\(primary.tilerUtilization ?? -1) inUse=\(primary.memoryInUseBytes ?? -1) alloc=\(primary.memoryAllocatedBytes ?? -1)")
    }

    func testLiveGPUProcessSamplerPublishesProcessesAndFamilies() throws {
        let published = expectation(description: "live GPUProcessSampler output")
        var observed: GPUProcessSnapshot?
        let sampler = GPUProcessSampler(processLimit: 10, familyLimit: 8, interval: 60) { snapshot in
            observed = snapshot
            published.fulfill()
        }
        defer { sampler.stop() }
        sampler.start()
        wait(for: [published], timeout: 5)

        guard let snapshot = observed else {
            throw XCTSkip("No IOAccelerator user-client metrics available on this host")
        }
        XCTAssertLessThanOrEqual(snapshot.processes.count, 10)
        XCTAssertLessThanOrEqual(snapshot.families.count, 8)
        if !snapshot.processes.isEmpty {
            XCTAssertFalse(snapshot.families.isEmpty)
        }
        for p in snapshot.processes {
            XCTAssertGreaterThan(p.pid, 0)
            XCTAssertTrue(p.usage.isFinite && p.usage >= 0)
            XCTAssertTrue(p.accumulatedSeconds.isFinite && p.accumulatedSeconds >= 0)
        }
        let summary = snapshot.processes.prefix(5).map { "\($0.name)(pid=\($0.pid),owner=\($0.ownerName))=\(String(format: "%.1f%%", $0.usage))" }.joined(separator: ", ")
        let famSummary = snapshot.families.prefix(5).map { "\($0.name)(\($0.processCount))=\(String(format: "%.1f%%", $0.usage))" }.joined(separator: ", ")
        print("[Live GPUProcess] top=\(summary) | families=\(famSummary)")
    }
}
