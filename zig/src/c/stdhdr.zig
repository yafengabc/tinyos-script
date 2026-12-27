//! Built-in virtual C standard headers. Functions are implemented natively by
//! the compiler backends (or inline IR), so headers only provide guards, macros
//! and typedefs (no function prototypes that would trigger "missing definition").

const std = @import("std");

pub const Entry = struct {
    name: []const u8,
    text: []const u8,
};

const size_null_guard =
    \\#ifndef __ZSC_SIZE_T_DEFINED
    \\#define __ZSC_SIZE_T_DEFINED
    \\typedef unsigned long long size_t;
    \\#endif
    \\#ifndef NULL
    \\#define NULL ((void *)0)
    \\#endif
    \\
;

pub const headers = [_]Entry{
    .{
        .name = "stddef.h",
        .text = "#ifndef __ZSC_STDDEF_H\n#define __ZSC_STDDEF_H\n" ++
            "#ifndef __ZSC_SIZE_T_DEFINED\n#define __ZSC_SIZE_T_DEFINED\ntypedef unsigned long long size_t;\n#endif\n" ++
            "#ifndef __ZSC_PTRDIFF_T_DEFINED\n#define __ZSC_PTRDIFF_T_DEFINED\ntypedef long long ptrdiff_t;\n#endif\n" ++
            "#ifndef NULL\n#define NULL ((void *)0)\n#endif\n#endif\n",
    },
    .{
        .name = "stdio.h",
        .text = "#ifndef __ZSC_STDIO_H\n#define __ZSC_STDIO_H\n" ++ size_null_guard ++
            "#ifndef __ZSC_PTRDIFF_T_DEFINED\n#define __ZSC_PTRDIFF_T_DEFINED\ntypedef long long ptrdiff_t;\n#endif\n" ++
            "#ifndef EOF\n#define EOF (-1)\n#endif\n" ++
            "#ifndef __ZSC_FILE_DEFINED\n#define __ZSC_FILE_DEFINED\ntypedef struct { int __zsc_file_opaque; } FILE;\n#endif\n" ++
            "#define BUFSIZ 512\n#define SEEK_SET 0\n#define SEEK_CUR 1\n#define SEEK_END 2\n#endif\n",
    },
    .{
        .name = "string.h",
        .text = "#ifndef __ZSC_STRING_H\n#define __ZSC_STRING_H\n" ++ size_null_guard ++ "#endif\n",
    },
    .{
        .name = "stdlib.h",
        .text = "#ifndef __ZSC_STDLIB_H\n#define __ZSC_STDLIB_H\n" ++ size_null_guard ++
            "typedef struct { int quot; int rem; } div_t;\ntypedef struct { long quot; long rem; } ldiv_t;\n" ++
            "#define EXIT_SUCCESS 0\n#define EXIT_FAILURE 1\n#ifndef RAND_MAX\n#define RAND_MAX 32767\n#endif\n#endif\n",
    },
    .{
        .name = "ctype.h",
        .text = "#ifndef __ZSC_CTYPE_H\n#define __ZSC_CTYPE_H\n#endif\n",
    },
    .{
        .name = "stdarg.h",
        .text = "#ifndef __ZSC_STDARG_H\n#define __ZSC_STDARG_H\n#endif\n",
    },
    .{
        .name = "math.h",
        .text = "#ifndef __ZSC_MATH_H\n#define __ZSC_MATH_H\n#endif\n",
    },
    .{
        .name = "limits.h",
        .text = "#ifndef __ZSC_LIMITS_H\n#define __ZSC_LIMITS_H\n" ++
            "#define CHAR_BIT 8\n#define SCHAR_MIN (-128)\n#define SCHAR_MAX 127\n#define UCHAR_MAX 255\n" ++
            "#define CHAR_MIN (-128)\n#define CHAR_MAX 127\n" ++
            "#define SHRT_MIN (-32768)\n#define SHRT_MAX 32767\n#define USHRT_MAX 65535\n" ++
            "#define INT_MIN (-2147483647 - 1)\n#define INT_MAX 2147483647\n#define UINT_MAX 4294967295U\n" ++
            "#define LONG_MIN (-2147483647L - 1L)\n#define LONG_MAX 2147483647L\n#define ULONG_MAX 4294967295UL\n#endif\n",
    },
    .{
        .name = "float.h",
        .text = "#ifndef __ZSC_FLOAT_H\n#define __ZSC_FLOAT_H\n" ++
            "#define FLT_RADIX 2\n#define FLT_MANT_DIG 24\n#define DBL_MANT_DIG 53\n#define FLT_DIG 6\n#define DBL_DIG 15\n" ++
            "#define FLT_EPSILON 1.19209290e-7F\n#define DBL_EPSILON 2.2204460492503131e-16\n" ++
            "#define FLT_MIN 1.17549435e-38F\n#define DBL_MIN 2.2250738585072014e-308\n" ++
            "#define FLT_MAX 3.40282347e+38F\n#define DBL_MAX 1.7976931348623157e+308\n#endif\n",
    },
};

pub fn find(name: []const u8) ?[]const u8 {
    for (headers) |h| {
        if (std.mem.eql(u8, h.name, name)) return h.text;
    }
    return null;
}
