//! 循環取り込みの文脈別コピー変体と関数内取り込みのインライン展開を構築する。
//! module_graph.zig の Loader と状態を共有するため、ここでは Loader を
//! 引数に取る自由関数として実装する（Issue #73 / #74）。

const std = @import("std");
const ast = @import("../frontend/ast.zig");
const parser = @import("../frontend/parser.zig");
const token_mod = @import("../frontend/token.zig");
const module_graph = @import("module_graph.zig");
const builtin_catalog = @import("builtin_catalog.zig");

const Loader = module_graph.Loader;
const Import = module_graph.Import;
const LoadedModule = module_graph.LoadedModule;
const orMode = module_graph.orMode;
const modeEql = module_graph.modeEql;

/// 循環取り込みの再展開コピーに文脈別のエントリ変体を構築する。
/// 公式は循環取り込み位置で有効だったモードを初期モードとして対象の
/// 変換済みトークンを再解析する。コピー内で実行される入れ子の実効辺
/// （対象がコピー元より後に展開される辺）でも同じずれが起き得るため、
/// （モジュール, 初期モード）単位の変体として再帰的に用意する。
/// 変数・関数シンボルは本体側と同一モジュールスコープで共有される。
pub fn buildCopyVariants(loader: *Loader) !void {
    for (loader.modules.items) |module| {
        for (module.imports) |*item| {
            if (!item.effective or !item.cyclic) continue;
            item.variant = try variantForSite(loader, item.target.?, item.site_mode, module.path, item.span);
        }
    }
}

/// コピーの解析開始モード（取り込み文位置のモード）が対象の本体側
/// 解析開始モード（初期＋強制）と異なる場合、またはコピー内で除去
/// される実効辺が本体側の解析へtailモードを残していた場合に変体を
/// 構築し、対象モジュール variants 内のindexを返す。共有本体の
/// 解析結果がコピーと一致する場合は null を返す。
fn variantForSite(loader: *Loader, target: u32, ambient: token_mod.Mode, site_path: []const u8, site_span: ast.Span) anyerror!?u32 {
    const target_module = loader.modules.items[target];
    const target_start = orMode(target_module.parse_initial, target_module.forced_mode);
    // 拡張子由来の強制モードはファイルの属性なのでコピー側でも有効。
    // 共有判定は文脈モードへ強制分を重ねた実効開始モードで比較する。
    const effective_initial = orMode(ambient, target_module.forced_mode);
    var shareable = modeEql(effective_initial, target_start);
    if (shareable) {
        // コピーでは、コピー元より先に展開済みのモジュールへの取り込み
        // 文が除去される。その辺が本体側の解析で後続文へ残したtail
        // モードがコピーの初期モードに未包含なら、コピーの途中モードは
        // 本体と異なる。モードは単調に有効化されるため、包含されてい
        // るtailの除去は後続へ影響しない。
        for (target_module.imports) |item| {
            if (!item.effective) continue;
            const nested = loader.modules.items[item.target.?];
            if (nested.expand_order > target_module.expand_order) continue;
            if ((item.tail_mode.dncl and !effective_initial.dncl) or
                (item.tail_mode.dncl2 and !effective_initial.dncl2) or
                (item.tail_mode.indent and !effective_initial.indent))
            {
                shareable = false;
                break;
            }
        }
    }
    if (shareable) return null;
    for (target_module.variants.items, 0..) |variant, index| {
        if (modeEql(variant.initial_mode, effective_initial)) return @intCast(index);
    }
    // 第1パスは初期モードのみで、取り込み文位置と文由来モードを得る。
    // コピー内で実行される入れ子辺の終端モードは位置へ適用し直す。
    const probe = parser.parseWithMode(loader.backing_allocator, target_module.source, target_module.path, .{
        .forced = target_module.forced_mode,
        .initial = effective_initial,
        .builtin_commands = &builtin_catalog.function_names,
        .has_exported_range_function = loader.has_exported_range_function,
        .imported_commands = target_module.imported_commands,
        .command_shadows = target_module.command_shadows,
    }) catch |err| {
        try loader.importDiagnosticAt(site_span, site_path, "循環取り込みの再展開コピーを文脈の構文モードで解析できません");
        return err;
    };
    // 文を持たない対象はコピーしても同じ結果になるため共有本体を使う。
    if (probe.root == null) {
        var probe_mut = probe;
        probe_mut.deinit();
        return null;
    }
    const variant_index: u32 = @intCast(target_module.variants.items.len);
    // 循環で自分自身へ戻る辺があっても終了するよう、解析前に登録する。
    try target_module.variants.append(loader.allocator, .{
        .initial_mode = effective_initial,
        .parse = probe,
        .imports = try loader.allocator.dupe(Import, target_module.imports),
    });
    var tail_modes: std.ArrayList(parser.TailMode) = .empty;
    var cumulative: token_mod.Mode = .{};
    for (target_module.variants.items[variant_index].imports) |*vitem| {
        if (!vitem.effective) continue;
        const nested = loader.modules.items[vitem.target.?];
        // ベース側の辺（対象がコピー元より先に展開済み）はコピー内で
        // 除去されるため、コピーの解析モードへも実行にも寄与しない。
        if (nested.expand_order <= target_module.expand_order) continue;
        var site_mode = cumulative;
        for (probe.import_modes) |record| {
            if (record.position == vitem.span.start) {
                site_mode = orMode(site_mode, record.own_mode);
                break;
            }
        }
        vitem.site_mode = site_mode;
        vitem.variant = try variantForSite(loader, vitem.target.?, site_mode, target_module.path, vitem.span);
        const tail = if (vitem.variant) |nested_index|
            nested.variants.items[nested_index].parse.final_mode
        else if (nested.parsed) |nested_parsed|
            nested_parsed.final_mode
        else
            token_mod.Mode{};
        cumulative = orMode(cumulative, tail);
        vitem.tail_mode = tail;
        try tail_modes.append(loader.allocator, .{ .position = vitem.span.start, .mode = tail });
    }
    if (tail_modes.items.len > 0) {
        const reparsed = parser.parseWithMode(loader.backing_allocator, target_module.source, target_module.path, .{
            .forced = target_module.forced_mode,
            .initial = ambient,
            .tail_modes = tail_modes.items,
            .builtin_commands = &builtin_catalog.function_names,
            .has_exported_range_function = loader.has_exported_range_function,
            .imported_commands = target_module.imported_commands,
            .command_shadows = target_module.command_shadows,
        }) catch |err| {
            try loader.importDiagnosticAt(site_span, site_path, "循環取り込みの再展開コピーを文脈の構文モードで解析できません");
            return err;
        };
        target_module.variants.items[variant_index].parse.deinit();
        target_module.variants.items[variant_index].parse = reparsed;
    }
    return variant_index;
}

