const std = @import("std");
const ast = @import("../frontend/ast.zig");
const module_graph = @import("module_graph.zig");
const analyzer = @import("analyzer.zig");

const load = module_graph.load;
const SourceProvider = module_graph.SourceProvider;

const MemoryProvider = struct {
    files: []const File,

    const File = struct { suffix: []const u8, source: []const u8 };

    fn sourceProvider(self: *MemoryProvider) SourceProvider {
        return .{ .context = self, .readFn = read };
    }

    fn read(context: *anyopaque, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        const self: *MemoryProvider = @ptrCast(@alignCast(context));
        for (self.files) |file| if (pathHasSuffix(path, file.suffix)) return allocator.dupe(u8, file.source);
        return error.FileNotFound;
    }
};

fn pathHasSuffix(path: []const u8, suffix: []const u8) bool {
    if (suffix.len > path.len) return false;
    const start = path.len - suffix.len;
    if (start > 0 and path[start - 1] != '/' and path[start - 1] != '\\') return false;
    for (suffix, 0..) |char, index| {
        if ((if (path[start + index] == '\\') '/' else path[start + index]) != (if (char == '\\') '/' else char)) return false;
    }
    return true;
}

const predicate = "●(Xが|Xを)判定とは\n  (X=3)で戻る\nここまで\n";

fn loadMain(main_source: []const u8, lib_source: []const u8) !module_graph.ModuleGraph {
    var memory = MemoryProvider{ .files = &.{
        .{ .suffix = "main.nako3", .source = main_source },
        .{ .suffix = "lib.nako3", .source = lib_source },
    } };
    return load(std.testing.allocator, "main.nako3", memory.sourceProvider(), .{});
}

test "取り込んだ公開述語を通常・否定・括弧・省略形で関数呼出しにする" {
    const cases = [_]struct { source: []const u8, negated: bool, grouped: bool, implicit: bool }{
        .{ .source = "!「./lib.nako3」を取り込む\nA=3\nもしAが判定ならば「T」と表示。違えば「F」と表示\n", .negated = false, .grouped = false, .implicit = false },
        .{ .source = "!「./lib.nako3」を取り込む\nA=3\nもしAが判定でなければ「T」と表示。違えば「F」と表示\n", .negated = true, .grouped = false, .implicit = false },
        .{ .source = "!「./lib.nako3」を取り込む\nA=3\nもし(Aが判定)ならば「T」と表示。違えば「F」と表示\n", .negated = false, .grouped = true, .implicit = false },
        .{ .source = "!「./lib.nako3」を取り込む\nA=3\nAが判定ならば「T」と表示。違えば「F」と表示\n", .negated = false, .grouped = false, .implicit = true },
        .{ .source = "!「./lib.nako3」を取り込む\nA=3\nAが判定でなければ「T」と表示。違えば「F」と表示\n", .negated = true, .grouped = false, .implicit = true },
    };
    for (cases) |case| {
        var graph = try loadMain(case.source, predicate);
        defer graph.deinit();
        try std.testing.expect(graph.succeeded());
        const condition = findConditionInModule(graph.modules[0]) orelse return error.MissingCondition;
        const call = if (case.negated) condition.children[0] else condition;
        if (case.negated) {
            try std.testing.expectEqual(ast.Kind.unary_operator, condition.kind);
            try std.testing.expectEqualStrings("not", condition.operator);
        }
        try std.testing.expectEqual(ast.Kind.function_call, call.kind);
        try std.testing.expectEqualStrings("判定", call.name);
        try std.testing.expectEqualStrings("A", call.children[0].value);
    }
}

test "取り込み文が条件より後でも述語を解決する" {
    const cases = [_][]const u8{
        "A=3\nもしAが判定ならば「T」と表示。違えば「F」と表示\n!「./lib.nako3」を取り込む\n",
        "A=3\nAが判定ならば\n  「T」と表示\n違えば\n  「F」と表示\nここまで\n!「./lib.nako3」を取り込む\n",
    };
    for (cases) |source| {
        var graph = try loadMain(source, predicate);
        defer graph.deinit();
        try std.testing.expect(graph.succeeded());
        const condition = findConditionInModule(graph.modules[0]) orelse return error.MissingCondition;
        try std.testing.expectEqual(ast.Kind.function_call, condition.kind);
        try std.testing.expectEqualStrings("判定", condition.name);
        var program = try graph.analyze(std.testing.allocator);
        defer program.deinit();
        try std.testing.expect(program.succeeded());
        try expectCallBinding(program, "判定");
    }
}

