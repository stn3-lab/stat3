import Darwin
import Foundation
import Stat3Model

/// Process readings from `libproc`: `proc_listallpids` + `proc_pid_rusage` + `proc_pidpath`/`proc_name`.
///
/// Unprivileged, so only readable processes appear — our own processes and whatever the kernel
/// allows. Anything unreadable is skipped rather than shown as zero.
public actor ProcessSampler {
    struct Previous: Sendable {
        var cpuTime, diskRead, diskWritten: UInt64
        var at: TimeInterval, startTime: UInt64 = 0, name: String? = nil
    }

    /// `rusage_info_v4` CPU times are Mach absolute ticks, not nanoseconds; read the host timebase once.
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        return mach_timebase_info(&info) == KERN_SUCCESS && info.denom > 0 ? info : mach_timebase_info_data_t(numer: 0, denom: 0)
    }()

    private static let maxPidBufferCount = 65_536
    private var previous: [Int32: Previous] = [:], nextPrevious: [Int32: Previous] = [:]
    private var pidBuffer = [pid_t](repeating: 0, count: 4_096), nameBuffer = [CChar](repeating: 0, count: 256)
    private var pathBuffer = [CChar](repeating: 0, count: ProcessPaths.maxExecutablePathBytes)
    private var seenPids: Set<pid_t> = [], scratchEntries: [Entry] = []
    private var spawnCandidates: [(index: Int, reading: Reading)] = []
    private var lastSampleAt: TimeInterval?, lastSamples: [ProcessSample]?
    private let maximumGap: TimeInterval = 10, minimumInterval: TimeInterval = 0.10
    private let uptime: @Sendable () -> TimeInterval, machNow: @Sendable () -> UInt64
    private let resolveName: (@Sendable (Int32) -> String?)?

    public init() { self.init(uptime: { ProcessInfo.processInfo.systemUptime }) }

    init(
        uptime: @escaping @Sendable () -> TimeInterval,
        machNow: @escaping @Sendable () -> UInt64 = { mach_absolute_time() },
        resolveName: (@Sendable (Int32) -> String?)? = nil
    ) {
        (self.uptime, self.machNow, self.resolveName) = (uptime, machNow, resolveName)
    }

    /// Drops cached per-PID baselines so the next sample re-baselines instead of computing a diluted rate across sleep/pause.
    public func resetBaselines() {
        previous.removeAll(keepingCapacity: true)
        nextPrevious.removeAll(keepingCapacity: true)
        (lastSampleAt, lastSamples) = (nil, nil)
    }

    struct Entry: Sendable { var pid: Int32, name: String, reading: Reading }

    public func sample(now: TimeInterval? = nil) -> [ProcessSample]? {
        let timestamp = now ?? uptime()
        if shouldCoalesce(at: timestamp) { return lastSamples }
        guard let pidCount = readAllPids() else { return nil }

        scratchEntries.removeAll(keepingCapacity: true)
        seenPids.removeAll(keepingCapacity: true)
        if scratchEntries.capacity < pidCount { scratchEntries.reserveCapacity(pidCount) }
        if seenPids.capacity < pidCount { seenPids.reserveCapacity(pidCount) }
        for index in 0..<pidCount {
            let pid = pidBuffer[index]
            guard pid > 0, seenPids.insert(pid).inserted, let reading = reading(pid: pid) else { continue }
            scratchEntries.append(Entry(pid: pid, name: name(of: pid, startTime: reading.startTime), reading: reading))
        }
        defer { scratchEntries.removeAll(keepingCapacity: true) }
        return sample(now: timestamp, entries: scratchEntries)
    }

    private func readAllPids() -> Int? {
        while true {
            let capacity = pidBuffer.count * MemoryLayout<pid_t>.size
            let count = pidBuffer.withUnsafeMutableBufferPointer { proc_listallpids($0.baseAddress, Int32(capacity)) }
            guard count > 0 else { return nil }
            let pidCount = Int(count)
            if pidCount >= pidBuffer.count, pidBuffer.count < Self.maxPidBufferCount {
                pidBuffer = [pid_t](repeating: 0, count: min(pidBuffer.count * 2, Self.maxPidBufferCount))
                continue
            }
            return min(pidCount, pidBuffer.count)
        }
    }

    private func shouldCoalesce(at now: TimeInterval) -> Bool {
        guard let lastSampleAt else { return false }
        let elapsed = now - lastSampleAt
        return elapsed.isFinite && elapsed >= 0 && elapsed < minimumInterval
    }

    func sample(entries: [Entry]) -> [ProcessSample]? { sample(now: uptime(), entries: entries) }

    func sample(now: TimeInterval, entries: [Entry]) -> [ProcessSample]? {
        if shouldCoalesce(at: now) { return lastSamples }
        nextPrevious.removeAll(keepingCapacity: true)
        if nextPrevious.capacity < entries.count { nextPrevious.reserveCapacity(entries.count) }
        spawnCandidates.removeAll(keepingCapacity: true)
        var samples: [ProcessSample] = []
        samples.reserveCapacity(entries.count)
        var hadBaseline = false

        for entry in entries where entry.pid > 0 {
            let (pid, reading) = (entry.pid, entry.reading)
            guard nextPrevious[pid] == nil else { continue }
            nextPrevious[pid] = Previous(
                cpuTime: reading.cpuTime, diskRead: reading.diskRead, diskWritten: reading.diskWritten,
                at: now, startTime: reading.startTime, name: Self.cacheableName(entry.name, pid: pid, startTime: reading.startTime)
            )
            let prev = previous[pid]
            let rates = prev.flatMap { Self.computeRates(previous: $0, current: reading, now: now, maximumGap: maximumGap) }
            if rates != nil { hadBaseline = true }
            if rates == nil, prev.map({ Self.isPIDReused(previous: $0, current: reading) }) ?? true, reading.startTime > 0 {
                spawnCandidates.append((samples.count, reading))
            }
            samples.append(Self.makeSample(pid: pid, name: entry.name, memory: reading.memory, rates: rates))
        }

        if hadBaseline, !spawnCandidates.isEmpty {
            let nowTicks = machNow()
            for (index, reading) in spawnCandidates {
                guard let rates = Self.computeSpawnRates(current: reading, nowTicks: nowTicks, maximumGap: maximumGap) else { continue }
                let existing = samples[index]
                samples[index] = Self.makeSample(pid: existing.pid, name: existing.name, memory: existing.memoryBytes, rates: rates)
            }
        }
        swap(&previous, &nextPrevious)
        nextPrevious.removeAll(keepingCapacity: true)
        (lastSampleAt, lastSamples) = (now, hadBaseline ? samples : nil)
        return lastSamples
    }

    private static func makeSample(pid: Int32, name: String, memory: UInt64, rates: (cpuFraction: Double, readRate: Double?, writeRate: Double?)?) -> ProcessSample {
        ProcessSample(pid: pid, name: name, cpuFraction: rates?.cpuFraction ?? 0, memoryBytes: memory, diskReadBytesPerSecond: rates?.readRate, diskWrittenBytesPerSecond: rates?.writeRate)
    }
    private static func isPIDReused(previous: Previous, current: Reading) -> Bool { previous.startTime != 0 && current.startTime != 0 && previous.startTime != current.startTime }

    /// Computes CPU and disk rates from a prior reading of the same PID, returning `nil` on invalid intervals or PID reuse.
    static func computeRates(previous: Previous, current: Reading, now: TimeInterval, maximumGap: TimeInterval = 10) -> (cpuFraction: Double, readRate: Double?, writeRate: Double?)? {
        let elapsed = now - previous.at
        guard elapsed.isFinite, elapsed > 0, elapsed <= maximumGap, !isPIDReused(previous: previous, current: current), current.cpuTime >= previous.cpuTime else { return nil }
        return makeRates(cpuTicks: current.cpuTime - previous.cpuTime, prevRead: previous.diskRead, read: current.diskRead, prevWritten: previous.diskWritten, written: current.diskWritten, elapsed: elapsed)
    }

    /// Initial CPU and disk rates for a newly-spawned process from cumulative usage divided by `max(0.05, age)`.
    static func computeSpawnRates(current: Reading, nowTicks: UInt64, maximumGap: TimeInterval = 10) -> (cpuFraction: Double, readRate: Double?, writeRate: Double?)? {
        guard current.startTime > 0, nowTicks > current.startTime,
              let age = seconds(fromMachTicks: nowTicks - current.startTime), age.isFinite, age >= 0, age <= maximumGap else { return nil }
        return makeRates(cpuTicks: current.cpuTime, prevRead: 0, read: current.diskRead, prevWritten: 0, written: current.diskWritten, elapsed: max(0.05, age))
    }

    private static func makeRates(
        cpuTicks: UInt64, prevRead: UInt64, read: UInt64, prevWritten: UInt64, written: UInt64, elapsed: TimeInterval
    ) -> (cpuFraction: Double, readRate: Double?, writeRate: Double?)? {
        guard let cpuSeconds = seconds(fromMachTicks: cpuTicks) else { return nil }
        let cpuFraction = cpuSeconds / elapsed
        guard cpuFraction.isFinite, cpuFraction >= 0 else { return nil }
        return (cpuFraction, RateCounter.rate(from: prevRead, to: read, interval: elapsed), RateCounter.rate(from: prevWritten, to: written, interval: elapsed))
    }

    struct Reading: Sendable {
        var cpuTime, diskRead, diskWritten, memory: UInt64
        var startTime: UInt64 = 0
    }

    private func reading(pid: Int32) -> Reading? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, Int32(RUSAGE_INFO_V4), $0) }
        }
        guard result == 0 else { return nil }
        return Reading(
            cpuTime: info.ri_user_time &+ info.ri_system_time, diskRead: info.ri_diskio_bytesread,
            diskWritten: info.ri_diskio_byteswritten, memory: info.ri_phys_footprint, startTime: info.ri_proc_start_abstime
        )
    }

    static func fallbackName(for pid: Int32) -> String { "pid \(pid)" }

    private static func cacheableName(_ name: String, pid: Int32, startTime: UInt64) -> String? {
        startTime != 0 && !name.isEmpty && name != fallbackName(for: pid) ? name : nil
    }

    func name(of pid: Int32, startTime: UInt64) -> String {
        if startTime != 0, let prev = previous[pid], prev.startTime == startTime, let cached = prev.name, !cached.isEmpty { return cached }
        if let resolveName { return resolveName(pid).flatMap { $0.isEmpty ? nil : $0 } ?? Self.fallbackName(for: pid) }
        return ProcessPaths.executableName(pid: pid, buffer: &pathBuffer) ?? procName(of: pid) ?? Self.fallbackName(for: pid)
    }

    private func procName(of pid: Int32) -> String? {
        nameBuffer[0] = 0
        let length = nameBuffer.withUnsafeMutableBufferPointer { proc_name(pid, $0.baseAddress, UInt32($0.count)) }
        guard length > 0 else { return nil }
        nameBuffer[min(Int(length), nameBuffer.count - 1)] = 0
        let name = String(cBuffer: nameBuffer)
        return name.isEmpty ? nil : name
    }

    /// Mach absolute ticks → seconds, or `nil` when the Mach timebase denominator is invalid.
    static func seconds(
        fromMachTicks ticks: UInt64,
        timebase: mach_timebase_info_data_t = ProcessSampler.timebase
    ) -> Double? {
        guard timebase.denom > 0 else { return nil }
        let seconds = Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
        return seconds.isFinite ? seconds : nil
    }
}

