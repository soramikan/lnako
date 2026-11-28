//! 取り込み先の公開関数名を、取り込み元パーサの既知命令名へ投影する。
//!
//! 公式の字句解析は取り込み文をトークン列へ展開したあと、結合後の全文を
//! `preDefineFunc`で走査する。そのため取り込み先の関数名は、取り込み文の
//! 位置や関数宣言の前後に関係なく`func`トークンとして扱われる。
//! lnakoはモジュール単位で構文解析するため、取り込み先の公開関数を
//! `ParseOptions.imported_commands`へ渡し、取り込み元を再パースする。
//! package所有moduleの裸名はAnalyzerの`lookupModList`と同じく公開しない。

const std = @import("std");
const ast = @import("../frontend/ast.zig");
const parser = @import("../frontend/parser.zig");
const token_mod = @import("../frontend/token.zig");
const module_graph = @import("module_graph.zig");
const builtin_catalog = @import("builtin_catalog.zig");

const Loader = module_graph.Loader;
const LoadedModule = module_graph.LoadedModule;
const Token = token_mod.Token;

const DefinitionKind = enum { function, variable };
const Definition = struct { kind: DefinitionKind, is_export: bool };
const ModuleSymbols = struct {
    order: []const []const u8 = &.{},
    definitions: []const Definition = &.{},
};
const NamespaceTarget = struct { target: u32, ambiguous: bool = false };