test "名前空間付きの取り込んだ述語を解決する" {
    var memory = MemoryProvider{ .files = &.{
        .{ .suffix = "main.nako3", .source = "!「./ライブラリ.nako3」を取り込む\nA=3\nもしAがライブラリ__判定ならば「T」と表示。違えば「F」と表示\n" },
        .{ .suffix = "ライブラリ.nako3", .source = predicate },
    } };
    var graph = try load(std.testing.allocator, "main.nako3", memory.sourceProvider(), .{});
    defer graph.deinit();
    try std.testing.expect(graph.succeeded());
    const condition = findConditionInModule(graph.modules[0]) orelse return error.MissingCondition;
    try std.testing.expectEqual(ast.Kind.function_call, condition.kind);
    try std.testing.expectEqualStrings("ライブラリ__判定", condition.name);
}

test "同じ非packageグラフの兄弟ファイルから取り込み述語を解決する" {
    const orders = [_][]const u8{
        "!「./lib.nako3」を取り込む\n!「./another.nako3」を取り込む\n",
        "!「./another.nako3」を取り込む\n!「./lib.nako3」を取り込む\n",
    };
    for (orders) |order| {
        var memory = MemoryProvider{ .files = &.{
            .{ .suffix = "main.nako3", .source = order },
            .{ .suffix = "lib.nako3", .source = predicate },
            .{ .suffix = "another.nako3", .source = "A=3\nもしAが判定ならば「T」と表示。違えば「F」と表示\n" },
        } };
        var graph = try load(std.testing.allocator, "main.nako3", memory.sourceProvider(), .{});
        defer graph.deinit();
        try std.testing.expect(graph.succeeded());
        var found = false;
        for (graph.modules) |module| {
            if (!std.mem.endsWith(u8, module.path, "another.nako3")) continue;
            const condition = findConditionInModule(module) orelse return error.MissingCondition;
            try std.testing.expectEqual(ast.Kind.function_call, condition.kind);
            try std.testing.expectEqualStrings("判定", condition.name);
            found = true;
        }
        try std.testing.expect(found);
    }
}

test "最後の同名関数が非公開なら裸名を呼出しにしない" {
    const lib = predicate ++ "●{非公開}(Xが|Xを)判定とは\n  (X=4)で戻る\nここまで\n";
    var graph = try loadMain("!「./lib.nako3」を取り込む\nA=3\nもしAが判定ならば「T」と表示。違えば「F」と表示\n", lib);
    defer graph.deinit();
    try std.testing.expect(graph.succeeded());
    const condition = findConditionInModule(graph.modules[0]) orelse return error.MissingCondition;
    try std.testing.expectEqual(ast.Kind.binary_operator, condition.kind);
    try std.testing.expectEqualStrings("eq", condition.operator);
    var program = try graph.analyze(std.testing.allocator);
    defer program.deinit();
    try std.testing.expect(program.succeeded());
}

test "明示的な変数宣言が同名の取り込み関数を隠す既存の束縛を保つ" {
    const cases = [_]struct { main: []const u8, vars: ?[]const u8 }{
        .{ .main = "!「./lib.nako3」を取り込む\n変数 判定=4\nA=4\nもしAが判定ならば「T」と表示。違えば「F」と表示\n", .vars = null },
        .{ .main = "!「./vars.nako3」を取り込む\n!「./lib.nako3」を取り込む\nA=4\nもしAが判定ならば「T」と表示。違えば「F」と表示\n", .vars = "変数 判定=4\n" },
    };
    for (cases) |case| {
        var files: [3]MemoryProvider.File = undefined;
        files[0] = .{ .suffix = "main.nako3", .source = case.main };
        var count: usize = 1;
        files[count] = .{ .suffix = "lib.nako3", .source = predicate };
        count += 1;
        if (case.vars) |vars| {
            files[count] = .{ .suffix = "vars.nako3", .source = vars };
            count += 1;
        }
        var memory = MemoryProvider{ .files = files[0..count] };
        var graph = try load(std.testing.allocator, "main.nako3", memory.sourceProvider(), .{});
        defer graph.deinit();
        try std.testing.expect(graph.succeeded());
        const condition = findConditionInModule(graph.modules[0]) orelse return error.MissingCondition;
        try std.testing.expectEqual(ast.Kind.binary_operator, condition.kind);
        try std.testing.expectEqualStrings("eq", condition.operator);
        var program = try graph.analyze(std.testing.allocator);
        defer program.deinit();
        try std.testing.expect(program.succeeded());
    }
}

