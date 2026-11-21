const c = @import("c");

fn read(clock: c.clockid_t) i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(clock, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

// Wall time in ms since the epoch, as JS Date.now() gave the protocol.
pub fn wallMs() i64 {
    return read(c.CLOCK_REALTIME);
}

pub fn monoMs() i64 {
    return read(c.CLOCK_MONOTONIC);
}
