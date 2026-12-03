const app = @import("metawork_app");

pub const std_options = app.log_options;
pub const panic = app.panic;
pub const debug = app.debug;

pub fn main(init: @import("std").process.Init) !void {
    return app.run(init);
}

test {
    _ = app;
}