test "条件の公開述語は同名の仮引数より優先する" {
    const forms = [_][]const u8{
        "もしAが判定ならば",
        "もし(Aが判定)ならば",
        "もし(Aが判定)かつ真ならば",
        "Aが判定ならば",
        "もしAが判定でなければ",
    };
    for (forms) |form| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "!「./lib.nako3」を取り込む\n●比較(判定)\n  A=3\n  {s}「T」と表示。違えば「F」と表示\nここまで\n比較(4)\n", .{form});
        defer std.testing.allocator.free(source);
        var graph = try loadMain(source, predicate);
        defer graph.deinit();
        try std.testing.expect(graph.succeeded());
        var program = try graph.analyze(std.testing.allocator);
        defer program.deinit();
        try std.testing.expect(program.succeeded());
        try expectCallBinding(program, "判定");
    }
}

const import_predicate = "!「./lib.nako3」を取り込む\n";
const top_level_condition = "A=3\nもしAが判定ならば「T」と表示。違えば「F」と表示\n";
const local_condition = "  A=4\n  もしAが判定ならば「T」と表示。違えば「F」と表示\n";

test "関数内に展開した変数はトップレベルの公開述語を隠さない" {
    const local_import = "●試験とは\n  !「./vars.nako3」を取り込む\n" ++ local_condition ++ "ここまで\n";
    const global_import = "!「./vars.nako3」を取り込む\n";
    const cases = [_]struct { imports: []const u8, vars: []const u8, expect_call: bool }{
        .{ .imports = local_import, .vars = "変数 判定=4\n", .expect_call = true },
        .{ .imports = local_import, .vars = "!「./nested.nako3」を取り込む\n", .expect_call = true },
        // 同じファイルの複数の取り込みでは最後の辺に内容が展開される。
        .{ .imports = global_import ++ local_import, .vars = "変数 判定=4\n", .expect_call = true },
        .{ .imports = local_import ++ global_import, .vars = "変数 判定=4\n", .expect_call = false },
    };
    for (cases) |case| {
        const source = try std.mem.concat(std.testing.allocator, u8, &.{ import_predicate, top_level_condition, case.imports });
        defer std.testing.allocator.free(source);
        var memory = MemoryProvider{ .files = &.{
            .{ .suffix = "main.nako3", .source = source },
            .{ .suffix = "lib.nako3", .source = predicate },
            .{ .suffix = "vars.nako3", .source = case.vars },
            .{ .suffix = "nested.nako3", .source = "変数 判定=4\n" },
        } };
        var graph = try load(std.testing.allocator, "main.nako3", memory.sourceProvider(), .{});
        defer graph.deinit();
        try std.testing.expect(graph.succeeded());
        const condition = findConditionInModule(graph.modules[0]) orelse return error.MissingCondition;
        try std.testing.expectEqual(if (case.expect_call) ast.Kind.function_call else .binary_operator, condition.kind);
        var program = try graph.analyze(std.testing.allocator);
        defer program.deinit();
        try std.testing.expect(program.succeeded());
        if (case.expect_call) {
            try expectCallBinding(program, "判定");
            try expectLocalConditionBinding(program);
        }
    }
}

