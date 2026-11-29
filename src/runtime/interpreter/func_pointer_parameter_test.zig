//! `{関数}`仮引数（Issue #303）のInterpreter実行テスト。
//! 既存のinterpreter/tests.zigが80KBを超えるため、追加分をこのファイルへ分離する。

const std = @import("std");
const istate = @import("state.zig");
const parser = @import("../../frontend/parser.zig");
const semantic = @import("../../semantic/analyzer.zig");
const hir = @import("../../ir/hir.zig");
const lower_ssa = @import("../../ir/lower_ssa.zig");
const ir = @import("../../ir/nako_ir.zig");

const Interpreter = istate.Interpreter;
const BufferHost = istate.BufferHost;
const Runtime = istate.Runtime;

const function_source =
    "●(Xを)倍算とは\n" ++
    "  (X*2)で戻る\n" ++
    "ここまで\n" ++
    "●呼出({関数}Fを|Fで)とは\n" ++
    "  F(3)で戻る\n" ++
    "ここまで\n";

test "『{関数}』仮引数へ名前付き関数を渡して動的に呼び出せる" {
    // 公式`yCallFunc`は`{関数}`仮引数へ渡す助詞引数のうち、関数名の裸の
    // 単語とC風呼出しを関数参照へ変換する。C風呼出しの位置指定は公式どおり
    // 型検査しないため、`{関数}倍算`の明示指定を使う。
    const output = try run(
        function_source ++
            "倍算を呼出して表示\n" ++
            "倍算(1)を呼出して表示\n" ++
            "呼出({関数}倍算)を表示\n" ++
            "「DONE」と表示\n",
    );
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("6\n6\n6\nDONE\n", output);
}

test "『{関数}』仮引数のC風呼出しは変数値を渡す" {
    // 公式`func_pointer`の`resolveCallTarget`は変数名を値へ解決する。
    const output = try run(
        function_source ++
            "G={関数}倍算\n" ++
            "G(1)を呼出して表示\n",
    );
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("6\n", output);
}

test "『{関数}』仮引数のC風呼出しは捨てる実引数式を評価しない" {
    const output = try run(
        function_source ++
            "倍算(「副作用」と表示)を呼出して表示\n" ++
            "倍算(ない関数())を呼出して表示\n",
    );
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("6\n6\n", output);
}

test "『{関数}』仮引数のC風呼出しが捨てる無名関数はHIRに生成しない" {
    const anonymous_argument =
        "関数()\n" ++
        "  「評価された」と表示\n" ++
        "  1で戻る\n" ++
        "ここまで";
    const output = try run(
        function_source ++
            "倍算(" ++ anonymous_argument ++ ")を呼出して表示\n" ++
            "G={関数}倍算\n" ++
            "G(" ++ anonymous_argument ++ ")を呼出して表示\n",
    );
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("6\n6\n", output);
}

fn run(source: []const u8) ![]const u8 {
    var parsed = try parser.parse(std.testing.allocator, source, "main.nako3");
    defer parsed.deinit();
    var analyzed = try semantic.analyze(std.testing.allocator, parsed.root.?, "main.nako3");
    defer analyzed.deinit();
    var hir_program = try hir.lowerSingle(std.testing.allocator, parsed.root.?, "main", "main.nako3", analyzed);
    defer hir_program.deinit();
    var ir_program = try lower_ssa.lower(std.testing.allocator, hir_program);
    defer ir_program.deinit();
    var runtime = Runtime.init(std.testing.allocator);
    defer runtime.deinit();
    var host = BufferHost{ .allocator = std.testing.allocator };
    defer host.deinit();
    var interpreter = Interpreter.init(std.testing.allocator, &runtime, ir_program, host.host());
    defer interpreter.deinit();
    _ = try interpreter.run();
    return std.testing.allocator.dupe(u8, host.written());
}