/// 関数本体内の実効取り込み文へ、取り込み先トップレベル文の複製を接続する。
/// 公式は取り込み先トークンをその位置へ展開するため、関数内では
/// 取り込み先の変数宣言・文が呼び出し元関数のローカルになる。
/// 複製内の取り込み文も関数内へ落ちるため再帰的に展開を接続する。
pub fn attachInlineExpansions(loader: *Loader, entry: u32) !void {
    var budget = ExpansionBudget{ .depths = try loader.allocator.alloc(usize, loader.modules.items.len) };
    @memset(budget.depths, 0);
    for (loader.modules.items) |module| {
        const parsed = module.parsed orelse continue;
        const root = parsed.root orelse continue;
        try attachSiteExpansions(loader, module.imports, root, false, entry, module.path, &budget, 0, 1);
        for (module.variants.items) |*variant| {
            const vroot = variant.parse.root orelse continue;
            try attachSiteExpansions(loader, variant.imports, vroot, false, entry, module.path, &budget, 0, 1);
        }
    }
    try checkExpansionDepth(loader);
}

/// 展開の構築中に合成後のAST深さを追跡する。展開は取り込み元ASTの途中へ
/// 接続されるため、`parser.parseWithMode`のファイル単体検査では合成後の深さを
/// 測れず、また複製を作る再帰自体が深い非循環チェーンでスタックを使い切る。
/// 構築しながら「取り込み元での位置 + 取り込み先のAST深さ」を積み上げ、上限を
/// 超える辺は展開せず診断へ変換する。
const ExpansionBudget = struct {
    /// モジュール索引ごとのAST深さ（0は未計算）。
    depths: []usize,

    fn depthOf(self: *ExpansionBudget, loader: *Loader, module: *LoadedModule) !usize {
        if (self.depths[module.index] == 0) {
            const root = if (module.parsed) |parsed| parsed.root else null;
            self.depths[module.index] = if (root) |node| try astDepth(loader.allocator, node) else 1;
        }
        return self.depths[module.index];
    }
};

