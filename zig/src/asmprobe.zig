// Probe: assemble a snippet and print the machine code, so encodings can be
// compared against GNU as without going through the whole C pipeline.
//   zig run src/asmprobe.zig -- "movsxd rax, edx"
const std = @import("std");
const asmz = @import("asmz.zig");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try buf.appendSlice(arena, ".intel_syntax noprefix\n.text\nprobe:\n");
    for (args[1..]) |a| {
        try buf.appendSlice(arena, "  ");
        try buf.appendSlice(arena, a);
        try buf.appendSlice(arena, "\n");
    }

    var a = asmz.Asm.init(arena);
    if (!a.assemble("probe", buf.items)) {
        std.debug.print("asm error line {d}: {s}\n", .{ a.err_line, a.err_msg });
        std.process.exit(1);
    }
    var out_buf: [4096]u8 = undefined;
    var n: usize = 0;
    for (a.obj.text[0..a.obj.ntext]) |b| {
        const s = try std.fmt.bufPrint(out_buf[n..], "{X:0>2} ", .{b});
        n += s.len;
    }
    out_buf[n] = '\n';
    n += 1;
    Io.File.stdout().writeStreamingAll(io, out_buf[0..n]) catch {};
}
