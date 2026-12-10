#if os(macOS)
  import Foundation

  /// One unprivileged telemetry sample collected during an active APFS shrink
  /// (zero `diskutil` calls, zero process-termination capability).
  public struct ResizeStallSample: Equatable, Sendable {
    public let timestamp: Date
    /// False when `/bin/ps` failed or produced unreadable output; process absence
    /// must never be inferred from a failed probe.
    public let processProbeSucceeded: Bool
    public let diskutilPID: Int32?
    public let diskutilStartTime: Date?
    public let storagekitdPID: Int32?
    public let storagekitdStartTime: Date?
    /// Cumulative bytes read + written reported by IOKit `IOBlockStorageDriver`.
    public let ioTotalBytes: UInt64?
    /// `statvfs("/System/Volumes/Data")` `f_blocks * f_frsize`.
    public let volumeTotalBytes: UInt64?
    /// Backing GPT physical store `IOMedia` `"Size"` in bytes (zero `diskutil`
    /// calls). Used to confirm `P > target + tolerance` (strictly partial-partition
    /// resize whose GPT partition map has not updated to `target`, excluding full-
    /// partition/free-space grows and already-finished shrinks even on relaunch).
    public let physicalStoreBytes: UInt64?
    /// Planned (or relaunch `diskutil` argv) target macOS container size in bytes.
    public let targetContainerBytes: UInt64?

    public init(
      timestamp: Date,
      processProbeSucceeded: Bool = true,
      diskutilPID: Int32? = nil,
      diskutilStartTime: Date? = nil,
      storagekitdPID: Int32? = nil,
      storagekitdStartTime: Date? = nil,
      ioTotalBytes: UInt64? = nil,
      volumeTotalBytes: UInt64? = nil,
      physicalStoreBytes: UInt64? = nil,
      targetContainerBytes: UInt64? = nil
    ) {
      self.timestamp = timestamp
      self.processProbeSucceeded = processProbeSucceeded
      self.diskutilPID = diskutilPID
      self.diskutilStartTime = diskutilStartTime
      self.storagekitdPID = storagekitdPID
      self.storagekitdStartTime = storagekitdStartTime
      self.ioTotalBytes = ioTotalBytes
      self.volumeTotalBytes = volumeTotalBytes
      self.physicalStoreBytes = physicalStoreBytes
      self.targetContainerBytes = targetContainerBytes
    }
  }

  /// Advisory-only classification of an in-progress APFS container shrink.
  /// Never triggers automatic signals or process termination (`INV-7`).
  public enum ResizeStallState: Equatable, Sendable {
    case active(throughputBytesPerSecond: Double?)
    case likelyStalled(idleDuration: TimeInterval)
  }

  /// Pure state machine classifying whether a long APFS shrink is still working
  /// or has likely hit the `#196` `storagekitd` idle-exit stall after eviction.
  ///
  /// Requires ALL THREE independent signals simultaneously before surfacing
  /// `.likelyStalled`:
  /// 1. `storagekitd` loss or respawn (anchor PID observed during resize died or
  ///    changed in `.live` mode; or absent / started >= 5 min after `diskutil` in
  ///    `.relaunch` mode).
  /// 2. `statvfs` total container bytes reached the planned/argv target within
  ///    alignment tolerance (proving APFS eviction already committed).
  /// 3. `IOBlockStorageDriver` throughput stayed `<= 1 MB/s` continuously for
  ///    at least 5 minutes across periodic samples (gaps `> maximumSampleGap`
  ///    reset the sustained-idle clock so sleep or clock jumps never trigger it).
  public struct ResizeStallDetector: Equatable, Sendable {
    public enum Mode: Equatable, Sendable {
      /// Observing from the start of an active resize on the install screen.
      case live
      /// Attached mid-resize after app relaunch without an earlier anchor PID.
      case relaunch
    }

    public static let defaultIdleThroughputThresholdBytesPerSecond: Double = 1_000_000
    public static let defaultSustainedIdleDuration: TimeInterval = 5 * 60
    public static let defaultRelaunchRespawnMinimumDelay: TimeInterval = 5 * 60
    /// Maximum wall-clock gap between consecutive samples that counts as
    /// continuous observation (polling interval is 5s). Larger gaps (sleep,
    /// clock jumps, or polling interruptions) reset the sustained-idle timer.
    public static let defaultMaximumSampleGap: TimeInterval = 60
    /// `TKT-002` empirically confirmed `statvfs == CapacityCeiling` with 0-byte
    /// delta; 16 MiB accommodates APFS shrink-delta alignment rounding.
    public static let defaultTargetAlignmentToleranceBytes: UInt64 = 16 * 1_048_576

    public let mode: Mode
    public let idleThroughputThresholdBytesPerSecond: Double
    public let sustainedIdleDuration: TimeInterval
    public let relaunchRespawnMinimumDelay: TimeInterval
    public let targetAlignmentToleranceBytes: UInt64
    public let maximumSampleGap: TimeInterval

    public private(set) var trackedDiskutilPID: Int32?
    public private(set) var trackedDiskutilStartTime: Date?
    public private(set) var anchorStoragekitdPID: Int32?
    public private(set) var anchorStoragekitdLostOrReplaced = false
    public private(set) var initialVolumeTotalBytes: UInt64?
    private var lastIOBytes: UInt64?
    private var lastIOTimestamp: Date?
    private var idleSince: Date?

    public init(
      mode: Mode = .live,
      idleThroughputThresholdBytesPerSecond: Double =
        ResizeStallDetector.defaultIdleThroughputThresholdBytesPerSecond,
      sustainedIdleDuration: TimeInterval = ResizeStallDetector.defaultSustainedIdleDuration,
      relaunchRespawnMinimumDelay: TimeInterval =
        ResizeStallDetector.defaultRelaunchRespawnMinimumDelay,
      targetAlignmentToleranceBytes: UInt64 =
        ResizeStallDetector.defaultTargetAlignmentToleranceBytes,
      maximumSampleGap: TimeInterval = ResizeStallDetector.defaultMaximumSampleGap
    ) {
      self.mode = mode
      self.idleThroughputThresholdBytesPerSecond = idleThroughputThresholdBytesPerSecond
      self.sustainedIdleDuration = sustainedIdleDuration
      self.relaunchRespawnMinimumDelay = relaunchRespawnMinimumDelay
      self.targetAlignmentToleranceBytes = targetAlignmentToleranceBytes
      self.maximumSampleGap = maximumSampleGap
    }

    public mutating func reset() {
      resetProcessTracking()
    }

    public mutating func ingest(_ sample: ResizeStallSample) -> ResizeStallState {
      // Never infer process exit or storagekitd absence from a failed `ps` probe,
      // and never advance sustained-idle time across unverified process states.
      guard sample.processProbeSucceeded else {
        idleSince = nil
        lastIOBytes = nil
        lastIOTimestamp = nil
        return .active(throughputBytesPerSecond: nil)
      }

      // Both live and relaunch modes require a currently running `diskutil`
      // resize process. Resetting whenever no resize PID is present ensures
      // sustained-idle time can never accumulate before `diskutil` launches
      // and clears any stall advisory immediately once the resize exits.
      guard let pid = sample.diskutilPID else {
        resetProcessTracking()
        return .active(throughputBytesPerSecond: nil)
      }

      // Re-anchor cleanly if a new diskutil resize process PID appears.
      if let tracked = trackedDiskutilPID, tracked != pid {
        resetProcessTracking()
      }
      trackedDiskutilPID = pid
      if let start = sample.diskutilStartTime {
        trackedDiskutilStartTime = start
      }
      if initialVolumeTotalBytes == nil, let volumeBytes = sample.volumeTotalBytes {
        initialVolumeTotalBytes = volumeBytes
      }

      let throughput = updateThroughput(
        currentBytes: sample.ioTotalBytes,
        at: sample.timestamp
      )

      // Condition 1: track storagekitd anchor PID loss / respawn.
      if let skdPID = sample.storagekitdPID {
        if let anchor = anchorStoragekitdPID {
          if skdPID != anchor {
            anchorStoragekitdLostOrReplaced = true
          }
        } else {
          anchorStoragekitdPID = skdPID
        }
      } else if anchorStoragekitdPID != nil {
        anchorStoragekitdLostOrReplaced = true
      }

      let condition1StoragekitdLostOrRespawned: Bool
      switch mode {
      case .live:
        // Live mode strictly requires observing an anchor storagekitd PID during
        // this resize and later observing that anchor exit or be replaced.
        condition1StoragekitdLostOrRespawned = anchorStoragekitdLostOrReplaced
      case .relaunch:
        if sample.storagekitdPID == nil {
          condition1StoragekitdLostOrRespawned = true
        } else if anchorStoragekitdLostOrReplaced {
          condition1StoragekitdLostOrRespawned = true
        } else if let diskStart = sample.diskutilStartTime ?? trackedDiskutilStartTime,
          let skdStart = sample.storagekitdStartTime
        {
          condition1StoragekitdLostOrRespawned =
            skdStart.timeIntervalSince(diskStart) >= relaunchRespawnMinimumDelay
        } else {
          condition1StoragekitdLostOrRespawned = false
        }
      }

      // Condition 2: statvfs total bytes reached the target size without
      // growing upward while observed (`initialVolume >= target`, `volume >= target`,
      // `volume <= initialVolume`, `volume - target <= 16 MiB`), AND the backing
      // GPT physical store is still strictly larger than `target + 16 MiB`.
      // This excludes all grows observed below target, all grows to full
      // partition or trailing free space (`target >= P - 16 MiB`), already-
      // finished partition shrinks (`P == target`), and missing store sizes.
      // If a mid-resize relaunch observes a partial-partition resize already at
      // `target < P - 16 MiB` alongside lost `storagekitd` and 5 minutes of
      // `<= 1 MB/s` I/O, surfacing the restart advisory is intentional:
      // restarting cleanly and reopening Remove Omarchy either records and
      // reclaims trapped space (for an interrupted install) or surfaces the
      // preserved unfinished-removal record for review (for an interrupted
      // Step 1 repair).
      let condition2TargetReached: Bool
      if let volumeBytes = sample.volumeTotalBytes,
        let initialVolume = initialVolumeTotalBytes,
        let storeBytes = sample.physicalStoreBytes,
        let targetBytes = sample.targetContainerBytes,
        targetBytes > 0
      {
        condition2TargetReached =
          storeBytes > targetBytes
          && (storeBytes - targetBytes) > targetAlignmentToleranceBytes
          && initialVolume >= targetBytes
          && volumeBytes >= targetBytes
          && volumeBytes <= initialVolume
          && (volumeBytes - targetBytes) <= targetAlignmentToleranceBytes
      } else {
        condition2TargetReached = false
      }

      // Condition 3: sustained IOBlockStorageDriver throughput <= 1 MB/s for >= 5 minutes.
      guard let idleSince else {
        return .active(throughputBytesPerSecond: throughput)
      }
      let idleDuration = max(0, sample.timestamp.timeIntervalSince(idleSince))
      if condition1StoragekitdLostOrRespawned,
        condition2TargetReached,
        idleDuration >= sustainedIdleDuration
      {
        return .likelyStalled(idleDuration: idleDuration)
      }
      return .active(throughputBytesPerSecond: throughput)
    }

    private mutating func updateThroughput(currentBytes: UInt64?, at timestamp: Date) -> Double? {
      guard let currentBytes else {
        idleSince = nil
        lastIOBytes = nil
        lastIOTimestamp = nil
        return nil
      }
      guard let previousBytes = lastIOBytes, let previousTimestamp = lastIOTimestamp else {
        lastIOBytes = currentBytes
        lastIOTimestamp = timestamp
        idleSince = nil
        return nil
      }
      let dt = timestamp.timeIntervalSince(previousTimestamp)
      guard dt > 0 else {
        if dt < 0 {
          idleSince = nil
          lastIOBytes = currentBytes
          lastIOTimestamp = timestamp
        }
        return nil
      }
      lastIOBytes = currentBytes
      lastIOTimestamp = timestamp

      // Large sampling gap (sleep, wall-clock jump, or stalled polling) cannot
      // prove continuous idle activity across the unobserved interval.
      guard dt <= maximumSampleGap else {
        idleSince = nil
        return nil
      }

      // Counter wrap or driver reset: treat conservatively as disk activity.
      guard currentBytes >= previousBytes else {
        idleSince = nil
        return nil
      }
      let deltaBytes = currentBytes - previousBytes
      let throughput = Double(deltaBytes) / dt
      if throughput > idleThroughputThresholdBytesPerSecond {
        idleSince = nil
      } else if idleSince == nil {
        idleSince = previousTimestamp
      }
      return throughput
    }

    private mutating func resetProcessTracking() {
      trackedDiskutilPID = nil
      trackedDiskutilStartTime = nil
      anchorStoragekitdPID = nil
      anchorStoragekitdLostOrReplaced = false
      initialVolumeTotalBytes = nil
      lastIOBytes = nil
      lastIOTimestamp = nil
      idleSince = nil
    }
  }
#endif
