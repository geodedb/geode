//! The application-security fuzz library (see fuzz/README.md).
pub const payloads = @import("payloads.zig");
pub const driver = @import("driver.zig");
pub const Source = driver.Source;
pub const run = driver.run;

test {
    _ = payloads;
    _ = driver;
}
