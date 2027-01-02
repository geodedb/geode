//! When the watchdog over all QUIC connections asks every read to stop
//! (`metricsLoop` in main.zig).

const std = @import("std");

/// Past the longest expected handler hop, and before the QUIC idle timeout.
const min_threshold_ns: u64 = 60 * std.time.ns_per_s;
/// While one stall lasts, the request is repeated this often.
const repeat_ns: u64 = 30 * std.time.ns_per_s;

pub const StallWatch = struct {
    threshold_ns: u64,
    /// How long no message had been read at the last request; 0 = none was
    /// made in this stall.
    requested_at_ns: u64 = 0,

    // CANARY: REQ=REQ-AUDIT-2026-12-22-STALL-SETTING; FEATURE="QUIC Abandoned Read Cancellation"; ASPECT=ProcessWideThresholdFollowsSetting; STATUS=TESTED; TEST=tests/test_sonny6466_abandoned_read_cancel.zig; OWNER=transport; UPDATED=2026-12-23
    /// `setting_ns` is GEODE_QUIC_STALL_CANCEL_MS. A longer one raises the
    /// threshold: a fixed 60 s stopped the reads it allows. A shorter one acts
    /// per connection (`connectionLevelStall`).
    pub fn init(setting_ns: u64) StallWatch {
        return .{ .threshold_ns = @max(min_threshold_ns, setting_ns) };
    }

    /// Whether to ask now, `idle_ns` after the last message was read on any
    /// connection, with `pending` stream handlers.
    pub fn due(self: *StallWatch, idle_ns: u64, pending: u32) bool {
        if (idle_ns < self.threshold_ns or pending == 0) {
            self.requested_at_ns = 0;
            return false;
        }
        if (self.requested_at_ns != 0 and idle_ns -| self.requested_at_ns < repeat_ns) return false;
        self.requested_at_ns = idle_ns;
        return true;
    }
};
