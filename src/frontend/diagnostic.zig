const std = @import("std");
const source_mod = @import("source.zig");
const token_mod = @import("token.zig");

pub const Severity = enum { error_severity, warning };

pub const Code = enum {
    unexpected_token,
    expected_expression,
    expected_name,
    expected_token,
    missing_block_end,
    invalid_assignment,
    invalid_array_access,
    invalid_function_definition,
    invalid_control_statement,
    duplicate_symbol,
    undefined_symbol,
    invalid_argument_count,
    /// `{関数}`仮引数へ関数参照以外の値を渡した。公式`yCallFunc`は
    /// `func`トークン以外を『引数『F』には関数オブジェクトが必要です』にする。
    invalid_function_pointer,
    assign_to_constant,
    /// 組み込み命令名（公式の`func token`）への代入。v3.1.21で廃止された
    /// 代入的呼出しに当たり、公式は構文エラー『関数『X』に代入できません』にする。
    assign_to_function,
    invalid_import,
    import_not_found,
    ambiguous_import,
    legacy_deprecated,
    /// 式・命令・連鎖の入れ子が上限を超えた。公式も深い入れ子を文法エラー
    /// 『Maximum call stack size exceeded』で拒否するため、受理せず位置付き診断にする。
    nesting_too_deep,
    /// 命令呼出しを構成せずに文の末尾へ残った式。公式は『不完全な文です。
    /// Xが解決していません』で拒否する。
    incomplete_statement,
    /// 命令の宣言助詞のどのスロットにも一致しない引数。公式`yCallFunc`は
    /// 一致しない値をスタックへ残し、行末で『未解決の単語があります』の
    /// 文法エラーにする。
    unresolved_word,
    /// package の宣言命令 metadata が環境に無く、その alias 経由の呼出しを
    /// 静的に検査できなかった（Issue #52）。警告であり、コンパイルは止めない。
    uninspected_package_command,
    /// 宣言 metadata の種別（関数/変数）と、取り込んだソースで解決した
    /// シンボルの種別が一致しない（Issue #52）。
    declared_command_kind_mismatch,
    /// 宣言 metadata の引数個数・助詞列と、取り込んだソースの関数定義が
    /// 一致しない（Issue #52）。
    declared_command_signature_mismatch,
};

pub const Diagnostic = struct {
    severity: Severity = .error_severity,
    code: Code,
    message: []const u8,
    file: []const u8,
    span: token_mod.Span,

    /// 公式処理系がエラーとして記録しながら構文解析を継続する診断。
    /// 通常のerror severityとは異なり、これだけではコンパイルを失敗させない。
    pub fn blocksCompilation(self: Diagnostic) bool {
        return self.severity == .error_severity and self.code != .legacy_deprecated;
    }

    pub fn render(self: Diagnostic, source: []const u8, writer: *std.Io.Writer) !void {
        const line = sourceLine(source, self.span.source_start);
        try writer.print("{s}:{d}:{d}: {s}[{s}]: {s}\n", .{
            self.file,
            self.span.line + 1,
            self.span.column,
            if (self.severity == .error_severity) "error" else "warning",
            @tagName(self.code),
            self.message,
        });
        if (line.text.len == 0) return;
        try writer.print("  {s}\n  ", .{line.text});
        var index: usize = 1;
        while (index < self.span.column) : (index += 1) try writer.writeByte(' ');
        try writer.writeAll("^\n");
    }
};

const SourceLine = struct { text: []const u8 };

/// ファイル先頭のUTF-8 BOMは本文ではないため、先頭行の診断表示から除外する。
/// 字句解析の行・列はBOMを除いた本文先頭から数えているので、
/// 表示する行本文も同じ基準に揃えてキャレット位置を一致させる。
fn sourceLine(source: []const u8, offset: usize) SourceLine {
    const safe_offset = @min(offset, source.len);
    var start = safe_offset;
    while (start > 0 and source[start - 1] != '\n' and source[start - 1] != '\r') start -= 1;
    if (start == 0 and std.mem.startsWith(u8, source, source_mod.utf8_bom)) start = source_mod.utf8_bom.len;
    var end = safe_offset;
    while (end < source.len and source[end] != '\n' and source[end] != '\r') end += 1;
    if (end < start) end = start;
    return .{ .text = source[start..end] };
}

test "診断をファイル位置とソース行付きで表示する" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const diagnostic: Diagnostic = .{
        .code = .expected_expression,
        .message = "式が必要です",
        .file = "main.nako3",
        .span = .{ .start = 4, .end = 5, .source_start = 4, .source_end = 5, .line = 1, .column = 3 },
    };
    try diagnostic.render("A=1\nB=\n", &output.writer);
    try std.testing.expectEqualStrings(
        "main.nako3:2:3: error[expected_expression]: 式が必要です\n  B=\n    ^\n",
        output.written(),
    );
}

test "BOM付きソースの先頭行はBOMを除いて表示する" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const diagnostic: Diagnostic = .{
        .code = .expected_expression,
        .message = "式が必要です",
        .file = "bom.nako3",
        .span = .{ .start = 2, .end = 2, .source_start = 5, .source_end = 5, .line = 0, .column = 3 },
    };
    try diagnostic.render(source_mod.utf8_bom ++ "B=", &output.writer);
    try std.testing.expectEqualStrings(
        "bom.nako3:1:3: error[expected_expression]: 式が必要です\n  B=\n    ^\n",
        output.written(),
    );
}