test "名前付き関数と無名関数の変数宣言はその関数内でだけ公開述語を隠す" {
    const sources = [_][]const u8{
        import_predicate ++ top_level_condition ++ "●試験とは\n  変数 判定=4\n" ++ local_condition ++ "ここまで\n",
        import_predicate ++ top_level_condition ++ "F=関数()\n  変数 判定=4\n" ++ local_condition ++ "ここまで\n",
        import_predicate ++ top_level_condition ++ "●試験とは\n  変数 判定=4\n  F=関数()\n    A=3\n    もし(Aが判定)ならば「T」と表示。違えば「F」と表示\n  ここまで\nここまで\n",
    };
    for (sources) |source| {
        var graph = try loadMain(source, predicate);
        defer graph.deinit();
        try std.testing.expect(graph.succeeded());
        const condition = findConditionInModule(graph.modules[0]) orelse return error.MissingCondition;
        try std.testing.expectEqual(ast.Kind.function_call, condition.kind);
        var program = try graph.analyze(std.testing.allocator);
        defer program.deinit();
        try std.testing.expect(program.succeeded());
        try expectCallBinding(program, "判定");
        try expectLocalConditionBinding(program);
    }
}

fn expectLocalConditionBinding(program: analyzer.Program) !void {
    for (program.bindings) |binding| {
        if (binding.node.kind != .word or binding.kind != .reference or !std.mem.eql(u8, binding.name, "判定")) continue;
        const symbol = program.symbols[binding.symbol orelse return error.MissingSymbol];
        try std.testing.expectEqual(analyzer.SymbolKind.variable, symbol.kind);
        try std.testing.expect(program.scopes[symbol.scope].kind != .module);
        return;
    }
    return error.MissingLocalConditionBinding;
}

fn findConditionInModule(module: *module_graph.LoadedModule) ?*ast.Node {
    const parsed = module.parsed orelse return null;
    const root = parsed.root orelse return null;
    var stack: std.ArrayList(*ast.Node) = .empty;
    defer stack.deinit(std.testing.allocator);
    stack.append(std.testing.allocator, root) catch return null;
    while (stack.pop()) |node| {
        if (node.kind == .if_statement) return node.children[0];
        var index = node.children.len;
        while (index > 0) {
            index -= 1;
            stack.append(std.testing.allocator, node.children[index]) catch return null;
        }
    }
    return null;
}

fn expectCallBinding(program: analyzer.Program, name: []const u8) !void {
    for (program.bindings) |binding| {
        if (binding.kind != .call or !std.mem.eql(u8, binding.name, name)) continue;
        try std.testing.expectEqual(analyzer.SymbolKind.function, program.symbols[binding.symbol orelse return error.MissingSymbol].kind);
        try std.testing.expect(std.mem.endsWith(u8, binding.resolved_name, "__判定"));
        return;
    }
    return error.MissingCallBinding;
}

test "「もし」省略形より後にあるDNCLモードと取り込みを暫定解析で失わない" {
    const lib = "●(Xが|Xを)判定とは\n  T=[1,3]\n  (T[1]=1)で戻る\nここまで\n";
    var graph = try loadMain(
        "!DNCLモード\nA=3\nAが判定ならば「T」と表示。違えば「F」と表示\n!「./lib.nako3」を取り込む\n",
        lib,
    );
    defer graph.deinit();
    try std.testing.expect(graph.succeeded());
    const condition = findConditionInModule(graph.modules[0]) orelse return error.MissingCondition;
    try std.testing.expectEqual(ast.Kind.function_call, condition.kind);
    try std.testing.expectEqualStrings("判定", condition.name);
    var program = try graph.analyze(std.testing.allocator);
    defer program.deinit();
    try std.testing.expect(program.succeeded());
}

test "取り込み先の暫定解析で失われた公開述語も親から解決する" {
    var memory = MemoryProvider{ .files = &.{
        .{ .suffix = "main.nako3", .source = "!「./lib.nako3」を取り込む\nA=3\nもしAが外判定ならば「M-T」と表示。違えば「M-F」と表示\n" },
        .{ .suffix = "lib.nako3", .source = "!「./sub.nako3」を取り込む\n●(Xが|Xを)外判定とは\n  (X=3)で戻る\nここまで\nA=3\nAが内判定ならば「L-T」と表示。違えば「L-F」と表示\n" },
        .{ .suffix = "sub.nako3", .source = "●(Xが|Xを)内判定とは\n  (X=3)で戻る\nここまで\n" },
    } };
    var graph = try load(std.testing.allocator, "main.nako3", memory.sourceProvider(), .{});
    defer graph.deinit();
    try std.testing.expect(graph.succeeded());
    const main_condition = findConditionInModule(graph.modules[0]) orelse return error.MissingCondition;
    try std.testing.expectEqual(ast.Kind.function_call, main_condition.kind);
    try std.testing.expectEqualStrings("外判定", main_condition.name);
    var lib_condition: ?*ast.Node = null;
    for (graph.modules) |module| {
        if (!std.mem.endsWith(u8, module.path, "lib.nako3")) continue;
        lib_condition = findConditionInModule(module);
    }
    const condition = lib_condition orelse return error.MissingCondition;
    try std.testing.expectEqual(ast.Kind.function_call, condition.kind);
    try std.testing.expectEqualStrings("内判定", condition.name);
    var program = try graph.analyze(std.testing.allocator);
    defer program.deinit();
    try std.testing.expect(program.succeeded());
}