/// 一次解析が「もし」省略形の未知述語で失敗したとき、取り込み文と
/// `recordImportMode`を失わないための暫定解析を一度だけ行う。
/// 得られたASTは最終結果ではなく、モード伝搬後に厳密に再パースされる。
pub fn retryProvisionalParse(
    loader: *Loader,
    module: *LoadedModule,
    source: []const u8,
    path: []const u8,
    forced_mode: token_mod.Mode,
    initial: ?token_mod.Mode,
) !void {
    const parsed = parser.parseWithMode(loader.backing_allocator, source, path, .{
        .forced = forced_mode,
        .initial = initial,
        .builtin_commands = &builtin_catalog.function_names,
        .provisional_implicit_if = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    if (parsed.root == null) {
        var failed = parsed;
        failed.deinit();
        return;
    }
    module.parsed.?.deinit();
    module.parsed = parsed;
    module.provisional_parse = true;
}

/// 各モジュールへ、可視な取り込み先公開関数名を設定する。
/// ASTはモジュールごとに一度だけ反復走査し、再パースのたびに走査しない。
pub fn populate(loader: *Loader) !void {
    const allocator = loader.allocator;
    const modules = loader.modules.items;
    const symbols = try allocator.alloc(ModuleSymbols, modules.len);
    for (modules, 0..) |module, index| {
        symbols[index] = try collectModuleSymbols(allocator, module);
    }

    var bare_functions: std.ArrayList([]const u8) = .empty;
    var bare_function_seen: std.StringHashMapUnmanaged(void) = .empty;
    // 明示的な変数宣言が同名関数を隠す既存の束縛を維持する。
    var bare_variables: std.StringHashMapUnmanaged(void) = .empty;
    var qualified: std.ArrayList([]const u8) = .empty;
    var qualified_seen: std.StringHashMapUnmanaged(void) = .empty;
    // 同じ修飾接頭辞を複数の相対モジュールが持つ場合、Analyzerの名前空間
    // 選択は一意でない。この曖昧な接頭辞は既知名へ投影せず、基点の
    // `Aがlib__B`（等価比較）を呼出しへ変えない。
    var namespaces: std.StringHashMapUnmanaged(NamespaceTarget) = .empty;
    // 先に全namespaceを登録し、後から追加された同名moduleで判定が
    // 変わらないようにする。
    for (modules, 0..) |module, index| {
        if (isPackageModule(module)) continue;
        try registerNamespace(allocator, &namespaces, module.name, @intCast(index));
    }
    for (modules) |module| {
        for (module.imports) |item| {
            const target = item.target orelse continue;
            if (target >= modules.len) continue;
            if (isPackageModule(modules[target])) continue;
            const namespace = item.namespace orelse modules[target].name;
            try registerNamespace(allocator, &namespaces, namespace, target);
        }
    }
    for (modules, 0..) |module, index| {
        if (isPackageModule(module)) continue;
        for (symbols[index].order, symbols[index].definitions) |name, definition| {
            if (!definition.is_export) continue;
            switch (definition.kind) {
                .function => {
                    try addUnique(allocator, &bare_functions, &bare_function_seen, name);
                    if (!namespaceIsAmbiguous(namespaces, module.name)) {
                        try addQualified(allocator, &qualified, &qualified_seen, module.name, name);
                    }
                },
                .variable => try bare_variables.put(allocator, name, {}),
            }
        }
    }
    // package入口は裸名・修飾名ともparse時の既知名へ投影しない。実際の
    // scoped aliasは取り込み位置以後にだけ有効で、無修飾・先行参照を
    // 関数呼出しへ変えるとAnalyzerの可視性と食い違う。#300は相対取り込み
    // だけを対象にするため、非packageの相対ファイルに限定する。
    for (modules) |module| {
        for (module.imports) |item| {
            const target = item.target orelse continue;
            if (target >= modules.len) continue;
            if (isPackageModule(modules[target])) continue;
            const namespace = item.namespace orelse modules[target].name;
            if (namespaceIsAmbiguous(namespaces, namespace)) continue;
            for (symbols[target].order, symbols[target].definitions) |name, definition| {
                if (!definition.is_export or definition.kind != .function) continue;
                try addQualified(allocator, &qualified, &qualified_seen, namespace, name);
            }
        }
    }

    for (modules, 0..) |module, index| {
        var names: std.ArrayList([]const u8) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (bare_functions.items) |name| {
            if (bare_variables.contains(name)) continue;
            if (hasFinalVariable(symbols[index], name)) continue;
            try addUnique(allocator, &names, &seen, name);
        }
        for (qualified.items) |name| try addUnique(allocator, &names, &seen, name);
        module.imported_commands = try names.toOwnedSlice(allocator);
    }
}

/// 取り込み名を含む文脈だけを再パース対象にする。無関係なモジュールへ
/// 常時再パースを持ち込まず、既存の有界な解析回数を保つ。
pub fn referencesAny(tokens: []const Token, names: []const []const u8) bool {
    if (names.len == 0) return false;
    for (tokens) |token| {
        if (token.kind != .identifier) continue;
        for (names) |name| if (std.mem.eql(u8, token.value, name)) return true;
    }
    return false;
}

fn collectModuleSymbols(allocator: std.mem.Allocator, module: *LoadedModule) !ModuleSymbols {
    const parsed = module.parsed orelse return .{};
    const root = parsed.root orelse return .{};
    var order: std.ArrayList([]const u8) = .empty;
    var definitions: std.ArrayList(Definition) = .empty;
    var index_by_name: std.StringHashMapUnmanaged(usize) = .empty;
    var stack: std.ArrayList(*const ast.Node) = .empty;
    try stack.append(allocator, root);
    while (stack.pop()) |node| {
        switch (node.kind) {
            .function_definition, .test_definition => try recordDefinition(allocator, node.name, .function, node.is_export, &order, &definitions, &index_by_name),
            .variable_definition => try recordDefinition(allocator, node.name, .variable, node.is_export, &order, &definitions, &index_by_name),
            .variable_list_definition => {
                for (node.arguments) |argument| {
                    try recordDefinition(allocator, argument.name, .variable, node.is_export, &order, &definitions, &index_by_name);
                }
            },
            else => {},
        }
        var child_index = node.children.len;
        while (child_index > 0) {
            child_index -= 1;
            try stack.append(allocator, node.children[child_index]);
        }
    }
    return .{
        .order = try order.toOwnedSlice(allocator),
        .definitions = try definitions.toOwnedSlice(allocator),
    };
}

fn recordDefinition(
    allocator: std.mem.Allocator,
    name: []const u8,
    kind: DefinitionKind,
    is_export: bool,
    order: *std.ArrayList([]const u8),
    definitions: *std.ArrayList(Definition),
    index_by_name: *std.StringHashMapUnmanaged(usize),
) !void {
    if (name.len == 0) return;
    if (index_by_name.get(name)) |index| {
        // 同名定義は後勝ち。Analyzerの`lookupModule`が返す最終シンボルに合せる。
        definitions.items[index] = .{ .kind = kind, .is_export = is_export };
        return;
    }
    const owned = try allocator.dupe(u8, name);
    try index_by_name.put(allocator, owned, definitions.items.len);
    try order.append(allocator, owned);
    try definitions.append(allocator, .{ .kind = kind, .is_export = is_export });
}

fn hasFinalVariable(symbols: ModuleSymbols, name: []const u8) bool {
    for (symbols.order, symbols.definitions) |candidate, definition| {
        if (definition.kind == .variable and std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

fn registerNamespace(
    allocator: std.mem.Allocator,
    namespaces: *std.StringHashMapUnmanaged(NamespaceTarget),
    namespace: []const u8,
    target: u32,
) !void {
    if (namespace.len == 0) return;
    if (namespaces.getPtr(namespace)) |existing| {
        if (existing.target != target) existing.ambiguous = true;
        return;
    }
    try namespaces.put(allocator, namespace, .{ .target = target });
}

fn namespaceIsAmbiguous(namespaces: std.StringHashMapUnmanaged(NamespaceTarget), namespace: []const u8) bool {
    const entry = namespaces.get(namespace) orelse return false;
    return entry.ambiguous;
}

fn isPackageModule(module: *const LoadedModule) bool {
    return module.canonical_id != null or module.package_owner != null or module.package_root != null;
}

fn addUnique(
    allocator: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    seen: *std.StringHashMapUnmanaged(void),
    name: []const u8,
) !void {
    if (seen.contains(name)) return;
    try seen.put(allocator, name, {});
    try names.append(allocator, name);
}

fn addQualified(
    allocator: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    seen: *std.StringHashMapUnmanaged(void),
    namespace: []const u8,
    name: []const u8,
) !void {
    const qualified = try std.fmt.allocPrint(allocator, "{s}__{s}", .{ namespace, name });
    try addUnique(allocator, names, seen, qualified);
}
