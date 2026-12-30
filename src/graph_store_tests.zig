//! The graph store's inline tests and the RLS bridge share the same Zig types.
//! The bridge uses the same two exports as it does in the engine library.
pub const graph_store = @import("graph_store.zig");
pub const value_types = @import("value_types.zig");

test {
    _ = graph_store;
}