test "暫定解析だけでは未知の「もし」省略形を最終ASTにしない" {
    var graph = try loadMain("!「./lib.nako3」を取り込む\nA=3\nAが未定義ならば「T」と表示。違えば「F」と表示\n", predicate);
    defer graph.deinit();
    try std.testing.expect(!graph.succeeded());
}

test "ループ引数の組み込み助詞を暫定解析で確定せず公開関数を取り込む" {
    const loop = "1を[10,20]の要素数の回\n  「x」を表示\nここまで\n";
    const source = "!「./lib.nako3」を取り込む\nA=3\nAが判定ならば「T」と表示。違えば「F」と表示\n" ++ loop;
    const override = "●(XをYの)要素数とは\n  (X+Y[0]-9)で戻る\nここまで\n";
    var graph = try loadMain(source, predicate ++ override);
    defer graph.deinit();
    try std.testing.expect(graph.succeeded());
    try std.testing.expectEqual(@as(usize, 2), graph.modules.len);
    var program = try graph.analyze(std.testing.allocator);
    defer program.deinit();
    try std.testing.expect(program.succeeded());
    try expectCallBinding(program, "判定");

    // 取り込んだ関数が助詞を受け取らなければ、最終解析では未解決語になる。
    var builtin = try loadMain(source, predicate);
    defer builtin.deinit();
    try std.testing.expectEqual(@as(usize, 2), builtin.modules.len);
    try std.testing.expect(!builtin.succeeded());
    try std.testing.expectEqual(.unresolved_word, builtin.modules[0].parsed.?.diagnostics[0].code);
}

test "暫定解析の範囲繰り返しの本体からも取り込み文を集める" {
    const source = "A=3\nAが判定ならば「T」と表示。違えば「F」と表示\n" ++
        "Iを0から[10,20]の要素数-1まで繰り返す\n" ++
        "  !「./lib.nako3」を取り込む\n  Iを表示\nここまで\n";
    var graph = try loadMain(source, predicate);
    defer graph.deinit();
    try std.testing.expect(graph.succeeded());
    try std.testing.expectEqual(@as(usize, 2), graph.modules.len);
    var program = try graph.analyze(std.testing.allocator);
    defer program.deinit();
    try std.testing.expect(program.succeeded());
    try expectCallBinding(program, "判定");
}

test "同じ修飾接頭辞を持つ複数の相対moduleは曖昧な修飾名を既知名にしない" {
    var memory = MemoryProvider{ .files = &.{
        .{ .suffix = "main.nako3", .source = "!「./one/lib.nako3」を取り込む\n!「./two/lib.nako3」を取り込む\nA=3\nもしAがlib__二判定ならば「T」と表示。違えば「F」と表示\n" },
        .{ .suffix = "one/lib.nako3", .source = "●(Xが|Xを)一判定とは\n  (X=3)で戻る\nここまで\n" },
        .{ .suffix = "two/lib.nako3", .source = "●(Xが|Xを)二判定とは\n  (X=3)で戻る\nここまで\n" },
    } };
    var graph = try load(std.testing.allocator, "main.nako3", memory.sourceProvider(), .{});
    defer graph.deinit();
    try std.testing.expect(graph.succeeded());
    const condition = findConditionInModule(graph.modules[0]) orelse return error.MissingCondition;
    try std.testing.expectEqual(ast.Kind.binary_operator, condition.kind);
    try std.testing.expectEqualStrings("eq", condition.operator);
    var program = try graph.analyze(std.testing.allocator);
    defer program.deinit();
    try std.testing.expect(program.succeeded());
}