/// `children`だけを辿ったASTの最大深さ。展開子は別モジュールなので数えない。
fn astDepth(allocator: std.mem.Allocator, root: *ast.Node) std.mem.Allocator.Error!usize {
    const Frame = struct { node: *ast.Node, index: usize, depth: usize };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .node = root, .index = 0, .depth = 1 });
    var deepest: usize = 1;
    while (stack.items.len > 0) {
        const top = stack.items[stack.items.len - 1];
        if (top.index >= top.node.children.len) {
            _ = stack.pop();
            continue;
        }
        stack.items[stack.items.len - 1].index += 1;
        const child = top.node.children[top.index];
        if (top.depth + 1 > deepest) deepest = top.depth + 1;
        try stack.append(allocator, .{ .node = child, .index = 0, .depth = top.depth + 1 });
    }
    return deepest;
}

/// 展開子を接続した後は、childrenとexpansionを合わせた実効の深さが
/// ファイル単体の解析時検査より深くなる。意味解析とloweringは展開を
/// 呼び出し元の再帰途中から走査するため、合成後の深さを測り直す。
/// 検査自体を再帰にすると同じクラッシュを起こすため明示的なスタックで測る。
fn checkExpansionDepth(loader: *Loader) !void {
    for (loader.modules.items) |module| {
        const parsed = module.parsed orelse continue;
        if (parsed.root) |root| {
            if (try exceedCombinedDepth(loader.allocator, root)) |span| {
                try loader.nestingDiagnosticAt(span, module.path, "式や命令の入れ子が深すぎます");
            }
        }
        for (module.variants.items) |*variant| {
            const vroot = variant.parse.root orelse continue;
            if (try exceedCombinedDepth(loader.allocator, vroot)) |span| {
                try loader.nestingDiagnosticAt(span, module.path, "式や命令の入れ子が深すぎます");
            }
        }
    }
}

/// childrenとexpansionを合わせた深さが上限を超えたとき、最深部の位置を返す。
/// `expansion`の子は別モジュールの複製なので、その`span`は診断へ渡す
/// `module.path`のソース位置ではない。展開へ入る辺を越えたら、その辺を
/// 持つ取り込み文（診断対象モジュール側のノード）の位置を返す。
fn exceedCombinedDepth(allocator: std.mem.Allocator, root: *ast.Node) std.mem.Allocator.Error!?ast.Span {
    const Frame = struct { node: *ast.Node, index: usize, origin: *ast.Node };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .node = root, .index = 0, .origin = root });
    while (stack.items.len > 0) {
        const top = stack.items[stack.items.len - 1];
        if (top.index >= top.node.children.len + top.node.expansion.len) {
            _ = stack.pop();
            continue;
        }
        stack.items[stack.items.len - 1].index += 1;
        const in_children = top.index < top.node.children.len;
        const child = if (in_children)
            top.node.children[top.index]
        else
            top.node.expansion[top.index - top.node.children.len];
        if (stack.items.len + 1 > parser.max_ast_depth) return (if (in_children) child else top.origin).span;
        try stack.append(allocator, .{
            .node = child,
            .index = 0,
            .origin = if (in_children) child else top.origin,
        });
    }
    return null;
}

fn attachSiteExpansions(
    loader: *Loader,
    imports: []Import,
    node: *ast.Node,
    in_function: bool,
    entry: u32,
    module_path: []const u8,
    budget: *ExpansionBudget,
    accumulated: usize,
    depth: usize,
) !void {
    if (node.kind == .import and in_function) {
        for (imports) |*item| {
            if (item.span.start != node.span.start) continue;
            if (item.effective) if (item.target) |target| {
                const target_module = loader.modules.items[target];
                // エントリモジュールは本体側のトップレベル実行で変数が
                // グローバル生成済みのため、コピー内でも隠さない。
                if (target_module.kind == .nako3) {
                    if (target != entry) target_module.expands_in_function = true;
                    const target_depth = try budget.depthOf(loader, target_module);
                    if (accumulated + depth + target_depth > parser.max_ast_depth) {
                        // 合成後の深さが上限を超える辺は展開しない。構築を
                        // 続けると意味解析より先に複製の再帰が深くなる。
                        try loader.nestingDiagnosticAt(node.span, module_path, "式や命令の入れ子が深すぎます");
                    } else {
                        const chain = try loader.allocator.alloc(bool, loader.modules.items.len);
                        @memset(chain, false);
                        node.expansion = try copyExpansion(loader, target_module, item.variant, entry, chain, budget, accumulated + depth + 1);
                    }
                }
            };
            break;
        }
    }
    const child_in_function = in_function or node.kind == .function_definition or
        node.kind == .test_definition or node.kind == .anonymous_function;
    for (node.children) |child| try attachSiteExpansions(loader, imports, child, child_in_function, entry, module_path, budget, accumulated, depth + 1);
}