/// The path of a process' executable, from `proc_pidpath` (unprivileged).
public enum ProcessPaths {
    /// Matches Darwin's `PROC_PIDPATHINFO_MAXSIZE` (`4 * MAXPATHLEN`, not imported by Swift).
    static let maxExecutablePathBytes = 4 * Int(MAXPATHLEN)

    /// The absolute executable path, or `nil` when the process is gone or belongs to another user.
    public static func executablePath(pid: Int32) -> String? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: maxExecutablePathBytes) { buffer in
            guard let base = buffer.baseAddress else { return nil }
            base[0] = 0
            let length = proc_pidpath(pid, base, UInt32(buffer.count))
            guard length > 0 else { return nil }
            let path = String(decoding: UnsafeRawBufferPointer(buffer).prefix(min(Int(length), buffer.count)).prefix { $0 != 0 }, as: UTF8.self)
            return path.isEmpty ? nil : path
        }
    }

    /// Reads the executable basename into a reusable caller buffer without allocating the full path string.
    static func executableName(pid: Int32, buffer: inout [CChar]) -> String? {
        buffer[0] = 0
        let length = buffer.withUnsafeMutableBufferPointer { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        guard length > 0 else { return nil }
        return buffer.withUnsafeBytes { raw in
            let valid = raw.prefix(min(Int(length), raw.count))
            var end = valid.firstIndex(of: 0) ?? valid.count
            while end > 0 && valid[end - 1] == UInt8(ascii: "/") { end -= 1 }
            guard end > 0 else { return nil }
            var start = end
            while start > 0 && valid[start - 1] != UInt8(ascii: "/") { start -= 1 }
            guard start < end else { return nil }
            return String(decoding: valid[start..<end], as: UTF8.self)
        }
    }

    /// The untruncated executable basename from a path, or `nil` when empty or root-only.
    public static func executableName(fromPath path: String?) -> String? {
        guard let path else { return nil }
        var trimmed = path[...]
        while trimmed.last == "/" { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }
        let base = trimmed.lastIndex(of: "/").map { trimmed[trimmed.index(after: $0)...] } ?? trimmed
        return base.isEmpty ? nil : String(base)
    }
}
