const std = @import("std");

pub const c = @cImport({
    @cInclude("JavaScriptCore/JavaScript.h");
});