/// 実効取り込みサイト用に、取り込み先トップレベル文を複製する。
/// 複製内の取り込み文は全て関数内へ落ちるため、実効辺には再帰的に
/// 展開を接続する。chain はこの展開系で複製中のモジュールを表し、
/// 公式のfilePathガード相当として系内で既出の対象への辺は
/// 展開しない（取り込み文は残るが展開子は空＝実行時に何もしない）。
fn copyExpansion(
    loader: *Loader,
    module: *LoadedModule,
    variant_index: ?u32,
    entry: u32,
    chain: []bool,
    budget: *ExpansionBudget,
    accumulated: usize,
) anyerror![]const *ast.Node {
    if (chain[module.index]) return &.{};
    chain[module.index] = true;
    defer chain[module.index] = false;
    const imports = if (variant_index) |v| module.variants.items[v].imports else module.imports;
    const root = if (variant_index) |v| module.variants.items[v].parse.root else module.parsed.?.root;
    const source_root = root orelse return &.{};
    const children = try loader.allocator.alloc(*ast.Node, source_root.children.len);
    for (source_root.children, 0..) |child, index| children[index] = try copySubtree(loader, child);
    for (children) |child| try attachCopyExpansions(loader, imports, child, entry, chain, module.path, budget, accumulated, 1);
    return children;
}

fn attachCopyExpansions(
    loader: *Loader,
    imports: []Import,
    node: *ast.Node,
    entry: u32,
    chain: []bool,
    module_path: []const u8,
    budget: *ExpansionBudget,
    accumulated: usize,
    depth: usize,
) !void {
    if (node.kind == .import and node.expansion.len == 0) {
        for (imports) |*item| {
            if (item.span.start != node.span.start) continue;
            if (item.effective) if (item.target) |target| {
                const target_module = loader.modules.items[target];
                if (target_module.kind == .nako3 and !chain[target]) {
                    if (target != entry) target_module.expands_in_function = true;
                    const target_depth = try budget.depthOf(loader, target_module);
                    if (accumulated + depth + target_depth > parser.max_ast_depth) {
                        try loader.nestingDiagnosticAt(node.span, module_path, "式や命令の入れ子が深すぎます");
                    } else {
                        node.expansion = try copyExpansion(loader, target_module, item.variant, entry, chain, budget, accumulated + depth + 1);
                    }
                }
            };
            break;
        }
    }
    // node.expansion は copyExpansion で作成時に対象モジュール自身の辺で
    // 処理済み。ここで外側モジュールのimportsで再走査すると、循環ガードで
    // 空にした取り込み文が位置一致で別対象として再展開され無限再帰する。
    for (node.children) |child| try attachCopyExpansions(loader, imports, child, entry, chain, module_path, budget, accumulated, depth + 1);
}

fn copySubtree(loader: *Loader, node: *ast.Node) anyerror!*ast.Node {
    const copy = try loader.allocator.create(ast.Node);
    copy.* = node.*;
    if (node.children.len > 0) {
        const children = try loader.allocator.alloc(*ast.Node, node.children.len);
        for (node.children, 0..) |child, index| children[index] = try copySubtree(loader, child);
        copy.children = children;
    }
    if (node.arguments.len > 0) copy.arguments = try loader.allocator.dupe(ast.Argument, node.arguments);
    if (node.expansion.len > 0) {
        const expansion = try loader.allocator.alloc(*ast.Node, node.expansion.len);
        for (node.expansion, 0..) |child, index| expansion[index] = try copySubtree(loader, child);
        copy.expansion = expansion;
    }
    return copy;
}
