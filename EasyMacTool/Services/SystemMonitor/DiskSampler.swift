import Darwin
import Foundation
import IOKit

nonisolated final class DiskSampler: @unchecked Sendable {
    private struct RateSample {
        var readBytesPerSec: Double?
        var writeBytesPerSec: Double?
        var totalRead: UInt64?
        var totalWritten: UInt64?
    }

    private struct DiskMetadata {
        var bsdName: String?
        var wholeDisk: String?
        var fileSystem: String?
        var ioCounterIDs: [String] = []
        var totalBytes: UInt64?
        var freeBytes: UInt64?
        var usedBytes: UInt64?
        var isInternal: Bool?
        var isRemovable: Bool?
        var isEjectable: Bool?
    }

    private var previous: [String: (counters: DiskIOCounters, time: TimeInterval)] = [:]
    private var sessionTotals: [String: DiskIOCounters] = [:]
    private var metadataCache: [String: (metadata: DiskMetadata, updatedAt: TimeInterval)] = [:]
    private static let metadataRefreshInterval: TimeInterval = 30
    /// P2: 失败元数据（diskutil 未返回可用结果）的短重试 TTL——避免一次
    /// 瞬时失败被 30s 完整 TTL 缓存住，期间读写速率/容量一直显示未知。
    private static let failedMetadataRetryInterval: TimeInterval = 3
    private static let maxGap: TimeInterval = 15
    private static let diskutilTimeout: DispatchTimeInterval = .seconds(2)
    private static let diskutilTerminationGrace: DispatchTimeInterval = .milliseconds(250)

    func sample(now: TimeInterval, refreshMetadata: Bool = true) -> DiskReading {
        let counters = Self.readCounters()
        let volumes = Self.mountedVolumes()
        // APFS volumes commonly share one physical counter. Calculate a disk's
        // delta once per tick and reuse it for every volume backed by that disk.
        var ratesByDiskID: [String: RateSample] = [:]
        let devices = volumes.map { volume -> DiskDeviceReading in
            let metadata = metadata(for: volume, now: now, refresh: refreshMetadata)
            let wholeDisk = metadata.wholeDisk
            let counter = Self.bestCounter(from: metadata.ioCounterIDs, counters: counters)
            let diskID = counter?.id ?? wholeDisk ?? metadata.bsdName ?? volume.mountPath
            let rates: RateSample
            if let counter {
                if let cached = ratesByDiskID[diskID] {
                    rates = cached
                } else {
                    let measured = ratesAndTotals(for: diskID, counters: counter.counters, now: now)
                    let sample = RateSample(readBytesPerSec: measured.readBytesPerSec,
                                            writeBytesPerSec: measured.writeBytesPerSec,
                                            totalRead: measured.totalRead,
                                            totalWritten: measured.totalWritten)
                    ratesByDiskID[diskID] = sample
                    rates = sample
                }
            } else {
                // Missing registry statistics means unknown, not zero IO.
                rates = RateSample(readBytesPerSec: nil, writeBytesPerSec: nil,
                                   totalRead: nil, totalWritten: nil)
            }
            let isInternal = metadata.isInternal ?? volume.isInternal
            let isRemovable = metadata.isRemovable ?? volume.isRemovable
            let isEjectable = (metadata.isEjectable ?? volume.isEjectable) || (!isInternal && isRemovable)
            let capacity = Self.bestCapacity(volume: volume, metadata: metadata)
            return DiskDeviceReading(id: volume.mountPath,
                                     name: volume.name,
                                     mountPath: volume.mountPath,
                                     bsdName: metadata.bsdName,
                                     wholeDisk: wholeDisk,
                                     ioCounterID: counter?.id,
                                     fileSystem: metadata.fileSystem,
                                     totalBytes: capacity.total,
                                     freeBytes: capacity.free,
                                     usedBytes: capacity.used,
                                     isInternal: isInternal,
                                     isRemovable: isRemovable,
                                     isEjectable: isEjectable,
                                     readBytesPerSec: rates.readBytesPerSec,
                                     writeBytesPerSec: rates.writeBytesPerSec,
                                     totalReadBytes: rates.totalRead,
                                     totalWrittenBytes: rates.totalWritten)
        }
        pruneCaches(activeMountPaths: Set(volumes.map(\.mountPath)), devices: devices)
        return DiskReading(devices: devices.sorted(by: sortVolumes))
    }

    private func pruneCaches(activeMountPaths: Set<String>, devices: [DiskDeviceReading]) {
        metadataCache = metadataCache.filter { activeMountPaths.contains($0.key) }
        let activeDiskIDs = Set(devices.map {
            $0.ioCounterID ?? $0.wholeDisk ?? $0.bsdName ?? $0.mountPath
        })
        previous = previous.filter { activeDiskIDs.contains($0.key) }
        sessionTotals = sessionTotals.filter { activeDiskIDs.contains($0.key) }
    }

    private static func bestCounter(from ids: [String], counters: [String: DiskIOCounters])
        -> (id: String, counters: DiskIOCounters)? {
        for id in ids {
            if let value = counters[id] {
                return (id, value)
            }
        }
        return nil
    }

    private static func bestCapacity(volume: MountedVolume, metadata: DiskMetadata)
        -> (total: UInt64, free: UInt64, used: UInt64) {
        let total = volume.totalBytes > 0 ? volume.totalBytes : (metadata.totalBytes ?? 0)
        let free: UInt64
        if volume.freeBytes > 0 {
            free = volume.freeBytes
        } else if let metadataFree = metadata.freeBytes {
            free = metadataFree
        } else {
            free = 0
        }
        let clampedFree = min(free, total)
        return (total, clampedFree, total - clampedFree)
    }

    private func ratesAndTotals(for diskID: String, counters: DiskIOCounters, now: TimeInterval)
        -> (readBytesPerSec: Double?, writeBytesPerSec: Double?, totalRead: UInt64?, totalWritten: UInt64?) {
        defer { previous[diskID] = (counters, now) }
        var totals = sessionTotals[diskID] ?? DiskIOCounters()
        guard let prev = previous[diskID], now > prev.time, now - prev.time <= Self.maxGap else {
            sessionTotals[diskID] = totals
            return (nil, nil, totals.read, totals.written)
        }

        let speed = MetricFormat.diskSpeed(previous: prev.counters, current: counters, elapsed: now - prev.time)
        if counters.read >= prev.counters.read {
            totals.read += counters.read - prev.counters.read
        }
        if counters.written >= prev.counters.written {
            totals.written += counters.written - prev.counters.written
        }
        sessionTotals[diskID] = totals
        return (speed.read, speed.write, totals.read, totals.written)
    }

    private func metadata(for volume: MountedVolume, now: TimeInterval, refresh: Bool) -> DiskMetadata {
        if let cached = metadataCache[volume.mountPath] {
            // P2: 失败结果（bsdName 为 nil = diskutil 未返回可用元数据）按
            // 3s 短 TTL 重试；成功结果维持 30s 完整刷新间隔。
            let ttl = cached.metadata.bsdName == nil
                ? Self.failedMetadataRetryInterval
                : Self.metadataRefreshInterval
            if !refresh || now - cached.updatedAt < ttl {
                return cached.metadata
            }
        }
        let metadata = Self.diskutilInfo(for: volume.mountPath)
        metadataCache[volume.mountPath] = (metadata, now)
        return metadata
    }

    private func sortVolumes(_ lhs: DiskDeviceReading, _ rhs: DiskDeviceReading) -> Bool {
        if lhs.isInternal != rhs.isInternal { return lhs.isInternal && !rhs.isInternal }
        if lhs.mountPath == "/" { return true }
        if rhs.mountPath == "/" { return false }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    private struct MountedVolume {
        var name: String
        var mountPath: String
        var totalBytes: UInt64
        var freeBytes: UInt64
        var isInternal: Bool
        var isRemovable: Bool
        var isEjectable: Bool
        var bsdName: String?
        var fileSystemType: String?
    }

    private static func mountedVolumes() -> [MountedVolume] {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey,
            .volumeLocalizedNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
            .volumeIsLocalKey,
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                               options: [.skipHiddenVolumes]) else {
            return []
        }

        return urls.compactMap { url -> MountedVolume? in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsLocal != false,
                  let total = positiveUInt(values.volumeTotalCapacity),
                  total > 0 else { return nil }
            let free = positiveUInt(values.volumeAvailableCapacityForImportantUsage, requiringPositive: true)
                ?? positiveUInt(values.volumeAvailableCapacity, requiringPositive: true)
                ?? positiveUInt(values.volumeAvailableCapacityForImportantUsage)
                ?? positiveUInt(values.volumeAvailableCapacity)
                ?? 0
            let name = values.volumeLocalizedName ?? values.volumeName ?? url.lastPathComponent
            let identity = statfsIdentity(for: url.path)
            return MountedVolume(name: name.isEmpty ? url.path : name,
                                 mountPath: url.path,
                                 totalBytes: total,
                                 freeBytes: min(free, total),
                                 isInternal: values.volumeIsInternal ?? false,
                                 isRemovable: values.volumeIsRemovable ?? false,
                                 isEjectable: values.volumeIsEjectable ?? false,
                                 bsdName: identity.bsdName,
                                 fileSystemType: identity.fileSystemType)
        }
    }

    private static func statfsIdentity(for mountPath: String) -> (bsdName: String?, fileSystemType: String?) {
        var fs = statfs()
        guard statfs(mountPath, &fs) == 0 else { return (nil, nil) }
        let bsdName = withUnsafeBytes(of: fs.f_mntfromname) { rawBuffer -> String? in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: CChar.self) else {
                return nil
            }
            let value = String(cString: base)
            let trimmed = value.replacingOccurrences(of: "/dev/", with: "")
            return trimmed.hasPrefix("disk") ? trimmed : nil
        }
        let fileSystemType = withUnsafeBytes(of: fs.f_fstypename) { rawBuffer -> String? in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: CChar.self) else {
                return nil
            }
            let value = String(cString: base)
            return value.isEmpty ? nil : value
        }
        return (bsdName, fileSystemType)
    }

    private static func positiveUInt(_ value: Int64?) -> UInt64? {
        guard let value, value >= 0 else { return nil }
        return UInt64(value)
    }

    private static func positiveUInt(_ value: Int?) -> UInt64? {
        guard let value, value >= 0 else { return nil }
        return UInt64(value)
    }

    private static func positiveUInt(_ value: Int64?, requiringPositive: Bool) -> UInt64? {
        guard let result = positiveUInt(value), !requiringPositive || result > 0 else { return nil }
        return result
    }

    private static func positiveUInt(_ value: Int?, requiringPositive: Bool) -> UInt64? {
        guard let result = positiveUInt(value), !requiringPositive || result > 0 else { return nil }
        return result
    }

    private static func diskutilInfo(for mountPath: String) -> DiskMetadata {
        guard let info = runDiskutilInfo(mountPath) else { return DiskMetadata() }
        let bsdName = info["DeviceIdentifier"] as? String
        let parentWholeDisk = info["ParentWholeDisk"] as? String
        let physicalStore = (info["APFSPhysicalStores"] as? [[String: Any]])?.first?["APFSPhysicalStore"] as? String
        let wholeDisk = physicalWholeDisk(from: physicalStore)
            ?? physicalWholeDisk(from: parentWholeDisk)
            ?? physicalWholeDisk(from: bsdName)
        let total = uint(info["APFSContainerSize"]) ?? uint(info["TotalSize"])
        let free = uint(info["APFSContainerFree"]) ?? uint(info["FreeSpace"])
        let used = uint(info["CapacityInUse"])
            ?? total.flatMap { total in free.map { total >= $0 ? total - $0 : 0 } }
        let ioIDs = ioCounterIDs(bsdName: bsdName,
                                 parentWholeDisk: parentWholeDisk,
                                 physicalStore: physicalStore,
                                 isInternal: info["Internal"] as? Bool ?? false)
        return DiskMetadata(bsdName: bsdName,
                            wholeDisk: wholeDisk,
                            fileSystem: info["FilesystemType"] as? String,
                            ioCounterIDs: ioIDs,
                            totalBytes: total,
                            freeBytes: free,
                            usedBytes: used,
                            isInternal: info["Internal"] as? Bool,
                            isRemovable: (info["RemovableMediaOrExternalDevice"] as? Bool)
                                ?? (info["Removable"] as? Bool)
                                ?? (info["RemovableMedia"] as? Bool),
                            isEjectable: (info["Ejectable"] as? Bool)
                                ?? (info["EjectableOnly"] as? Bool))
    }

    private static func uint(_ value: Any?) -> UInt64? {
        switch value {
        case let value as Int: return value >= 0 ? UInt64(value) : nil
        case let value as NSNumber:
            let i64 = value.int64Value
            return i64 >= 0 ? UInt64(i64) : nil
        case let value as String: return UInt64(value)
        default: return nil
        }
    }

    private static func ioCounterIDs(bsdName: String?, parentWholeDisk: String?,
                                     physicalStore: String?, isInternal: Bool) -> [String] {
        let physicalWhole = physicalWholeDisk(from: physicalStore)
        let parentWhole = physicalWholeDisk(from: parentWholeDisk)
        let bsdWhole = physicalWholeDisk(from: bsdName)
        let raw = isInternal
            ? [physicalWhole, parentWhole, bsdWhole, bsdName]
            : [bsdName, parentWhole, physicalWhole, bsdWhole]
        var seen = Set<String>()
        return raw.compactMap { $0 }.filter { seen.insert($0).inserted }
    }

    private static func physicalWholeDisk(from identifier: String?) -> String? {
        guard let identifier, !identifier.isEmpty else { return nil }
        let trimmed = identifier.replacingOccurrences(of: "/dev/", with: "")
        guard trimmed.hasPrefix("disk") else { return nil }
        var index = trimmed.index(trimmed.startIndex, offsetBy: 4)
        let numberStart = index
        while index < trimmed.endIndex, trimmed[index].isNumber {
            index = trimmed.index(after: index)
        }
        guard index > numberStart else { return nil }
        return String(trimmed[..<index])
    }

    private static func runDiskutilInfo(_ mountPath: String) -> [String: Any]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["info", "-plist", mountPath]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        guard finished.wait(timeout: .now() + diskutilTimeout) == .success else {
            process.terminate()
            if finished.wait(timeout: .now() + diskutilTerminationGrace) == .timedOut {
                if process.isRunning {
                    Darwin.kill(process.processIdentifier, SIGKILL)
                }
                _ = finished.wait(timeout: .now() + diskutilTerminationGrace)
            }
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else { return nil }
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: &format),
              let dict = plist as? [String: Any] else { return nil }
        return dict
    }

    static func readCounters() -> [String: DiskIOCounters] {
        var counters = readBlockStorageCounters()
        for (key, value) in readMediaCounters() where counters[key] == nil {
            counters[key] = value
        }
        return counters
    }

    private static func readBlockStorageCounters() -> [String: DiskIOCounters] {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOBlockStorageDriver"),
                                           &iterator) == kIOReturnSuccess else { return [:] }
        defer { IOObjectRelease(iterator) }

        var result: [String: DiskIOCounters] = [:]
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let bsdName = wholeDiskBSDName(descendingFrom: service),
               let stats = property("Statistics", from: service) as? [String: Any] {
                guard let read = uint(stats["Bytes (Read)"]),
                      let written = uint(stats["Bytes (Write)"]) else {
                    IOObjectRelease(service)
                    service = IOIteratorNext(iterator)
                    continue
                }
                result[bsdName] = DiskIOCounters(read: read, written: written)
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return result
    }

    private static func readMediaCounters() -> [String: DiskIOCounters] {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOMedia"),
                                           &iterator) == kIOReturnSuccess else { return [:] }
        defer { IOObjectRelease(iterator) }

        var result: [String: DiskIOCounters] = [:]
        var media = IOIteratorNext(iterator)
        while media != 0 {
            if let bsdName = property("BSD Name", from: media) as? String,
               let stats = property("Statistics", from: media) as? [String: Any],
               let counters = counters(from: stats) {
                result[bsdName] = counters
            }
            IOObjectRelease(media)
            media = IOIteratorNext(iterator)
        }
        return result
    }

    private static func counters(from stats: [String: Any]) -> DiskIOCounters? {
        let read = uint(stats["Bytes (Read)"])
            ?? uint(stats["Bytes read from block device"])
            ?? uint(stats["Bytes read by user"])
        let written = uint(stats["Bytes (Write)"])
            ?? uint(stats["Bytes written to block device"])
            ?? uint(stats["Bytes written by user"])
        guard let read, let written else { return nil }
        return DiskIOCounters(read: read, written: written)
    }

    private static func wholeDiskBSDName(descendingFrom entry: io_registry_entry_t) -> String? {
        if let whole = property("Whole", from: entry) as? Bool,
           whole,
           let name = property("BSD Name", from: entry) as? String {
            return name
        }

        var iterator = io_iterator_t()
        guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &iterator) == kIOReturnSuccess else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var child = IOIteratorNext(iterator)
        while child != 0 {
            if let name = wholeDiskBSDName(descendingFrom: child) {
                IOObjectRelease(child)
                return name
            }
            IOObjectRelease(child)
            child = IOIteratorNext(iterator)
        }
        return nil
    }

    private static func property(_ key: String, from entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
    }
}
