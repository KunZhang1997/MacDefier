// proc_pid_rusage and IOKit Statistics access adapted from Stats Modules/Disk/readers.swift (MIT).
// Copyright (c) 2019 Serhiy Mytrovtsiy. See app/NOTICE.
// MacDefier adds monotonic time, process-start identity, unavailable states and restart/reset handling.
import Darwin
import Foundation
import IOKit

public struct IORate: Codable, Equatable, Sendable {
    public var read: Double
    public var write: Double
}
public struct ProcessDiskActivity: Codable, Equatable, Sendable, Identifiable {
    public var identity: MonitoredProcessIdentity
    public var rate: IORate
    public var id: String { identity.id }
}
public struct DeviceDiskActivity: Codable, Equatable, Sendable, Identifiable {
    public var id: UInt64
    public var name: String
    public var rate: IORate?
}
public struct DiskActivity: Codable, Equatable, Sendable {
    public var sampledAt: Date
    public var devices: [DeviceDiskActivity]
    public var processes: [ProcessDiskActivity]
    public var readableProcesses: Int
    public var unavailableProcesses: Int
    public var total: IORate? {
        guard !devices.isEmpty, devices.allSatisfy({ $0.rate != nil }) else { return nil }
        return devices.reduce(IORate(read: 0, write: 0)) {
            IORate(read: $0.read + ($1.rate?.read ?? 0), write: $0.write + ($1.rate?.write ?? 0))
        }
    }
    public func isFresh(at now: Date) -> Bool { (0...15).contains(now.timeIntervalSince(sampledAt)) }
}

struct CounterRateTracker<Key: Hashable> {
    struct Sample { var read: UInt64; var write: UInt64; var time: Double }
    var previous: [Key: Sample] = [:]
    mutating func sample(key: Key, read: UInt64, write: UInt64, time: Double) -> IORate? {
        defer { previous[key] = Sample(read: read, write: write, time: time) }
        guard let old = previous[key], time > old.time, time - old.time <= 30,
              read >= old.read, write >= old.write else { return nil }
        return IORate(read: Double(read - old.read) / (time - old.time),
                      write: Double(write - old.write) / (time - old.time))
    }
    mutating func retain(_ keys: Set<Key>) { previous = previous.filter { keys.contains($0.key) } }
}

public final class DiskActivitySampler: Sampler<DiskActivity> {
    private var processes = CounterRateTracker<ProcessRunKey>()
    private var devices = CounterRateTracker<UInt64>()
    private var mediaNameCache: [UInt64: String?] = [:]
    private var lastTableUptime: Double?
    public override func samplingDidStart() { processes = .init(); devices = .init(); lastTableUptime = nil }
    public override func read() {
        let maxAge = min(1.5, max(0.25, Double(interval) * 0.4))
        guard let table = ProcessTableCache.recentOrCapture(
            maxAge: maxAge,
            newerThanUptime: lastTableUptime,
            shouldContinue: { [weak self] in
                self?.shouldContinueCurrentRead ?? false
            }
        ) else {
            publish(nil)
            return
        }
        lastTableUptime = table.uptime
        let sampleTime = table.uptime
        var activeRates: [(key: ProcessRunKey, rate: IORate)] = []
        var seen = Set<ProcessRunKey>()
        seen.reserveCapacity(table.readableRUsageCount)

        for entry in table.entries where entry.hasRUsage {
            guard shouldContinueCurrentRead else { return }
            let key = entry.runKey
            seen.insert(key)
            if let rate = processes.sample(
                key: key,
                read: entry.diskReadBytes,
                write: entry.diskWriteBytes,
                time: sampleTime
            ), rate.read + rate.write > 0 {
                activeRates.append((key: key, rate: rate))
            }
        }
        processes.retain(seen)
        activeRates.sort { $0.rate.read + $0.rate.write > $1.rate.read + $1.rate.write }

        // Resolve full MonitoredProcessIdentity only for the top active I/O processes.
        var result: [ProcessDiskActivity] = []
        result.reserveCapacity(min(8, activeRates.count))
        for item in activeRates {
            guard shouldContinueCurrentRead else { return }
            if let identity = MonitoredProcessIdentity.read(pid: item.key.pid),
               identity.startSeconds == item.key.startSeconds,
               identity.startMicroseconds == item.key.startMicroseconds {
                result.append(.init(identity: identity, rate: item.rate))
                if result.count >= 8 { break }
            }
        }

        let deviceTime = ProcessInfo.processInfo.systemUptime
        publish(.init(
            sampledAt: Date(),
            devices: readDevices(time: deviceTime),
            processes: result,
            readableProcesses: seen.count,
            unavailableProcesses: table.unavailableRUsageCount
        ))
    }

    private static func physicalMediaName(_ driver: io_registry_entry_t) -> String? {
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        guard let protocolInfo = IORegistryEntrySearchCFProperty(driver, kIOServicePlane, "Protocol Characteristics" as CFString,
                kCFAllocatorDefault, options) as? [String: Any],
              let location = protocolInfo["Physical Interconnect Location"] as? String,
              location != "Virtual", protocolInfo["Physical Interconnect"] as? String != "Virtual Interface" else { return nil }
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(driver, kIOServicePlane, &children) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(children) }
        while case let child = IOIteratorNext(children), child != 0 {
            defer { IOObjectRelease(child) }
            guard IOObjectConformsTo(child, "IOMedia") != 0,
                  IORegistryEntryCreateCFProperty(child, "Whole" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool == true,
                  let bsd = IORegistryEntryCreateCFProperty(child, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String else { continue }
            var name = [CChar](repeating: 0, count: 128)
            IORegistryEntryGetName(child, &name)
            return "\(String(cString: name)) · \(bsd)"
        }
        return nil
    }

    private func readDevices(time: Double) -> [DeviceDiskActivity] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else {
            devices = .init(); return []
        }
        defer { IOObjectRelease(iterator) }
        var result: [DeviceDiskActivity] = []
        var seen = Set<UInt64>()
        var seenAll = Set<UInt64>()
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS else { continue }
            seenAll.insert(id)
            // Skip image-backed storage and empty readers. Cache driver -> whole IOMedia name by registry ID.
            let mediaName: String?
            if let cached = mediaNameCache[id] {
                mediaName = cached
            } else {
                let resolved = Self.physicalMediaName(service)
                mediaNameCache[id] = .some(resolved)
                mediaName = resolved
            }
            guard let mediaName,
                  let stats = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
                  let read = stats["Bytes (Read)"] as? NSNumber,
                  let write = stats["Bytes (Write)"] as? NSNumber else { continue }
            guard seen.insert(id).inserted else { continue }
            result.append(.init(id: id, name: mediaName,
                                rate: devices.sample(key: id, read: read.uint64Value, write: write.uint64Value, time: time)))
        }
        if mediaNameCache.count > seenAll.count + 8 {
            mediaNameCache = mediaNameCache.filter { seenAll.contains($0.key) }
        }
        devices.retain(seen)
        return result.sorted { $0.id < $1.id }
    }
}
