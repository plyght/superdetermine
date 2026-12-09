const std = @import("std");
const oid = @import("oid.zig");
const cdc = @import("cdc.zig");
const object = @import("object.zig");
const store = @import("store.zig");
const workspace = @import("workspace.zig");
const oplog = @import("oplog.zig");
const opdag = @import("opdag.zig");
const git = @import("git.zig");
const diff = @import("diff.zig");
const branches = @import("branches.zig");
const config = @import("config.zig");
const merge = @import("merge.zig");
const replay = @import("replay.zig");
const history = @import("history.zig");
const watch = @import("watch.zig");
const moment = @import("moment.zig");
const verdict = @import("verdict.zig");
const revspec = @import("revspec.zig");
const checks = @import("checks.zig");
const readset = @import("readset.zig");
const warrant = @import("warrant.zig");
const tracer = @import("tracer.zig");
const grade = @import("grade.zig");
const probe = @import("probe.zig");
const sched = @import("sched.zig");
const rewind = @import("rewind.zig");
const freshness = @import("freshness.zig");
const fork = @import("fork.zig");
const recap = @import("recap.zig");
const flow = @import("flow.zig");
const superpose = @import("superpose.zig");
const hook = @import("hook.zig");
const live = @import("live.zig");
const mesh = @import("mesh.zig");
const net = @import("net.zig");
const ignore = @import("ignore.zig");
const settings = @import("settings.zig");
const index = @import("index.zig");
const provenance = @import("provenance.zig");
const attribution = @import("attribution.zig");
const agentscan = @import("agentscan.zig");
const update = @import("update.zig");
const gc = @import("gc.zig");
const integrity = @import("integrity.zig");
const purge = @import("purge.zig");
const blame = @import("blame.zig");
const completions = @import("completions.zig");
const absorb = @import("absorb.zig");
const lfs = @import("lfs.zig");
const attest = @import("attest.zig");
const proc = @import("proc.zig");
const seal = @import("seal.zig");
const keyring = @import("keyring.zig");
const share = @import("share.zig");
const wormhole = @import("wormhole.zig");
const ui = @import("ui.zig");
const discovery = @import("discovery.zig");
const apricot_bridge = @import("apricot_bridge.zig");
const worktrees = @import("worktrees.zig");
const transfer = @import("transfer.zig");
const stack = @import("stack.zig");
const resolution = @import("resolution.zig");
const lazy = @import("lazy.zig");
const ipnet = std.Io.net;

const Oid = oid.Oid;
const Store = store.Store;

const version = @import("build_options").version;

const Flag = struct { name: []const u8, desc: []const u8 };
const Example = struct { cmd: []const u8, note: []const u8 = "" };
const Entry = struct {
    name: []const u8,
    alias: []const u8 = "",
    args: []const u8 = "",
    desc: []const u8,
    example: []const u8 = "",
    flags: []const Flag = &.{},
    examples: []const Example = &.{},
};
const Section = struct { title: []const u8, entries: []const Entry };

const usage_col: usize = blk: {
    var widest: usize = 0;
    for (sections) |section| {
        for (section.entries) |e| {
            const used = e.name.len + (if (e.args.len != 0) 1 + e.args.len else 0);
            if (used > widest) widest = used;
        }
    }
    break :blk widest + 2;
};

const repo_url = "https://github.com/plyght/superdetermine";

const everyday = [_][]const []const u8{
    &.{ "save", "status", "diff", "log", "undo" },
    &.{ "green", "back", "grade", "probe" },
    &.{ "new", "switch", "merge" },
    &.{ "clone", "push", "pull" },
    &.{"init"},
};

const short_name_col: usize = 10;
const short_example_col: usize = blk: {
    @setEvalBranchQuota(20_000);
    var widest: usize = 0;
    for (everyday) |group| {
        for (group) |name| {
            const e = findEntry(name) orelse continue;
            if (e.example.len > widest) widest = e.example.len;
        }
    }
    break :blk widest + 3;
};

fn findEntry(name: []const u8) ?Entry {
    for (sections) |section| {
        for (section.entries) |e| {
            if (eq(e.name, name)) return e;
        }
    }
    return null;
}

const sections = [_]Section{
    .{ .title = "everyday", .entries = &.{
        .{
            .name = "save",
            .alias = "sv",
            .args = "[-m msg]",
            .desc = "checkpoint the working tree",
            .example = "-m \"fix parser\"",
            .flags = &.{
                .{ .name = "-m, --message <msg>", .desc = "name this change; without it the change is unnamed" },
            },
            .examples = &.{
                .{ .cmd = "sdt save", .note = "checkpoint everything, unnamed" },
                .{ .cmd = "sdt save -m \"fix parser\"", .note = "checkpoint with a name" },
                .{ .cmd = "sdt describe -m \"fix parser\"", .note = "name it later" },
            },
        },
        .{
            .name = "status",
            .alias = "st",
            .desc = "what changed since the last save",
            .flags = &.{
                .{ .name = "--json", .desc = "machine-readable output" },
            },
            .examples = &.{
                .{ .cmd = "sdt status" },
                .{ .cmd = "sdt status --json | jq '.[].path'" },
            },
        },
        .{
            .name = "diff",
            .alias = "d",
            .args = "[<ref> | <a>..<b>]",
            .desc = "line-level diff vs the last save, or between states",
            .example = "@green",
            .examples = &.{
                .{ .cmd = "sdt diff", .note = "working tree vs the last save" },
                .{ .cmd = "sdt diff @green", .note = "working tree vs the last state that passed" },
                .{ .cmd = "sdt diff @2h..@save", .note = "between two states" },
            },
        },
        .{ .name = "show", .alias = "sh", .args = "<ref>", .desc = "what one change or moment contains" },
        .{ .name = "cat", .args = "<ref>:<path>", .desc = "one file's content as of any state" },
        .{
            .name = "log",
            .alias = "l",
            .desc = "the change history",
            .flags = &.{
                .{ .name = "--json", .desc = "machine-readable output" },
            },
            .examples = &.{
                .{ .cmd = "sdt log" },
                .{ .cmd = "sdt log --json | jq '.[0].id'" },
            },
        },
        .{ .name = "describe", .alias = "desc", .args = "-m msg [--at]", .desc = "name or rename any change" },
    } },
    .{ .title = "branches and worktrees", .entries = &.{
        .{
            .name = "new",
            .alias = "n",
            .args = "<name> [@ref]",
            .desc = "branch off here and switch to it",
            .example = "fix-parser",
            .examples = &.{
                .{ .cmd = "sdt new fix-parser", .note = "branch from here" },
                .{ .cmd = "sdt new fix-parser @green", .note = "branch from the last state that passed" },
            },
        },
        .{
            .name = "switch",
            .alias = "sw",
            .args = "<name>",
            .desc = "move to another branch (auto-saves)",
            .example = "main",
            .examples = &.{
                .{ .cmd = "sdt switch main", .note = "unsaved edits are saved first, nothing is lost" },
            },
        },
        .{ .name = "branch", .alias = "b", .args = "[-d name]", .desc = "list branches, or delete one" },
        .{ .name = "work", .alias = "wt", .args = "<dir> [--at <ref>]", .desc = "instant copy-on-write worktree" },
        .{ .name = "work list", .args = "[--all] [--json]", .desc = "every worktree, its branch, and what is unsaved" },
        .{ .name = "work status", .args = "[<dir|name>] [--json]", .desc = "one worktree in detail, or all of them" },
        .{ .name = "work merge", .args = "<dir|name>", .desc = "bring a worktree's saved changes back here" },
        .{ .name = "work remove", .args = "<dir|name> [--force]", .desc = "set a worktree aside (refuses unsaved edits)" },
        .{ .name = "work restore", .args = "<dir|name>", .desc = "put a removed worktree back" },
        .{ .name = "restore", .alias = "rs", .args = "<file>... [--at ref]", .desc = "put one file back, from the last save or any state" },
        .{
            .name = "merge",
            .alias = "mg",
            .args = "<branch>",
            .desc = "merge another branch into this one",
            .example = "fix-parser",
            .examples = &.{
                .{ .cmd = "sdt merge fix-parser" },
                .{ .cmd = "sdt super", .note = "afterwards: paths that hold more than one version" },
            },
        },
        .{ .name = "resolve", .alias = "res", .args = "<file>", .desc = "mark a conflict resolved (--abort, --list, --forget <id>)" },
        .{ .name = "revert", .alias = "rev", .desc = "undo a change as a new change" },
        .{ .name = "absorb", .alias = "ab", .args = "[-- <paths>]", .desc = "fold edits into the changes they belong to" },
    } },
    .{ .title = "stacked branches", .entries = &.{
        .{ .name = "stack", .alias = "sk", .desc = "this stack, base to tip, with each branch's grade" },
        .{ .name = "stack add", .args = "<branch> --on <parent>", .desc = "stack a branch on its parent" },
        .{ .name = "stack remove", .args = "<branch>", .desc = "take a branch out of its stack" },
        .{ .name = "stack rebase", .desc = "replay every branch onto its rewritten parent, in order" },
        .{ .name = "stack merge", .args = "[--into <base>]", .desc = "merge the stack into the base branch, bottom up" },
        .{ .name = "stack squash", .args = "[branch] [-m msg]", .desc = "collapse one level's changes into one" },
    } },
    .{ .title = "reshaping history", .entries = &.{
        .{ .name = "point", .alias = "pt", .args = "<ref>", .desc = "move this branch's tip to any ref" },
        .{ .name = "rebase", .alias = "rb", .args = "<ref>", .desc = "replay this branch onto a new base" },
        .{ .name = "amend", .alias = "am", .args = "[--at ref]", .desc = "fold working edits into a named change" },
        .{ .name = "squash", .alias = "sq", .args = "[n] [--at] [-m]", .desc = "collapse adjacent changes into one" },
        .{ .name = "split", .alias = "spl", .args = "[ref] -- <paths>", .desc = "split one change in two, by path or hunk" },
        .{ .name = "drop", .alias = "dr", .args = "[ref]", .desc = "remove a change, keep its edits in the tree" },
        .{ .name = "reorder", .alias = "ro", .args = "<order...>", .desc = "reorder the last changes, 1 = oldest" },
        .{ .name = "take", .alias = "tk", .args = "<ref>", .desc = "copy a change from another branch onto this one" },
        .{ .name = "move", .alias = "mv", .args = "<ref> <branch>", .desc = "move a change onto another branch" },
    } },
    .{ .title = "authorship", .entries = &.{
        .{ .name = "blame", .alias = "bl", .args = "<file>", .desc = "per-line authorship, incl. agent/prompt" },
        .{ .name = "provenance", .alias = "prov", .desc = "which agent/prompt produced each change" },
        .{ .name = "why", .args = "<file>", .desc = "who last authored a file" },
    } },
    .{ .title = "undo", .entries = &.{
        .{
            .name = "undo",
            .alias = "u",
            .desc = "revert the last operation, whole repo",
            .examples = &.{
                .{ .cmd = "sdt undo", .note = "any operation: a merge, a rebase, a rewind, a purge" },
                .{ .cmd = "sdt redo", .note = "put it back" },
            },
        },
        .{ .name = "redo", .alias = "r", .desc = "reapply what you just undid" },
    } },
    .{ .title = "what worked", .entries = &.{
        .{
            .name = "green",
            .alias = "gn",
            .desc = "rewind to the last state that passed",
            .examples = &.{
                .{ .cmd = "sdt green", .note = "same as sdt rewind @green" },
                .{ .cmd = "sdt undo", .note = "if that was not the state you wanted" },
            },
        },
        .{
            .name = "back",
            .alias = "bk",
            .args = "[n]",
            .desc = "rewind n moments, default 1",
            .example = "2",
            .examples = &.{
                .{ .cmd = "sdt back", .note = "one moment back" },
                .{ .cmd = "sdt back 3", .note = "three moments back" },
            },
        },
        .{ .name = "rewind", .alias = "rw", .args = "<ref>", .desc = "rewind to any @ref (--dry-run)" },
        .{ .name = "moments", .alias = "mo", .args = "[-n N] [--path f] [--json]", .desc = "captured states, their age and their verdicts" },
        .{
            .name = "grade",
            .alias = "gd",
            .args = "[git-ref]",
            .desc = "grade now, or any git ref; --on automates",
            .flags = &.{
                .{ .name = "--on, --off", .desc = "grade every moment in the background, or stop" },
                .{ .name = "--once", .desc = "one background pass, then exit" },
                .{ .name = "--fast, --full", .desc = "pick the fast or the full check when both are configured" },
                .{ .name = "--install, --uninstall", .desc = "run the background grader as a login service" },
                .{ .name = "--repo <dir>", .desc = "grade another repo" },
                .{ .name = "--json", .desc = "machine-readable verdict" },
            },
            .examples = &.{
                .{ .cmd = "sdt grade", .note = "run the repo's check on the tree as it is now" },
                .{ .cmd = "sdt grade --on", .note = "grade every captured moment from now on" },
                .{ .cmd = "sdt grade HEAD~3", .note = "grade a git ref" },
            },
        },
        .{
            .name = "probe",
            .alias = "pb",
            .args = "<ref>[..<ref>] [-- <cmd>]",
            .desc = "run a command against a state in a clone; a range bisects",
            .example = "@green..@save",
            .flags = &.{
                .{ .name = "-j, --jobs <n>", .desc = "bisect n states at once" },
                .{ .name = "--rerun", .desc = "ignore cached verdicts" },
                .{ .name = "--json", .desc = "machine-readable result" },
                .{ .name = "-- <cmd>", .desc = "the command to run; defaults to the repo's check" },
            },
            .examples = &.{
                .{ .cmd = "sdt probe @2h", .note = "run the check against the state two hours ago" },
                .{ .cmd = "sdt probe @green..@save -- bun test", .note = "bisect: which moment flipped it" },
            },
        },
        .{ .name = "doctor", .alias = "doc", .desc = "what is on, what is degraded, and why" },
        .{ .name = "recap", .alias = "rc", .args = "[@ref..]", .desc = "green and red spans, and what thrashed" },
    } },
    .{ .title = "conflicts", .entries = &.{
        .{ .name = "super", .alias = "sp", .args = "[path]", .desc = "paths holding more than one version" },
        .{ .name = "collapse", .alias = "cp", .args = "<path> <A|--greenest>", .desc = "keep one; nothing is deleted" },
        .{ .name = "note", .args = "<f>:<n> <text>", .desc = "annotate a line for whoever has it next" },
        .{ .name = "notes", .desc = "every annotation recorded here" },
    } },
    .{ .title = "secrets", .entries = &.{
        .{ .name = "seal", .alias = "sl", .args = "<path>", .desc = "seal a .env-style file" },
        .{ .name = "unseal", .alias = "us", .desc = "write the plaintext back out" },
        .{ .name = "key", .alias = "k", .args = "<cmd>", .desc = "new | show | add | remove | list" },
        .{ .name = "rotate", .alias = "rot", .desc = "new repo key, re-wrapped to every member" },
    } },
    .{ .title = "sharing", .entries = &.{
        .{ .name = "send", .alias = "snd", .desc = "peer-to-peer on this network, via a code" },
        .{ .name = "send", .args = "<ref>", .desc = "one exact state, with its check and verdict" },
        .{ .name = "send --file", .args = "<f>", .desc = "one sealed file, no network at all" },
        .{ .name = "send --link", .args = "<dir>", .desc = "static files you upload anywhere" },
        .{ .name = "get", .alias = "g", .args = "<code|url|file> [--thin]", .desc = "the other side of all three" },
        .{ .name = "relay", .alias = "rv", .desc = "run a meeting point for internet transfers" },
    } },
    .{ .title = "peers and servers", .entries = &.{
        .{ .name = "mesh", .alias = "mp", .desc = "live multiplayer: every peer a writer, no server" },
        .{ .name = "mesh open", .desc = "start a room here and print its secret" },
        .{ .name = "mesh join", .args = "<secret> [--thin]", .desc = "join the room that secret names" },
        .{ .name = "serve", .alias = "srv", .args = "[port]", .desc = "share this repo's objects over TCP" },
        .{ .name = "serve --link", .args = "<dir>", .desc = "host a `send --link` export over HTTP" },
        .{ .name = "fetch", .alias = "f", .args = "<src> | --all", .desc = "sparse-pull a branch; --all fills a thin store" },
        .{ .name = "watch", .desc = "experimental: auto-save on every change" },
        .{ .name = "hook", .args = "[install]", .desc = "tell a coding agent whether its work passed" },
    } },
    .{ .title = "git", .entries = &.{
        .{
            .name = "clone",
            .alias = "cl",
            .args = "<src> [dir] [--thin]",
            .desc = "a git repo, share URL, bundle, or served host:port",
            .example = "git@github.com:you/repo",
            .flags = &.{
                .{ .name = "--thin", .desc = "hold history whole, fetch file contents on demand" },
            },
            .examples = &.{
                .{ .cmd = "sdt clone https://github.com/you/repo.git" },
                .{ .cmd = "sdt clone --thin https://github.com/you/repo.git", .note = "fast start, contents arrive as needed" },
                .{ .cmd = "sdt clone host:7777 repo", .note = "from a repo someone is serving" },
            },
        },
        .{ .name = "import", .args = "<repo>", .desc = "pull a git repo's HEAD into superdetermine" },
        .{ .name = "export", .args = "<repo> [--force]", .desc = "write superdetermine HEAD out as git commits" },
        .{ .name = "sync", .args = "<dir> [--force]", .desc = "mirror HEAD into the colocated .git" },
        .{
            .name = "push",
            .alias = "ps",
            .args = "[remote] [branch]",
            .desc = "push to a git remote with your existing git credentials",
            .flags = &.{
                .{ .name = "--require-green", .desc = "refuse to push a tree whose last verdict was red" },
                .{ .name = "--no-require-green", .desc = "push regardless of the verdict" },
                .{ .name = "-f, --force", .desc = "overwrite the remote branch" },
                .{ .name = "-v, --verbose", .desc = "show git's own output" },
            },
            .examples = &.{
                .{ .cmd = "sdt push", .note = "origin, current branch" },
                .{ .cmd = "sdt push origin main --require-green" },
            },
        },
        .{
            .name = "pull",
            .alias = "pl",
            .args = "[remote] [branch]",
            .desc = "fetch and merge from a git remote",
            .flags = &.{
                .{ .name = "-v, --verbose", .desc = "show git's own output" },
            },
            .examples = &.{
                .{ .cmd = "sdt pull", .note = "origin, current branch" },
                .{ .cmd = "sdt pull origin main" },
            },
        },
        .{ .name = "attest", .alias = "at", .args = "[ref] [--dry-run]", .desc = "post the warrant as a GitHub commit status" },
        .{ .name = "lfs", .args = "<cmd>", .desc = "git-lfs interop" },
    } },
    .{ .title = "housekeeping", .entries = &.{
        .{
            .name = "init",
            .desc = "create a superdetermine repo here",
            .flags = &.{
                .{ .name = "--watch", .desc = "register a background watcher" },
                .{ .name = "--no-watch", .desc = "skip background registration (the default)" },
            },
            .examples = &.{
                .{ .cmd = "sdt init", .note = "in an existing git repo too; git keeps working" },
                .{ .cmd = "sdt setup", .note = "then: three questions, including the check to grade with" },
            },
        },
        .{ .name = "gc", .args = "[--dry-run]", .desc = "reclaim unreachable objects" },
        .{ .name = "purge", .args = "<path...>", .desc = "erase a path from all history, then gc" },
        .{ .name = "setup", .desc = "answer three questions and be configured" },
        .{ .name = "config", .alias = "cfg", .args = "[name] [value]", .desc = "every setting, by name" },
        .{ .name = "completions", .alias = "comp", .args = "<shell>", .desc = "fish | zsh | bash" },
        .{ .name = "update", .desc = "update sdt (--nightly for the latest build)" },
        .{ .name = "version", .desc = "print the version" },
    } },
};

/// True when any argument asks for help. Checked before dispatch, so it holds
/// for every subcommand rather than the three that remembered to look.
fn wantsHelp(rest: []const []const u8) bool {
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        // Everything after `--` is a pathspec, and a message is free text, so
        // neither can ask for help. `sdt save -m -h` saves under that message.
        if (eq(rest[i], "--")) return false;
        if (eq(rest[i], "-m") or eq(rest[i], "--message")) {
            i += 1;
            continue;
        }
        if (eq(rest[i], "-h") or eq(rest[i], "--help")) return true;
    }
    return false;
}

/// Print one command's usage line. Falls back to the full listing for a name
/// the table does not carry.
fn printCommandHelp(w: *std.Io.Writer, cmd: []const u8) !void {
    if (eq(cmd, "work")) return printWorkUsage(w);
    const e = findEntry(cmd) orelse return printShort(w);
    try w.print("{s}sdt {s}:{s} {s}{s}{s}\n\n", .{ ui.on(.bold), e.name, ui.off(), ui.on(.dim), e.desc, ui.off() });
    try w.print("{s}Usage:{s} sdt {s}", .{ ui.on(.bold), ui.off(), e.name });
    if (e.args.len != 0) try w.print(" {s}{s}{s}", .{ ui.on(.dim), e.args, ui.off() });
    try w.writeAll("\n");
    if (e.flags.len != 0) {
        var widest: usize = 0;
        for (e.flags) |f| widest = @max(widest, f.name.len);
        try w.print("\n{s}Flags:{s}\n", .{ ui.on(.bold), ui.off() });
        for (e.flags) |f| {
            try w.print("  {s}{s}{s}", .{ ui.on(.cyan), f.name, ui.off() });
            try padTo(w, f.name.len, widest + 3);
            _ = try writeWrapped(w, f.desc, 2 + widest + 3, 2 + widest + 3);
            try w.writeAll("\n");
        }
    }
    if (e.examples.len != 0) {
        var widest: usize = 0;
        for (e.examples) |x| widest = @max(widest, x.cmd.len);
        try w.print("\n{s}Examples:{s}\n", .{ ui.on(.bold), ui.off() });
        for (e.examples) |x| {
            try w.print("  {s}", .{x.cmd});
            if (x.note.len != 0) {
                try padTo(w, x.cmd.len, widest + 3);
                try w.writeAll(ui.on(.dim));
                _ = try writeWrapped(w, x.note, 2 + widest + 3, 2 + widest + 3);
                try w.writeAll(ui.off());
            }
            try w.writeAll("\n");
        }
    }
    if (e.alias.len != 0) try w.print("\n{s}Alias:{s} sdt {s}\n", .{ ui.on(.bold), ui.off(), e.alias });
}

fn printHeader(w: *std.Io.Writer) !void {
    try w.print("{s}sdt{s} keeps your code in superposition. {s}({s}){s}\n\n", .{
        ui.on(.bold), ui.off(), ui.on(.dim), version, ui.off(),
    });
    try w.print("{s}Usage:{s} sdt <command> {s}[...flags] [...args]{s}\n", .{ ui.on(.bold), ui.off(), ui.on(.dim), ui.off() });
}

fn printFooter(w: *std.Io.Writer) !void {
    try w.print("\nDocs and issues: {s}{s}{s}\n", .{ ui.on(.cyan), repo_url, ui.off() });
}

fn printAliasTail(w: *std.Io.Writer, alias: []const u8, col: usize, indent: usize) !void {
    if (alias.len == 0) return;
    if (col + "(sdt )".len + alias.len + 1 > ui.terminalWidth()) {
        try w.writeAll("\n");
        try w.splatByteAll(' ', indent);
    } else {
        try w.writeAll(" ");
    }
    try w.print("{s}(sdt {s}){s}", .{ ui.on(.dim), alias, ui.off() });
}

fn printShort(w: *std.Io.Writer) !void {
    try printHeader(w);
    try w.print("\n{s}Commands:{s}\n", .{ ui.on(.bold), ui.off() });
    const with_examples = ui.terminalWidth() >= 2 + short_name_col + short_example_col + 40;
    const at = 2 + short_name_col + (if (with_examples) short_example_col else 0);
    for (everyday, 0..) |group, gi| {
        if (gi != 0) try w.writeAll("\n");
        for (group) |name| {
            const e = findEntry(name) orelse continue;
            try w.print("  {s}{s}{s}", .{ ui.on(.cyan), e.name, ui.off() });
            try padTo(w, e.name.len, short_name_col);
            if (with_examples) {
                try w.print("{s}{s}{s}", .{ ui.on(.dim), e.example, ui.off() });
                try padTo(w, e.example.len, short_example_col);
            }
            const col = try writeWrapped(w, e.desc, at, at);
            try printAliasTail(w, e.alias, col, at);
            try w.writeAll("\n");
        }
    }
    try w.writeAll("\n");
    const foot = @max(at, 2 + "<command> --help".len + 2);
    try w.print("  {s}<command>{s} {s}--help{s}", .{ ui.on(.dim), ui.off(), ui.on(.cyan), ui.off() });
    try padTo(w, "<command> --help".len, foot - 2);
    _ = try writeWrapped(w, "flags and examples for one command", foot, foot);
    try w.writeAll("\n");
    try w.print("  {s}help{s} {s}--all{s}", .{ ui.on(.cyan), ui.off(), ui.on(.dim), ui.off() });
    try padTo(w, "help --all".len, foot - 2);
    _ = try writeWrapped(w, "every command, grouped", foot, foot);
    try w.writeAll("\n");
    try printFooter(w);
}

fn printUsage(w: *std.Io.Writer) !void {
    try printHeader(w);
    for (sections) |section| {
        try w.print("\n{s}{s}{s}\n", .{ ui.on(.bold), section.title, ui.off() });
        for (section.entries) |e| {
            try w.print("  {s}{s}{s}", .{ ui.on(.cyan), e.name, ui.off() });
            var used = e.name.len;
            if (e.args.len != 0) {
                try w.print(" {s}{s}{s}", .{ ui.on(.dim), e.args, ui.off() });
                used += 1 + e.args.len;
            }
            try padTo(w, used, usage_col);
            const col = try writeWrapped(w, e.desc, 2 + usage_col, 2 + usage_col);
            try printAliasTail(w, e.alias, col, 2 + usage_col);
            try w.writeAll("\n");
        }
    }
    try w.print("\n{s}--json{s} on status, log, moments, stack, probe, work list, and resolve --list. {s}NO_COLOR{s} is respected.\n", .{
        ui.on(.cyan), ui.off(), ui.on(.cyan), ui.off(),
    });
    try printFooter(w);
}

fn writeWrapped(w: *std.Io.Writer, text: []const u8, at: usize, indent: usize) !usize {
    const limit = ui.terminalWidth();
    var col = at;
    var first = true;
    var it = std.mem.splitScalar(u8, text, ' ');
    while (it.next()) |word| {
        if (!first and col + 1 + word.len > limit and limit > indent + word.len) {
            try w.writeAll("\n");
            try w.splatByteAll(' ', indent);
            col = indent;
        } else if (!first) {
            try w.writeAll(" ");
            col += 1;
        }
        try w.writeAll(word);
        col += word.len;
        first = false;
    }
    return col;
}

fn padTo(w: *std.Io.Writer, used: usize, target: usize) !void {
    try w.splatByteAll(' ', if (used >= target) 1 else target - used);
}

const default_author = "you <you@localhost>";

const Alias = struct { short: []const u8, full: []const u8 };

const aliases = [_]Alias{
    .{ .short = "sv", .full = "save" },
    .{ .short = "snapshot", .full = "save" },
    .{ .short = "snap", .full = "save" },
    .{ .short = "ci", .full = "save" },
    .{ .short = "st", .full = "status" },
    .{ .short = "d", .full = "diff" },
    .{ .short = "sh", .full = "show" },
    .{ .short = "l", .full = "log" },
    .{ .short = "desc", .full = "describe" },
    .{ .short = "b", .full = "branch" },
    .{ .short = "br", .full = "branch" },
    .{ .short = "branches", .full = "branch" },
    .{ .short = "n", .full = "new" },
    .{ .short = "sw", .full = "switch" },
    .{ .short = "co", .full = "switch" },
    .{ .short = "wt", .full = "work" },
    .{ .short = "rs", .full = "restore" },
    .{ .short = "mg", .full = "merge" },
    .{ .short = "res", .full = "resolve" },
    .{ .short = "rev", .full = "revert" },
    .{ .short = "ab", .full = "absorb" },
    .{ .short = "sk", .full = "stack" },
    .{ .short = "stacks", .full = "stack" },
    .{ .short = "pt", .full = "point" },
    .{ .short = "rb", .full = "rebase" },
    .{ .short = "am", .full = "amend" },
    .{ .short = "sq", .full = "squash" },
    .{ .short = "spl", .full = "split" },
    .{ .short = "dr", .full = "drop" },
    .{ .short = "ro", .full = "reorder" },
    .{ .short = "tk", .full = "take" },
    .{ .short = "mv", .full = "move" },
    .{ .short = "bl", .full = "blame" },
    .{ .short = "prov", .full = "provenance" },
    .{ .short = "u", .full = "undo" },
    .{ .short = "r", .full = "redo" },
    .{ .short = "gn", .full = "green" },
    .{ .short = "bk", .full = "back" },
    .{ .short = "rw", .full = "rewind" },
    .{ .short = "mo", .full = "moments" },
    .{ .short = "gd", .full = "grade" },
    .{ .short = "pb", .full = "probe" },
    .{ .short = "doc", .full = "doctor" },
    .{ .short = "rc", .full = "recap" },
    .{ .short = "sp", .full = "super" },
    .{ .short = "cp", .full = "collapse" },
    .{ .short = "mp", .full = "mesh" },
    .{ .short = "multiplayer", .full = "mesh" },
    .{ .short = "srv", .full = "serve" },
    .{ .short = "f", .full = "fetch" },
    .{ .short = "cl", .full = "clone" },
    .{ .short = "ps", .full = "push" },
    .{ .short = "pl", .full = "pull" },
    .{ .short = "at", .full = "attest" },
    .{ .short = "cfg", .full = "config" },
    .{ .short = "comp", .full = "completions" },
    .{ .short = "sl", .full = "seal" },
    .{ .short = "us", .full = "unseal" },
    .{ .short = "k", .full = "key" },
    .{ .short = "rot", .full = "rotate" },
    .{ .short = "snd", .full = "send" },
    .{ .short = "share", .full = "send" },
    .{ .short = "bundle", .full = "send" },
    .{ .short = "g", .full = "get" },
    .{ .short = "receive", .full = "get" },
    .{ .short = "recv", .full = "get" },
    .{ .short = "rc", .full = "get" },
    .{ .short = "rv", .full = "relay" },
    .{ .short = "rendezvous", .full = "relay" },
    .{ .short = "upgrade", .full = "update" },
    .{ .short = "-h", .full = "help" },
    .{ .short = "--help", .full = "help" },
    .{ .short = "--version", .full = "version" },
};

fn editDistance(a: []const u8, b: []const u8) usize {
    if (a.len == 0) return b.len;
    if (b.len == 0) return a.len;
    if (a.len > 64 or b.len > 64) return std.math.maxInt(usize);

    var prev: [65]usize = undefined;
    var cur: [65]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;

    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = if (ca == cb) 0 else 1;
            cur[j + 1] = @min(@min(cur[j] + 1, prev[j + 1] + 1), prev[j] + cost);
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    return prev[b.len];
}

fn nearestCommand(cmd: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_score: usize = 3;
    for (sections) |section| {
        for (section.entries) |e| {
            const d = editDistance(cmd, e.name);
            if (d < best_score) {
                best_score = d;
                best = e.name;
            }
        }
    }
    for (aliases) |a| {
        const d = editDistance(cmd, a.short);
        if (d < best_score) {
            best_score = d;
            best = a.full;
        }
    }
    return best;
}

fn canonical(cmd: []const u8) []const u8 {
    for (aliases) |a| {
        if (eq(cmd, a.short)) return a.full;
    }
    return cmd;
}

pub fn main(init: std.process.Init) !void {
    run(init) catch |e| switch (e) {
        error.WriteFailed => return,
        error.InvalidUsage => std.process.exit(2),
        error.ContentUnavailable => {
            reportUnavailable(init.io);
            std.process.exit(lazy.exit_code);
        },
        error.CloneFailed, error.SwitchFailed => std.process.exit(1),
        else => return e,
    };
}

fn reportUnavailable(io: std.Io) void {
    var buf: [2048]u8 = undefined;
    var ew = std.Io.File.stderr().writer(io, &buf);
    const e = &ew.interface;
    var hex: [Oid.len * 2]u8 = undefined;
    const miss = &lazy.last_miss;
    const what = miss.path();
    if (what.len != 0) {
        e.print("{s}{s}{s} cannot read {s}: chunk {s} is not held here; tried {s}\n", .{
            ui.on(.red), ui.cross, ui.off(), what, shortHex(miss.id, &hex), miss.tried(),
        }) catch {};
    } else {
        e.print("{s}{s}{s} object {s} is not held here; tried {s}\n", .{
            ui.on(.red), ui.cross, ui.off(), shortHex(miss.id, &hex), miss.tried(),
        }) catch {};
    }
    e.flush() catch {};
}

fn run(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(alloc);
    var arg_it = init.minimal.args.iterate();
    defer arg_it.deinit();
    while (arg_it.next()) |a| try args_list.append(alloc, a);
    const args = args_list.items;

    var stdout_buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    const w = &stdout.interface;
    ui.init(io, std.Io.File.stdout());
    lazy.report = w;
    defer w.flush() catch {};

    if (args.len < 2) {
        try printShort(w);
        return;
    }

    const cmd = canonical(args[1]);
    const rest = args[2..];

    // Asking for help must never be a mutation. Without this, `sdt save --help`
    // fell through to the save path and checkpointed the tree under an empty
    // message, sweeping in whatever else happened to be uncommitted.
    if (wantsHelp(rest)) {
        try printCommandHelp(w, cmd);
        return;
    }

    if (eq(cmd, "version")) {
        try w.print("sdt {s}\n", .{version});
    } else if (eq(cmd, "update")) {
        var nightly = false;
        for (rest) |a| {
            if (eq(a, "--nightly")) nightly = true;
        }
        try update.run(io, alloc, w, version, nightly);
    } else if (eq(cmd, "help")) {
        if (rest.len != 0 and (eq(rest[0], "--all") or eq(rest[0], "-a"))) {
            try printUsage(w);
        } else if (rest.len != 0 and !eq(rest[0], "-h") and !eq(rest[0], "--help")) {
            try printCommandHelp(w, canonical(rest[0]));
        } else if (eq(args[1], "help")) {
            try printShort(w);
        } else {
            try printUsage(w);
        }
    } else if (eq(cmd, "init")) {
        _ = sched.prune(io, alloc);
        try cmdInit(io, alloc, w, hasFlag(rest, "--watch") and !hasFlag(rest, "--no-watch"));
    } else if (eq(cmd, "save")) {
        try cmdSave(io, alloc, w, rest);
    } else if (eq(cmd, "describe")) {
        try cmdDescribe(io, alloc, w, rest);
    } else if (eq(cmd, "status")) {
        try cmdStatus(io, alloc, w, rest);
    } else if (eq(cmd, "diff")) {
        try cmdDiff(io, alloc, w, rest);
    } else if (eq(cmd, "show")) {
        try cmdShow(io, alloc, w, rest);
    } else if (eq(cmd, "cat")) {
        try cmdCat(io, alloc, w, rest);
    } else if (eq(cmd, "log")) {
        try cmdLog(io, alloc, w, rest);
    } else if (eq(cmd, "branch")) {
        try cmdBranch(io, alloc, w, rest);
    } else if (eq(cmd, "new")) {
        try cmdNew(io, alloc, w, rest);
    } else if (eq(cmd, "switch")) {
        try cmdSwitch(io, alloc, w, rest);
    } else if (eq(cmd, "work")) {
        try cmdWork(io, alloc, w, rest);
    } else if (eq(cmd, "restore")) {
        try cmdRestore(io, alloc, w, rest);
    } else if (eq(cmd, "merge")) {
        try cmdMerge(io, alloc, w, rest);
    } else if (eq(cmd, "serve")) {
        try cmdServe(io, alloc, w, rest);
    } else if (eq(cmd, "fetch")) {
        const code = try cmdFetch(io, alloc, w, rest);
        if (code != 0) {
            try w.flush();
            std.process.exit(code);
        }
    } else if (eq(cmd, "mesh")) {
        try cmdMesh(io, alloc, w, rest);
    } else if (eq(cmd, "watch")) {
        try cmdWatch(io, alloc, w);
    } else if (eq(cmd, "moments")) {
        try cmdMoments(io, alloc, w, rest);
    } else if (eq(cmd, "grade")) {
        const code = try cmdGrade(io, alloc, w, rest);
        if (code != 0) {
            try w.flush();
            std.process.exit(code);
        }
    } else if (eq(cmd, "probe")) {
        const code = try cmdProbe(io, alloc, w, rest);
        if (code != 0) {
            try w.flush();
            std.process.exit(code);
        }
    } else if (eq(cmd, "doctor")) {
        try cmdDoctor(io, alloc, w);
    } else if (eq(cmd, "rewind")) {
        try cmdRewind(io, alloc, w, rest);
    } else if (eq(cmd, "back")) {
        try cmdBack(io, alloc, w, rest);
    } else if (eq(cmd, "green")) {
        try cmdGreen(io, alloc, w);
    } else if (eq(cmd, "recap")) {
        try cmdRecap(io, alloc, w, rest);
    } else if (eq(cmd, "super")) {
        try cmdSuper(io, alloc, w, rest);
    } else if (eq(cmd, "collapse")) {
        try cmdCollapse(io, alloc, w, rest);
    } else if (eq(cmd, "note")) {
        try cmdNote(io, alloc, w, rest);
    } else if (eq(cmd, "notes")) {
        try cmdNotes(io, alloc, w);
    } else if (eq(cmd, "undo")) {
        try cmdUndo(io, alloc, w);
    } else if (eq(cmd, "redo")) {
        try cmdRedo(io, alloc, w);
    } else if (eq(cmd, "import")) {
        try cmdGit(io, alloc, w, rest, .import);
    } else if (eq(cmd, "export")) {
        try cmdGit(io, alloc, w, rest, .export_);
    } else if (eq(cmd, "sync")) {
        try cmdGit(io, alloc, w, rest, .sync);
    } else if (eq(cmd, "push")) {
        try cmdPush(io, alloc, w, rest);
    } else if (eq(cmd, "pull")) {
        try cmdPull(io, alloc, w, rest);
    } else if (eq(cmd, "attest")) {
        const code = try cmdAttest(io, alloc, w, rest);
        if (code != 0) {
            try w.flush();
            std.process.exit(code);
        }
    } else if (eq(cmd, "clone")) {
        try cmdClone(io, alloc, w, rest);
    } else if (eq(cmd, "config")) {
        try cmdConfig(io, alloc, w, rest);
    } else if (eq(cmd, "setup")) {
        try cmdSetup(io, alloc, w);
    } else if (eq(cmd, "why")) {
        try cmdWhy(io, alloc, w, rest);
    } else if (eq(cmd, "provenance")) {
        try cmdProvenance(io, alloc, w);
    } else if (eq(cmd, "blame")) {
        try cmdBlame(io, alloc, w, rest);
    } else if (eq(cmd, "resolve")) {
        try cmdResolve(io, alloc, w, rest);
    } else if (eq(cmd, "revert")) {
        try cmdRevert(io, alloc, w, rest);
    } else if (eq(cmd, "absorb")) {
        try cmdAbsorb(io, alloc, w, rest);
    } else if (eq(cmd, "amend")) {
        try cmdAmend(io, alloc, w, rest);
    } else if (eq(cmd, "drop")) {
        try cmdDrop(io, alloc, w, rest);
    } else if (eq(cmd, "point")) {
        try cmdPoint(io, alloc, w, rest);
    } else if (eq(cmd, "rebase")) {
        try cmdRebase(io, alloc, w, rest);
    } else if (eq(cmd, "stack")) {
        try cmdStack(io, alloc, w, rest);
    } else if (eq(cmd, "squash")) {
        try cmdSquash(io, alloc, w, rest);
    } else if (eq(cmd, "split")) {
        try cmdSplit(io, alloc, w, rest);
    } else if (eq(cmd, "reorder")) {
        try cmdReorder(io, alloc, w, rest);
    } else if (eq(cmd, "take")) {
        try cmdTake(io, alloc, w, rest);
    } else if (eq(cmd, "move")) {
        try cmdMove(io, alloc, w, rest);
    } else if (eq(cmd, "hook")) {
        hook.run(io, alloc, w, rest);
    } else if (eq(cmd, "gc")) {
        try cmdGc(io, alloc, w, rest);
    } else if (eq(cmd, "purge")) {
        try cmdPurge(io, alloc, w, rest);
    } else if (eq(cmd, "lfs")) {
        try cmdLfs(io, alloc, w, rest);
    } else if (eq(cmd, "completions")) {
        try cmdCompletions(w, rest);
    } else if (eq(cmd, "key")) {
        try cmdKey(io, alloc, w, rest);
    } else if (eq(cmd, "seal")) {
        try cmdSeal(io, alloc, w, rest);
    } else if (eq(cmd, "unseal")) {
        try cmdUnseal(io, alloc, w);
    } else if (eq(cmd, "rotate")) {
        try cmdRotate(io, alloc, w);
    } else if (eq(cmd, "send")) {
        try cmdSend(io, alloc, w, rest);
    } else if (eq(cmd, "get")) {
        try cmdGet(io, alloc, w, rest);
    } else if (eq(cmd, "relay")) {
        try cmdRelay(io, alloc, w, rest);
    } else {
        try w.print("{s}{s}{s} unknown command: {s}{s}{s}\n", .{
            ui.on(.red), ui.cross, ui.off(), ui.on(.bold), cmd, ui.off(),
        });
        if (nearestCommand(cmd)) |guess| {
            try w.print("  did you mean {s}sdt {s}{s}?\n", .{ ui.on(.cyan), guess, ui.off() });
        }
        try w.print("{s}run `sdt --help` for the full list{s}\n", .{ ui.on(.dim), ui.off() });
    }
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn nowSeconds(io: std.Io) i64 {
    const ns = std.Io.Clock.now(.real, io).nanoseconds;
    return @intCast(@divTrunc(ns, 1_000_000_000));
}

fn messageFlag(rest: []const []const u8) []const u8 {
    return flagValue(rest, "-m", "--message");
}

fn flagValue(rest: []const []const u8, short: []const u8, long: []const u8) []const u8 {
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if ((eq(rest[i], short) or eq(rest[i], long)) and i + 1 < rest.len) {
            return rest[i + 1];
        }
    }
    return "";
}

fn envOr(name: [:0]const u8, fallback: []const u8) []const u8 {
    if (fallback.len != 0) return fallback;
    if (std.c.getenv(name)) |v| {
        const s = std.mem.span(v);
        if (s.len != 0) return s;
    }
    return "";
}

// Provenance is OFF by default: only recorded when a prompt/agent is explicitly
// supplied (--prompt/--agent flag or SDT_PROMPT/SDT_AGENT env), and never when
// config `provenance` is a falsy kill-switch.
fn recordProvenance(io: std.Io, alloc: std.mem.Allocator, s: *Store, change: Oid, rest: []const []const u8) void {
    const prompt = envOr("SDT_PROMPT", flagValue(rest, "--prompt", "--prompt"));
    const agent = envOr("SDT_AGENT", flagValue(rest, "--agent", "--agent"));
    if (prompt.len == 0 and agent.len == 0) return;
    if (config.get(s, alloc, "provenance")) |maybe| {
        if (maybe) |v| {
            defer alloc.free(v);
            if (eq(v, "off") or eq(v, "false") or eq(v, "0") or eq(v, "no")) return;
        }
    } else |_| {}
    provenance.record(s, change, agent, prompt, nowSeconds(io)) catch {};
}

/// The worktree root, which is the directory holding the repo dir and not the
/// directory the command was typed in. Tracked paths are stored repo-root
/// relative, so resolving them against the cwd would write a second copy of the
/// tree into whatever subdirectory happened to be current.
fn openWork(io: std.Io) !std.Io.Dir {
    // cwd() is a special AT_FDCWD handle that cannot be iterated/seeked.
    return openWorkFrom(io, std.Io.Dir.cwd());
}

fn openWorkFrom(io: std.Io, start: std.Io.Dir) !std.Io.Dir {
    var dir = try start.openDir(io, ".", .{ .iterate = true });
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) {
        if (isWorkRoot(io, dir)) return dir;
        const parent = dir.openDir(io, "..", .{ .iterate = true }) catch break;
        dir.close(io);
        dir = parent;
    }
    dir.close(io);
    return start.openDir(io, ".", .{ .iterate = true });
}

fn isWorkRoot(io: std.Io, dir: std.Io.Dir) bool {
    if (dir.access(io, store.dir_name, .{})) |_| return true else |_| {}
    return false;
}

fn openRepo(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !?Store {
    var s = Store.discover(io, alloc, std.Io.Dir.cwd()) catch {
        try w.print("{s}{s}{s} not a superdetermine repo\n", .{ ui.on(.red), ui.cross, ui.off() });
        try ui.hint(w, "run `sdt init` here, or cd into a repo");
        return null;
    };
    absorbGitWrites(io, alloc, &s);
    return s;
}

var facade_absorbed: ?git.Absorbed = null;

fn absorbGitWrites(io: std.Io, alloc: std.mem.Allocator, s: *Store) void {
    var work = openWork(io) catch return;
    defer work.close(io);
    if (!git.colocatedSyncOn(s, work)) return;
    var sink: std.Io.Writer.Discarding = .init(&.{});
    excludeFromColocatedGit(io, alloc, &sink.writer, work) catch {};
    const path = work.realPathFileAlloc(io, ".", alloc) catch return;
    defer alloc.free(path);
    facade_absorbed = git.absorbIfChanged(s, work, path) catch null;
}

fn followGitHead(io: std.Io, alloc: std.mem.Allocator, s: *Store, branch: []const u8) void {
    var work = openWork(io) catch return;
    defer work.close(io);
    if (!git.colocatedSyncOn(s, work)) return;
    const path = work.realPathFileAlloc(io, ".", alloc) catch return;
    defer alloc.free(path);
    git.pointColocatedHead(s, path, branch) catch {};
}

fn reportAbsorbed(w: *std.Io.Writer, a: git.Absorbed) !void {
    if (a.commits != 0) {
        try w.print("{s}absorbed {d} git commit{s} on {s}{s}\n", .{
            ui.on(.dim), a.commits, if (a.commits == 1) "" else "s", a.branch(), ui.off(),
        });
    }
    if (a.followed) {
        try w.print("{s}followed git to {s}{s}\n", .{ ui.on(.dim), a.head(), ui.off() });
    }
}

fn shortHex(o: Oid, buf: []u8) []const u8 {
    _ = o.toHex(buf);
    return buf[0..12];
}

fn cmdInit(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, register_watcher: bool) !void {
    var s = Store.init(io, alloc, std.Io.Dir.cwd()) catch |e| switch (e) {
        Store.Error.RepoExists => {
            try w.writeAll("superdetermine repo already exists here\n");
            return;
        },
        else => return e,
    };
    const db = config.defaultBranch(io, alloc) catch try alloc.dupe(u8, "main");
    defer alloc.free(db);
    s.setHeadBranch(db) catch {};
    s.deinit();
    try w.print("{s}{s}{s} initialized empty superdetermine repo in {s}{s}{s} on {s}{s}{s}\n", .{
        ui.on(.green), ui.check,       ui.off(),
        ui.on(.dim),   store.dir_name, ui.off(),
        ui.on(.cyan),  db,             ui.off(),
    });

    try excludeFromColocatedGit(io, alloc, w, std.Io.Dir.cwd());
    if (register_watcher) try startCapturing(io, alloc, w);
}

/// Keep the repo dir out of a colocated git repo's eyes.
///
/// Without this line `git status` in a colocated repo reports `.sdt/` as
/// untracked forever, which is not a cosmetic problem: it makes every git-side
/// check that expects a clean tree fail from the moment superdetermine is
/// initialized. `.git/info/exclude` is the right home for it because it is
/// local to the clone and is not itself a tracked file.
fn excludeFromColocatedGit(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, root: std.Io.Dir) !void {
    var git_dir = root.openDir(io, ".git", .{}) catch return;
    defer git_dir.close(io);

    const existing: ?[]u8 = git_dir.readFileAlloc(io, "info/exclude", alloc, .unlimited) catch null;
    defer if (existing) |e| alloc.free(e);

    if (existing) |e| {
        var it = std.mem.splitScalar(u8, e, '\n');
        while (it.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r/");
            if (eq(t, store.dir_name)) return;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    if (existing) |e| {
        try out.appendSlice(alloc, e);
        if (e.len != 0 and e[e.len - 1] != '\n') try out.append(alloc, '\n');
    }
    try out.appendSlice(alloc, store.dir_name ++ "/\n");

    git_dir.createDirPath(io, "info") catch {};
    git_dir.writeFile(io, .{ .sub_path = "info/exclude", .data = out.items }) catch return;

    try w.print("{s}{s}{s} told the colocated git repo to ignore {s}{s}/{s}\n", .{
        ui.on(.green), ui.check,       ui.off(),
        ui.on(.dim),   store.dir_name, ui.off(),
    });
}

/// Turn on continuous capture for a new repo.
///
/// This is opinionated on purpose. The claim is that nothing is ever unsaved,
/// and that is only true if capture is running before anything goes wrong — a
/// safety net you have to switch on is a safety net you switch on after the
/// fall. Capture is cheap, stays entirely local, and runs none of your code:
/// grading is what runs your code, and grading stays inert until you configure
/// a check.
///
/// It is still one command to undo, and this says so rather than being quiet
/// about having registered something.
fn startCapturing(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var work = openWork(io) catch return;
    defer work.close(io);
    const repo_abs = work.realPathFileAlloc(io, ".", alloc) catch return;
    defer alloc.free(repo_abs);

    const exe = update.selfExePathAlloc(alloc) catch {
        try ui.hint(w, "run `sdt watch` to capture every state as you work");
        return;
    };
    defer alloc.free(exe);

    sched.install(io, alloc, exe, repo_abs, .{}) catch {
        // No OS scheduler here, or it refused. The foreground path does the
        // same work, so say that instead of failing the init.
        try ui.hint(w, "run `sdt watch` to capture every state as you work");
        return;
    };

    try w.print("{s}{s}{s} capturing every state, in the background, with no daemon\n", .{
        ui.on(.green), ui.check, ui.off(),
    });
    try ui.hint(w, "`sdt moments` lists them, `sdt green` needs a check: `sdt setup`");
    try ui.hint(w, "`sdt grade --off` stops it");
}

fn cmdProvenance(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const records = try provenance.all(&s, alloc);
    defer provenance.freeAll(alloc, records);
    if (records.len == 0) {
        try w.writeAll("no provenance recorded (set SDT_PROMPT/SDT_AGENT or use `sdt save --prompt`)\n");
        return;
    }
    var buf: [Oid.len * 2]u8 = undefined;
    for (records) |r| {
        try w.print("{s}", .{shortHex(r.change, &buf)});
        if (r.entry.agent.len != 0) try w.print("  [{s}]", .{r.entry.agent});
        try w.print("\n    {s}\n", .{r.entry.prompt});
    }
}

fn cmdBlame(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt blame <file>\n");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    try blame.run(&s, alloc, w, rest[0]);
}

fn cmdResolve(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);

    if (hasFlag(rest, "--list")) return resolveList(io, alloc, w, &s, hasFlag(rest, "--json"));
    if (hasFlag(rest, "--forget")) {
        const id = flagValue(rest, "--forget", "--forget");
        if (id.len == 0) {
            try w.writeAll("usage: sdt resolve --forget <id>\n");
            try ui.hint(w, "`sdt resolve --list` shows every recorded resolution and its id");
            return;
        }
        return resolveForget(alloc, w, &s, id);
    }

    var work = try openWork(io);
    defer work.close(io);

    if (hasFlag(rest, "--abort")) {
        merge.abort(&s, alloc, work) catch |e| switch (e) {
            error.NoMergeInProgress => {
                try w.writeAll("no merge in progress\n");
                return;
            },
            else => return e,
        };
        resolution.clearPending(&s) catch {};
        try w.writeAll("merge aborted. working tree restored\n");
        return;
    }
    if (rest.len < 1) {
        const rem = try merge.remainingConflicts(&s, alloc);
        defer {
            for (rem) |p| alloc.free(p);
            alloc.free(rem);
        }
        if (rem.len == 0) {
            try w.writeAll("no merge in progress\n");
            return;
        }
        try w.writeAll("usage: sdt resolve <file>   (or --abort, --list, --forget <id>)\nunresolved:\n");
        for (rem) |p| try w.print("  ! {s}\n", .{p});
        return;
    }
    const identity = conflictIdentity(alloc, &s, rest[0]);
    merge.markResolved(&s, alloc, work, rest[0]) catch |e| switch (e) {
        error.StillConflicted => {
            try w.print("{s} still has conflict markers. fix them first\n", .{rest[0]});
            return;
        },
        error.NoMergeInProgress => {
            try w.writeAll("no merge in progress\n");
            return;
        },
        else => return e,
    };
    const remembered = if (identity) |id| stageResolution(io, alloc, &s, work, rest[0], id) else false;
    const rem = try merge.remainingConflicts(&s, alloc);
    defer {
        for (rem) |p| alloc.free(p);
        alloc.free(rem);
    }
    if (rem.len == 0) {
        try w.print("resolved {s}. all conflicts cleared, now `sdt save`\n", .{rest[0]});
    } else {
        try w.print("resolved {s}. {d} conflict(s) left\n", .{ rest[0], rem.len });
    }
    if (remembered) try ui.hint(w, "once this tree grades green, the resolution is recorded and reused next time");
}

fn conflictIdentity(alloc: std.mem.Allocator, s: *Store, path: []const u8) ?merge.ConflictIdentity {
    const state = (merge.loadState(s, alloc) catch return null) orelse return null;
    defer merge.freeState(alloc, state);
    for (state.conflicts, state.identities) |p, identity| {
        if (eq(p, path)) return identity;
    }
    return null;
}

fn stageResolution(
    io: std.Io,
    alloc: std.mem.Allocator,
    s: *Store,
    work: std.Io.Dir,
    path: []const u8,
    identity: merge.ConflictIdentity,
) bool {
    const conflict: resolution.Conflict = .{ .base = identity.base, .candidates = &identity.candidates };
    const data = work.readFileAlloc(io, path, alloc, .unlimited) catch |e| switch (e) {
        error.FileNotFound => {
            resolution.stage(s, alloc, path, conflict, .deleted) catch return false;
            return true;
        },
        else => return false,
    };
    defer alloc.free(data);
    resolution.stage(s, alloc, path, conflict, .{ .content = data }) catch return false;
    return true;
}

fn resolveList(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, s: *Store, json: bool) !void {
    _ = resolution.settle(s, alloc) catch 0;
    const entries = try resolution.list(s, alloc);
    defer resolution.freeEntries(alloc, entries);
    const waiting = resolution.pending(s, alloc) catch try alloc.alloc(resolution.Pending, 0);
    defer resolution.freePending(alloc, waiting);

    if (json) {
        try w.writeAll("{\"recorded\":[");
        for (entries, 0..) |e, i| {
            if (i != 0) try w.writeByte(',');
            var hex: [Oid.len * 2]u8 = undefined;
            try w.print("{{\"id\":\"{s}\",\"kind\":\"{s}\",\"recorded_ms\":{d},\"verified\":{s}", .{
                e.fingerprint.toHex(&hex),
                @tagName(e.resolution),
                e.recorded_ms,
                if (e.evidence != null) "true" else "false",
            });
            if (e.evidence) |ev| try w.print(",\"tier\":\"{s}\"", .{ev.tier.label()});
            try w.writeByte('}');
        }
        try w.writeAll("],\"pending\":[");
        for (waiting, 0..) |item, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"path\":");
            try writeJsonString(w, item.path);
            try w.print(",\"kind\":\"{s}\"}}", .{@tagName(item.resolution)});
        }
        try w.writeAll("]}\n");
        return;
    }

    if (entries.len == 0 and waiting.len == 0) {
        try w.writeAll("no recorded resolutions\n");
        try ui.hint(w, "a conflict you `sdt resolve` is recorded once the tree grades green, and reused when it recurs");
        return;
    }
    const now_ms = nowMillis(io);
    for (entries) |e| {
        var hex: [Oid.len * 2]u8 = undefined;
        try w.print("{s}{s}{s}  ", .{ ui.on(.cyan), shortHex(e.fingerprint, &hex), ui.off() });
        try writeAge(w, now_ms, e.recorded_ms);
        try w.print("{s: <7}  ", .{@tagName(e.resolution)});
        if (e.evidence) |ev| {
            try w.print("{s}green{s} {s}{s}{s}\n", .{ ui.on(.green), ui.off(), ui.on(.dim), ev.tier.label(), ui.off() });
        } else {
            try w.print("{s}unverified{s}\n", .{ ui.on(.dim), ui.off() });
        }
    }
    for (waiting) |item| {
        try w.print("{s}{s}{s}  {s: <7}  {s}waiting for a green grade{s}\n", .{
            ui.on(.dim), item.path, ui.off(), @tagName(item.resolution), ui.on(.dim), ui.off(),
        });
    }
    if (entries.len != 0) try ui.hint(w, "`sdt resolve --forget <id>` drops one");
}

fn resolveForget(alloc: std.mem.Allocator, w: *std.Io.Writer, s: *Store, id: []const u8) !void {
    const entries = try resolution.list(s, alloc);
    defer resolution.freeEntries(alloc, entries);
    var found: ?Oid = null;
    var matches: usize = 0;
    for (entries) |e| {
        var hex: [Oid.len * 2]u8 = undefined;
        const full = e.fingerprint.toHex(&hex);
        if (id.len > full.len or !std.ascii.eqlIgnoreCase(full[0..id.len], id)) continue;
        matches += 1;
        found = e.fingerprint;
    }
    if (matches == 0) {
        try w.print("no recorded resolution matches {s}\n", .{id});
        try ui.hint(w, "`sdt resolve --list` shows the ids");
        return;
    }
    if (matches > 1) {
        try w.print("{s} is ambiguous: {d} resolutions start with it\n", .{ id, matches });
        return;
    }
    _ = resolution.forget(s, alloc, found.?) catch |e| switch (e) {
        resolution.Error.CorruptResolutionRecord => {
            try w.writeAll("that resolution's record is corrupt and already unusable\n");
            return;
        },
        else => return e,
    };
    var hex: [Oid.len * 2]u8 = undefined;
    try w.print("forgot resolution {s}\n", .{shortHex(found.?, &hex)});
}

fn cmdRevert(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    const branch = try s.headBranch();
    defer alloc.free(branch);
    const tip = s.readRef(branch) catch {
        try w.writeAll("nothing to revert. no changes yet\n");
        return;
    };
    const head_change = try s.readChange(tip);
    defer object.freeChange(alloc, head_change);

    // Target tree: an explicit change hex, else the parent of HEAD (undo last).
    var target_tree: Oid = undefined;
    var target_desc: []const u8 = "";
    if (rest.len >= 1 and !std.mem.startsWith(u8, rest[0], "-")) {
        const target_oid = Oid.fromHex(rest[0]) catch {
            try w.print("not a change id: {s}\n", .{rest[0]});
            return;
        };
        const tc = s.readChange(target_oid) catch {
            try w.print("no such change: {s}\n", .{rest[0]});
            return;
        };
        defer object.freeChange(alloc, tc);
        target_tree = tc.tree;
        target_desc = rest[0];
    } else if (head_change.parents.len != 0) {
        const parent = try s.readChange(head_change.parents[0]);
        defer object.freeChange(alloc, parent);
        target_tree = parent.tree;
    } else {
        try w.writeAll("nothing before the first change to revert to\n");
        return;
    }

    var work = try openWork(io);
    defer work.close(io);

    // Clean-checkout the target tree: drop currently-tracked files that the
    // target does not have, then materialize the target's files.
    try workspace.checkout(&s, work, head_change.tree, target_tree);

    const author = try config.author(&s, alloc);
    defer alloc.free(author);
    var msg_buf: [96]u8 = undefined;
    const msg = if (target_desc.len != 0)
        std.fmt.bufPrint(&msg_buf, "revert to {s}", .{target_desc}) catch "revert"
    else
        "revert last change";
    const prev = s.readRef(branch) catch Oid.zero();
    const change = try workspace.snapshot(&s, work, author, msg, nowSeconds(io));
    oplog.record(&s, .{ .kind = .other, .branch = branch, .prev = prev, .new = change, .timestamp = nowSeconds(io) }) catch {};
    var buf: [Oid.len * 2]u8 = undefined;
    try w.print("reverted. new change {s}\n", .{shortHex(change, &buf)});
}

/// The shared surface of `absorb` and `amend`: an optional target, and an
/// optional scope of paths or hunks within the working tree.
const AmendArgs = struct {
    at: []const u8 = "",
    paths: std.ArrayList([]const u8) = .empty,
    hunks: std.ArrayList(history.HunkSpec) = .empty,

    fn deinit(self: *AmendArgs, alloc: std.mem.Allocator) void {
        self.paths.deinit(alloc);
        for (self.hunks.items) |h| alloc.free(h.indices);
        self.hunks.deinit(alloc);
    }

    fn scope(self: *const AmendArgs) absorb.Scope {
        if (self.hunks.items.len != 0) return .{ .hunks = self.hunks.items };
        if (self.paths.items.len != 0) return .{ .paths = self.paths.items };
        return .all;
    }
};

fn parseAmendArgs(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    rest: []const []const u8,
    args: *AmendArgs,
) !bool {
    var after_sep = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (eq(a, "--")) {
            after_sep = true;
        } else if (after_sep) {
            try args.paths.append(alloc, a);
        } else if (eq(a, "--at")) {
            i += 1;
            if (i >= rest.len) {
                try amendUsage(w);
                return false;
            }
            args.at = rest[i];
        } else if (eq(a, "--hunk") or eq(a, "-H")) {
            i += 1;
            if (i >= rest.len) {
                try amendUsage(w);
                return false;
            }
            if (!try appendHunkSpec(alloc, w, rest[i], &args.hunks)) return false;
        } else if (a.len != 0 and a[0] == '-') {
            try w.print("unknown option '{s}'\n", .{a});
            return false;
        } else if (args.at.len == 0) {
            args.at = a;
        }
    }
    if (args.paths.items.len != 0 and args.hunks.items.len != 0) {
        try w.writeAll("amend takes paths or --hunk selectors, not both at once\n");
        return false;
    }
    return true;
}

fn amendUsage(w: *std.Io.Writer) !void {
    try w.writeAll("usage: sdt amend [--at <ref>] [-- <paths>]\n");
    try w.writeAll("       sdt amend --at <ref> --hunk <path>:<n[,n][,a-b]> ...\n");
    try ui.hint(w, "folds working-tree edits into that change, then replays everything after it");
    try ui.hint(w, "run it once per hunk to send different hunks of one file to different changes");
}

fn cmdAbsorb(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var args: AmendArgs = .{};
    defer args.deinit(alloc);
    if (!try parseAmendArgs(alloc, w, rest, &args)) return;

    if (args.hunks.items.len != 0 and args.at.len == 0) {
        try w.writeAll("--hunk needs a target change to absorb into\n");
        try ui.hint(w, "`sdt absorb --at <ref> --hunk <path>:<n>` picks the change by hand");
        return;
    }
    if (args.at.len != 0) return amendInto(io, alloc, w, &args, "absorbed");

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    var work = try openWork(io);
    defer work.close(io);
    try absorb.run(&s, alloc, work, args.paths.items, w);
}

fn cmdAmend(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var args: AmendArgs = .{};
    defer args.deinit(alloc);
    if (!try parseAmendArgs(alloc, w, rest, &args)) return;
    try amendInto(io, alloc, w, &args, "amended");
}

fn amendInto(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    args: *const AmendArgs,
    what: []const u8,
) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);

    const branch = try s.headBranch();
    defer alloc.free(branch);
    const target = if (args.at.len != 0)
        (try resolveChangeOrFail(io, alloc, w, &s, args.at)) orelse return
    else
        history.tipOf(&s, branch) catch {
            try w.writeAll("nothing saved on this branch yet\n");
            return;
        };
    const before_tree = branches.headTree(&s);

    var work = try openWork(io);
    defer work.close(io);

    const r = absorb.amend(&s, alloc, work, target, args.scope(), nowSeconds(io)) catch |e| {
        if (try reportHistoryError(w, e, "amend")) return;
        return e;
    };
    defer r.deinit(alloc);

    // The working tree already holds the edit, and whatever was not selected is
    // still an edit, so it is left alone. A conflicted fold is the exception:
    // the marked-up merge is written out so it is in front of you rather than
    // only in the change.
    try reportRewrite(io, alloc, w, &s, before_tree, r, what, if (r.clean()) .keep else .checkout);
    if (r.clean()) try ui.hint(w, "`sdt status` shows whatever you did not fold in");
}

fn cmdDrop(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "drop");

    const branch = try s.headBranch();
    defer alloc.free(branch);
    const target = if (rest.len != 0 and rest[0].len != 0 and rest[0][0] != '-')
        (try resolveChangeOrFail(io, alloc, w, &s, rest[0])) orelse return
    else
        history.tipOf(&s, branch) catch {
            try w.writeAll("nothing saved on this branch yet\n");
            return;
        };
    const before_tree = branches.headTree(&s);

    const r = history.drop(&s, alloc, branch, target, nowSeconds(io)) catch |e| {
        if (try reportHistoryError(w, e, "drop")) return;
        return e;
    };
    defer r.deinit(alloc);

    if (r.new.isZero()) {
        try w.print("{s}{s}{s} dropped the only change; {s}{s}{s} is unborn again\n", .{
            ui.on(.green), ui.check, ui.off(), ui.on(.cyan), branch, ui.off(),
        });
        try ui.hint(w, "`sdt undo` puts the old history back");
    } else {
        // The whole point is that the content survives, so the working tree is
        // never touched: what the change held comes back as an uncommitted edit.
        try reportRewrite(io, alloc, w, &s, before_tree, r, "dropped", .keep);
    }
    try w.writeAll("its edits are still in the working tree\n");
}

/// Auto-save before a command that will overwrite the working tree, matching
/// what `switch` has always done. Merge and pull did not, and silently ate
/// uncommitted edits.
fn autoSaveIfDirty(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, s: *Store, verb: []const u8) !void {
    var work = try openWork(io);
    defer work.close(io);
    const dirty = try workspace.status(s, work, alloc);
    const had_changes = dirty.len > 0;
    for (dirty) |e| alloc.free(e.path);
    alloc.free(dirty);
    if (!had_changes) return;
    var msg_buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "wip (auto-saved before {s})", .{verb}) catch "wip (auto-saved)";
    _ = try doSave(io, alloc, s, msg);
    try w.writeAll("auto-saved your work first\n");
}

/// Resolve any address to the change a branch could point at. Captured moments
/// that no change corresponds to are not such an address, and say so rather
/// than being rounded to something nearby.
fn resolveChangeOrFail(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    spec: []const u8,
) !?Oid {
    const set = checks.settings(s, alloc);
    defer set.deinit(alloc);
    var ix = try verdict.Index.load(s, alloc);
    defer ix.deinit();

    const resolved = resolveSpecOrFail(io, alloc, w, s, spec, &ix, set);
    defer resolved.deinit(alloc);

    const m = switch (resolved.target) {
        .live => {
            try w.writeAll("@ is the live tree, not a change. save it first\n");
            return null;
        },
        .at => |at| at,
    };

    return history.changeOfMoment(s, alloc, &m.id, m.full_tree) catch {
        try w.print("{s}{s}{s} {s}{s}{s} is a captured moment, not a change\n", .{
            ui.on(.red), ui.cross, ui.off(), ui.on(.bold), spec, ui.off(),
        });
        try ui.hint(w, "a branch can only point at a change; `sdt rewind` moves the working tree to a moment");
        return null;
    };
}

/// Whether a rewrite's report puts the new tip's tree on disk, or leaves the
/// working tree exactly as the command found it.
const TreeAfter = enum { checkout, keep };

fn reportRewrite(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    before_tree: ?Oid,
    r: history.Result,
    what: []const u8,
    tree_after: TreeAfter,
) !void {
    const tip = s.readChange(r.new) catch {
        try w.print("{s} done\n", .{what});
        return;
    };
    defer object.freeChange(alloc, tip);

    if (tree_after == .checkout) {
        var work = try openWork(io);
        defer work.close(io);
        workspace.checkout(s, work, before_tree, tip.tree) catch {};
    }

    var buf: [Oid.len * 2]u8 = undefined;
    if (r.rewritten == 0) {
        try w.print("{s}{s}{s} {s}, now at {s}{s}{s}\n", .{
            ui.on(.green), ui.check, ui.off(), what, ui.on(.cyan), shortHex(r.new, &buf), ui.off(),
        });
    } else {
        try w.print("{s}{s}{s} {s}: {d} change(s) rewritten, now at {s}{s}{s}\n", .{
            ui.on(.green), ui.check,     ui.off(),              what,
            r.rewritten,   ui.on(.cyan), shortHex(r.new, &buf), ui.off(),
        });
    }
    try reportReused(w, r.reused);
    if (!r.clean()) {
        try w.print("{d} path(s) came out conflicted, with both sides marked:\n", .{r.conflicts.len});
        for (r.conflicts) |p| try w.print("  ! {s}\n", .{p});
        try ui.hint(w, "fix the markers and `sdt save`, or `sdt undo` to put history back");
        return;
    }
    try mirrorRewriteToGit(io, alloc, w, s);
    try ui.hint(w, "`sdt undo` puts the old history back");
}

fn reportReused(w: *std.Io.Writer, reused: []const []u8) !void {
    for (reused) |p| try w.print("resolved {s} from a recorded resolution\n", .{p});
}

fn reportHistoryError(w: *std.Io.Writer, e: anyerror, what: []const u8) !bool {
    switch (e) {
        replay.Error.MergeChangeNotReplayable => {
            try w.print("{s}{s}{s} that span contains a merge, so it cannot be replayed\n", .{
                ui.on(.red), ui.cross, ui.off(),
            });
            try ui.hint(w, "rewrite the changes on one side of the merge instead");
        },
        history.Error.UnbornBranch => try w.writeAll("nothing saved on this branch yet\n"),
        history.Error.NothingToDo => try w.print("nothing to {s}\n", .{what}),
        history.Error.OutOfRange => try w.writeAll("that is more history than this branch has\n"),
        history.Error.NotAChange => try w.writeAll("that ref is not a change on this branch\n"),
        history.Error.NotAPermutation => try w.writeAll("the order must list each position exactly once, starting at 1\n"),
        history.Error.NoSuchHunk => {
            try w.writeAll("that change does not have a hunk with that number\n");
            try ui.hint(w, "`sdt diff` numbers the hunks of each file from 1, top to bottom");
        },
        history.Error.BinaryHasNoHunks => {
            try w.writeAll("that file is binary, so it has no hunks to select\n");
            try ui.hint(w, "move the whole file instead: `sdt split <ref> -- <path>`");
        },
        history.Error.PathNotModified => {
            try w.writeAll("that path is not modified in place by this change, so it has no hunks\n");
            try ui.hint(w, "added and deleted files move whole: `sdt split <ref> -- <path>`");
        },
        else => return false,
    }
    return true;
}

fn cmdPoint(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt point <ref>\n");
        try ui.hint(w, "moves this branch's tip anywhere: `sdt point @~2`, `sdt point other-branch`");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "point");

    const target = (try resolveChangeOrFail(io, alloc, w, &s, rest[0])) orelse return;
    const branch = try s.headBranch();
    defer alloc.free(branch);
    const before_tree = branches.headTree(&s);

    const r = history.point(&s, alloc, branch, target, nowSeconds(io)) catch |e| {
        if (try reportHistoryError(w, e, "point at")) return;
        return e;
    };
    defer r.deinit(alloc);
    try reportRewrite(io, alloc, w, &s, before_tree, r, "moved the tip", .checkout);
}

fn cmdRebase(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt rebase <ref>\n");
        try ui.hint(w, "replays this branch's own changes onto <ref>, keeping their identities");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "rebase");

    const onto = (try resolveChangeOrFail(io, alloc, w, &s, rest[0])) orelse return;
    const branch = try s.headBranch();
    defer alloc.free(branch);
    const before_tree = branches.headTree(&s);

    const r = history.rebase(&s, alloc, branch, onto, nowSeconds(io)) catch |e| {
        if (try reportHistoryError(w, e, "rebase")) return;
        return e;
    };
    defer r.deinit(alloc);
    try reportRewrite(io, alloc, w, &s, before_tree, r, "rebased", .checkout);
}

fn repoDefaultBranch(io: std.Io, alloc: std.mem.Allocator, s: *Store) ![]u8 {
    const configured = config.defaultBranch(io, alloc) catch try alloc.dupe(u8, "main");
    if (s.refExists(configured)) return configured;
    defer alloc.free(configured);
    for ([_][]const u8{ "main", "master" }) |name| {
        if (s.refExists(name)) return alloc.dupe(u8, name);
    }
    return alloc.dupe(u8, configured);
}

fn stackUsage(w: *std.Io.Writer) !void {
    try w.writeAll("usage: sdt stack                      (this stack, base to tip)\n");
    try w.writeAll("       sdt stack add <branch> --on <parent>\n");
    try w.writeAll("       sdt stack remove <branch>\n");
    try w.writeAll("       sdt stack rebase | merge [--into <base>] | squash [branch] [-m msg]\n");
    try ui.hint(w, "`sdt new <name>` from a branch other than the default stacks the new one on it");
}

fn cmdStack(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len == 0 or rest[0].len == 0 or rest[0][0] == '-') return stackShow(io, alloc, w, rest);
    const sub = rest[0];
    const args = rest[1..];
    if (eq(sub, "show") or eq(sub, "list")) return stackShow(io, alloc, w, args);
    if (eq(sub, "add")) return stackAdd(io, alloc, w, args);
    if (eq(sub, "remove")) return stackRemove(io, alloc, w, args);
    if (eq(sub, "rebase")) return stackRebase(io, alloc, w);
    if (eq(sub, "merge")) return stackMerge(io, alloc, w, args);
    if (eq(sub, "squash")) return stackSquash(io, alloc, w, args);
    try w.print("unknown stack command: {s}\n", .{sub});
    try stackUsage(w);
}

const StackRow = struct {
    name: []u8,
    parent: ?[]u8,
    depth: usize,
};

fn stackDescendants(s: *Store, alloc: std.mem.Allocator, rows: *std.ArrayList(StackRow), parent: []const u8, depth: usize) !void {
    const kids = try stack.childrenOf(s, alloc, parent);
    defer stack.freeNames(alloc, kids);
    for (kids) |kid| {
        try rows.append(alloc, .{
            .name = try alloc.dupe(u8, kid),
            .parent = try alloc.dupe(u8, parent),
            .depth = depth,
        });
        try stackDescendants(s, alloc, rows, kid, depth + 1);
    }
}

fn stackShow(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    const json = hasFlag(rest, "--json");
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);
    const cur = try s.headBranch();
    defer alloc.free(cur);
    const names = try stack.lineage(&s, alloc, cur);
    defer stack.freeNames(alloc, names);
    const default_branch = try repoDefaultBranch(io, alloc, &s);
    defer alloc.free(default_branch);

    var rows: std.ArrayList(StackRow) = .empty;
    defer {
        for (rows.items) |r| {
            alloc.free(r.name);
            if (r.parent) |p| alloc.free(p);
        }
        rows.deinit(alloc);
    }
    if (!eq(names[0], default_branch) and s.refExists(default_branch)) {
        try rows.append(alloc, .{ .name = try alloc.dupe(u8, default_branch), .parent = null, .depth = 0 });
    }
    for (names) |n| {
        const parent: ?[]u8 = if (rows.items.len == 0) null else try alloc.dupe(u8, rows.items[rows.items.len - 1].name);
        errdefer if (parent) |p| alloc.free(p);
        try rows.append(alloc, .{ .name = try alloc.dupe(u8, n), .parent = parent, .depth = 0 });
    }
    try stackDescendants(&s, alloc, &rows, cur, 1);

    if (rows.items.len == 1) {
        if (json) {
            try w.writeAll("{\"current\":");
            try writeJsonString(w, cur);
            try w.writeAll(",\"branches\":[]}\n");
            return;
        }
        try w.print("{s} is not stacked\n", .{cur});
        try ui.hint(w, "`sdt stack add <branch> --on <parent>` stacks it; `sdt new <name>` from here stacks the new one on it");
        return;
    }

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    var ix = try verdict.Index.load(&s, alloc);
    defer ix.deinit();
    const fast = verdict.commandHash(set.command(.fast));
    const full = verdict.commandHash(set.command(.full));

    if (json) {
        try w.writeAll("{\"current\":");
        try writeJsonString(w, cur);
        try w.writeAll(",\"branches\":[");
    }
    for (rows.items, 0..) |row, i| {
        const tip: Oid = s.readRef(row.name) catch Oid.zero();
        var grade_of: ?verdict.Verdict = null;
        if (s.readChange(tip)) |change| {
            defer object.freeChange(alloc, change);
            grade_of = ix.best(change.tree, fast, full);
        } else |_| {}
        var changes: ?usize = null;
        var in_place = true;
        if (row.parent) |parent| {
            if (stack.uniqueChanges(&s, alloc, row.name, parent)) |unique| {
                changes = unique.len;
                alloc.free(unique);
            } else |_| {}
            in_place = stack.settled(&s, alloc, row.name, parent);
        }
        var hex: [Oid.len * 2]u8 = undefined;
        if (json) {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try writeJsonString(w, row.name);
            try w.writeAll(",\"parent\":");
            if (row.parent) |parent| try writeJsonString(w, parent) else try w.writeAll("null");
            try w.print(",\"tip\":\"{s}\",\"current\":{s},\"settled\":{s},\"changes\":", .{
                tip.toHex(&hex),
                if (eq(row.name, cur)) "true" else "false",
                if (in_place) "true" else "false",
            });
            if (changes) |n| try w.print("{d}", .{n}) else try w.writeAll("null");
            try w.writeAll(",\"grade\":");
            if (grade_of) |v| {
                try w.print("{{\"result\":\"{s}\",\"tier\":\"{s}\"}}", .{ v.result.label(), v.tier.label() });
            } else try w.writeAll("null");
            try w.writeByte('}');
            continue;
        }
        if (eq(row.name, cur)) {
            try w.print("{s}{s}{s} ", .{ ui.on(.cyan), ui.branch_mark, ui.off() });
        } else {
            try w.print("{s}{s}{s} ", .{ ui.on(.dim), ui.bullet, ui.off() });
        }
        try w.splatByteAll(' ', row.depth * 2);
        try w.writeAll(row.name);
        try ui.pad(w, row.name, 16 -| row.depth * 2);
        try w.print("  {s}{s}{s}  ", .{ ui.on(.dim), shortHex(tip, &hex), ui.off() });
        if (grade_of) |v| {
            const colour: ui.Color = if (v.result == .green) .green else .red;
            try w.print("{s}{s}{s} {s}{s}{s}", .{ ui.on(colour), v.result.label(), ui.off(), ui.on(.dim), v.tier.label(), ui.off() });
        } else {
            try w.print("{s}ungraded{s}", .{ ui.on(.dim), ui.off() });
        }
        if (changes) |n| {
            try w.print("  {s}{d} change{s}{s}", .{ ui.on(.dim), n, if (n == 1) "" else "s", ui.off() });
        }
        if (!in_place) {
            try w.print("  {s}behind {s}{s}", .{ ui.on(.yellow), row.parent.?, ui.off() });
        }
        try w.writeAll("\n");
    }
    if (json) {
        try w.writeAll("]}\n");
        return;
    }
    for (rows.items) |row| {
        if (row.parent != null and !stack.settled(&s, alloc, row.name, row.parent.?)) {
            try ui.hint(w, "`sdt stack rebase` replays every branch onto its parent again");
            break;
        }
    }
}

fn stackAdd(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, args: []const []const u8) !void {
    const parent = flagValue(args, "--on", "--on");
    var name: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (eq(args[i], "--on")) {
            i += 1;
        } else if (name.len == 0 and args[i].len != 0 and args[i][0] != '-') {
            name = args[i];
        }
    }
    if (parent.len == 0) {
        try w.writeAll("usage: sdt stack add <branch> --on <parent>\n");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const cur = try s.headBranch();
    defer alloc.free(cur);
    const child = if (name.len != 0) name else cur;
    stack.setParent(&s, alloc, child, parent) catch |e| switch (e) {
        stack.Error.InvalidName => {
            try w.print("{s} cannot be stacked on {s}\n", .{ child, parent });
            return;
        },
        stack.Error.NoSuchBranch => {
            try w.print("no such branch: {s}\n", .{if (s.refExists(child)) parent else child});
            return;
        },
        stack.Error.Cycle => {
            try w.print("{s} is already above {s} in this stack\n", .{ parent, child });
            return;
        },
        else => return e,
    };
    try w.print("stacked {s} on {s}\n", .{ child, parent });
}

fn stackRemove(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, args: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const cur = try s.headBranch();
    defer alloc.free(cur);
    const name = if (args.len != 0 and args[0].len != 0 and args[0][0] != '-') args[0] else cur;
    if (try stack.remove(&s, alloc, name)) {
        try w.print("removed {s} from its stack\n", .{name});
    } else {
        try w.print("{s} is not stacked\n", .{name});
    }
}

fn reportMoved(w: *std.Io.Writer, m: stack.Moved, what: []const u8) !void {
    var buf: [Oid.len * 2]u8 = undefined;
    if (m.rewritten == 0) {
        try w.print("{s}{s}{s} {s} {s} onto {s}, now at {s}{s}{s}\n", .{
            ui.on(.green), ui.check, ui.off(), what, m.child, m.parent, ui.on(.cyan), shortHex(m.new, &buf), ui.off(),
        });
    } else {
        try w.print("{s}{s}{s} {s} {s} onto {s}: {d} change(s) rewritten, now at {s}{s}{s}\n", .{
            ui.on(.green), ui.check, ui.off(), what, m.child, m.parent, m.rewritten, ui.on(.cyan), shortHex(m.new, &buf), ui.off(),
        });
    }
    try reportReused(w, m.reused);
    if (!m.clean()) {
        try w.print("{d} path(s) came out conflicted on {s}, with both sides marked:\n", .{ m.conflicts.len, m.child });
        for (m.conflicts) |p| try w.print("  ! {s}\n", .{p});
    }
}

fn finishStack(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    before_tree: ?Oid,
    cur: []const u8,
    report: stack.Report,
) !void {
    if (report.find(cur)) |m| {
        if (s.readChange(m.new)) |tip| {
            defer object.freeChange(alloc, tip);
            var work = try openWork(io);
            defer work.close(io);
            workspace.checkout(s, work, before_tree, tip.tree) catch {};
        } else |_| {}
    }
    var conflicted = false;
    for (report.moved) |m| {
        if (!m.clean()) conflicted = true;
    }
    if (conflicted) {
        try ui.hint(w, "fix the markers on that branch and `sdt save`, or `sdt undo` to put every branch back");
        return;
    }
    try mirrorRewriteToGit(io, alloc, w, s);
    try ui.hint(w, "`sdt undo` puts every branch back");
}

fn reportStackError(w: *std.Io.Writer, e: anyerror, what: []const u8) !bool {
    switch (e) {
        stack.Error.NoSuchBranch => try w.writeAll("a branch in this stack no longer exists\n"),
        stack.Error.ParentNotAncestor => try w.writeAll("a branch in this stack shares no history with its parent\n"),
        else => return reportHistoryError(w, e, what),
    }
    return true;
}

fn stackRebase(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "stack rebase");
    const cur = try s.headBranch();
    defer alloc.free(cur);
    const root = try stack.rootOf(&s, alloc, cur);
    defer alloc.free(root);
    const before_tree = branches.headTree(&s);

    const report = stack.restackAll(&s, alloc, root, nowSeconds(io)) catch |e| {
        if (try reportStackError(w, e, "rebase")) return;
        return e;
    };
    defer report.deinit(alloc);
    if (report.moved.len == 0) {
        if (report.settled.len == 0) {
            try w.print("{s} is not stacked\n", .{cur});
            try ui.hint(w, "`sdt stack add <branch> --on <parent>` stacks it");
        } else {
            try w.writeAll("every branch is already on its parent\n");
        }
        return;
    }
    for (report.moved) |m| try reportMoved(w, m, "rebased");
    try finishStack(io, alloc, w, &s, before_tree, cur, report);
}

fn stackMerge(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, args: []const []const u8) !void {
    const into = flagValue(args, "--into", "--into");
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "stack merge");
    const cur = try s.headBranch();
    defer alloc.free(cur);
    const names = try stack.lineage(&s, alloc, cur);
    defer stack.freeNames(alloc, names);
    const default_branch = try repoDefaultBranch(io, alloc, &s);
    defer alloc.free(default_branch);
    const base = if (into.len != 0) into else default_branch;
    if (!s.refExists(base)) {
        try w.print("no such branch: {s}\n", .{base});
        return;
    }
    const levels = if (eq(names[0], base)) names[1..] else names;
    if (levels.len == 0) {
        try w.print("{s} is the base, nothing to merge into it\n", .{cur});
        return;
    }
    for (levels) |level| {
        if (!s.refExists(level)) {
            try w.print("no such branch: {s}\n", .{level});
            return;
        }
    }

    var work = try openWork(io);
    defer work.close(io);
    if (!eq(cur, base)) {
        branches.switchTo(&s, work, base) catch |e| {
            try w.print("could not switch to {s}: {s}\n", .{ base, @errorName(e) });
            return;
        };
        try w.print("switched to {s}\n", .{base});
    }
    const author = try config.author(&s, alloc);
    defer alloc.free(author);
    const before = s.readRef(base) catch Oid.zero();
    var tree = branches.headTree(&s);

    for (levels) |level| {
        const pre = s.readRef(base) catch Oid.zero();
        const result = merge.merge(&s, alloc, base, level, author, nowSeconds(io)) catch |e| {
            try w.print("merge of {s} failed: {s}\n", .{ level, @errorName(e) });
            break;
        };
        defer merge.freeMergeResult(alloc, result);
        workspace.checkout(&s, work, tree, result.tree) catch {};
        tree = result.tree;
        try reportReused(w, result.reused);
        if (result.conflicts.len == 0) {
            try w.print("merged {s} into {s}, clean\n", .{ level, base });
            continue;
        }
        merge.saveState(&s, level, pre, result.conflicts) catch {};
        try w.print("merged {s} into {s} with {d} conflict(s):\n", .{ level, base, result.conflicts.len });
        for (result.conflicts) |p| try w.print("  ! {s}\n", .{p});
        try w.writeAll("fix the markers, then `sdt resolve <file>` each, or `sdt resolve --abort`\n");
        break;
    }
    const after = s.readRef(base) catch Oid.zero();
    if (!after.eql(before)) {
        const moves = [_]oplog.Move{.{ .branch = base, .prev = before, .new = after }};
        oplog.recordStack(&s, &moves, nowSeconds(io)) catch {};
        try ui.hint(w, "`sdt undo` puts the base back where it was");
    }
}

fn stackSquash(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, args: []const []const u8) !void {
    const message = messageFlag(args);
    var name: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (eq(args[i], "-m") or eq(args[i], "--message")) {
            i += 1;
        } else if (name.len == 0 and args[i].len != 0 and args[i][0] != '-') {
            name = args[i];
        }
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "stack squash");
    const cur = try s.headBranch();
    defer alloc.free(cur);
    const branch = if (name.len != 0) name else cur;
    const before_tree = branches.headTree(&s);

    const report = stack.squashLevel(&s, alloc, branch, message, nowSeconds(io)) catch |e| switch (e) {
        stack.Error.NoParent => {
            try w.print("{s} is not stacked\n", .{branch});
            try ui.hint(w, "`sdt stack add <branch> --on <parent>` stacks it; `sdt squash` collapses changes on any branch");
            return;
        },
        history.Error.NothingToDo => {
            try w.print("nothing to squash: {s} holds at most one change over its parent\n", .{branch});
            return;
        },
        else => {
            if (try reportStackError(w, e, "squash")) return;
            return e;
        },
    };
    defer report.deinit(alloc);
    var buf: [Oid.len * 2]u8 = undefined;
    const first = report.moved[0];
    try w.print("{s}{s}{s} squashed {s} into one change, now at {s}{s}{s}\n", .{
        ui.on(.green), ui.check, ui.off(), first.child, ui.on(.cyan), shortHex(first.new, &buf), ui.off(),
    });
    for (report.moved[1..]) |m| try reportMoved(w, m, "rebased");
    try finishStack(io, alloc, w, &s, before_tree, cur, report);
}

fn cmdSquash(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "squash");

    const message = messageFlag(rest);
    const at = flagValue(rest, "--at", "--at");
    var count: usize = 2;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (eq(a, "-m") or eq(a, "--message") or eq(a, "--at")) {
            i += 1;
        } else if (a.len != 0 and a[0] != '-') {
            count = std.fmt.parseInt(usize, a, 10) catch count;
        }
    }

    const branch = try s.headBranch();
    defer alloc.free(branch);
    const end = if (at.len != 0)
        (try resolveChangeOrFail(io, alloc, w, &s, at)) orelse return
    else
        history.tipOf(&s, branch) catch {
            try w.writeAll("nothing saved on this branch yet\n");
            return;
        };
    const before_tree = branches.headTree(&s);

    const r = history.squash(&s, alloc, branch, end, count, message, nowSeconds(io)) catch |e| {
        if (try reportHistoryError(w, e, "squash")) return;
        return e;
    };
    defer r.deinit(alloc);
    try reportRewrite(io, alloc, w, &s, before_tree, r, "squashed", .checkout);
}

/// Parse `1,3-5` into 1-based hunk numbers. Ranges are inclusive and a bare
/// number is a range of one.
fn parseHunkNumbers(alloc: std.mem.Allocator, text: []const u8, out: *std.ArrayList(usize)) !void {
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |part| {
        if (part.len == 0) return error.BadHunkSelector;
        if (std.mem.indexOfScalar(u8, part, '-')) |dash| {
            const lo = std.fmt.parseInt(usize, part[0..dash], 10) catch return error.BadHunkSelector;
            const hi = std.fmt.parseInt(usize, part[dash + 1 ..], 10) catch return error.BadHunkSelector;
            if (lo == 0 or hi < lo) return error.BadHunkSelector;
            var n = lo;
            while (n <= hi) : (n += 1) try out.append(alloc, n);
        } else {
            const n = std.fmt.parseInt(usize, part, 10) catch return error.BadHunkSelector;
            if (n == 0) return error.BadHunkSelector;
            try out.append(alloc, n);
        }
    }
    if (out.items.len == 0) return error.BadHunkSelector;
}

fn badHunkSelector(w: *std.Io.Writer, sel: []const u8) !void {
    try w.print("not a hunk selector: {s}\n", .{sel});
    try ui.hint(w, "the form is <path>:<n>, e.g. `--hunk src/a.zig:1,3-4`");
}

/// Parse one `<path>:<n[,n][,a-b]>` selector onto `out`. Returns false when the
/// selector was malformed, having already said so.
fn appendHunkSpec(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    sel: []const u8,
    out: *std.ArrayList(history.HunkSpec),
) !bool {
    const colon = std.mem.lastIndexOfScalar(u8, sel, ':') orelse 0;
    if (colon == 0 or colon + 1 == sel.len) {
        try badHunkSelector(w, sel);
        return false;
    }
    var numbers: std.ArrayList(usize) = .empty;
    errdefer numbers.deinit(alloc);
    parseHunkNumbers(alloc, sel[colon + 1 ..], &numbers) catch {
        numbers.deinit(alloc);
        try badHunkSelector(w, sel);
        return false;
    };
    try out.append(alloc, .{
        .path = sel[0..colon],
        .indices = try numbers.toOwnedSlice(alloc),
    });
    return true;
}

fn splitUsage(w: *std.Io.Writer) !void {
    try w.writeAll("usage: sdt split [ref] [-m msg] -- <paths>\n");
    try w.writeAll("       sdt split [ref] [-m msg] --hunk <path>:<n[,n][,a-b]> ...\n");
    try ui.hint(w, "the listed paths become the first change; everything else stays in the second");
    try ui.hint(w, "--hunk works within a file: `sdt split --hunk src/a.zig:1,3-4` takes those hunks only");
}

fn cmdSplit(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var spec: []const u8 = "";
    var message: []const u8 = "";
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(alloc);
    var hunks: std.ArrayList(history.HunkSpec) = .empty;
    defer {
        for (hunks.items) |h| alloc.free(h.indices);
        hunks.deinit(alloc);
    }

    var after_sep = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (eq(a, "--")) {
            after_sep = true;
        } else if (eq(a, "-m") or eq(a, "--message")) {
            // Also after `--`: a message placed there used to be swallowed as a
            // pathspec, which silently split on a path nobody named.
            i += 1;
            if (i < rest.len) message = rest[i];
        } else if (after_sep) {
            try paths.append(alloc, a);
        } else if (eq(a, "--hunk") or eq(a, "-H")) {
            i += 1;
            if (i >= rest.len) {
                try splitUsage(w);
                return;
            }
            if (!try appendHunkSpec(alloc, w, rest[i], &hunks)) return;
        } else if (spec.len == 0 and a.len != 0 and a[0] != '-') {
            spec = a;
        }
    }

    if (paths.items.len != 0 and hunks.items.len != 0) {
        try w.writeAll("split takes paths or --hunk selectors, not both at once\n");
        try ui.hint(w, "run the path split first, then split the result by hunk");
        return;
    }
    if (paths.items.len == 0 and hunks.items.len == 0) {
        try splitUsage(w);
        return;
    }

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "split");

    const branch = try s.headBranch();
    defer alloc.free(branch);
    const target = if (spec.len != 0)
        (try resolveChangeOrFail(io, alloc, w, &s, spec)) orelse return
    else
        history.tipOf(&s, branch) catch {
            try w.writeAll("nothing saved on this branch yet\n");
            return;
        };
    const before_tree = branches.headTree(&s);

    const attempt = if (hunks.items.len != 0)
        history.splitHunks(&s, alloc, branch, target, hunks.items, message, nowSeconds(io))
    else
        history.split(&s, alloc, branch, target, paths.items, message, nowSeconds(io));

    const r = attempt catch |e| {
        if (try reportHistoryError(w, e, "split")) return;
        return e;
    };
    defer r.deinit(alloc);
    try reportRewrite(io, alloc, w, &s, before_tree, r, "split", .checkout);
}

fn cmdReorder(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var order: std.ArrayList(usize) = .empty;
    defer order.deinit(alloc);
    for (rest) |a| {
        if (a.len == 0 or a[0] == '-') continue;
        const n = std.fmt.parseInt(usize, a, 10) catch {
            try w.print("not a position: {s}\n", .{a});
            return;
        };
        try order.append(alloc, n);
    }
    if (order.items.len < 2) {
        try w.writeAll("usage: sdt reorder <order...>\n");
        try ui.hint(w, "`sdt reorder 2 1` swaps the last two changes; 1 is the oldest of the span");
        return;
    }

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "reorder");

    const branch = try s.headBranch();
    defer alloc.free(branch);
    const before_tree = branches.headTree(&s);

    const r = history.reorder(&s, alloc, branch, order.items, nowSeconds(io)) catch |e| {
        if (try reportHistoryError(w, e, "reorder")) return;
        return e;
    };
    defer r.deinit(alloc);
    try reportRewrite(io, alloc, w, &s, before_tree, r, "reordered", .checkout);
}

fn cmdTake(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt take <ref>\n");
        try ui.hint(w, "copies that change onto this branch, keeping its identity; `sdt move` takes it off the other branch too");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "take");

    const source = (try resolveChangeOrFail(io, alloc, w, &s, rest[0])) orelse return;
    const branch = try s.headBranch();
    defer alloc.free(branch);
    if (try transfer.holds(&s, alloc, branch, source)) {
        try w.print("that change is already on {s}\n", .{branch});
        return;
    }
    const before_tree = branches.headTree(&s);

    const r = transfer.take(&s, alloc, source, branch, .tip, nowSeconds(io)) catch |e| {
        if (try reportTransferError(w, e, "take", branch)) return;
        return e;
    };
    defer r.deinit(alloc);

    var buf: [Oid.len * 2]u8 = undefined;
    try w.print("{s}{s}{s} took {s}{s}{s} onto {s}{s}{s}", .{
        ui.on(.green), ui.check,               ui.off(),
        ui.on(.cyan),  shortHex(source, &buf), ui.off(),
        ui.on(.cyan),  branch,                 ui.off(),
    });
    try reportTransfer(io, alloc, w, &s, before_tree, r.destination_new, r.rewritten, r.conflicts, "`sdt undo` puts the old history back");
}

fn cmdMove(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 2) {
        try w.writeAll("usage: sdt move <ref> <branch>\n");
        try ui.hint(w, "moves that change onto <branch> and off the branch it is on, keeping its identity");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "move");

    const change = (try resolveChangeOrFail(io, alloc, w, &s, rest[0])) orelse return;
    const destination = rest[1];
    if (!s.refExists(destination)) {
        try w.print("no such branch: {s}\n", .{destination});
        try ui.hint(w, "`sdt branch` lists them; `sdt new <name>` makes one");
        return;
    }
    const current = try s.headBranch();
    defer alloc.free(current);
    const source = (transfer.branchHolding(&s, alloc, current, change) catch |e| switch (e) {
        transfer.Error.AmbiguousSource => {
            try w.writeAll("that change sits on more than one branch\n");
            try ui.hint(w, "`sdt switch` to the one it should leave, then move it from there");
            return;
        },
        else => return e,
    }) orelse {
        try w.writeAll("that change is not on any branch\n");
        try ui.hint(w, "`sdt take <ref>` copies a change from anywhere in history");
        return;
    };
    defer alloc.free(source);
    if (eq(source, destination)) {
        try w.print("that change is already on {s}\n", .{destination});
        return;
    }
    const before_tree = branches.headTree(&s);

    const r = transfer.move(&s, alloc, source, change, destination, .tip, nowSeconds(io)) catch |e| {
        if (try reportTransferError(w, e, "move", destination)) return;
        return e;
    };
    defer r.deinit(alloc);

    var buf: [Oid.len * 2]u8 = undefined;
    try w.print("{s}{s}{s} moved {s}{s}{s} from {s}{s}{s} to {s}{s}{s}", .{
        ui.on(.green), ui.check,               ui.off(),
        ui.on(.cyan),  shortHex(change, &buf), ui.off(),
        ui.on(.cyan),  source,                 ui.off(),
        ui.on(.cyan),  destination,            ui.off(),
    });
    if (r.source_new == null) try w.print("; {s} is unborn again", .{source});
    const here: ?Oid = if (eq(current, destination))
        r.destination_new
    else if (eq(current, source))
        r.source_new
    else
        s.readRef(current) catch null;
    try reportTransfer(io, alloc, w, &s, before_tree, here, r.rewritten, r.conflicts, "`sdt undo` puts both branches back");
}

fn reportTransfer(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    before_tree: ?Oid,
    here: ?Oid,
    rewritten: usize,
    conflicts: []const []u8,
    undo_hint: []const u8,
) !void {
    if (rewritten > 1) try w.print(": {d} change(s) rewritten", .{rewritten});
    try w.writeAll("\n");

    var work = try openWork(io);
    defer work.close(io);
    const to_tree: Oid = if (here) |tip| blk: {
        const change = s.readChange(tip) catch break :blk try s.writeTree(.{ .entries = &.{} });
        defer object.freeChange(alloc, change);
        break :blk change.tree;
    } else try s.writeTree(.{ .entries = &.{} });
    workspace.checkout(s, work, before_tree, to_tree) catch {};

    if (conflicts.len != 0) {
        try w.print("{d} path(s) came out conflicted, with both sides marked:\n", .{conflicts.len});
        for (conflicts) |p| try w.print("  ! {s}\n", .{p});
        try ui.hint(w, "fix the markers and `sdt save`, or `sdt undo` to put history back");
        return;
    }
    try mirrorRewriteToGit(io, alloc, w, s);
    try ui.hint(w, undo_hint);
}

fn reportTransferError(w: *std.Io.Writer, e: anyerror, what: []const u8, branch: []const u8) !bool {
    switch (e) {
        transfer.Error.NothingToDo => try w.print("nothing to {s}\n", .{what}),
        transfer.Error.SameBranch => try w.print("that change is already on {s}\n", .{branch}),
        transfer.Error.SourceNotFound => try w.writeAll("that ref is not a change on a branch\n"),
        transfer.Error.DestinationNotFound => try w.print("nothing saved on {s} yet\n", .{branch}),
        transfer.Error.InvalidPosition => try w.writeAll("that position is not on this branch\n"),
        else => return reportHistoryError(w, e, what),
    }
    return true;
}

fn cmdGc(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);
    const dry_run = hasFlag(rest, "--dry-run") or hasFlag(rest, "-n");
    try gc.run(&s, alloc, w, dry_run);
}

fn warnDiverge(w: *std.Io.Writer, unmapped: usize, dry_run: bool) !void {
    try w.print("  {s}{s}{s} {d} changes {s} their git mapping; a later `sdt push` re-writes those\n", .{
        ui.on(.yellow), ui.warn, ui.off(), unmapped, if (dry_run) "would lose" else "lost",
    });
    try w.writeAll("    commits, so a shared remote diverges and needs a force push\n");
}

fn cmdPurge(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);

    const dry_run = hasFlag(rest, "--dry-run") or hasFlag(rest, "-n");
    const force = hasFlag(rest, "--force") or hasFlag(rest, "-f");

    var specs: std.ArrayList([]const u8) = .empty;
    defer specs.deinit(alloc);
    for (rest) |a| {
        if (a.len != 0 and a[0] == '-') continue;
        try specs.append(alloc, a);
    }
    if (specs.items.len == 0) {
        try w.writeAll("usage: sdt purge <path...> [--dry-run] [--force]\n");
        return;
    }

    if (!dry_run and !force) {
        try w.print("{s}{s}{s} purge rewrites every change and resets the moment and operation logs.\n", .{
            ui.on(.yellow), ui.warn, ui.off(),
        });
        try w.writeAll("  `sdt undo` cannot bring the purged content back.\n");
        try w.writeAll("  run `sdt purge --dry-run <path...>` first, then re-run with --force\n");
        return;
    }

    const stats = purge.purge(&s, alloc, specs.items, nowSeconds(io), dry_run) catch |e| switch (e) {
        purge.Error.NothingMatched => {
            try w.writeAll("no change in this repo holds any of those paths\n");
            return;
        },
        purge.Error.NoPathspec => {
            try w.writeAll("usage: sdt purge <path...> [--dry-run] [--force]\n");
            return;
        },
        else => return e,
    };

    var buf: [32]u8 = undefined;
    const human = ui.humanBytes(stats.bytes, &buf);
    if (dry_run) {
        try w.print("purge: would drop {d} paths from {d} changes across {d} branches, freeing up to {s}\n", .{
            stats.paths, stats.changes, stats.branches, human,
        });
        if (stats.unmapped != 0) try warnDiverge(w, stats.unmapped, true);
        return;
    }
    try w.print("{s}{s}{s} purged {d} paths from {d} changes across {d} branches, up to {s}\n", .{
        ui.on(.green), ui.check, ui.off(), stats.paths, stats.changes, stats.branches, human,
    });
    if (stats.unmapped != 0) try warnDiverge(w, stats.unmapped, false);
    try w.writeAll("  run `sdt gc` to reclaim the disk\n");
}

fn cmdLfs(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    // Share `.git/lfs/objects` with git-lfs when a git repo sits alongside.
    var git_dir: ?[:0]u8 = null;
    defer if (git_dir) |g| alloc.free(g);
    if (std.Io.Dir.cwd().access(io, ".git", .{})) |_| {
        git_dir = std.Io.Dir.cwd().realPathFileAlloc(io, ".git", alloc) catch null;
    } else |_| {}

    const remote_name = flagValue(rest, "--remote", "--remote");
    const url = resolveRemote(io, alloc, &s, if (remote_name.len != 0) remote_name else "origin") catch null;
    defer if (url) |u| alloc.free(u);

    try lfs.run(.{
        .store = &s,
        .work = work,
        .git_dir_abs = git_dir,
        .remote_url = url,
    }, w, rest);
}

fn cmdCompletions(w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt completions <fish|zsh|bash>\n");
        return;
    }
    completions.run(rest[0], w) catch |e| switch (e) {
        error.UnknownShell => {},
        else => return e,
    };
}

fn cmdWhy(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt why <file>\n");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const path = rest[0];
    const maybe = attribution.lastForPath(&s, alloc, path) catch null;
    const e = maybe orelse {
        try w.print("{s}\n  \u{21b3} no attribution yet (save it, or it predates auto-provenance)\n", .{path});
        return;
    };
    defer attribution.freeEntry(alloc, e);
    switch (e.kind) {
        .human => try w.print("{s}\n  \u{21b3} human\n", .{path}),
        .agent => {
            try w.print("{s}\n  \u{21b3} {s} ({s})\n", .{ path, e.agent, @tagName(e.confidence) });
            if (e.session.len != 0) try w.print("  \u{21b3} session: {s}\n", .{e.session});
            if (e.prompt.len != 0) try w.print("  \u{21b3} prompt: {s}\n", .{e.prompt});
        },
    }
}

/// Where a value came from, which is most of what somebody asking "why is it
/// doing that" needs to know.
const Source = enum { local, global, default };

const Resolved = struct {
    /// Owned when present.
    value: ?[]u8,
    from: Source,
};

fn resolveSetting(
    io: std.Io,
    alloc: std.mem.Allocator,
    s: ?*Store,
    key: []const u8,
) Resolved {
    if (s) |repo| {
        if (config.getLocal(repo, alloc, key) catch null) |v| {
            if (v.len != 0) return .{ .value = v, .from = .local };
            alloc.free(v);
        }
    }
    if (config.globalGet(io, alloc, key) catch null) |v| {
        if (v.len != 0) return .{ .value = v, .from = .global };
        alloc.free(v);
    }
    return .{ .value = null, .from = .default };
}

fn sourceLabel(from: Source) []const u8 {
    return switch (from) {
        .local => "this repo",
        .global => "you",
        .default => "default",
    };
}

/// Print every setting, what it is, and where its value came from.
fn listConfig(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, s: ?*Store) !void {
    try w.print("{s}sdt config{s} {s}what this repo and this machine are set to{s}\n", .{
        ui.on(.bold), ui.off(), ui.on(.dim), ui.off(),
    });

    var group: []const u8 = "";
    for (&settings.table) |*item| {
        if (!eq(group, item.group)) {
            group = item.group;
            try w.print("\n  {s}{s}{s}\n", .{ ui.on(.bold), group, ui.off() });
        }
        const r = resolveSetting(io, alloc, s, item.key);
        defer if (r.value) |v| alloc.free(v);

        try w.print("    {s}{s}{s}", .{ ui.on(.cyan), item.name, ui.off() });
        try ui.pad(w, item.name, 20);

        if (r.value) |v| {
            const shown = try settings.display(alloc, item, v);
            defer alloc.free(shown);
            try w.writeAll(shown);
            try ui.pad(w, shown, 26);
            try w.print("{s}{s}{s}\n", .{ ui.on(.dim), sourceLabel(r.from), ui.off() });
        } else {
            const unset_note = if (item.default.len != 0) item.default else "unset";
            try w.print("{s}{s}{s}", .{ ui.on(.dim), unset_note, ui.off() });
            try ui.pad(w, unset_note, 26);
            try w.print("{s}{s}{s}\n", .{ ui.on(.dim), item.desc, ui.off() });
        }
    }

    try w.writeAll("\n");
    try ui.hint(w, "`sdt config <name> <value>` sets one, `--global` for every repo");
    try ui.hint(w, "`sdt config <name>` explains one; `sdt setup` asks for the few that matter");
}

/// Explain one setting: what it is, what it takes, and what it is set to.
fn explainSetting(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: ?*Store,
    item: *const settings.Setting,
) !void {
    const r = resolveSetting(io, alloc, s, item.key);
    defer if (r.value) |v| alloc.free(v);

    if (r.value) |v| {
        const shown = try settings.display(alloc, item, v);
        defer alloc.free(shown);
        try w.print("{s}{s}{s} {s}  {s}({s}){s}\n", .{
            ui.on(.cyan), item.name, ui.off(), shown, ui.on(.dim), sourceLabel(r.from), ui.off(),
        });
    } else if (item.default.len != 0) {
        try w.print("{s}{s}{s} {s}{s} (default){s}\n", .{
            ui.on(.cyan), item.name, ui.off(), ui.on(.dim), item.default, ui.off(),
        });
    } else {
        try w.print("{s}{s}{s} {s}unset{s}\n", .{
            ui.on(.cyan), item.name, ui.off(), ui.on(.dim), ui.off(),
        });
    }
    try w.print("  {s}{s}{s}\n", .{ ui.on(.dim), item.desc, ui.off() });
    if (item.choices.len != 0) {
        try w.print("  {s}one of:{s}", .{ ui.on(.dim), ui.off() });
        for (item.choices) |c| try w.print(" {s}", .{c});
        try w.writeAll("\n");
    } else {
        try w.print("  {s}takes {s}{s}\n", .{ ui.on(.dim), settings.expected(item), ui.off() });
    }
    try w.print("  {s}stored as {s} in {s}{s}\n", .{
        ui.on(.dim),
        item.key,
        if (item.scope == .global) "your config" else ".sdt/config",
        ui.off(),
    });
}

/// The dotted keys, for the config files where they are what you write.
fn listKeys(w: *std.Io.Writer) !void {
    try w.print("{s}the keys `.sdt/config` and your global config use{s}\n\n", .{ ui.on(.dim), ui.off() });
    for (&settings.table) |*item| {
        try w.print("  {s}{s}{s}", .{ ui.on(.cyan), item.key, ui.off() });
        try ui.pad(w, item.key, 28);
        try w.print("{s}\n", .{item.name});
    }
}

fn setSetting(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: ?*Store,
    item: *const settings.Setting,
    scope: settings.Scope,
    raw: []const u8,
) !void {
    const value = settings.normalize(alloc, item, raw) catch {
        try w.print("{s}{s}{s} {s} takes ", .{ ui.on(.red), ui.cross, ui.off(), item.name });
        if (item.choices.len != 0) {
            for (item.choices, 0..) |c, i| {
                if (i != 0) try w.writeAll(if (i + 1 == item.choices.len) " or " else ", ");
                try w.print("{s}", .{c});
            }
        } else {
            try w.writeAll(settings.expected(item));
        }
        try w.print(", not {s}{s}{s}\n", .{ ui.on(.bold), raw, ui.off() });
        return error.InvalidUsage;
    };
    defer alloc.free(value);

    switch (scope) {
        .global => try config.globalSet(io, alloc, item.key, value),
        .local => {
            const repo = s orelse {
                try w.print("{s}{s}{s} {s} belongs to a repo, and this is not one\n", .{
                    ui.on(.red), ui.cross, ui.off(), item.name,
                });
                try ui.hint(w, "run `sdt init` here, or set it for every repo with --global");
                return error.InvalidUsage;
            };
            try config.set(repo, item.key, value);
        },
    }

    if (eq(item.key, lazy.thin_key) and settings.boolOf(value) == true) {
        try ui.hint(w, "chunks outside the current tree now leave on the next `sdt gc`, once a source is known to hold them");
    }
    const shown = try settings.display(alloc, item, value);
    defer alloc.free(shown);
    try w.print("{s}{s}{s} {s} is {s}{s}{s}{s}\n", .{
        ui.on(.green), ui.check,                                         ui.off(),
        item.name,     ui.on(.bold),                                     shown,
        ui.off(),      if (scope == .global) ", for every repo" else "",
    });
}

fn unsetSetting(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: ?*Store,
    item: *const settings.Setting,
    scope: settings.Scope,
) !void {
    switch (scope) {
        .global => config.globalUnset(io, alloc, item.key) catch {},
        .local => {
            const repo = s orelse return;
            config.unset(repo, item.key) catch {};
        },
    }
    try w.print("{s}{s}{s} {s} is back to {s}\n", .{
        ui.on(.green),                                        ui.check, ui.off(), item.name,
        if (item.default.len != 0) item.default else "unset",
    });
}

fn cmdConfig(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var scope: ?settings.Scope = null;
    var do_unset = false;
    var pos: [2][]const u8 = undefined;
    var np: usize = 0;

    for (rest) |a| {
        if (eq(a, "--global") or eq(a, "-g")) {
            scope = .global;
        } else if (eq(a, "--local") or eq(a, "-l")) {
            scope = .local;
        } else if (eq(a, "--unset") or eq(a, "--remove")) {
            do_unset = true;
        } else if (eq(a, "--keys")) {
            return listKeys(w);
        } else if (np < 2) {
            pos[np] = a;
            np += 1;
        }
    }
    // `sdt config unset <name>` reads the way people say it.
    if (np != 0 and eq(pos[0], "unset")) {
        do_unset = true;
        pos[0] = if (np > 1) pos[1] else "";
        np -= 1;
    }

    // A repo is optional: identity and defaults are worth reading and writing
    // from anywhere, and only a repo-scoped write actually needs one.
    var store_val = Store.discover(io, alloc, std.Io.Dir.cwd()) catch null;
    defer if (store_val) |*st| st.deinit();
    const s: ?*Store = if (store_val) |*st| st else null;

    if (np == 0) return listConfig(io, alloc, w, s);

    const name = pos[0];
    const item = settings.find(name) orelse {
        // A dotted key this version does not know is still a key: config files
        // outlive the table, and a setting added by a newer sdt must remain
        // writable by an older one.
        if (std.mem.indexOfScalar(u8, name, '.') != null) {
            return rawKey(io, alloc, w, s, name, if (np > 1) pos[1] else null, scope orelse .local, do_unset);
        }
        try w.print("{s}{s}{s} there is no setting called {s}{s}{s}\n", .{
            ui.on(.red), ui.cross, ui.off(), ui.on(.bold), name, ui.off(),
        });
        if (settings.suggest(name)) |near| {
            try w.print("  did you mean {s}{s}{s}? {s}{s}{s}\n", .{
                ui.on(.cyan), near.name, ui.off(), ui.on(.dim), near.desc, ui.off(),
            });
        }
        try ui.hint(w, "`sdt config` lists every setting there is");
        return error.InvalidUsage;
    };

    const effective = scope orelse item.scope;
    if (do_unset) return unsetSetting(io, alloc, w, s, item, effective);
    if (np < 2) return explainSetting(io, alloc, w, s, item);
    return setSetting(io, alloc, w, s, item, effective, pos[1]);
}

/// Read or write a dotted key with no entry in the table, verbatim.
fn rawKey(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: ?*Store,
    key: []const u8,
    value: ?[]const u8,
    scope: settings.Scope,
    do_unset: bool,
) !void {
    if (do_unset) {
        switch (scope) {
            .global => config.globalUnset(io, alloc, key) catch {},
            .local => if (s) |repo| config.unset(repo, key) catch {},
        }
        try w.print("{s}{s}{s} {s} unset\n", .{ ui.on(.green), ui.check, ui.off(), key });
        return;
    }
    if (value) |v| {
        switch (scope) {
            .global => try config.globalSet(io, alloc, key, v),
            .local => {
                const repo = s orelse {
                    try w.print("{s}{s}{s} not a superdetermine repo\n", .{ ui.on(.red), ui.cross, ui.off() });
                    return;
                };
                try config.set(repo, key, v);
            },
        }
        try w.print("{s}{s}{s} {s} = {s}\n", .{ ui.on(.green), ui.check, ui.off(), key, v });
        return;
    }
    const r = resolveSetting(io, alloc, s, key);
    defer if (r.value) |v| alloc.free(v);
    if (r.value) |v| try w.print("{s}\n", .{v}) else try w.writeAll("(unset)\n");
}

fn cmdSave(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);
    {
        var work = try openWork(io);
        defer work.close(io);
        try noteSealMigration(io, alloc, w, &s, work);
    }
    const change = try doSave(io, alloc, &s, messageFlag(rest));
    recordProvenance(io, alloc, &s, change, rest);
    const branch = try s.headBranch();
    defer alloc.free(branch);
    var buf: [Oid.len * 2]u8 = undefined;
    try w.print("{s}{s}{s} saved {s}{s}{s} on {s}{s}{s}\n", .{
        ui.on(.green),  ui.check,               ui.off(),
        ui.on(.yellow), shortHex(change, &buf), ui.off(),
        ui.on(.cyan),   branch,                 ui.off(),
    });
    if (sync_blocked) try reportNotFastForward(w, git.at_risk.branch(), "sdt sync . --force");
}

// Snapshot the working tree and log the op. Shared by save and auto-save.
fn doSave(io: std.Io, alloc: std.mem.Allocator, s: *Store, message: []const u8) !Oid {
    const branch = try s.headBranch();
    defer alloc.free(branch);
    const prev: Oid = s.readRef(branch) catch Oid.zero();
    const author = try config.author(s, alloc);
    defer alloc.free(author);
    var work = try openWork(io);
    defer work.close(io);
    // Capture what changed BEFORE the snapshot (afterwards the tree is clean), so
    // passive attribution can match each file against agent session logs.
    var changed: ?[]workspace.StatusEntry = null;
    defer if (changed) |c| {
        for (c) |e| s.alloc.free(e.path);
        s.alloc.free(c);
    };
    const change = try workspace.snapshotWithStatus(s, work, author, message, nowSeconds(io), &changed);
    try oplog.record(s, .{ .kind = .snapshot, .branch = branch, .prev = prev, .new = change, .timestamp = nowSeconds(io) });
    attribution.autoAttribute(s, work, change, changed orelse &.{});
    maybeSyncGit(io, alloc, s);
    return change;
}

// Opt-in dual-write: only when the folder is ALREADY a git repo AND config
fn configTruthy(s: *Store, alloc: std.mem.Allocator, key: []const u8) bool {
    const v = (config.get(s, alloc, key) catch return false) orelse return false;
    defer alloc.free(v);
    return eq(v, "true") or eq(v, "1") or eq(v, "yes") or eq(v, "on");
}

/// The gate: a red or ungraded tree does not leave this machine. A hollow green
/// passes and says so, because the warrant labels and never blocks.
fn gateOnGreen(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, s: *Store) !bool {
    const set = checks.settings(s, alloc);
    defer set.deinit(alloc);
    if (!set.enabled or !(set.has(.full) or set.has(.fast))) {
        try w.print("{s}{s}{s} no check configured, so nothing can be verified\n", .{
            ui.on(.red), ui.cross, ui.off(),
        });
        try ui.hint(w, "set one with `sdt config check \"zig build test\"`, or pass `--no-require-green`");
        return false;
    }

    const all = try moment.readAll(s, alloc);
    defer moment.freeMoments(alloc, all);
    if (all.len == 0) {
        try w.print("{s}{s}{s} nothing has been captured, so nothing has been graded\n", .{
            ui.on(.red), ui.cross, ui.off(),
        });
        try ui.hint(w, "`sdt grade` grades the tree you have now");
        return false;
    }

    const head = all[all.len - 1];
    var ix = try verdict.Index.load(s, alloc);
    defer ix.deinit();
    const v = ix.best(
        head.full_tree,
        verdict.commandHash(set.command(.fast)),
        verdict.commandHash(set.command(.full)),
    ) orelse {
        try w.print("{s}{s}{s} this tree has never been graded\n", .{
            ui.on(.red), ui.cross, ui.off(),
        });
        try ui.hint(w, "`sdt grade` grades it; `sdt green` rewinds to the last state that passed");
        return false;
    };

    if (v.result != .green) {
        var id_buf: [16]u8 = undefined;
        try w.print("{s}{s}{s} this tree graded {s}\n", .{
            ui.on(.red), ui.cross, ui.off(), v.result.label(),
        });
        try warrant.render(w, head.shortId(&id_buf), v);
        try ui.hint(w, "`sdt green` rewinds to the last state that passed");
        return false;
    }

    var id_buf: [16]u8 = undefined;
    try warrant.render(w, head.shortId(&id_buf), v);
    if (v.isHollow()) {
        try ui.hint(w, "green, but the warrant says this green proves little; pushing anyway");
    }
    _ = io;
    return true;
}

// `sync.git` is enabled, mirror this save into the colocated `.git`. Best-effort.
fn maybeSyncGit(io: std.Io, alloc: std.mem.Allocator, s: *Store) void {
    std.Io.Dir.cwd().access(io, ".git", .{}) catch return;
    if (!configTruthy(s, alloc, "sync.git")) return;
    sync_blocked = false;
    git.syncColocated(s, ".") catch |e| {
        if (e == git.Error.NotFastForward) sync_blocked = true;
    };
}

/// A rewrite or an undo moved sdt's tip somewhere the colocated git branch
/// cannot fast-forward to, so the ordinary save-time mirror would refuse and
/// leave `git log` showing history sdt no longer has. Split a change and git
/// kept the one commit; undo a save and git kept the commit, and the next save
/// was then refused for being behind.
///
/// Mirror it anyway when every commit on that git branch is one sdt exported
/// itself: those commits are sdt's own, still reachable through sdt, and still
/// in git's reflog. When git holds anything of its own, stop and say exactly
/// what, because a rewrite of sdt history is not permission to drop history sdt
/// never had.
fn mirrorRewriteToGit(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, s: *Store) !void {
    std.Io.Dir.cwd().access(io, ".git", .{}) catch return;
    if (!configTruthy(s, alloc, "sync.git")) return;

    const branch = s.headBranch() catch return;
    defer alloc.free(branch);
    if (!s.refExists(branch)) {
        try w.print("{s}{s}{s} .git was left as it was: superdetermine has no changes on {s} to mirror\n", .{
            ui.on(.yellow), ui.warn, ui.off(), branch,
        });
        try ui.hint(w, "`sdt redo` puts the change back; `sdt import .` takes git's commits instead");
        return;
    }

    // The ordinary save-time mirror grafts onto whatever git already has, which
    // is right for a save and wrong for a rewrite: it would leave `git log`
    // showing the pre-split commit followed by commits that undo half of it.
    // A rewrite has to rebuild the chain from sdt truth, and that is allowed
    // only when every commit on the git branch is one sdt exported.
    switch (git.colocatedState(s, ".", null)) {
        .rewritten => {
            git.syncColocatedRewrite(s, ".", null) catch |e| {
                try w.print("{s}{s}{s} could not mirror into .git: {s}\n", .{
                    ui.on(.yellow), ui.warn, ui.off(), @errorName(e),
                });
                return;
            };
            try w.print("{s}the colocated .git branch now matches{s}\n", .{ ui.on(.dim), ui.off() });
        },
        .foreign => {
            const risk = &git.at_risk;
            try w.print("{s}{s}{s} .git was left as it was: {d} commit(s) there are not in superdetermine\n", .{
                ui.on(.yellow), ui.warn, ui.off(), risk.total,
            });
            var i: usize = 0;
            while (i < risk.shown) : (i += 1) {
                try w.print("  {s}  {s}\n", .{ risk.id(i)[0..12], risk.subject(i) });
            }
            try ui.hint(w, "`sdt pull` brings them in; `sdt sync . --force` makes git match anyway");
        },
        .in_step, .unavailable => git.syncColocated(s, ".") catch {},
    }
}

// Set when the last save could not mirror into .git because doing so would have
// dropped git-side commits. The save itself still happened; only the mirror was
// held back, and the command that ran the save says so.
var sync_blocked: bool = false;

fn cmdDescribe(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);
    const message = messageFlag(rest);
    if (message.len == 0) {
        try w.writeAll("usage: sdt desc -m \"message\" [--at <ref>]\n");
        try ui.hint(w, "--at renames a change further back, replaying everything after it");
        return;
    }
    const at = flagValue(rest, "--at", "--at");
    if (at.len != 0) return describeAt(io, alloc, w, &s, at, message);

    const branch = try s.headBranch();
    defer alloc.free(branch);
    const tip = s.readRef(branch) catch {
        try w.writeAll("nothing to describe. save something first\n");
        return;
    };
    const change = try s.readChange(tip);
    defer object.freeChange(alloc, change);
    // Amend in place: same tree/parents/change_id, new message.
    const amended = object.Change{
        .tree = change.tree,
        .parents = change.parents,
        .change_id = change.change_id,
        .timestamp = change.timestamp,
        .tz_offset_min = change.tz_offset_min,
        .author = change.author,
        .message = message,
    };
    const new_oid = try s.writeChange(amended);
    try s.updateRef(branch, new_oid);
    oplog.record(&s, .{ .kind = .other, .branch = branch, .prev = tip, .new = new_oid, .timestamp = nowSeconds(io) }) catch {};
    var buf: [Oid.len * 2]u8 = undefined;
    try w.print("described {s}\n", .{shortHex(new_oid, &buf)});
}

/// Rename a change that is not the tip. Every descendant is replayed onto an
/// identical tree, so nothing but the message and the parent links move.
fn describeAt(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    at: []const u8,
    message: []const u8,
) !void {
    captureBefore(io, alloc, s);
    try autoSaveIfDirty(io, alloc, w, s, "describe");

    const target = (try resolveChangeOrFail(io, alloc, w, s, at)) orelse return;
    const branch = try s.headBranch();
    defer alloc.free(branch);
    const before_tree = branches.headTree(s);

    const r = history.reword(s, alloc, branch, target, message, nowSeconds(io)) catch |e| {
        if (try reportHistoryError(w, e, "describe")) return;
        return e;
    };
    defer r.deinit(alloc);
    try reportRewrite(io, alloc, w, s, before_tree, r, "described", .checkout);
}

fn hasFlag(rest: []const []const u8, name: []const u8) bool {
    for (rest) |a| if (eq(a, name)) return true;
    return false;
}

fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => if (c < 0x20) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// A file bigger than this is not scanned for conflict markers. Markers are a
/// text-file problem, and reading a large asset on every `status` would cost
/// more than it can ever find.
const conflict_scan_limit = 4 * 1024 * 1024;

/// Tracked files that currently hold conflict markers.
///
/// This looks at the files rather than at recorded state on purpose. A rebase
/// saves its conflicted result as a change, so by the time anyone runs `status`
/// there is no operation in progress to ask — and markers can also arrive from a
/// split, an amend, a git import, or a bad paste. Bytes on disk are the one
/// source that is true for all of them, and there is no state to go stale when
/// the rewrite is undone.
fn markedTrackedPaths(io: std.Io, alloc: std.mem.Allocator, s: *Store, work: std.Io.Dir, snapshot: *const workspace.StatusSnapshot) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }

    const tree = snapshot.tree orelse return out.toOwnedSlice(alloc);

    // Every tracked file is looked at, but a file whose bytes have not changed
    // since a scan that found no markers is never read again: the stat cache
    // names the blob it holds, and the clean-blob set answers for that blob.
    const observed: ?*const index.Index = if (snapshot.index) |*cache| cache else null;
    var clean = merge.CleanBlobs.load(s, alloc);
    defer clean.deinit();
    defer clean.save(s);

    for (tree.entries) |e| {
        if (e.mode == .symlink) continue;
        if (observed) |cache| {
            if (cache.observed(e.path)) |entry| {
                if (entry.size > conflict_scan_limit or clean.keepKnownClean(entry.blob)) continue;
            }
        }
        const st = work.statFile(io, e.path, .{}) catch continue;
        if (st.size > conflict_scan_limit) continue;
        const cached = if (observed) |cache| cache.lookup(e.path, st) else null;
        if (cached) |blob| {
            if (clean.keepKnownClean(blob)) continue;
        }
        const data = readWorkFile(io, work, e.path, alloc) catch continue;
        defer alloc.free(data);
        if (isBinary(data) or !merge.hasConflictMarkers(data)) {
            if (cached) |blob| {
                const checked = s.hashFileContent(data) catch continue;
                if (checked.eql(blob)) clean.markClean(blob);
            }
            continue;
        }
        try out.append(alloc, try alloc.dupe(u8, e.path));
    }
    return out.toOwnedSlice(alloc);
}

fn listed(paths: []const []const u8, p: []const u8) bool {
    for (paths) |x| {
        if (eq(x, p)) return true;
    }
    return false;
}

fn cmdStatus(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    const json = hasFlag(rest, "--json");
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);
    try noteSealMigration(io, alloc, w, &s, work);
    var snapshot: workspace.StatusSnapshot = .{};
    defer snapshot.deinit(s.alloc);
    const entries = try workspace.statusWithSnapshot(&s, work, alloc, &snapshot);
    defer {
        for (entries) |e| alloc.free(e.path);
        alloc.free(entries);
    }
    const conflicts = try merge.remainingConflicts(&s, alloc);
    defer {
        for (conflicts) |p| alloc.free(p);
        alloc.free(conflicts);
    }
    // Safety rule, same reasoning as superposition below: a conflict a merge no
    // longer knows about is still a conflict, and shipping `<<<<<<< ours` is
    // worse than any cost of looking.
    const marked = try markedTrackedPaths(io, alloc, &s, work, &snapshot);
    defer {
        for (marked) |p| alloc.free(p);
        alloc.free(marked);
    }
    // Safety rule: a superposed path is never invisible. A file quietly holding
    // a second value is a real change to the mental model, so it is surfaced
    // here every single time rather than only when someone goes looking.
    const superposed = superpose.count(&s, alloc) catch 0;
    const diverged = divergence(alloc, &s);
    defer if (diverged) |v| v.deinit(alloc);

    if (json) {
        try w.writeAll("{\"changes\":[");
        for (entries, 0..) |e, i| {
            if (i != 0) try w.writeByte(',');
            const kind = switch (e.kind) {
                .added => "added",
                .modified => "modified",
                .deleted => "deleted",
            };
            try w.print("{{\"kind\":\"{s}\",\"path\":", .{kind});
            try writeJsonString(w, e.path);
            try w.writeByte('}');
        }
        try w.writeAll("],\"conflicts\":[");
        for (conflicts, 0..) |p, i| {
            if (i != 0) try w.writeByte(',');
            try writeJsonString(w, p);
        }
        try w.writeAll("],\"marked\":[");
        for (marked, 0..) |p, i| {
            if (i != 0) try w.writeByte(',');
            try writeJsonString(w, p);
        }
        try w.writeAll("],\"diverged\":[");
        if (diverged) |v| {
            var n: usize = 0;
            for (v.refs) |r| {
                if (!r.diverged()) continue;
                if (n != 0) try w.writeByte(',');
                n += 1;
                try w.writeAll("{\"branch\":");
                try writeJsonString(w, r.name);
                try w.print(",\"tips\":{d}}}", .{r.tips.len});
            }
        }
        try w.print("],\"superposed\":{d}}}\n", .{superposed});
        return;
    }

    if (superposed != 0) try superpose.statusLine(w, superposed);

    if (diverged) |v| {
        for (v.refs) |r| {
            if (!r.diverged()) continue;
            try w.print("{s}{s} branch {s} diverged: {d} tips{s}\n", .{
                ui.on(.yellow), ui.warn, r.name, r.tips.len, ui.off(),
            });
        }
        try ui.hint(w, "`sdt branch` lists every tip; `sdt point <ref>` keeps the one you want");
    }

    if (conflicts.len != 0) {
        try w.print("{s}{s} merge in progress: {d} unresolved conflict(s){s}\n", .{
            ui.on(.red), ui.warn, conflicts.len, ui.off(),
        });
        for (conflicts) |p| try w.print("  {s}{s}{s} {s}\n", .{ ui.on(.red), ui.warn, ui.off(), p });
        try ui.hint(w, "fix the markers then `sdt resolve <file>`, or `sdt resolve --abort`");
    }

    var unresolved: usize = 0;
    for (marked) |p| {
        if (listed(conflicts, p)) continue;
        unresolved += 1;
    }
    if (unresolved != 0) {
        try w.print("{s}{s} unresolved conflict in {d} saved file(s){s}\n", .{
            ui.on(.red), ui.warn, unresolved, ui.off(),
        });
        for (marked) |p| {
            if (listed(conflicts, p)) continue;
            try w.print("  {s}{s}{s} {s}\n", .{ ui.on(.red), ui.warn, ui.off(), p });
        }
        try ui.hint(w, "the markers are already inside the last saved change: fix them and `sdt save`");
        try ui.hint(w, "`sdt undo` puts the history back the way it was");
    }

    if (entries.len == 0) {
        if (conflicts.len == 0 and unresolved == 0 and superposed == 0 and diverged == null) {
            try w.print("{s}{s}{s} clean, nothing to save\n", .{ ui.on(.green), ui.check, ui.off() });
        }
        return;
    }
    var added: usize = 0;
    var modified: usize = 0;
    var deleted: usize = 0;
    for (entries) |e| {
        const symbol, const color = switch (e.kind) {
            .added => .{ "+", ui.Color.green },
            .modified => .{ "~", ui.Color.yellow },
            .deleted => .{ "-", ui.Color.red },
        };
        switch (e.kind) {
            .added => added += 1,
            .modified => modified += 1,
            .deleted => deleted += 1,
        }
        try w.print("  {s}{s}{s}  {s}\n", .{ ui.on(color), symbol, ui.off(), e.path });
    }
    try w.print("\n{s}{d} added · {d} modified · {d} deleted{s}\n", .{
        ui.on(.dim), added, modified, deleted, ui.off(),
    });
}

/// `sdt diff` with no argument is the working tree against the last save.
/// `sdt diff <ref>` is the working tree against a named state, and
/// `sdt diff <a>..<b>` is two states against each other. The single-ref form
/// used to be silently ignored, so it printed "no changes" on a clean tree and
/// looked like the ref held nothing.
fn cmdDiff(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var spec = flagValue(rest, "--at", "--at");
    if (spec.len == 0) {
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (eq(a, "--at")) {
                i += 1;
                continue;
            }
            if (a.len != 0 and a[0] == '-') continue;
            spec = a;
            break;
        }
    }
    if (spec.len != 0) return diffSpec(io, alloc, w, spec);
    return diffWorkingTree(io, alloc, w);
}

/// The entry list a target holds. `.live` is the working tree, captured the same
/// way a save would capture it, so a diff against it sees exactly what a save
/// would record.
fn entriesFor(s: *Store, work: std.Io.Dir, t: revspec.Target) ![]object.TreeEntry {
    return switch (t) {
        .live => try workspace.captureEntries(s, work),
        .at => |m| try moment.entriesOf(s, m),
    };
}

/// Unified diff between two path-sorted entry lists. Every form of `sdt diff`
/// that names a state, and `sdt show`, come through here, so they cannot
/// disagree about what counts as a change.
fn writeTreeDiff(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    old: []const object.TreeEntry,
    new: []const object.TreeEntry,
) !usize {
    var i: usize = 0;
    var j: usize = 0;
    var shown: usize = 0;
    while (i < old.len or j < new.len) {
        var path: []const u8 = undefined;
        var old_blob: ?Oid = null;
        var new_blob: ?Oid = null;

        if (j >= new.len or (i < old.len and std.mem.lessThan(u8, old[i].path, new[j].path))) {
            path = old[i].path;
            old_blob = old[i].blob;
            i += 1;
        } else if (i >= old.len or std.mem.lessThan(u8, new[j].path, old[i].path)) {
            path = new[j].path;
            new_blob = new[j].blob;
            j += 1;
        } else {
            path = old[i].path;
            old_blob = old[i].blob;
            new_blob = new[j].blob;
            i += 1;
            j += 1;
            if (old_blob.?.eql(new_blob.?)) continue;
        }

        const old_content: []u8 = if (old_blob) |b| try s.readFileContent(b) else try alloc.dupe(u8, "");
        defer alloc.free(old_content);
        const new_content: []u8 = if (new_blob) |b| try s.readFileContent(b) else try alloc.dupe(u8, "");
        defer alloc.free(new_content);

        shown += 1;
        if (isBinary(old_content) or isBinary(new_content)) {
            try w.print("Binary file {s} differs\n", .{path});
            continue;
        }
        const ops = try diff.diffLines(alloc, old_content, new_content);
        defer alloc.free(ops);
        try diff.writeUnified(w, path, ops);
    }
    return shown;
}

fn diffSpec(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, spec: []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    var ix = try verdict.Index.load(&s, alloc);
    defer ix.deinit();

    var shown: usize = 0;
    if (std.mem.indexOf(u8, spec, "..") != null) {
        const range = resolveRangeOrFail(io, alloc, w, &s, spec, &ix, set);
        defer range.deinit(alloc);

        var old_entries: []object.TreeEntry = &.{};
        var owned = false;
        if (range.from) |f| {
            old_entries = try entriesFor(&s, work, f.target);
            owned = true;
        }
        defer if (owned) workspace.freeTreeEntries(alloc, old_entries);

        const new_entries = try entriesFor(&s, work, range.to.target);
        defer workspace.freeTreeEntries(alloc, new_entries);

        shown = try writeTreeDiff(alloc, w, &s, old_entries, new_entries);
    } else {
        const resolved = resolveSpecOrFail(io, alloc, w, &s, spec, &ix, set);
        defer resolved.deinit(alloc);

        const old_entries = try entriesFor(&s, work, resolved.target);
        defer workspace.freeTreeEntries(alloc, old_entries);
        const new_entries = try workspace.captureEntries(&s, work);
        defer workspace.freeTreeEntries(alloc, new_entries);

        shown = try writeTreeDiff(alloc, w, &s, old_entries, new_entries);
    }
    if (shown == 0) try w.print("{s}{s}{s} no changes\n", .{ ui.on(.green), ui.check, ui.off() });
}

/// What a change or a moment contains: its own diff against the state one step
/// before it, which is the question `sdt diff` cannot answer because it always
/// has one foot in the working tree.
fn cmdShow(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var spec: []const u8 = "";
    for (rest) |a| {
        if (a.len != 0 and a[0] != '-') {
            spec = a;
            break;
        }
    }
    if (spec.len == 0) {
        try w.writeAll("usage: sdt show <ref>\n");
        try ui.hint(w, "try `sdt show @`, `sdt show @green`, or `sdt show <id>`");
        return;
    }

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    var ix = try verdict.Index.load(&s, alloc);
    defer ix.deinit();

    const resolved = resolveSpecOrFail(io, alloc, w, &s, spec, &ix, set);
    defer resolved.deinit(alloc);

    const new_entries = try entriesFor(&s, work, resolved.target);
    defer workspace.freeTreeEntries(alloc, new_entries);

    switch (resolved.target) {
        .live => try w.print("{s}@{s}  {s}the live tree{s}\n", .{ ui.on(.cyan), ui.off(), ui.on(.dim), ui.off() }),
        .at => |m| {
            var id_hex: [16]u8 = undefined;
            _ = m.shortId(&id_hex);
            try w.print("{s}@{s}{s}  {s}{s}{s}", .{
                ui.on(.cyan), id_hex[0..12], ui.off(), ui.on(.dim), m.cause.label(), ui.off(),
            });
            if (resolved.verdict) |v| {
                try w.print(" {s}({s} {s}){s}", .{ ui.on(.dim), v.result.label(), v.tier.label(), ui.off() });
            }
            try w.writeAll("\n");
        },
    }

    // The state one step back along whatever line the spec selected. A root
    // change has none, and then everything it holds is what it introduced.
    const parent = revspec.resolveBack(specContext(io, alloc, &s, &ix, set), spec, 1) catch null;
    defer if (parent) |pr| pr.deinit(alloc);

    var old_entries: []object.TreeEntry = &.{};
    var owned = false;
    if (parent) |pr| {
        old_entries = entriesFor(&s, work, pr.target) catch &.{};
        owned = old_entries.len != 0;
    }
    defer if (owned) workspace.freeTreeEntries(alloc, old_entries);

    const shown = try writeTreeDiff(alloc, w, &s, old_entries, new_entries);
    if (shown == 0) try w.print("{s}{s}{s} nothing changed here\n", .{ ui.on(.dim), ui.bullet, ui.off() });
}

/// One file's content as of any state, without moving the working tree.
///
/// This is the recovery primitive the rest of the tool was missing: when a
/// file's only good content lives in a moment, getting it back must not cost
/// everyone else's concurrent work.
fn cmdCat(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var spec: []const u8 = "";
    var path: []const u8 = "";
    var positional: [2][]const u8 = .{ "", "" };
    var np: usize = 0;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (eq(a, "--at")) {
            i += 1;
            if (i < rest.len) spec = rest[i];
            continue;
        }
        if (a.len != 0 and a[0] == '-') continue;
        if (np < positional.len) {
            positional[np] = a;
            np += 1;
        }
    }

    if (np == 2) {
        spec = positional[0];
        path = positional[1];
    } else if (np == 1 and spec.len != 0) {
        path = positional[0];
    } else if (np == 1) {
        // `<ref>:<path>`. Refs never contain a colon, so the first one splits.
        const at = std.mem.indexOfScalar(u8, positional[0], ':') orelse 0;
        if (at != 0) {
            spec = positional[0][0..at];
            path = positional[0][at + 1 ..];
        }
    }

    if (spec.len == 0 or path.len == 0) {
        try w.writeAll("usage: sdt cat <ref>:<path>\n");
        try ui.hint(w, "also `sdt cat <ref> <path>` and `sdt cat <path> --at <ref>`");
        return;
    }

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    var ix = try verdict.Index.load(&s, alloc);
    defer ix.deinit();

    const resolved = resolveSpecOrFail(io, alloc, w, &s, spec, &ix, set);
    defer resolved.deinit(alloc);

    const entries = try entriesFor(&s, work, resolved.target);
    defer workspace.freeTreeEntries(alloc, entries);

    for (entries) |e| {
        if (!eq(e.path, path)) continue;
        const content = try s.readFileContent(e.blob);
        defer alloc.free(content);
        try w.writeAll(content);
        return;
    }

    try w.print("{s}{s}{s} {s} is not in {s}\n", .{ ui.on(.red), ui.cross, ui.off(), path, spec });
    try ui.hint(w, "`sdt moments --path <file>` shows which states held it");
}

fn diffWorkingTree(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();

    // Build a path -> blobOid map of the last saved tree.
    var head_map = std.StringHashMap(Oid).init(alloc);
    defer {
        var it = head_map.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        head_map.deinit();
    }
    const branch = try s.headBranch();
    defer alloc.free(branch);
    if (s.readRef(branch)) |tip| {
        const change = try s.readChange(tip);
        defer object.freeChange(alloc, change);
        const tree = try s.readTree(change.tree);
        defer object.freeTree(alloc, tree);
        for (tree.entries) |e| try head_map.put(try alloc.dupe(u8, e.path), e.blob);
    } else |_| {}

    var work = try openWork(io);
    defer work.close(io);
    const entries = try workspace.status(&s, work, alloc);
    defer {
        for (entries) |e| alloc.free(e.path);
        alloc.free(entries);
    }
    if (entries.len == 0) {
        try w.print("{s}{s}{s} no changes\n", .{ ui.on(.green), ui.check, ui.off() });
        return;
    }

    for (entries) |e| {
        const old_content: []u8 = if (head_map.get(e.path)) |blob|
            try s.readFileContent(blob)
        else
            try alloc.dupe(u8, "");
        defer alloc.free(old_content);
        const new_content: []u8 = if (e.kind == .deleted)
            try alloc.dupe(u8, "")
        else
            readWorkFile(io, work, e.path, alloc) catch try alloc.dupe(u8, "");
        defer alloc.free(new_content);

        if (isBinary(old_content) or isBinary(new_content)) {
            try w.print("Binary file {s} differs\n", .{e.path});
            continue;
        }
        const ops = try diff.diffLines(alloc, old_content, new_content);
        defer alloc.free(ops);
        try diff.writeUnified(w, e.path, ops);
    }
}

fn readWorkFile(io: std.Io, work: std.Io.Dir, path: []const u8, alloc: std.mem.Allocator) ![]u8 {
    return work.readFileAlloc(io, path, alloc, .unlimited);
}

fn isBinary(data: []const u8) bool {
    const n = @min(data.len, 8000);
    return std.mem.indexOfScalar(u8, data[0..n], 0) != null;
}

fn cmdLog(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    const json = hasFlag(rest, "--json");
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const branch = try s.headBranch();
    defer alloc.free(branch);
    var cur: Oid = s.readRef(branch) catch {
        if (json) try w.writeAll("[]\n") else try w.writeAll("no changes yet\n");
        return;
    };
    var records = try provenance.Index.load(&s, alloc);
    defer records.deinit(alloc);
    if (json) try w.writeByte('[');
    var first_change = true;
    var first = true;
    while (!cur.isZero()) {
        const change = try s.readChange(cur);
        defer object.freeChange(alloc, change);
        const entry = try records.get(alloc, cur);
        defer if (entry) |p| provenance.freeEntry(alloc, p);
        var buf: [Oid.len * 2]u8 = undefined;
        if (json) {
            var hex: [Oid.len * 2]u8 = undefined;
            if (!first) try w.writeByte(',');
            first = false;
            try w.print("{{\"id\":\"{s}\",\"author\":", .{cur.toHex(&hex)});
            try writeJsonString(w, change.author);
            try w.print(",\"timestamp\":{d},\"message\":", .{change.timestamp});
            try writeJsonString(w, change.message);
            if (entry) |p| {
                try w.writeAll(",\"agent\":");
                try writeJsonString(w, p.agent);
                try w.writeAll(",\"prompt\":");
                try writeJsonString(w, p.prompt);
            }
            try w.writeByte('}');
        } else {
            const full = if (change.message.len == 0) "(no message)" else change.message;
            const nl = std.mem.indexOfScalar(u8, full, '\n');
            const msg = if (nl) |k| full[0..k] else full;
            if (!first_change) try w.writeByte('\n');
            first_change = false;
            try w.print("{s}{s}{s} {s}{s}{s}  {s}{s}{s}\n", .{
                ui.on(.yellow), ui.branch_mark,      ui.off(),
                ui.on(.yellow), shortHex(cur, &buf), ui.off(),
                ui.on(.bold),   msg,                 ui.off(),
            });
            try w.print("  {s}{s}{s}\n", .{ ui.on(.dim), change.author, ui.off() });
            if (entry) |p| {
                if (p.agent.len != 0) {
                    try w.print("  {s}{s} agent: {s}{s}\n", .{ ui.on(.magenta), ui.arrow, p.agent, ui.off() });
                }
                if (p.prompt.len != 0) {
                    try w.print("  {s}{s} prompt: {s}{s}\n", .{ ui.on(.dim), ui.arrow, p.prompt, ui.off() });
                }
            }
        }
        if (change.parents.len == 0) break;
        cur = change.parents[0];
    }
    if (json) try w.writeAll("]\n");
}

fn cmdBranch(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var deleting = false;
    var force = false;
    var name: []const u8 = "";
    for (rest) |a| {
        if (eq(a, "-d") or eq(a, "--delete")) {
            deleting = true;
        } else if (eq(a, "-D")) {
            deleting = true;
            force = true;
        } else if (eq(a, "-f") or eq(a, "--force")) {
            force = true;
        } else if (a.len != 0 and a[0] == '-') {
            try w.print("unknown option '{s}'\n", .{a});
            return;
        } else if (name.len == 0) {
            name = a;
        }
    }
    if (deleting or name.len != 0) return branchDelete(io, alloc, w, name, force, deleting);

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const cur = try s.headBranch();
    defer alloc.free(cur);
    const names = try branches.list(&s, alloc);
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }
    if (names.len == 0) {
        try w.print("{s}{s} {s}{s} {s}(unborn){s}\n", .{
            ui.on(.cyan), ui.branch_mark, cur, ui.off(), ui.on(.dim), ui.off(),
        });
        return;
    }
    const diverged = divergence(alloc, &s);
    defer if (diverged) |v| v.deinit(alloc);

    var any_diverged = false;
    for (names) |n| {
        if (eq(n, cur)) {
            try w.print("{s}{s} {s}{s}\n", .{ ui.on(.cyan), ui.branch_mark, n, ui.off() });
        } else {
            try w.print("{s}{s}{s} {s}\n", .{ ui.on(.dim), ui.bullet, ui.off(), n });
        }
        const state = if (diverged) |v| v.find(n) else null;
        if (state) |r| {
            if (!r.diverged()) continue;
            any_diverged = true;
            const tip: Oid = s.readRef(n) catch Oid.zero();
            for (r.tips) |t| {
                var buf: [Oid.len * 2]u8 = undefined;
                const mark = if (t.eql(tip)) ui.arrow else " ";
                try w.print("    {s}{s} {s}{s}\n", .{
                    ui.on(.yellow), mark, shortHex(t, &buf), ui.off(),
                });
            }
        }
    }
    if (any_diverged) {
        try ui.hint(w, "more than one tip: `sdt point <ref>` keeps the one you want");
    }
}

/// Really delete a branch ref. `sdt export` publishes every branch it finds, so
/// a scratch branch that cannot be deleted is a scratch branch that ends up in
/// git forever; refusing to delete the current one, and refusing history no
/// other branch reaches unless forced, keeps that from becoming a way to lose
/// work instead.
fn branchDelete(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    name: []const u8,
    force: bool,
    deleting: bool,
) !void {
    if (!deleting or name.len == 0) {
        try w.writeAll("usage: sdt branch            (list)\n");
        try w.writeAll("       sdt branch -d <name>  (delete; -D deletes unmerged history too)\n");
        try ui.hint(w, "`sdt new <name>` is how you make one");
        return;
    }

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);

    const tip = history.deleteBranch(&s, alloc, name, force, nowSeconds(io)) catch |e| switch (e) {
        history.Error.CurrentBranch => {
            try w.print("{s}{s}{s} {s} is the branch you are on\n", .{
                ui.on(.red), ui.cross, ui.off(), name,
            });
            try ui.hint(w, "`sdt switch <other>` first, then delete it");
            return;
        },
        history.Error.NoSuchBranch => {
            try w.print("no such branch: {s}\n", .{name});
            return;
        },
        history.Error.BranchNotMerged => {
            try w.print("{s}{s}{s} {s} holds changes no other branch reaches\n", .{
                ui.on(.red), ui.cross, ui.off(), name,
            });
            try ui.hint(w, "`sdt branch -D <name>` deletes it anyway; `sdt undo` puts it back");
            return;
        },
        else => return e,
    };

    _ = stack.remove(&s, alloc, name) catch false;

    var buf: [Oid.len * 2]u8 = undefined;
    try w.print("{s}{s}{s} deleted branch {s}{s}{s}, was at {s}{s}{s}\n", .{
        ui.on(.green), ui.check,            ui.off(),
        ui.on(.cyan),  name,                ui.off(),
        ui.on(.dim),   shortHex(tip, &buf), ui.off(),
    });
    try ui.hint(w, "`sdt undo` puts the branch back");
}

fn cmdNew(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt new <branch-name>\n");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);
    const name = rest[0];

    // `sdt new <name> @<moment>` turns a fork into a branch once you decide it
    // was worth keeping.
    if (rest.len >= 2 and revspec.looksLikeRevspec(rest[1])) {
        const set = checks.settings(&s, alloc);
        defer set.deinit(alloc);
        var ix = try verdict.Index.load(&s, alloc);
        defer ix.deinit();
        const resolved = resolveSpecOrFail(io, alloc, w, &s, rest[1], &ix, set);
        defer resolved.deinit(alloc);
        if (resolved.target == .live) {
            try w.writeAll("@ is the live tree; `sdt new <name>` already branches from here\n");
            return;
        }
        const author = try config.author(&s, alloc);
        defer alloc.free(author);
        _ = fork.newBranchAt(&s, name, resolved.target.at, author, nowSeconds(io)) catch |e| switch (e) {
            fork.Error.BranchExists => {
                try w.print("branch {s} already exists\n", .{name});
                return;
            },
            else => return e,
        };
        try autoSaveIfDirty(io, alloc, w, &s, "new");
        var work2 = try openWork(io);
        defer work2.close(io);
        try branches.switchTo(&s, work2, name);
        followGitHead(io, alloc, &s, name);
        try w.print("on new branch {s}, at that moment\n", .{name});
        return;
    }

    try autoSaveIfDirty(io, alloc, w, &s, "new");
    const from = try s.headBranch();
    defer alloc.free(from);
    branches.create(&s, name) catch |e| switch (e) {
        branches.Error.BranchExists => {
            try w.print("branch {s} already exists\n", .{name});
            return;
        },
        else => return e,
    };
    var work = try openWork(io);
    defer work.close(io);
    try branches.switchTo(&s, work, name);
    followGitHead(io, alloc, &s, name);
    const default_branch = try repoDefaultBranch(io, alloc, &s);
    defer alloc.free(default_branch);
    if (!eq(from, default_branch) and s.refExists(from)) {
        stack.setParent(&s, alloc, name, from) catch {
            try w.print("on new branch {s}\n", .{name});
            return;
        };
        try w.print("on new branch {s}, stacked on {s}\n", .{ name, from });
        return;
    }
    try w.print("on new branch {s}\n", .{name});
}

fn cmdSwitch(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt switch <branch-name>\n");
        return;
    }
    if (ui.isTty()) {
        try w.writeAll("checking the working tree before switching\n");
        try w.flush();
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);
    resolveOps(alloc, &s);

    // Never lose work: auto-save the current tree before moving.
    const dirty = dirty: {
        var changed = false;
        const entries = try workspace.captureEntriesWithDirty(&s, work, &changed);
        defer workspace.freeTreeEntries(alloc, entries);
        const saved_moment = moment.captureFromEntries(&s, entries, .command, momentSettings(&s, alloc)) catch break :dirty changed;
        if (saved_moment == .captured) alloc.free(saved_moment.captured.branch);
        break :dirty changed;
    };
    if (dirty) {
        _ = try doSave(io, alloc, &s, "wip (auto-saved before switch)");
        try w.writeAll("auto-saved your work first\n");
    }

    if (ui.isTty()) {
        try w.print("checking out {s}\n", .{rest[0]});
        try w.flush();
    }
    branches.switchTo(&s, work, rest[0]) catch |e| {
        if (e == error.ContentUnavailable) return e;
        const detail = if (e == error.CheckoutPathCollision) "the branch contains paths that differ only by case on this filesystem" else @errorName(e);
        try w.print("could not switch to {s}: {s}\n", .{ rest[0], detail });
        return error.SwitchFailed;
    };
    followGitHead(io, alloc, &s, rest[0]);
    try w.print("switched to {s}\n", .{rest[0]});
}

/// A failed worktree says which syscall failed, on which two paths, and with
/// which errno. `CloneFailed` on its own left nothing to act on.
fn reportWorktreeFailure(w: *std.Io.Writer, e: anyerror) !void {
    const why = branches.lastCloneError();
    if (why.len == 0) {
        try w.print("could not create worktree: {s}\n", .{@errorName(e)});
    } else {
        try w.print("could not create worktree: {s}\n", .{why});
    }
    try ui.hint(w, "the destination's parent must exist and be writable, and nothing may sit at the destination itself");
}

fn printWorkUsage(w: *std.Io.Writer) !void {
    try w.writeAll("usage: sdt work <new-dir> [--at <ref>]\n");
    try w.writeAll("       sdt work list [--all] [--json]\n");
    try w.writeAll("       sdt work status [<dir|name>] [--json]\n");
    try w.writeAll("       sdt work merge <dir|name>\n");
    try w.writeAll("       sdt work remove <dir|name> [--force]\n");
    try w.writeAll("       sdt work restore <dir|name>\n");
    try w.writeAll("\nAlias: sdt wt\n");
}

fn cmdWork(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len == 0) return printWorkUsage(w);
    if (eq(rest[0], "list")) return cmdWorkList(io, alloc, w, rest[1..]);
    if (eq(rest[0], "status")) return cmdWorkStatus(io, alloc, w, rest[1..]);
    if (eq(rest[0], "merge")) return cmdWorkMerge(io, alloc, w, rest[1..]);
    if (eq(rest[0], "remove")) return cmdWorkRemove(io, alloc, w, rest[1..]);
    if (eq(rest[0], "restore")) return cmdWorkRestore(io, alloc, w, rest[1..]);
    const cwd_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", alloc);
    defer alloc.free(cwd_abs);
    const dst = rest[0];
    // dst must not already exist (clonefile requirement).
    if (std.Io.Dir.cwd().access(io, dst, .{})) |_| {
        try w.print("{s} already exists\n", .{dst});
        return;
    } else |_| {}
    const dst_abs = if (std.fs.path.isAbsolute(dst))
        try alloc.dupe(u8, dst)
    else
        try std.fs.path.join(alloc, &.{ cwd_abs, dst });
    defer alloc.free(dst_abs);

    // `--at <ref>` is the whole point of forking mid-run: an agent is forty
    // minutes in, you want the approach it considered at minute twelve, and no
    // commit exists there.
    const at = flagValue(rest, "--at", "--at");
    if (at.len != 0) {
        var s = (try openRepo(io, alloc, w)) orelse return;
        defer s.deinit();
        var work = try openWork(io);
        defer work.close(io);

        const set = checks.settings(&s, alloc);
        defer set.deinit(alloc);
        var ix = try verdict.Index.load(&s, alloc);
        defer ix.deinit();

        const resolved = resolveSpecOrFail(io, alloc, w, &s, at, &ix, set);
        defer resolved.deinit(alloc);
        if (resolved.target == .live) {
            try w.writeAll("@ is the live tree; `sdt work <dir>` already gives you that\n");
            return;
        }

        fork.workAt(&s, work, dst_abs, resolved.target.at) catch |e| {
            try reportWorktreeFailure(w, e);
            return;
        };
        try registerWorktree(io, alloc, w, &s, dst_abs);
        var id_hex: [16]u8 = undefined;
        _ = resolved.target.at.shortId(&id_hex);
        try w.print("worktree at {s}, holding {s}@{s}{s}", .{ dst, ui.on(.cyan), id_hex[0..12], ui.off() });
        if (resolved.verdict) |v| {
            try w.print(" {s}({s} {s}){s}", .{ ui.on(.dim), v.result.label(), v.tier.label(), ui.off() });
        }
        try w.writeAll("\n");
        return;
    }

    var native: ?Store = Store.discover(io, alloc, std.Io.Dir.cwd()) catch null;
    defer if (native) |*s| s.deinit();
    const src_abs = if (native != null) blk: {
        var work = try openWork(io);
        defer work.close(io);
        break :blk try work.realPathFileAlloc(io, ".", alloc);
    } else cwd_abs;
    defer if (native != null) alloc.free(src_abs);
    branches.work(io, src_abs, dst_abs) catch |e| {
        try reportWorktreeFailure(w, e);
        return;
    };
    if (native) |*s| try registerWorktree(io, alloc, w, s, dst_abs);
    try w.print("instant copy-on-write worktree at {s}\n", .{dst});
}

fn registerWorktree(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, s: *Store, dst_abs: []const u8) !void {
    const real = try std.Io.Dir.cwd().realPathFileAlloc(io, dst_abs, alloc);
    defer alloc.free(real);
    const inner = try std.fs.path.join(alloc, &.{ real, store.dir_name });
    defer alloc.free(inner);
    std.Io.Dir.cwd().access(io, inner, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try worktrees.forgetInherited(io, alloc, real);
    const entry = worktrees.register(s, real) catch |err| {
        try w.print("worktree created at {s}; registry write failed: {s}\n", .{ real, @errorName(err) });
        return err;
    };
    entry.deinit(alloc);
}

const WorktreeLook = union(enum) {
    active: worktrees.Inspection,
    removed,
    missing,

    fn deinit(self: WorktreeLook, alloc: std.mem.Allocator) void {
        if (self == .active) self.active.deinit(alloc);
    }
};

fn lookAtWorktree(s: *Store, alloc: std.mem.Allocator, entry: worktrees.Entry) !WorktreeLook {
    if (entry.state == .removed) return .removed;
    const looked = worktrees.inspect(s, alloc, entry.id) catch |e| switch (e) {
        worktrees.Error.WorktreeMissing => return .missing,
        else => return e,
    };
    return .{ .active = looked };
}

fn worktreeLine(w: *std.Io.Writer, entry: worktrees.Entry, look: WorktreeLook) !void {
    try w.print("{s}{s}{s} {s}{s}{s}  {s}{s}{s}", .{
        ui.on(.dim),  ui.bullet,             ui.off(),
        ui.on(.bold), worktrees.name(entry), ui.off(),
        ui.on(.dim),  entry.original_path,   ui.off(),
    });
    switch (look) {
        .removed => try w.print("  {s}(removed){s}\n", .{ ui.on(.yellow), ui.off() }),
        .missing => try w.print("  {s}(missing){s}\n", .{ ui.on(.red), ui.off() }),
        .active => |looked| {
            var buf: [Oid.len * 2]u8 = undefined;
            try w.print("  {s}{s}{s}", .{ ui.on(.cyan), looked.branch.?, ui.off() });
            if (looked.tip) |tip| try w.print(" {s}", .{shortHex(tip, &buf)}) else try w.writeAll(" (unborn)");
            if (looked.ahead == 0 and !looked.dirty()) {
                try w.print("  {s}clean{s}\n", .{ ui.on(.green), ui.off() });
                return;
            }
            try w.writeAll(" ");
            if (looked.ahead != 0) try w.print(" {d} ahead", .{looked.ahead});
            if (looked.dirty()) try w.print(" {s}{d} unsaved{s}", .{ ui.on(.yellow), looked.changes.len, ui.off() });
            try w.writeAll("\n");
        },
    }
}

fn worktreeJson(w: *std.Io.Writer, entry: worktrees.Entry, look: WorktreeLook, with_changes: bool) !void {
    try w.writeAll("{\"name\":");
    try writeJsonString(w, worktrees.name(entry));
    try w.writeAll(",\"path\":");
    try writeJsonString(w, entry.original_path);
    const state: []const u8 = switch (look) {
        .active => "active",
        .removed => "removed",
        .missing => "missing",
    };
    try w.print(",\"id\":\"{s}\",\"state\":\"{s}\"", .{ entry.id, state });
    switch (look) {
        .active => |looked| {
            try w.writeAll(",\"branch\":");
            try writeJsonString(w, looked.branch.?);
            if (looked.tip) |tip| {
                var buf: [Oid.len * 2]u8 = undefined;
                try w.print(",\"tip\":\"{s}\"", .{tip.toHex(&buf)});
            } else {
                try w.writeAll(",\"tip\":null");
            }
            try w.print(",\"ahead\":{d},\"unsaved\":{d}", .{ looked.ahead, looked.changes.len });
            if (with_changes) {
                try w.writeAll(",\"changes\":[");
                for (looked.changes, 0..) |e, i| {
                    if (i != 0) try w.writeByte(',');
                    try w.print("{{\"kind\":\"{s}\",\"path\":", .{@tagName(e.kind)});
                    try writeJsonString(w, e.path);
                    try w.writeByte('}');
                }
                try w.writeByte(']');
            }
        },
        .removed => {
            try w.writeAll(",\"kept_at\":");
            try writeJsonString(w, entry.path);
        },
        .missing => {},
    }
    try w.writeByte('}');
}

fn cmdWorkList(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    const json = hasFlag(rest, "--json");
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const entries = try worktrees.list(&s, alloc, hasFlag(rest, "--all"));
    defer {
        for (entries) |entry| entry.deinit(alloc);
        alloc.free(entries);
    }
    if (json) try w.writeByte('[');
    for (entries, 0..) |entry, i| {
        const look = try lookAtWorktree(&s, alloc, entry);
        defer look.deinit(alloc);
        if (json) {
            if (i != 0) try w.writeByte(',');
            try worktreeJson(w, entry, look, false);
        } else {
            try worktreeLine(w, entry, look);
        }
    }
    if (json) {
        try w.writeAll("]\n");
        return;
    }
    if (entries.len == 0) {
        try w.writeAll("no worktrees\n");
        try ui.hint(w, "`sdt work <dir>` makes one in milliseconds");
    }
}

fn cmdWorkStatus(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    const json = hasFlag(rest, "--json");
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const spec = firstArg(rest);
    var one: [1]worktrees.Entry = undefined;
    const entries: []worktrees.Entry = if (spec.len != 0) blk: {
        one[0] = (try findWorktreeOrFail(&s, alloc, w, spec)) orelse return;
        break :blk one[0..1];
    } else try worktrees.list(&s, alloc, true);
    defer {
        for (entries) |entry| entry.deinit(alloc);
        if (spec.len == 0) alloc.free(entries);
    }
    if (json) try w.writeByte('[');
    for (entries, 0..) |entry, i| {
        const look = try lookAtWorktree(&s, alloc, entry);
        defer look.deinit(alloc);
        if (json) {
            if (i != 0) try w.writeByte(',');
            try worktreeJson(w, entry, look, true);
            continue;
        }
        try worktreeLine(w, entry, look);
        switch (look) {
            .removed => try w.print("    kept at {s}\n", .{entry.path}),
            .missing => try w.writeAll("    the directory is gone\n"),
            .active => |looked| {
                var buf: [Oid.len * 2]u8 = undefined;
                try w.print("    made from {s}{s}{s} at {s}\n", .{
                    ui.on(.cyan), entry.branch, ui.off(), shortHex(entry.baseline, &buf),
                });
                for (looked.changes) |e| {
                    const mark: []const u8 = switch (e.kind) {
                        .added => "A",
                        .modified => "M",
                        .deleted => "D",
                    };
                    try w.print("    {s}{s}{s} {s}\n", .{ ui.on(.yellow), mark, ui.off(), e.path });
                }
            },
        }
    }
    if (json) {
        try w.writeAll("]\n");
        return;
    }
    if (entries.len == 0) {
        try w.writeAll("no worktrees\n");
        try ui.hint(w, "`sdt work <dir>` makes one in milliseconds");
    }
}

fn firstArg(rest: []const []const u8) []const u8 {
    for (rest) |a| {
        if (a.len != 0 and a[0] != '-') return a;
    }
    return "";
}

fn findWorktreeOrFail(s: *Store, alloc: std.mem.Allocator, w: *std.Io.Writer, spec: []const u8) !?worktrees.Entry {
    return worktrees.find(s, alloc, spec) catch |e| switch (e) {
        worktrees.Error.WorktreeNotFound => {
            try w.print("{s}{s}{s} no worktree matches {s}{s}{s}\n", .{
                ui.on(.red), ui.cross, ui.off(), ui.on(.bold), spec, ui.off(),
            });
            try ui.hint(w, "`sdt work list` names every one; a path, a name, or an id prefix all work");
            return null;
        },
        worktrees.Error.AmbiguousWorktree => {
            try w.print("{s}{s}{s} more than one worktree matches {s}{s}{s}\n", .{
                ui.on(.red), ui.cross, ui.off(), ui.on(.bold), spec, ui.off(),
            });
            try ui.hint(w, "`sdt work list` shows them; give the path");
            return null;
        },
        else => return e,
    };
}

fn cmdWorkMerge(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    const spec = firstArg(rest);
    if (spec.len == 0) {
        try w.writeAll("usage: sdt work merge <dir|name>\n");
        try ui.hint(w, "brings the changes saved in that worktree onto this branch; the worktree stays");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "merge");

    const entry = (try findWorktreeOrFail(&s, alloc, w, spec)) orelse return;
    defer entry.deinit(alloc);
    const name = worktrees.name(entry);
    const into = try s.headBranch();
    defer alloc.free(into);
    const author = try config.author(&s, alloc);
    defer alloc.free(author);
    const before_tree = branches.headTree(&s);

    const r = worktrees.mergeWorktree(&s, alloc, entry.id, into, author, nowSeconds(io)) catch |e| switch (e) {
        worktrees.Error.WorktreeDirty => {
            try w.print("{s}{s}{s} {s} has unsaved edits\n", .{ ui.on(.red), ui.cross, ui.off(), name });
            try ui.hint(w, "run `sdt save` inside it first, so the merge takes everything");
            return;
        },
        worktrees.Error.NothingToMerge => {
            try w.print("nothing to merge: {s} has no new saved changes\n", .{name});
            return;
        },
        worktrees.Error.WorktreeRemoved => {
            try w.print("{s} was removed\n", .{name});
            try ui.hint(w, "`sdt work restore <dir|name>` puts it back first");
            return;
        },
        worktrees.Error.WorktreeMissing => {
            try w.print("{s} is not on disk\n", .{entry.original_path});
            return;
        },
        history.Error.UnbornBranch => {
            try w.writeAll("nothing saved on this branch yet\n");
            return;
        },
        else => return e,
    };
    defer r.deinit(alloc);

    const tip = try s.readChange(r.new);
    defer object.freeChange(alloc, tip);
    var work = try openWork(io);
    defer work.close(io);
    workspace.checkout(&s, work, before_tree, tip.tree) catch {};

    var buf: [Oid.len * 2]u8 = undefined;
    const how: []const u8 = if (r.fast_forward) " (fast-forward)" else "";
    try w.print("{s}{s}{s} merged {s}{s}{s} into {s}{s}{s}{s}, now at {s}{s}{s}\n", .{
        ui.on(.green), ui.check,     ui.off(),
        ui.on(.bold),  name,         ui.off(),
        ui.on(.cyan),  into,         ui.off(),
        how,           ui.on(.cyan), shortHex(r.new, &buf),
        ui.off(),
    });
    if (!r.clean()) {
        merge.saveState(&s, into, r.prev, r.conflicts) catch {};
        try w.print("{d} conflict(s):\n", .{r.conflicts.len});
        for (r.conflicts) |p| try w.print("  ! {s}\n", .{p});
        try w.writeAll("fix the markers, then `sdt resolve <file>` each, or `sdt resolve --abort`\n");
        return;
    }
    try mirrorRewriteToGit(io, alloc, w, &s);
    try ui.hint(w, "`sdt undo` puts this branch back; the worktree is untouched either way");
}

fn cmdWorkRemove(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    const spec = firstArg(rest);
    if (spec.len == 0) {
        try w.writeAll("usage: sdt work remove <dir|name> [--force]\n");
        try ui.hint(w, "sets the directory aside; `sdt work restore` brings it back");
        return;
    }
    const force = hasFlag(rest, "--force") or hasFlag(rest, "-f");
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const entry = (try findWorktreeOrFail(&s, alloc, w, spec)) orelse return;
    defer entry.deinit(alloc);
    const name = worktrees.name(entry);
    if (entry.state == .removed) {
        try w.print("{s} is already removed\n", .{name});
        try ui.hint(w, "`sdt work restore <dir|name>` puts it back");
        return;
    }
    const look = try lookAtWorktree(&s, alloc, entry);
    defer look.deinit(alloc);
    if (look == .missing) {
        try w.print("{s} is not on disk\n", .{entry.original_path});
        try ui.hint(w, "it was deleted outside sdt, so there is nothing to set aside");
        return;
    }
    if (look.active.dirty() and !force) {
        try w.print("{s}{s}{s} {s} has {d} unsaved edit(s)\n", .{
            ui.on(.red), ui.cross, ui.off(), name, look.active.changes.len,
        });
        for (look.active.changes) |e| try w.print("  {s}\n", .{e.path});
        try ui.hint(w, "run `sdt save` inside it, or `sdt work remove <dir|name> --force`");
        return;
    }
    var work = try openWork(io);
    defer work.close(io);
    const origin_abs = try work.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(origin_abs);
    const removed = worktrees.remove(&s, alloc, origin_abs, entry.id) catch |e| switch (e) {
        worktrees.Error.CannotRemoveOrigin => {
            try w.writeAll("that is the repo you are standing in\n");
            return;
        },
        worktrees.Error.RestoreTargetExists => {
            try w.print("something already sits where {s} would be kept\n", .{name});
            return;
        },
        worktrees.Error.WorktreeMissing => {
            try w.print("{s} is not on disk\n", .{entry.original_path});
            return;
        },
        else => return e,
    };
    defer removed.deinit(alloc);
    try w.print("{s}{s}{s} removed worktree {s}{s}{s}\n", .{
        ui.on(.green), ui.check, ui.off(), ui.on(.bold), name, ui.off(),
    });
    if (look.active.dirty()) try w.print("  its {d} unsaved edit(s) went with it\n", .{look.active.changes.len});
    try w.print("  {s}kept at {s}{s}\n", .{ ui.on(.dim), removed.path, ui.off() });
    try ui.hint(w, "`sdt work restore <dir|name>` puts it back");
}

fn cmdWorkRestore(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    const spec = firstArg(rest);
    if (spec.len == 0) {
        try w.writeAll("usage: sdt work restore <dir|name>\n");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const entry = (try findWorktreeOrFail(&s, alloc, w, spec)) orelse return;
    defer entry.deinit(alloc);
    const name = worktrees.name(entry);
    const restored = worktrees.restore(&s, alloc, entry.id) catch |e| switch (e) {
        worktrees.Error.AlreadyRegistered => {
            try w.print("{s} is not removed\n", .{name});
            return;
        },
        worktrees.Error.RestoreTargetExists => {
            try w.print("something already sits at {s}\n", .{entry.original_path});
            try ui.hint(w, "move it away, then restore again");
            return;
        },
        worktrees.Error.WorktreeMissing => {
            try w.print("the removed copy at {s} is gone\n", .{entry.path});
            return;
        },
        else => return e,
    };
    defer restored.deinit(alloc);
    try w.print("{s}{s}{s} restored worktree {s}{s}{s} at {s}\n", .{
        ui.on(.green), ui.check, ui.off(), ui.on(.bold), name, ui.off(), restored.path,
    });
}

fn cmdRestore(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    const at = flagValue(rest, "--at", "--at");
    const dry_run = hasFlag(rest, "--dry-run") or hasFlag(rest, "-n");

    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(alloc);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (eq(a, "--at")) {
            i += 1;
            continue;
        }
        if (a.len != 0 and a[0] == '-') continue;
        try files.append(alloc, a);
    }

    if (files.items.len == 0) {
        try w.writeAll("usage: sdt restore <file>... [--at <ref>] [--dry-run]\n");
        try ui.hint(w, "--at pulls the file out of any state, moment or change, leaving the rest of the tree alone");
        return;
    }

    if (at.len != 0) return restoreAt(io, alloc, w, at, files.items, dry_run);

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    var work = try openWork(io);
    defer work.close(io);
    for (files.items) |f| {
        workspace.restoreFile(&s, work, f) catch |e| switch (e) {
            error.PathNotInHead => {
                try w.print("{s} is not in the last save\n", .{f});
                try ui.hint(w, "`sdt moments --path <file>` shows which states held it; `--at` pulls it from one");
                continue;
            },
            else => return e,
        };
        try w.print("restored {s}\n", .{f});
    }
}

/// Put named paths back to what a state held, and touch nothing else.
///
/// This is the case a whole-tree rewind cannot serve: several agents are mid-run
/// in one worktree, one file's only good content lives in a moment, and getting
/// it back must not discard everyone else's concurrent work.
fn restoreAt(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    spec: []const u8,
    files: []const []const u8,
    dry_run: bool,
) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    var ix = try verdict.Index.load(&s, alloc);
    defer ix.deinit();

    const resolved = resolveSpecOrFail(io, alloc, w, &s, spec, &ix, set);
    defer resolved.deinit(alloc);

    const target = switch (resolved.target) {
        .live => {
            try w.writeAll("@ is the live tree, which is what the file already holds\n");
            return;
        },
        .at => |m| m,
    };

    const entries = try moment.entriesOf(&s, target);
    defer workspace.freeTreeEntries(alloc, entries);

    var id_hex: [16]u8 = undefined;
    _ = target.shortId(&id_hex);

    // Refuse before writing anything if a named path is not in that state.
    // Restoring a file the state never held means deleting it, which is the
    // opposite of what the word promises.
    var missing: usize = 0;
    for (files) |f| {
        var found = false;
        for (entries) |e| {
            if (eq(e.path, f)) {
                found = true;
                break;
            }
            if (e.path.len > f.len and std.mem.startsWith(u8, e.path, f) and e.path[f.len] == '/') {
                found = true;
                break;
            }
        }
        if (!found) {
            try w.print("{s}{s}{s} {s} is not in {s}@{s}{s}\n", .{
                ui.on(.red), ui.cross, ui.off(), f, ui.on(.cyan), id_hex[0..12], ui.off(),
            });
            missing += 1;
        }
    }
    if (missing != 0) {
        try ui.hint(w, "`sdt moments --path <file>` shows which states held it");
        return;
    }

    if (dry_run) {
        const pv = try rewind.preview(&s, alloc, work, entries, files);
        defer pv.deinit(alloc);
        if (pv.changes.len == 0) {
            try w.print("already matches {s}@{s}{s}\n", .{ ui.on(.cyan), id_hex[0..12], ui.off() });
            return;
        }
        try w.print("would restore from {s}@{s}{s}\n", .{ ui.on(.cyan), id_hex[0..12], ui.off() });
        for (pv.changes) |c| {
            try w.print("  {s}{s}{s} {s}\n", .{ ui.on(.dim), c.label(), ui.off(), c.path });
        }
        return;
    }

    const applied = try rewind.apply(&s, work, entries, momentSettings(&s, alloc), files);
    try w.print("{s}{s}{s} restored {d} path{s} from {s}@{s}{s}", .{
        ui.on(.green),   ui.check,                              ui.off(),
        applied.changed, if (applied.changed == 1) "" else "s", ui.on(.cyan),
        id_hex[0..12],   ui.off(),
    });
    if (resolved.verdict) |v| {
        try w.print(" {s}({s} {s}){s}", .{ ui.on(.dim), v.result.label(), v.tier.label(), ui.off() });
    }
    try w.writeAll("\n");
    try ui.hint(w, "`sdt undo` puts it back; nothing else in the tree was touched");
}

fn cmdMerge(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt merge <branch>\n");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    try autoSaveIfDirty(io, alloc, w, &s, "merge");
    const into = try s.headBranch();
    defer alloc.free(into);
    const author = try config.author(&s, alloc);
    defer alloc.free(author);

    const before = s.readRef(into) catch Oid.zero();
    const before_tree = branches.headTree(&s);
    const result = merge.merge(&s, alloc, into, rest[0], author, nowSeconds(io)) catch |e| {
        try w.print("merge failed: {s}\n", .{@errorName(e)});
        return;
    };
    defer merge.freeMergeResult(alloc, result);
    const after = s.readRef(into) catch Oid.zero();
    oplog.record(&s, .{ .kind = .other, .branch = into, .prev = before, .new = after, .timestamp = nowSeconds(io) }) catch {};
    maybeSyncGit(io, alloc, &s);

    // Materialize the merged tree into the working directory.
    var work = try openWork(io);
    defer work.close(io);
    workspace.checkout(&s, work, before_tree, result.tree) catch {};

    try reportReused(w, result.reused);
    if (result.conflicts.len == 0) {
        try w.print("merged {s} into {s}, clean\n", .{ rest[0], into });
    } else {
        merge.saveState(&s, rest[0], before, result.conflicts) catch {};
        try w.print("merged {s} into {s} with {d} conflict(s):\n", .{ rest[0], into, result.conflicts.len });
        for (result.conflicts) |p| try w.print("  ! {s}\n", .{p});
        try w.writeAll("fix the markers, then `sdt resolve <file>` each, or `sdt resolve --abort`\n");
    }
}

fn cmdServe(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len >= 2 and eq(rest[0], "--link")) {
        var dir = std.Io.Dir.cwd().openDir(io, rest[1], .{}) catch {
            try w.print("no such directory: {s}\n", .{rest[1]});
            return;
        };
        defer dir.close(io);
        const link_port: u16 = if (rest.len >= 3)
            std.fmt.parseInt(u16, rest[2], 10) catch 7788
        else
            7788;
        try w.print("serving {s}{s}{s} on port {d} (ctrl-c to stop)\n", .{
            ui.on(.cyan), rest[1], ui.off(), link_port,
        });
        try ui.hint(w, "this process cannot decrypt what it is serving.");
        try w.flush();
        return share.serveDir(io, alloc, dir, link_port);
    }

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var port: u16 = 7777;
    if (rest.len >= 1) port = std.fmt.parseInt(u16, rest[0], 10) catch 7777;
    try w.print("serving superdetermine objects on port {d} (ctrl-c to stop)\n", .{port});
    try w.flush();
    try net.serve(&s, port);
}

fn cmdFetch(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !u8 {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt fetch <src-repo-dir> [path-prefix]\n");
        try w.writeAll("       sdt fetch --all              fetch every chunk a thin store lacks, and stop being thin\n");
        return 2;
    }
    if (eq(rest[0], "--all")) return fetchAll(io, alloc, w);
    var s = (try openRepo(io, alloc, w)) orelse return 1;
    defer s.deinit();
    resolveOps(alloc, &s);
    const branch = try s.headBranch();
    defer alloc.free(branch);
    const prefix = if (rest.len >= 2) rest[1] else "";
    const change = net.fetchSparse(&s, rest[0], branch, prefix) catch |e| {
        try w.print("fetch failed: {s}\n", .{@errorName(e)});
        return 1;
    };
    var buf: [Oid.len * 2]u8 = undefined;
    if (prefix.len == 0) {
        try w.print("fetched {s} ({s})\n", .{ shortHex(change, &buf), branch });
    } else {
        try w.print("sparse-fetched {s}: only paths under '{s}' ({s})\n", .{ shortHex(change, &buf), prefix, branch });
    }
    return 0;
}

fn fetchAll(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !u8 {
    var s = (try openRepo(io, alloc, w)) orelse return 1;
    defer s.deinit();
    if (!s.thin) {
        try w.writeAll("this store is not thin; it already holds everything it references\n");
        return 0;
    }
    const got = try lazy.fetchAll(&s, alloc);
    try config.set(&s, lazy.thin_key, "false");
    lazy.forgetHydrated(&s);
    var buf: [32]u8 = undefined;
    try w.print("{s}{s}{s} full: fetched {d} chunk{s} ({s}); nothing is fetched on demand any more\n", .{
        ui.on(.green), ui.check,                          ui.off(),
        got.objects,   if (got.objects == 1) "" else "s", ui.humanBytes(got.bytes, &buf),
    });
    return 0;
}

fn meshUsage(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\usage: sdt mesh [run] [--peer <host:port>] [--port <n>] [--quiet]
        \\       sdt mesh open              start a room here and print its secret
        \\       sdt mesh join <secret>     join the room that secret names (--thin: fetch chunks from peers as needed)
        \\       sdt mesh status            what is configured, and what it means
        \\       sdt mesh leave             forget the secret; stop being a member
        \\
    );
}

fn meshSettingsOrHint(
    s: *Store,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
) !?mesh.Settings {
    const set = mesh.settings(s, alloc);
    if (set.secret == null) {
        set.deinit(alloc);
        try w.print("{s}{s}{s} no room here yet\n", .{ ui.on(.yellow), ui.warn, ui.off() });
        try ui.hint(w, "`sdt mesh open` starts one, `sdt mesh join <secret>` joins one");
        return null;
    }
    return set;
}

fn cmdMesh(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len != 0) {
        const sub = rest[0];
        if (eq(sub, "open")) return meshOpen(io, alloc, w);
        if (eq(sub, "join")) return meshJoin(io, alloc, w, rest[1..]);
        if (eq(sub, "status")) return meshStatus(io, alloc, w);
        if (eq(sub, "leave")) return meshLeave(io, alloc, w);
        if (eq(sub, "run")) return meshRun(io, alloc, w, rest[1..]);
        if (std.mem.startsWith(u8, sub, "-")) return meshRun(io, alloc, w, rest);
        return meshUsage(w);
    }
    return meshRun(io, alloc, w, rest);
}

fn meshOpen(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();

    const existing = mesh.settings(&s, alloc);
    defer existing.deinit(alloc);
    if (existing.secret) |secret| {
        try w.print("this repo is already in a room\n\n  {s}{s}{s}\n\n", .{
            ui.on(.cyan), secret, ui.off(),
        });
        try ui.hint(w, "`sdt mesh leave` first if you want a different one");
        return;
    }

    const secret = try mesh.newSecret(io, alloc);
    defer alloc.free(secret);
    try config.set(&s, "mesh.secret", secret);

    try w.print("{s}{s}{s} room open\n\n  {s}{s}{s}\n\n", .{
        ui.on(.green), ui.check, ui.off(), ui.on(.cyan), secret, ui.off(),
    });
    try w.writeAll("give that to whoever is joining. they run:\n\n");
    try w.print("  sdt mesh join {s}\n  sdt mesh\n\n", .{secret});
    try ui.hint(w, "the secret is never sent; both ends prove they know it without saying it");
    try ui.hint(w, "it is in .sdt/config, which is local — it is not committed and does not travel");
}

fn meshJoin(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len == 0) {
        try w.writeAll("usage: sdt mesh join <secret>\n");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();

    var secret: []const u8 = "";
    var thin = false;
    for (rest) |a| {
        if (eq(a, "--thin")) thin = true else if (secret.len == 0) secret = a;
    }
    if (secret.len == 0) {
        try w.writeAll("usage: sdt mesh join <secret> [--thin]\n");
        return;
    }
    if (secret.len > wormhole.max_password_len) {
        try w.print("that secret is longer than {d} characters\n", .{wormhole.max_password_len});
        return;
    }
    try config.set(&s, "mesh.secret", secret);
    if (thin) try config.set(&s, lazy.thin_key, "true");

    var tag_hex: [mesh.room_tag_len * 2]u8 = undefined;
    const tag = mesh.roomTag(secret);
    _ = std.fmt.bufPrint(&tag_hex, "{x}", .{&tag}) catch {};
    try w.print("{s}{s}{s} joined room {s}{s}{s}{s}\n", .{
        ui.on(.green), ui.check, ui.off(), ui.on(.dim), tag_hex[0..8], if (thin) ", thin" else "", ui.off(),
    });
    try ui.hint(w, "`sdt mesh` to go live");
    if (thin) try ui.hint(w, "history arrives whole; a file's chunks arrive from a peer the first time you read it");
}

fn meshLeave(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    try config.set(&s, "mesh.secret", "");
    try w.print("{s}{s}{s} left the room\n", .{ ui.on(.green), ui.check, ui.off() });
    try ui.hint(w, "nothing was deleted; the history you synced is yours to keep");
}

fn meshStatus(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();

    const set = (try meshSettingsOrHint(&s, alloc, w)) orelse return;
    defer set.deinit(alloc);

    const tag = mesh.roomTag(set.secret.?);
    try w.print("{s}room{s}      ", .{ ui.on(.bold), ui.off() });
    for (tag[0..4]) |byte| try w.print("{x:0>2}", .{byte});
    try w.writeAll("\n");
    try w.print("{s}live{s}      {s}\n", .{
        ui.on(.bold),
        ui.off(),
        if (set.enabled) "yes, when `sdt mesh` runs" else "no (mesh.enabled is off)",
    });
    try w.print("{s}poll{s}      every {d}ms\n", .{ ui.on(.bold), ui.off(), set.interval_ms });
    try w.print("{s}verdicts{s}  {s}\n", .{
        ui.on(.bold),
        ui.off(),
        if (set.share_verdicts) "shared with the room" else "kept local",
    });
    try ui.hint(w, "peers are whoever holds the secret; there is no list to be on");
}

fn parseSeed(arg: []const u8) ?mesh.Seed {
    const colon = std.mem.lastIndexOfScalar(u8, arg, ':') orelse return null;
    if (colon == 0 or colon + 1 >= arg.len) return null;
    const port = std.fmt.parseInt(u16, arg[colon + 1 ..], 10) catch return null;
    return .{ .host = arg[0..colon], .port = port };
}

fn meshRun(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();

    const set = (try meshSettingsOrHint(&s, alloc, w)) orelse return;
    defer set.deinit(alloc);

    if (!set.enabled) {
        try w.print("{s}{s}{s} mesh.enabled is off\n", .{ ui.on(.yellow), ui.warn, ui.off() });
        try ui.hint(w, "`sdt config mesh on` to turn it back on");
        return;
    }

    var seeds: std.ArrayList(mesh.Seed) = .empty;
    defer seeds.deinit(alloc);
    var listen_port: u16 = 0;
    var quiet = false;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (eq(arg, "--quiet")) {
            quiet = true;
        } else if (eq(arg, "--peer") and i + 1 < rest.len) {
            i += 1;
            const seed = parseSeed(rest[i]) orelse {
                try w.print("cannot read `{s}` as host:port\n", .{rest[i]});
                return;
            };
            try seeds.append(alloc, seed);
        } else if (eq(arg, "--port") and i + 1 < rest.len) {
            i += 1;
            listen_port = std.fmt.parseInt(u16, rest[i], 10) catch 0;
        } else {
            try w.print("unknown option `{s}`\n", .{arg});
            return meshUsage(w);
        }
    }

    const m = mesh.Mesh.open(io, alloc, &s, .{
        .secret = set.secret.?,
        .listen_port = listen_port,
        .interval_ms = set.interval_ms,
        .share_verdicts = set.share_verdicts,
        .seeds = seeds.items,
    }) catch |e| {
        try w.print("cannot open the mesh: {s}\n", .{@errorName(e)});
        return;
    };
    defer m.close();
    try m.start();

    const tag = mesh.roomTag(set.secret.?);
    try w.print("{s}{s}{s} in the room on port {d}, announcing every {d}ms\n", .{
        ui.on(.green), ui.branch_mark, ui.off(), m.tcp_port, 250,
    });
    try w.writeAll("  room ");
    for (tag[0..4]) |byte| try w.print("{x:0>2}", .{byte});
    try w.print(", polling this tree every {d}ms\n", .{set.interval_ms});
    try ui.hint(w, "ctrl-c to leave. nothing is uploaded anywhere, and no peer is a server");
    try w.flush();

    // A line per change rather than a repainting dashboard: the interesting
    // events here are rare and worth keeping in the scrollback, and a spinner
    // would imply the mesh is busy when the whole point is that it is not.
    var last = m.status();
    while (true) {
        io.sleep(.{ .nanoseconds = 250 * std.time.ns_per_ms }, .awake) catch break;
        const now = m.status();
        const moved = now.peers != last.peers or
            now.objects_received != last.objects_received or
            now.verdicts_adopted != last.verdicts_adopted;
        if (!moved or quiet) {
            last = now;
            continue;
        }
        try meshLine(w, now);
        last = now;
    }
}

fn meshLine(w: *std.Io.Writer, st: mesh.Status) !void {
    try w.print("{s}{s}{s} {d} peer{s}", .{
        ui.on(.dim),
        ui.arrow,
        ui.off(),
        st.peers,
        if (st.peers == 1) "" else "s",
    });
    if (st.best_rtt_us != 0) {
        const ms = @as(f64, @floatFromInt(st.best_rtt_us)) / 1000.0;
        try w.print(" {s} {d:.1}ms away", .{ ui.bullet, ms });
    }
    try w.print(" {s} {d} objects in, {d} out", .{
        ui.bullet,
        st.objects_received,
        st.objects_sent,
    });
    if (st.verdicts_adopted != 0) {
        try w.print(" {s} {d} verdict{s} adopted", .{
            ui.bullet,
            st.verdicts_adopted,
            if (st.verdicts_adopted == 1) "" else "s",
        });
    }
    try w.writeAll("\n");
    try w.flush();
}

fn cmdWatch(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = Store.discover(io, alloc, std.Io.Dir.cwd()) catch {
        try w.print("{s}{s}{s} not a superdetermine repo\n", .{ ui.on(.red), ui.cross, ui.off() });
        try ui.hint(w, "run `sdt init` here, or cd into a repo");
        return;
    };
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    const rules = warrant.pathRules(&s, alloc);
    defer rules.deinit(alloc);

    var mset = moment.settings(&s, alloc);
    mset.enabled = true;

    try w.print("{s}watching{s} ", .{ ui.on(.bold), ui.off() });
    if (set.enabled) {
        try w.print("and grading, every {d}ms\n", .{mset.interval_ms});
    } else {
        try w.print("every {d}ms; no check configured, so nothing is ever run\n", .{mset.interval_ms});
        try ui.hint(w, "set one with `sdt config check \"zig build test\"`");
    }
    try ui.hint(w, "ctrl-c to stop; `sdt grade --on` does this with no terminal and no daemon");
    try w.flush();

    const ctx = gradeContext(alloc, &s, work, set, rules);
    try watch.live(&s, work, ctx, mset, sched.settings(&s, alloc));
}

// --- verified history ---

fn momentSettings(s: *Store, alloc: std.mem.Allocator) moment.Settings {
    var mset = moment.settings(s, alloc);
    // The CLI captures on demand rather than on a poll, so an unconfigured repo
    // still gets a moment when it explicitly asks for one.
    mset.enabled = true;
    return mset;
}

fn gradeContext(
    alloc: std.mem.Allocator,
    s: *Store,
    work: std.Io.Dir,
    set: checks.Settings,
    rules: warrant.PathRules,
) grade.Context {
    return .{
        .store = s,
        .work_dir = work,
        .alloc = alloc,
        .set = set,
        .rules = rules,
    };
}

fn nowMillis(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.real, io).nanoseconds, 1_000_000));
}

/// Resolve a revspec with verdicts wired in, so `@green` can answer.
fn resolveSpec(
    io: std.Io,
    alloc: std.mem.Allocator,
    s: *Store,
    spec: []const u8,
    ix: ?*const verdict.Index,
    set: checks.Settings,
) !revspec.Resolved {
    const ctx = specContext(io, alloc, s, ix, set);
    return revspec.resolve(ctx, spec) catch |e| {
        switch (e) {
            revspec.Error.NotARevspec, revspec.Error.UnknownSelector => {
                // A colocated repo makes git revisions real addresses here, so
                // `origin/master` resolves to whatever sdt imported it as.
                switch (git.lookupGitRef(s, ".", spec)) {
                    .mapped => |o| return revspec.resolveChangeOid(ctx, o),
                    else => return e,
                }
            },
            else => return e,
        }
    };
}

fn specContext(
    io: std.Io,
    alloc: std.mem.Allocator,
    s: *Store,
    ix: ?*const verdict.Index,
    set: checks.Settings,
) revspec.Context {
    return .{
        .store = s,
        .alloc = alloc,
        .verdicts = ix,
        .command_fast = verdict.commandHash(set.command(.fast)),
        .command_full = verdict.commandHash(set.command(.full)),
        .now_ms = nowMillis(io),
    };
}

fn failSpec(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    spec: []const u8,
    ix: ?*const verdict.Index,
    set: checks.Settings,
    e: anyerror,
) noreturn {
    reportSpec(io, alloc, w, s, spec, ix, set, e) catch {};
    w.flush() catch {};
    std.process.exit(1);
}

fn reportSpec(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    spec: []const u8,
    ix: ?*const verdict.Index,
    set: checks.Settings,
    e: anyerror,
) !void {
    switch (e) {
        revspec.Error.NoSuchMoment => {
            try w.print("{s}{s}{s} nothing matches {s}{s}{s}\n", .{
                ui.on(.red), ui.cross, ui.off(), ui.on(.bold), spec, ui.off(),
            });
            if (std.mem.indexOf(u8, spec, "green") != null) {
                try ui.hint(w, "no state has been graded green yet; set `checks.full` and run `sdt grade`");
            }
        },
        revspec.Error.AmbiguousMoment => {
            try w.print("{s}{s}{s} {s}{s}{s} matches more than one state\n", .{
                ui.on(.red), ui.cross, ui.off(), ui.on(.bold), spec, ui.off(),
            });
            var found: std.ArrayList(revspec.Match) = .empty;
            defer found.deinit(alloc);
            revspec.matches(specContext(io, alloc, s, ix, set), spec, &found) catch {};
            for (found.items) |m| {
                const id = m.id();
                try w.print("  {s}{s}{s}  {s}{s}{s}\n", .{
                    ui.on(.cyan), id[0..@min(id.len, 12)], ui.off(),
                    ui.on(.dim),  @tagName(m.kind),        ui.off(),
                });
            }
            try ui.hint(w, "use more characters of the id");
        },
        revspec.Error.NotARevspec, revspec.Error.UnknownSelector => {
            switch (git.lookupGitRef(s, ".", spec)) {
                .unmapped => {
                    try w.print("{s}{s}{s} git knows {s}{s}{s}, but superdetermine has not imported it\n", .{
                        ui.on(.red), ui.cross, ui.off(), ui.on(.bold), spec, ui.off(),
                    });
                    try ui.hint(w, "`sdt pull` brings a remote branch in; `sdt import .` brings the whole colocated repo in");
                    return;
                },
                else => {},
            }
            try w.print("{s}{s}{s} not a ref: {s}{s}{s}\n", .{
                ui.on(.red), ui.cross, ui.off(), ui.on(.bold), spec, ui.off(),
            });
            try ui.hint(w, "refs are @green, @2h, @yesterday, @save, '@~1', a branch name, an imported git ref, or an id from `sdt log`");
        },
        else => {
            try w.print("{s}{s}{s} could not resolve {s}{s}{s}: {s}\n", .{
                ui.on(.red), ui.cross, ui.off(), ui.on(.bold), spec, ui.off(), @errorName(e),
            });
        },
    }
}

fn resolveSpecOrFail(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    spec: []const u8,
    ix: ?*const verdict.Index,
    set: checks.Settings,
) revspec.Resolved {
    return resolveSpec(io, alloc, s, spec, ix, set) catch |e|
        failSpec(io, alloc, w, s, spec, ix, set, e);
}

fn resolveRangeOrFail(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    spec: []const u8,
    ix: ?*const verdict.Index,
    set: checks.Settings,
) revspec.Range {
    return revspec.resolveRange(specContext(io, alloc, s, ix, set), spec) catch |e|
        failSpec(io, alloc, w, s, spec, ix, set, e);
}

/// A moment's age, in the same units the revspecs use, so a row reads straight
/// across into `sdt rewind @2h`. Without it there is no way to pick the state
/// from just before something broke short of dry-running every moment.
fn writeAge(w: *std.Io.Writer, now_ms: i64, then_ms: i64) !void {
    const secs = @divTrunc(@max(now_ms - then_ms, 0), 1000);
    var buf: [16]u8 = undefined;
    const text = if (secs < 60)
        try std.fmt.bufPrint(&buf, "{d}s", .{secs})
    else if (secs < 60 * 60)
        try std.fmt.bufPrint(&buf, "{d}m", .{@divTrunc(secs, 60)})
    else if (secs < 24 * 60 * 60)
        try std.fmt.bufPrint(&buf, "{d}h", .{@divTrunc(secs, 60 * 60)})
    else
        try std.fmt.bufPrint(&buf, "{d}d", .{@divTrunc(secs, 24 * 60 * 60)});
    try w.print("{s}{s: >4} ago{s}  ", .{ ui.on(.dim), text, ui.off() });
}

/// The blob a moment held at `path`, or null when it held no such file.
fn blobAt(s: *Store, m: moment.Moment, path: []const u8) ?Oid {
    const entries = moment.entriesOf(s, m) catch return null;
    defer workspace.freeTreeEntries(s.alloc, entries);
    for (entries) |e| {
        if (std.mem.eql(u8, e.path, path)) return e.blob;
    }
    return null;
}

fn cmdMoments(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const json = hasFlag(rest, "--json");

    var limit: usize = 20;
    if (flagValue(rest, "-n", "--number").len != 0) {
        limit = std.fmt.parseInt(usize, flagValue(rest, "-n", "--number"), 10) catch 20;
    }
    const path_filter = flagValue(rest, "--path", "--path");

    var recent_buffer: [20]moment.Moment = undefined;
    const recent = if (path_filter.len == 0 and limit != 0 and limit <= recent_buffer.len)
        moment.readRecent(&s, alloc, recent_buffer[0..limit], .requested) catch null
    else
        null;
    if (recent) |items| std.mem.reverse(moment.Moment, items);
    const all = recent orelse try moment.readAll(&s, alloc);
    defer if (recent != null) {
        for (all) |m| alloc.free(m.branch);
    } else {
        moment.freeMoments(alloc, all);
    };
    if (all.len == 0) {
        if (json) {
            try w.writeAll("[]\n");
        } else {
            try w.writeAll("no moments captured yet\n");
            try ui.hint(w, "run `sdt grade --once`, or `sdt watch`, to start capturing");
        }
        return;
    }

    // With `--path`, keep only the moments where that file's content actually
    // moved. "Which states held a different version of this file" is the
    // question you have when you are trying to get one file back, and it is not
    // the same question as "which states differ from the tree I have now".
    var picked: std.ArrayList(moment.Moment) = .empty;
    defer picked.deinit(alloc);
    var rows: []const moment.Moment = all;
    if (path_filter.len != 0) {
        var prev: ?Oid = null;
        for (all) |m| {
            const cur = blobAt(&s, m, path_filter);
            const moved = if (prev) |p|
                (if (cur) |c| !p.eql(c) else true)
            else
                cur != null;
            prev = cur;
            if (moved) try picked.append(alloc, m);
        }
        if (picked.items.len == 0) {
            if (json) try w.writeAll("[]\n") else try w.print("no captured moment holds a version of {s}\n", .{path_filter});
            return;
        }
        rows = picked.items;
    }
    rows = rows[rows.len - @min(rows.len, limit) ..];
    if (rows.len == 0) {
        if (json) try w.writeAll("[]\n");
        return;
    }

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    var ix = try verdict.Index.loadForMomentCommands(&s, alloc, .{
        .fast = verdict.commandHash(set.command(.fast)),
        .full = verdict.commandHash(set.command(.full)),
    }, rows);
    defer ix.deinit();

    if (json) {
        const fast = verdict.commandHash(set.command(.fast));
        const full = verdict.commandHash(set.command(.full));
        try w.writeByte('[');
        for (rows, 0..) |m, i| {
            if (i != 0) try w.writeByte(',');
            try writeMomentJson(w, m, ix.best(m.full_tree, fast, full));
        }
        try w.writeAll("]\n");
        return;
    }

    const now_ms = nowMillis(io);
    for (rows) |m| {
        try writeMomentRow(w, &ix, set, now_ms, m);
        try w.writeAll("\n");
    }
}

fn writeMomentJson(w: *std.Io.Writer, m: moment.Moment, v: ?verdict.Verdict) !void {
    var id_hex: [16]u8 = undefined;
    var tree_hex: [Oid.len * 2]u8 = undefined;
    try w.print("{{\"id\":\"{s}\",\"timestamp_ms\":{d},\"tree\":\"{s}\",\"cause\":\"{s}\",\"branch\":", .{ m.shortId(&id_hex), m.ms, m.full_tree.toHex(&tree_hex), m.cause.label() });
    try writeJsonString(w, m.branch);
    if (v) |got| {
        try w.print(",\"verdict\":{{\"result\":\"{s}\",\"tier\":\"{s}\",\"warrant\":{{\"independence\":\"{s}\",\"relevance_hit\":{d},\"relevance_total\":{d},\"discrimination\":\"{s}\",\"hollow\":{s}}}}}}}", .{
            got.result.label(), got.tier.label(), got.independence.label(), got.relevance_hit, got.relevance_total, got.discrimination.label(), if (got.isHollow()) "true" else "false",
        });
    } else {
        try w.writeAll(",\"verdict\":null}");
    }
}

fn writeMomentRow(
    w: *std.Io.Writer,
    ix: *const verdict.Index,
    set: checks.Settings,
    now_ms: i64,
    m: moment.Moment,
) !void {
    var id_hex: [16]u8 = undefined;
    _ = m.shortId(&id_hex);
    const v = ix.best(
        m.full_tree,
        verdict.commandHash(set.command(.fast)),
        verdict.commandHash(set.command(.full)),
    );
    try w.print("{s}@{s}{s}  ", .{ ui.on(.cyan), id_hex[0..12], ui.off() });
    try writeAge(w, now_ms, m.ms);
    if (v) |got| {
        const colour: ui.Color = if (got.result == .green) .green else .red;
        try w.print("{s}{s}{s} {s}{s}{s}", .{
            ui.on(colour), got.result.label(), ui.off(),
            ui.on(.dim),   got.tier.label(),   ui.off(),
        });
        // A green is never shown bare: the warrant travels with the claim.
        if (got.result == .green) {
            try w.print("  {s}{s}  relevance {d}/{d}  {s}{s}", .{
                ui.on(.dim),
                got.independence.label(),
                got.relevance_hit,
                got.relevance_total,
                got.discrimination.label(),
                ui.off(),
            });
        }
    } else {
        try w.print("{s}ungraded{s}", .{ ui.on(.dim), ui.off() });
    }
    try w.print("  {s}{s}{s}", .{ ui.on(.dim), m.cause.label(), ui.off() });
}

fn recentGreen(s: *Store, alloc: std.mem.Allocator, full_command: Oid) ?revspec.Resolved {
    var buffer: [4]moment.Moment = undefined;
    const recent = moment.readRecent(s, alloc, &buffer, .tail) catch return null;
    defer for (recent) |m| alloc.free(m.branch);
    for (recent) |m| {
        const v = (verdict.lookupRecentHistorical(s, .{
            .tree = m.full_tree,
            .tier = .full,
            .command = full_command,
        }) catch null) orelse return null;
        if (v.result == .green) {
            var chosen = m;
            chosen.branch = alloc.dupe(u8, m.branch) catch return null;
            return .{ .target = .{ .at = chosen }, .verdict = v };
        }
    }
    return null;
}

fn rewindTo(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    spec: []const u8,
    dry_run: bool,
    paths: ?[]const []const u8,
) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    const full_command = verdict.commandHash(set.command(.full));
    const resolved = resolve: {
        if (eq(spec, "@green")) {
            if (recentGreen(&s, alloc, full_command)) |r| break :resolve r;
        }
        var ix = try verdict.Index.loadForCommands(&s, alloc, .{
            .fast = verdict.commandHash(set.command(.fast)),
            .full = full_command,
        });
        defer ix.deinit();
        break :resolve resolveSpecOrFail(io, alloc, w, &s, spec, &ix, set);
    };
    defer resolved.deinit(alloc);

    const target_moment = switch (resolved.target) {
        .live => {
            try w.writeAll("already there\n");
            return;
        },
        .at => |m| m,
    };

    const entries = try moment.entriesOf(&s, target_moment);
    defer workspace.freeTreeEntries(alloc, entries);

    var id_hex: [16]u8 = undefined;
    _ = target_moment.shortId(&id_hex);

    if (dry_run) {
        const pv = try rewind.preview(&s, alloc, work, entries, paths);
        defer pv.deinit(alloc);
        if (pv.changes.len == 0) {
            try w.writeAll("nothing would change\n");
            return;
        }
        try w.print("would rewind to {s}@{s}{s}\n", .{ ui.on(.cyan), id_hex[0..12], ui.off() });
        for (pv.changes) |c| {
            try w.print("  {s}{s}{s} {s}\n", .{ ui.on(.dim), c.label(), ui.off(), c.path });
        }
        return;
    }

    const applied = try rewind.apply(&s, work, entries, momentSettings(&s, alloc), paths);

    try w.print("{s}{s}{s} rewound to {s}@{s}{s}", .{
        ui.on(.green), ui.check, ui.off(), ui.on(.cyan), id_hex[0..12], ui.off(),
    });
    if (resolved.verdict) |v| {
        try w.print(" {s}({s} {s}){s}", .{ ui.on(.dim), v.result.label(), v.tier.label(), ui.off() });
    }
    try w.print(", {d} file{s} changed\n", .{ applied.changed, if (applied.changed == 1) "" else "s" });
    try ui.hint(w, "`sdt undo` puts it back; the state you left is still addressable");
}

fn cmdRewind(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var spec: []const u8 = "";
    var dry_run = false;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(alloc);

    var after_sep = false;
    for (rest) |a| {
        if (eq(a, "--")) {
            after_sep = true;
        } else if (after_sep) {
            try paths.append(alloc, a);
        } else if (eq(a, "--dry-run") or eq(a, "-n")) {
            dry_run = true;
        } else if (spec.len == 0) {
            spec = a;
        }
    }

    if (spec.len == 0) {
        try w.writeAll("usage: sdt rewind <ref> [--dry-run] [-- <paths>]\n");
        try ui.hint(w, "try `sdt rewind @green`, `sdt rewind @2h`, or `sdt back`");
        return;
    }

    try rewindTo(io, alloc, w, spec, dry_run, if (paths.items.len == 0) null else paths.items);
}

fn cmdBack(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var n: usize = 1;
    for (rest) |a| {
        if (a.len != 0 and a[0] != '-') {
            n = std.fmt.parseInt(usize, a, 10) catch 1;
            break;
        }
    }
    const spec = try std.fmt.allocPrint(alloc, "@~{d}", .{n});
    defer alloc.free(spec);
    try rewindTo(io, alloc, w, spec, false, null);
}

fn cmdGreen(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    try rewindTo(io, alloc, w, "@green", false, null);
}

/// One line from the terminal, or null at end of input. Read a byte at a time
/// on purpose: an answer is short, a person is slow, and this cannot lose a
/// partial line to a buffer boundary the way a delimited read can.
fn readLine(r: *std.Io.Reader, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const c = r.takeByte() catch return if (n == 0) null else buf[0..n];
        if (c == '\n') return buf[0..n];
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

/// One question, with what it is already set to offered as the answer.
///
/// Returns the answer, or null for "leave it alone" — an empty line with no
/// current value. Caller frees.
fn ask(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    r: *std.Io.Reader,
    question: []const u8,
    current: ?[]const u8,
) !?[]u8 {
    try w.print("  {s}", .{question});
    if (current) |c| {
        if (c.len != 0) try w.print(" {s}[{s}]{s}", .{ ui.on(.dim), c, ui.off() });
    }
    try w.writeAll(" ");
    try w.flush();

    var line_buf: [4096]u8 = undefined;
    const line = readLine(r, &line_buf) orelse return null;
    const answer = std.mem.trim(u8, line, " \t\r");
    if (answer.len != 0) return try alloc.dupe(u8, answer);
    if (current) |c| {
        if (c.len != 0) return try alloc.dupe(u8, c);
    }
    return null;
}

fn askYes(w: *std.Io.Writer, r: *std.Io.Reader, question: []const u8, default_yes: bool) !bool {
    try w.print("  {s} {s}[{s}]{s} ", .{
        question,
        ui.on(.dim),
        if (default_yes) "Y/n" else "y/N",
        ui.off(),
    });
    try w.flush();
    var line_buf: [64]u8 = undefined;
    const line = readLine(r, &line_buf) orelse return default_yes;
    const answer = std.mem.trim(u8, line, " \t\r");
    if (answer.len == 0) return default_yes;
    return settings.boolOf(answer) orelse default_yes;
}

/// The few settings that decide whether superdetermine can do anything for you,
/// asked one at a time.
///
/// Everything here can be set with `sdt config`; this exists because knowing
/// *which* three settings matter is the part a first-time user does not have,
/// and a list of forty is not an answer to that.
fn cmdSetup(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    if (!ui.isTty()) {
        try w.writeAll("`sdt setup` asks questions, so it needs a terminal\n");
        try ui.hint(w, "`sdt config <name> <value>` sets any of them directly");
        return;
    }

    var buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &buf);
    const r = &stdin.interface;

    var store_val = Store.discover(io, alloc, std.Io.Dir.cwd()) catch null;
    defer if (store_val) |*st| st.deinit();
    const s: ?*Store = if (store_val) |*st| st else null;

    try w.print("{s}setting up superdetermine{s}\n\n", .{ ui.on(.bold), ui.off() });

    // Identity is about you, so it is written once for every repo on this
    // machine rather than again in each one.
    const name_now = config.globalGet(io, alloc, "user.name") catch null;
    defer if (name_now) |v| alloc.free(v);
    if (try ask(alloc, w, r, "your name?", name_now)) |v| {
        defer alloc.free(v);
        config.globalSet(io, alloc, "user.name", v) catch {};
    }

    const email_now = config.globalGet(io, alloc, "user.email") catch null;
    defer if (email_now) |v| alloc.free(v);
    if (try ask(alloc, w, r, "your email?", email_now)) |v| {
        defer alloc.free(v);
        config.globalSet(io, alloc, "user.email", v) catch {};
    }

    if (s == null) {
        try w.print("\n{s}{s}{s} you are set up; this folder is not a repo yet\n", .{
            ui.on(.green), ui.check, ui.off(),
        });
        try ui.hint(w, "`sdt init` here, then `sdt setup` again to set the check");
        return;
    }
    const repo = s.?;

    // The check is the whole point: without one, nothing can be graded, `sdt
    // green` has nothing to rewind to, and every promise this tool makes about
    // knowing what worked is inert.
    const check_now = config.getLocal(repo, alloc, "checks.full") catch null;
    defer if (check_now) |v| alloc.free(v);
    try w.print("\n  {s}the command that says your code works, if there is one{s}\n", .{
        ui.on(.dim), ui.off(),
    });
    const check = try ask(alloc, w, r, "check?", check_now);
    defer if (check) |v| alloc.free(v);
    if (check) |v| config.set(repo, "checks.full", v) catch {};

    if (check == null) {
        try w.print("\n{s}{s}{s} you are set up; nothing will be graded until a check is set\n", .{
            ui.on(.green), ui.check, ui.off(),
        });
        try ui.hint(w, "`sdt config check \"<command>\"` when you have one");
        return;
    }

    var work = openWork(io) catch {
        try w.print("\n{s}{s}{s} you are set up\n", .{ ui.on(.green), ui.check, ui.off() });
        return;
    };
    defer work.close(io);
    const repo_abs = try work.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(repo_abs);

    const already = (sched.agentStatus(io, alloc, repo_abs) catch .unsupported) == .installed;
    if (already) {
        try w.print("\n{s}{s}{s} you are set up; the check already runs on its own\n", .{
            ui.on(.green), ui.check, ui.off(),
        });
        return;
    }

    try w.writeAll("\n");
    if (try askYes(w, r, "run it on its own whenever the tree changes?", true)) {
        _ = try startAutoGrading(io, alloc, w, repo_abs);
    } else {
        try w.print("{s}{s}{s} you are set up; `sdt grade` runs the check when you ask\n", .{
            ui.on(.green), ui.check, ui.off(),
        });
    }
}

/// Hand background grading to the OS scheduler for this repo. Reports whether
/// it is now on. Shared by `sdt grade --on` and `sdt setup`, because "and run it
/// for me" is the same promise however it was asked for.
fn startAutoGrading(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    repo_abs: []const u8,
) !bool {
    const exe = update.selfExePathAlloc(alloc) catch |e| {
        try w.print("could not locate the sdt binary: {s}\n", .{@errorName(e)});
        return false;
    };
    defer alloc.free(exe);

    // Apple documents WatchPaths but not whether it fires for a change inside a
    // watched directory, and the whole design rests on that. Measure it here
    // rather than promise it.
    if (!(sched.agentLoaded(io, alloc, repo_abs) catch false)) {
        try w.writeAll("checking that this machine can watch a directory... ");
        try w.flush();
        if (!sched.selfTest(io, alloc, 8000)) {
            try w.print("{s}no{s}\n", .{ ui.on(.yellow), ui.off() });
            try w.writeAll("automatic grading is not available here\n");
            try ui.hint(w, "run `sdt watch` in a terminal instead; it does the same work");
            return false;
        }
        try w.print("{s}yes{s}\n", .{ ui.on(.green), ui.off() });
    }

    sched.install(io, alloc, exe, repo_abs, .{}) catch |e| {
        try w.print("{s}{s}{s} could not install the agent: {s}\n", .{
            ui.on(.red), ui.cross, ui.off(), @errorName(e),
        });
        try ui.hint(w, "`sdt watch` does the same work in the foreground");
        return false;
    };
    try w.print("{s}{s}{s} automatic grading is on for this repo\n", .{
        ui.on(.green), ui.check, ui.off(),
    });
    try ui.hint(w, "edits are captured and graded with no sdt command and no resident process");
    return true;
}

fn cmdGrade(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !u8 {
    // The agent fires on any change to the worktree, and deleting one is a
    // change: `rm -rf` reliably wakes a tick against the repo it is removing.
    // So an automated run never discovers a repo upwards — an agent is bound to
    // one directory and must not end up grading its parent — and reads a missing
    // `.sdt` as the delete it is, retiring itself rather than writing files back
    // into a directory somebody is in the middle of removing.
    if (hasFlag(rest, "--once")) {
        if (rest.len == 1) if (std.c.getenv("SDT_WATCH_REPO")) |path| {
            const repo_path = std.mem.span(path);
            if (!std.fs.path.isAbsolute(repo_path)) return 0;
            var work = std.Io.Dir.openDirAbsolute(io, repo_path, .{ .iterate = true }) catch {
                sched.retireMissing(io, alloc, repo_path);
                return 0;
            };
            defer work.close(io);
            var s = Store.open(io, alloc, work) catch {
                sched.retireMissing(io, alloc, repo_path);
                return 0;
            };
            defer s.deinit();
            if (!sched.alive(&s)) {
                sched.retireMissing(io, alloc, repo_path);
                return 0;
            }
            try sched.background(&s, work, momentSettings(&s, alloc));
            return 0;
        };
        std.Io.Dir.cwd().access(io, store.dir_name, .{}) catch {
            _ = sched.prune(io, alloc);
            return 0;
        };
    }
    if (rest.len == 1 and eq(rest[0], "--once")) {
        var work = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
        defer work.close(io);
        var s = Store.open(io, alloc, work) catch return 0;
        defer s.deinit();
        try sched.background(&s, work, momentSettings(&s, alloc));
        return 0;
    }
    var s = (try openRepo(io, alloc, w)) orelse return 0;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    const repo_abs = try work.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(repo_abs);

    var git_ref: []const u8 = "";
    var git_repo: []const u8 = "";
    var selected_tier: ?verdict.Tier = null;
    var ref_json = false;
    var automated = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (eq(a, "--json")) {
            ref_json = true;
        } else if (eq(a, "--once")) {
            automated = true;
        } else if (eq(a, "--fast")) {
            selected_tier = .fast;
        } else if (eq(a, "--full")) {
            selected_tier = .full;
        } else if (eq(a, "--repo")) {
            i += 1;
            if (i < rest.len) git_repo = rest[i];
        } else if (a.len != 0 and a[0] != '-' and git_ref.len == 0) {
            git_ref = a;
        }
    }
    if (git_ref.len != 0 or git_repo.len != 0) {
        return cmdGradeRef(
            alloc,
            w,
            &s,
            work,
            git_ref,
            if (git_repo.len != 0) git_repo else repo_abs,
            selected_tier orelse .full,
            ref_json,
        );
    }

    for (rest) |a| {
        if (eq(a, "--install") or eq(a, "--on")) {
            _ = try startAutoGrading(io, alloc, w, repo_abs);
            return 0;
        }
        if (eq(a, "--uninstall") or eq(a, "--off")) {
            sched.uninstall(io, alloc, repo_abs) catch {};
            try w.writeAll("automatic grading off; `sdt grade` still works by hand\n");
            return 0;
        }
    }

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);

    // Deliberately no early return when no check is configured. Capture and
    // grading are separate promises: capture must keep running so nothing is
    // ever unsaved, and this is the entry point the background agent calls, so
    // returning here would mean a repo without a check captures nothing at all.
    const rules = warrant.pathRules(&s, alloc);
    defer rules.deinit(alloc);

    const ctx = gradeContext(alloc, &s, work, set, rules);
    var tick_settings = sched.settings(&s, alloc);
    tick_settings.grade_tier = selected_tier;
    const r = try sched.tick(&s, work, ctx, momentSettings(&s, alloc), tick_settings);

    const tier = selected_tier orelse if (set.has(.full)) verdict.Tier.full else .fast;
    var report = grade.Report{
        .status = .ungraded,
        .tier = tier,
        .ran = r.graded,
        .captured = r.captured,
        .cut = r.cut,
        .boundary = r.boundary,
        .skipped = r.skipped,
    };
    defer report.deinit(alloc);
    if (!set.enabled or !set.has(tier)) {
        report.status = .no_check;
    } else if (r.skipped == null) {
        if (try moment.last(&s, alloc)) |head| {
            defer alloc.free(head.branch);
            if (try verdict.lookupHistorical(&s, alloc, .{
                .tree = head.full_tree,
                .tier = tier,
                .command = verdict.commandHash(set.command(tier)),
            })) |v| {
                report.v = v;
                report.status = grade.statusOf(v);
                const inputs = try grade.currentInputs(ctx);
                defer inputs.deinit(alloc);
                report.miss = grade.missReason(ctx, v.inputs, inputs) catch null;
            }
        }
    }

    if (ref_json) {
        try report.writeJson(w);
        return if (automated) 0 else report.exitCode();
    }

    if (r.skipped) |why| {
        if (r.captured) try w.writeAll("captured a moment\n");
        try w.print("{s}skipped: {s}{s}\n", .{ ui.on(.dim), why, ui.off() });
        return if (automated) 0 else report.exitCode();
    }
    if (facade_absorbed) |a| try reportAbsorbed(w, a);
    if (r.absorbed) |a| try reportAbsorbed(w, a);
    if (r.captured) try w.writeAll("captured a moment\n");
    if (!set.enabled) {
        if (r.captured) {
            try ui.hint(w, "no check configured, so nothing was graded");
            try ui.hint(w, "set one with `sdt config check \"zig build test\"`");
        }
        return if (automated) 0 else report.exitCode();
    }
    if (r.cut) try w.print("{s}{s}{s} cut a verified change at the green boundary\n", .{
        ui.on(.green), ui.check, ui.off(),
    });
    if (r.graded == 0) {
        try w.writeAll("nothing needed running\n");
    } else {
        try w.print("ran {d} check{s}\n", .{ r.graded, if (r.graded == 1) "" else "s" });
    }
    if (r.boundary) |b| {
        try w.print("{s}broke between moment {d} and {d}{s}\n", .{
            ui.on(.yellow), b.last_green, b.first_red, ui.off(),
        });
        try ui.hint(w, "`sdt green` rewinds to the last state that worked");
    }
    return if (automated) 0 else report.exitCode();
}

fn probeUsage(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\usage: sdt probe <ref> [-- <cmd...>]             run it against that state, in a clone
        \\       sdt probe <ref>..<ref> [-- <cmd...>]      bisect the moments between the two
        \\       flags: --json  --rerun  -j <n>
        \\
    );
    try ui.hint(w, "without `-- <cmd>` the configured check runs; try `sdt probe @green -- zig build`");
}

fn needsQuoting(word: []const u8) bool {
    if (word.len == 0) return true;
    for (word) |c| {
        const plain = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-./:=@%+,", c) != null;
        if (!plain) return true;
    }
    return false;
}

fn joinCommand(alloc: std.mem.Allocator, words: []const []const u8) ![]u8 {
    if (words.len == 1) return alloc.dupe(u8, words[0]);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (words, 0..) |word, i| {
        if (i != 0) try out.append(alloc, ' ');
        if (!needsQuoting(word)) {
            try out.appendSlice(alloc, word);
            continue;
        }
        try out.append(alloc, '\'');
        for (word) |c| {
            if (c == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, c);
        }
        try out.append(alloc, '\'');
    }
    return out.toOwnedSlice(alloc);
}

fn exitFor(code: i32) u8 {
    const bits: u32 = @bitCast(code);
    return @intCast(bits & 0xff);
}

fn momentIndex(s: *Store, all: []const moment.Moment, r: revspec.Resolved) !?usize {
    const target = switch (r.target) {
        .live => return if (all.len == 0) null else all.len - 1,
        .at => |m| m,
    };
    for (all, 0..) |m, i| {
        if (std.mem.eql(u8, &m.id, &target.id)) return i;
    }
    for (all, 0..) |m, i| {
        if (m.full_tree.eql(target.full_tree)) return i;
    }
    if (target.kind != .keyframe or !target.repr.eql(target.full_tree)) return null;
    const raw = s.readRawLocal(target.full_tree) catch |err| switch (err) {
        Store.Error.ObjectNotFound => return null,
        else => return err,
    };
    defer s.alloc.free(raw);
    if (!object.Directory.isEncoding(raw)) return null;
    const tree = try s.decodeTree(target.full_tree, raw);
    defer object.freeTree(s.alloc, tree);
    const encoded = try tree.encode(s.alloc);
    defer s.alloc.free(encoded);
    const flat = Oid.ofBytes(encoded);
    for (all, 0..) |m, i| {
        if (m.full_tree.eql(flat)) return i;
    }
    return null;
}

test "probe range finds the flat capture of a directory revision" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Store.init(std.testing.io, alloc, tmp.dir);
    defer s.deinit();
    const blob = try s.writeFileContent("active");
    const entries: []const object.TreeEntry = &.{.{ .mode = .executable, .path = "dir/file", .blob = blob }};
    const capture = (try moment.captureFromEntries(&s, entries, .poll, .{ .enabled = true })).captured;
    defer alloc.free(capture.branch);
    const child = try s.writeDirectory(&.{.{ .name = "file", .mode = .executable, .id = blob }});
    const directory = try s.writeDirectory(&.{.{ .name = "dir", .mode = null, .id = child }});
    const target: revspec.Resolved = .{ .target = .{ .at = .{
        .id = @splat(1),
        .ms = capture.ms,
        .full_tree = directory,
        .repr = directory,
        .kind = .keyframe,
        .cause = .save,
        .branch = "main",
    } } };
    try std.testing.expect(!directory.eql(capture.full_tree));
    try std.testing.expectEqual(@as(?usize, 0), try momentIndex(&s, &.{capture}, target));
}

fn cmdProbe(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !u8 {
    var spec: []const u8 = "";
    var as_json = false;
    var rerun = false;
    var jobs: usize = 0;
    var words: std.ArrayList([]const u8) = .empty;
    defer words.deinit(alloc);

    var after_sep = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (after_sep) {
            try words.append(alloc, a);
        } else if (eq(a, "--")) {
            after_sep = true;
        } else if (eq(a, "--json")) {
            as_json = true;
        } else if (eq(a, "--rerun")) {
            rerun = true;
        } else if ((eq(a, "-j") or eq(a, "--jobs")) and i + 1 < rest.len) {
            i += 1;
            jobs = std.fmt.parseInt(usize, rest[i], 10) catch 0;
        } else if (spec.len == 0 and a.len != 0 and a[0] != '-') {
            spec = a;
        }
    }
    if (spec.len == 0) {
        try probeUsage(w);
        return 2;
    }

    var s = (try openRepo(io, alloc, w)) orelse return 0;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);

    const tier: verdict.Tier = if (set.has(.full)) .full else .fast;
    var joined: ?[]u8 = null;
    defer if (joined) |j| alloc.free(j);
    var command: []const u8 = set.command(tier);
    if (words.items.len != 0) {
        joined = try joinCommand(alloc, words.items);
        command = joined.?;
    }
    if (command.len == 0) {
        try w.print("{s}{s}{s} no command given and no check configured\n", .{ ui.on(.red), ui.cross, ui.off() });
        try ui.hint(w, "pass one after `--`, or set one with `sdt config check \"zig build test\"`");
        return grade.exit_no_check;
    }

    var cache_key: ?verdict.Key = null;
    if (!rerun) {
        if (set.has(.full) and eq(command, set.full)) {
            cache_key = .{ .tree = Oid.zero(), .tier = .full, .command = verdict.commandHash(set.full) };
        } else if (set.has(.fast) and eq(command, set.fast)) {
            cache_key = .{ .tree = Oid.zero(), .tier = .fast, .command = verdict.commandHash(set.fast) };
        }
    }

    const separator = std.mem.indexOf(u8, spec, "..");
    const recent_green = if (eq(spec, "@green")) recentGreen(&s, alloc, verdict.commandHash(set.command(.full))) else null;
    const needs_verdicts = if (separator) |split_at|
        !as_json or revspec.usesVerdictSelector(spec[0..split_at]) or revspec.usesVerdictSelector(spec[split_at + 2 ..])
    else
        recent_green == null and revspec.usesVerdictSelector(spec);
    const cached_tier = if (cache_key) |key| key.tier else null;
    var loaded = if (needs_verdicts or (separator != null and cache_key != null))
        try verdict.Index.loadForCommands(&s, alloc, .{
            .fast = if (needs_verdicts or cached_tier == .fast) verdict.commandHash(set.command(.fast)) else null,
            .full = if (needs_verdicts or cached_tier == .full) verdict.commandHash(set.command(.full)) else null,
        })
    else
        null;
    defer if (loaded) |*loaded_index| loaded_index.deinit();
    const ix = if (loaded) |*loaded_index| loaded_index else null;

    const launch = checks.Launch{
        .nice = set.nice,
        .timeout_ms = set.timeoutMs(tier),
        .kill_grace_ms = set.kill_grace_ms,
    };

    if (separator != null) {
        const cache: ?probe.Cache = if (cache_key) |key|
            .{ .index = ix.?, .tier = key.tier, .command = key.command }
        else
            null;
        return probeRange(io, alloc, w, &s, work, set, ix, spec, command, launch, cache, jobs, as_json);
    }

    const resolved = recent_green orelse resolveSpecOrFail(io, alloc, w, &s, spec, ix, set);
    defer resolved.deinit(alloc);
    const m = switch (resolved.target) {
        .live => {
            try w.writeAll("@ is the live tree; run the command here instead, or `@save` for the last save\n");
            return 2;
        },
        .at => |m| m,
    };
    var id_hex: [16]u8 = undefined;
    _ = m.shortId(&id_hex);
    const id = id_hex[0..12];

    if (cache_key) |key| {
        const target_key: verdict.Key = .{ .tree = m.full_tree, .tier = key.tier, .command = key.command };
        const cached = if (recent_green != null and key.tier == .full)
            recent_green.?.verdict
        else if (ix) |loaded_index|
            loaded_index.get(target_key)
        else
            try verdict.lookupHistorical(&s, alloc, target_key);
        if (cached) |v| {
            if (as_json) {
                try w.writeAll("{\"ref\":");
                try writeJsonString(w, spec);
                try w.writeAll(",\"moment\":");
                try writeJsonString(w, id);
                try w.writeAll(",\"command\":");
                try writeJsonString(w, command);
                try w.print(",\"exit_code\":{d},\"duration_ms\":{d},\"outcome\":\"{s}\",\"cached\":true}}\n", .{
                    v.exit_code, v.duration_ms, v.outcome.label(),
                });
                return exitFor(v.exit_code);
            }
            const colour: ui.Color = if (v.result == .green) .green else .red;
            try w.print("{s}@{s}{s}  {s}{s}{s} {s}{s}{s}  exit {d} after {d}ms, from the verdict cache\n", .{
                ui.on(.cyan),  id,               ui.off(),
                ui.on(colour), v.result.label(), ui.off(),
                ui.on(.dim),   v.tier.label(),   ui.off(),
                v.exit_code,   v.duration_ms,
            });
            try ui.hint(w, "`--rerun` runs it again and shows the output");
            return exitFor(v.exit_code);
        }
    }

    const entries = try moment.entriesOf(&s, m);
    defer workspace.freeTreeEntries(alloc, entries);

    if (!as_json) {
        try w.print("{s}probing @{s} in a clone: {s}{s}\n", .{ ui.on(.dim), id, command, ui.off() });
    }
    try w.flush();

    const clone = probe.prepare(&s, work, entries, id, null) catch |e| {
        try reportWorktreeFailure(w, e);
        return 1;
    };
    defer clone.discard(io, alloc);

    var streamed = launch;
    streamed.stdio = if (as_json) .stderr_only else .inherit;
    const outcome = try probe.execute(alloc, io, clone, command, streamed);

    if (as_json) {
        try w.writeAll("{\"ref\":");
        try writeJsonString(w, spec);
        try w.writeAll(",\"moment\":");
        try writeJsonString(w, id);
        try w.writeAll(",\"command\":");
        try writeJsonString(w, command);
        try w.print(",\"exit_code\":{d},\"duration_ms\":{d},\"outcome\":\"{s}\",\"cached\":false}}\n", .{
            outcome.exit_code, outcome.duration_ms, outcome.outcome.label(),
        });
        return exitFor(outcome.exit_code);
    }
    const ok = outcome.exit_code == 0;
    try w.print("{s}{s}{s} {s}@{s}{s} exit {d} after {d}ms\n", .{
        ui.on(if (ok) .green else .red), if (ok) ui.check else ui.cross, ui.off(),
        ui.on(.cyan),                    id,                             ui.off(),
        outcome.exit_code,               outcome.duration_ms,
    });
    return exitFor(outcome.exit_code);
}

fn probeRange(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    work: std.Io.Dir,
    set: checks.Settings,
    ix: ?*const verdict.Index,
    spec: []const u8,
    command: []const u8,
    launch: checks.Launch,
    cache: ?probe.Cache,
    jobs: usize,
    as_json: bool,
) !u8 {
    const all = try moment.readAll(s, alloc);
    defer moment.freeMoments(alloc, all);
    if (all.len < 2) {
        try w.writeAll("fewer than two moments captured, so there is nothing to bisect\n");
        return 1;
    }

    const range = resolveRangeOrFail(io, alloc, w, s, spec, ix, set);
    defer range.deinit(alloc);
    const from_ix: usize = if (range.from) |f| (try momentIndex(s, all, f)) orelse {
        try w.print("{s}{s}{s} the start of {s}{s}{s} is not a captured moment\n", .{
            ui.on(.red), ui.cross, ui.off(), ui.on(.bold), spec, ui.off(),
        });
        try ui.hint(w, "`sdt moments` lists what was captured; @save and @green always are");
        return 1;
    } else 0;
    const to_ix = (try momentIndex(s, all, range.to)) orelse {
        try w.print("{s}{s}{s} the end of {s}{s}{s} is not a captured moment\n", .{
            ui.on(.red), ui.cross, ui.off(), ui.on(.bold), spec, ui.off(),
        });
        try ui.hint(w, "`sdt moments` lists what was captured; @save and @green always are");
        return 1;
    };
    const lo = @min(from_ix, to_ix);
    const hi = @max(from_ix, to_ix);
    if (lo == hi) {
        try w.writeAll("the range holds a single moment; name two different states\n");
        return 1;
    }

    const width = if (jobs != 0) jobs else probe.parallelism(
        sched.powerOk(alloc, sched.settings(s, alloc)),
        set.budget_percent,
    );
    var runner = probe.Runner{
        .store = s,
        .work_dir = work,
        .moments = all,
        .command = command,
        .launch = launch,
        .cache = cache,
        .jobs = width,
    };
    defer runner.deinit();

    var lo_hex: [16]u8 = undefined;
    var hi_hex: [16]u8 = undefined;
    _ = all[lo].shortId(&lo_hex);
    _ = all[hi].shortId(&hi_hex);

    if (!as_json) {
        try w.print("{s}bisecting {d} moments between @{s} and @{s}, {d} at a time: {s}{s}\n", .{
            ui.on(.dim), hi - lo + 1, lo_hex[0..12], hi_hex[0..12], width, command, ui.off(),
        });
        try w.flush();
    }

    const flip = runner.bisect(lo, hi) catch |e| {
        try reportWorktreeFailure(w, e);
        return 1;
    };
    const runs = runner.sorted();

    var passing: ?usize = null;
    var failing: ?usize = null;
    if (flip) |f| {
        if (runner.known(f.before).?.passes()) {
            passing = f.before;
            failing = f.after;
        } else {
            passing = f.after;
            failing = f.before;
        }
    }

    if (as_json) {
        try w.writeAll("{\"command\":");
        try writeJsonString(w, command);
        try w.writeAll(",\"from\":");
        try writeJsonString(w, lo_hex[0..12]);
        try w.writeAll(",\"to\":");
        try writeJsonString(w, hi_hex[0..12]);
        try w.print(",\"jobs\":{d},\"first_failing\":", .{width});
        try writeJsonMomentId(w, all, failing);
        try w.writeAll(",\"last_passing\":");
        try writeJsonMomentId(w, all, passing);
        try w.writeAll(",\"runs\":[");
        for (runs, 0..) |r, i| {
            if (i != 0) try w.writeAll(",");
            var hex: [16]u8 = undefined;
            _ = all[r.index].shortId(&hex);
            try w.writeAll("{\"moment\":");
            try writeJsonString(w, hex[0..12]);
            try w.print(",\"exit_code\":{d},\"duration_ms\":{d},\"outcome\":\"{s}\",\"cached\":{s}}}", .{
                r.exit_code, r.duration_ms, r.outcome.label(), if (r.cached) "true" else "false",
            });
        }
        try w.writeAll("]}\n");
        return if (flip != null) 0 else 1;
    }

    if (flip == null) {
        try w.print("{s}no flip: exit {d} at @{s} and exit {d} at @{s}{s}\n", .{
            ui.on(.yellow),
            runner.known(lo).?.exit_code,
            lo_hex[0..12],
            runner.known(hi).?.exit_code,
            hi_hex[0..12],
            ui.off(),
        });
        try ui.hint(w, "a bisect needs one end that passes and one that fails");
        return 1;
    }

    const f = flip.?;
    const now_ms = nowMillis(io);
    try w.print("{s}exit flips from {d} to {d} at @{s}{s}\n", .{
        ui.on(.yellow),
        runner.known(f.before).?.exit_code,
        runner.known(f.after).?.exit_code,
        blk: {
            var hex: [16]u8 = undefined;
            _ = all[f.after].shortId(&hex);
            break :blk hex[0..12];
        },
        ui.off(),
    });
    const first = if (f.before > 0 and f.after + 1 >= all.len) f.before - 1 else f.before;
    const last = @min(f.after + 1, all.len - 1);
    for (first..last + 1) |i| {
        try w.writeAll(if (i == f.after) "\xe2\x86\x92 " else "  ");
        try writeMomentRow(w, ix.?, set, now_ms, all[i]);
        if (runner.known(i)) |r| {
            if (r.cached) {
                try w.print("  {s}exit {d}, from the verdict cache{s}", .{ ui.on(.dim), r.exit_code, ui.off() });
            } else {
                try w.print("  {s}exit {d} in {d}ms{s}", .{ ui.on(.dim), r.exit_code, r.duration_ms, ui.off() });
            }
        } else {
            try w.print("  {s}not run{s}", .{ ui.on(.dim), ui.off() });
        }
        try w.writeAll("\n");
    }

    var ran: usize = 0;
    var cached: usize = 0;
    for (runs) |r| {
        if (r.cached) cached += 1 else ran += 1;
    }
    var pass_hex: [16]u8 = undefined;
    var fail_hex: [16]u8 = undefined;
    _ = all[passing.?].shortId(&pass_hex);
    _ = all[failing.?].shortId(&fail_hex);
    if (passing.? < failing.?) {
        try w.print("last passing {s}@{s}{s}, first failing {s}@{s}{s}  {s}({d} run{s}, {d} from the cache){s}\n", .{
            ui.on(.cyan), pass_hex[0..12], ui.off(),
            ui.on(.cyan), fail_hex[0..12], ui.off(),
            ui.on(.dim),  ran,             if (ran == 1) "" else "s",
            cached,       ui.off(),
        });
        try w.print("{s}hint:{s} `sdt probe @{s} -- {s}` shows the failing output; `sdt rewind @{s}` goes back to the passing state\n", .{
            ui.on(.dim), ui.off(), fail_hex[0..12], command, pass_hex[0..12],
        });
    } else {
        try w.print("last failing {s}@{s}{s}, first passing {s}@{s}{s}  {s}({d} run{s}, {d} from the cache){s}\n", .{
            ui.on(.cyan), fail_hex[0..12], ui.off(),
            ui.on(.cyan), pass_hex[0..12], ui.off(),
            ui.on(.dim),  ran,             if (ran == 1) "" else "s",
            cached,       ui.off(),
        });
        try w.print("{s}hint:{s} `sdt show @{s}` is the change that made it pass; `sdt probe @{s} -- {s}` shows the last failing output\n", .{
            ui.on(.dim), ui.off(), pass_hex[0..12], fail_hex[0..12], command,
        });
    }
    return 0;
}

fn writeJsonMomentId(w: *std.Io.Writer, all: []const moment.Moment, at: ?usize) !void {
    const i = at orelse return w.writeAll("null");
    var hex: [16]u8 = undefined;
    _ = all[i].shortId(&hex);
    try writeJsonString(w, hex[0..12]);
}

fn cmdGradeRef(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    work: std.Io.Dir,
    git_ref: []const u8,
    git_repo: []const u8,
    tier: verdict.Tier,
    as_json: bool,
) !u8 {
    const shown = if (git_ref.len != 0) git_ref else "HEAD";

    const set = checks.settings(s, alloc);
    defer set.deinit(alloc);
    if (!set.has(tier)) {
        try w.print("{s}{s}{s} no {s} check configured, so there is nothing to grade with\n", .{
            ui.on(.red), ui.cross, ui.off(), tier.label(),
        });
        try ui.hint(w, "set one with `sdt config check \"zig build test\"`");
        return grade.exit_no_check;
    }

    const change_oid = git.importRefChange(
        s,
        git_repo,
        if (git_ref.len != 0) git_ref else null,
    ) catch |e| {
        try w.print("{s}{s}{s} could not resolve {s}{s}{s} in {s}: {s}\n", .{
            ui.on(.red),  ui.cross,      ui.off(),
            ui.on(.bold), shown,         ui.off(),
            git_repo,     @errorName(e),
        });
        try ui.hint(w, "pass `--repo <path>` for a git repo other than this one");
        return grade.exit_ungraded;
    };

    const rules = warrant.pathRules(s, alloc);
    defer rules.deinit(alloc);
    const ctx = gradeContext(alloc, s, work, set, rules);
    const v = try grade.gradeChange(ctx, change_oid, tier);

    var change_buf: [Oid.len * 2]u8 = undefined;
    var tree_buf: [Oid.len * 2]u8 = undefined;
    const change_hex = shortHex(change_oid, &change_buf);
    const tree_hex = shortHex(v.tree, &tree_buf);

    if (as_json) {
        try w.writeAll("{\"ref\":");
        try writeJsonString(w, shown);
        try w.writeAll(",\"repo\":");
        try writeJsonString(w, git_repo);
        try w.writeAll(",\"change\":");
        try writeJsonString(w, change_hex);
        try w.writeAll(",\"tree\":");
        try writeJsonString(w, tree_hex);
        try w.print(",\"tier\":\"{s}\",\"result\":\"{s}\",\"exit_code\":{d},\"duration_ms\":{d}", .{
            v.tier.label(), v.result.label(), v.exit_code, v.duration_ms,
        });
        try w.print(",\"independence\":\"{s}\",\"relevance_hit\":{d},\"relevance_total\":{d}", .{
            v.independence.label(), v.relevance_hit, v.relevance_total,
        });
        try w.print(",\"discrimination\":\"{s}\",\"hollow\":{s}", .{
            v.discrimination.label(), if (v.isHollow()) "true" else "false",
        });
        try w.print(",\"status\":\"{s}\",\"outcome\":\"{s}\"}}\n", .{
            @tagName(grade.statusOf(v)), v.outcome.label(),
        });
        return (grade.Report{ .status = grade.statusOf(v), .v = v, .tier = tier, .ran = 1 }).exitCode();
    }

    const colour: ui.Color = if (v.result == .green) .green else .red;
    try w.print("{s}{s}{s} {s}{s}{s} in {s}\n", .{
        ui.on(colour), if (v.result == .green) ui.check else ui.cross, ui.off(),
        ui.on(.bold),  shown,                                          ui.off(),
        git_repo,
    });
    try warrant.render(w, change_hex, v);
    if (v.result == .red) {
        try w.print("  exit {d} after {d}ms\n", .{ v.exit_code, v.duration_ms });
    }
    if (v.isHollow()) {
        try ui.hint(w, "green, but the warrant says this green proves little");
    } else if (v.independence == .unknown and v.discrimination == .unknown) {
        try ui.hint(w, "no attribution for these commits, so the warrant is unknown rather than clean");
    }
    return (grade.Report{ .status = grade.statusOf(v), .v = v, .tier = tier, .ran = 1 }).exitCode();
}

// Resolve a revision to the full git sha the remote knows it by. `lookupGitRef`
// answers in sdt ids and `branchTipHex` only takes a branch name, so the git
// side of the question is asked of git.
fn gitShaOf(alloc: std.mem.Allocator, repo_path: []const u8, spec: []const u8) !?[]u8 {
    if (try git.resolveCommitHex(alloc, repo_path, spec)) |sha| return try alloc.dupe(u8, &sha);
    const peeled = try std.fmt.allocPrint(alloc, "{s}^{{commit}}", .{spec});
    defer alloc.free(peeled);
    const out = proc.capture(
        alloc,
        &.{ "git", "-C", repo_path, "rev-parse", "--verify", "--quiet", peeled },
        "",
    ) catch return null;
    defer out.deinit(alloc);
    if (!out.ok()) return null;
    const sha = std.mem.trim(u8, out.stdout, " \t\r\n");
    if (!attest.isFullSha(sha)) return null;
    return try alloc.dupe(u8, sha);
}

/// Tell a git host what this tree's warrant says. The status is a label, not a
/// gate: whoever configures branch protection decides what to do with it, and
/// a hollow green posts as a success that says out loud that it is hollow.
/// Nothing here runs unless the user typed `sdt attest`.
fn cmdAttest(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !u8 {
    var s = (try openRepo(io, alloc, w)) orelse return 0;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    const repo_abs = try work.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(repo_abs);

    var git_ref: []const u8 = "HEAD";
    var remote_name: []const u8 = "origin";
    var tier: verdict.Tier = .full;
    var dry_run = false;
    var as_json = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (eq(a, "--dry-run")) {
            dry_run = true;
        } else if (eq(a, "--json")) {
            as_json = true;
        } else if (eq(a, "--fast")) {
            tier = .fast;
        } else if (eq(a, "--full")) {
            tier = .full;
        } else if (eq(a, "--remote")) {
            i += 1;
            if (i < rest.len) remote_name = rest[i];
        } else if (a.len != 0 and a[0] != '-') {
            git_ref = a;
        }
    }

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    if (!set.has(tier)) {
        try w.print("{s}{s}{s} no {s} check configured, so there is nothing to attest to\n", .{
            ui.on(.red), ui.cross, ui.off(), tier.label(),
        });
        try ui.hint(w, "set one with `sdt config check \"zig build test\"`");
        return grade.exit_no_check;
    }

    const sha = (try gitShaOf(alloc, repo_abs, git_ref)) orelse {
        try w.print("{s}{s}{s} could not resolve {s}{s}{s} to a git commit here\n", .{
            ui.on(.red),  ui.cross, ui.off(),
            ui.on(.bold), git_ref,  ui.off(),
        });
        try ui.hint(w, "a status attaches to a git sha, so the change has to exist in .git first");
        return grade.exit_ungraded;
    };
    defer alloc.free(sha);

    const remote_url = (try resolveRemote(io, alloc, &s, remote_name)) orelse {
        try w.print("unknown remote '{s}'. pass `--remote <name>`, or set it in git\n", .{remote_name});
        return grade.exit_ungraded;
    };
    defer alloc.free(remote_url);

    const target = (try attest.targetFromRemote(alloc, remote_url)) orelse {
        try w.print("{s}{s}{s} remote '{s}' is not a hosted repository, so there is nowhere to post\n", .{
            ui.on(.red), ui.cross, ui.off(), remote_name,
        });
        return grade.exit_ungraded;
    };
    defer target.deinit(alloc);

    const change_oid = git.importRefChange(&s, repo_abs, git_ref) catch |e| {
        try w.print("{s}{s}{s} could not read {s}{s}{s} out of git: {s}\n", .{
            ui.on(.red),   ui.cross, ui.off(),
            ui.on(.bold),  git_ref,  ui.off(),
            @errorName(e),
        });
        return grade.exit_ungraded;
    };

    const change = try s.readChange(change_oid);
    defer object.freeChange(alloc, change);

    var ix = try verdict.Index.load(&s, alloc);
    defer ix.deinit();
    const cached = ix.best(
        change.tree,
        verdict.commandHash(set.command(.fast)),
        verdict.commandHash(set.command(.full)),
    );

    const v = cached orelse blk: {
        const rules = warrant.pathRules(&s, alloc);
        defer rules.deinit(alloc);
        const ctx = gradeContext(alloc, &s, work, set, rules);
        break :blk try grade.gradeChange(ctx, change_oid, tier);
    };

    var desc_buf: [attest.max_description]u8 = undefined;
    const description = attest.describe(&desc_buf, v);
    var ctx_buf: [32]u8 = undefined;
    const context = attest.contextFor(&ctx_buf, v.tier);
    const state = attest.stateFor(v);

    const url = attest.statusUrl(alloc, target, sha) catch {
        try w.print("{s}{s}{s} {s} is not a full git sha\n", .{ ui.on(.red), ui.cross, ui.off(), sha });
        return grade.exit_ungraded;
    };
    defer alloc.free(url);

    const exit_result: u8 = if (v.result == .green) grade.exit_green else grade.exit_red;

    if (dry_run) {
        if (as_json) {
            try attestJson(w, url, context, state, description, v, null);
        } else {
            try w.print("{s}would POST{s} {s}\n", .{ ui.on(.dim), ui.off(), url });
            try w.print("  {s}{s}{s}  {s}  {s}\n", .{
                ui.on(.cyan), context, ui.off(), state.label(), description,
            });
        }
        return exit_result;
    }

    const tok = attest.envToken() orelse {
        try w.print("{s}{s}{s} no token, so nothing was sent\n", .{ ui.on(.red), ui.cross, ui.off() });
        try ui.hint(w, "set SDT_GITHUB_TOKEN (or GITHUB_TOKEN) to a token with `repo:status`; `--dry-run` shows what would go");
        return attest.exit_no_token;
    };
    const token = std.mem.span(tok);
    if (token.len == 0) {
        try w.print("{s}{s}{s} the token in the environment is empty, so nothing was sent\n", .{
            ui.on(.red), ui.cross, ui.off(),
        });
        return attest.exit_no_token;
    }

    const body = try attest.buildBody(alloc, state, context, description);
    defer alloc.free(body);

    const code = attest.post(alloc, url, token, body) catch |e| {
        try w.print("{s}{s}{s} could not reach {s}: {s}\n", .{
            ui.on(.red), ui.cross, ui.off(), target.api_base, @errorName(e),
        });
        return attest.exit_network;
    };
    if (code < 200 or code >= 300) {
        try w.print("{s}{s}{s} {s} refused the status (HTTP {d})\n", .{
            ui.on(.red), ui.cross, ui.off(), target.api_base, code,
        });
        try ui.hint(w, "the token needs `repo:status` here, and the commit has to be pushed already");
        return attest.exit_network;
    }

    if (as_json) {
        try attestJson(w, url, context, state, description, v, code);
        return exit_result;
    }

    const colour: ui.Color = if (v.result == .green) .green else .red;
    try w.print("{s}{s}{s} {s}{s}{s} on {s}{s}{s}\n", .{
        ui.on(colour), if (v.result == .green) ui.check else ui.cross, ui.off(),
        ui.on(.cyan),  context,                                        ui.off(),
        ui.on(.bold),  sha[0..12],                                     ui.off(),
    });
    try w.print("  {s}\n", .{description});
    if (v.isHollow()) {
        try ui.hint(w, "posted as a success, and the description says the green proves little");
    }
    return exit_result;
}

fn attestJson(
    w: *std.Io.Writer,
    url: []const u8,
    context: []const u8,
    state: attest.State,
    description: []const u8,
    v: verdict.Verdict,
    code: ?u16,
) !void {
    try w.writeAll("{\"url\":");
    try writeJsonString(w, url);
    try w.writeAll(",\"context\":");
    try writeJsonString(w, context);
    try w.print(",\"state\":\"{s}\",\"description\":", .{state.label()});
    try writeJsonString(w, description);
    try w.print(",\"result\":\"{s}\",\"tier\":\"{s}\",\"hollow\":{s},\"http_status\":", .{
        v.result.label(), v.tier.label(), if (v.isHollow()) "true" else "false",
    });
    if (code) |c| {
        try w.print("{d}}}\n", .{c});
    } else {
        try w.writeAll("null}\n");
    }
}

fn cmdDoctor(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);

    try w.print("{s}superdetermine doctor{s}\n\n", .{ ui.on(.bold), ui.off() });

    const mset = moment.settings(&s, alloc);
    const count = moment.count(&s, alloc) catch 0;
    const work_abs = try work.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(work_abs);
    const status = sched.agentStatus(io, alloc, work_abs) catch .unsupported;
    // `moments.enabled` governs only the polling loop. Commands capture on
    // demand regardless, so reporting a bare "off" beside a moment count would
    // read as a contradiction.
    try w.print("  capture      {s} ({d} moment{s}, keyframe every {d})\n", .{
        if (mset.enabled and status == .installed) "continuous" else "on demand",
        count,
        if (count == 1) "" else "s",
        mset.keyframe_interval,
    });
    if (mset.enabled and status == .installed) {
        try w.print("               polling every {d}ms\n", .{mset.interval_ms});
    }

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    if (!set.enabled) {
        try w.writeAll("  checks       none configured, so nothing is ever run\n");
    } else {
        if (set.has(.fast)) try w.print("  checks.fast  {s}\n", .{set.fast});
        if (set.has(.full)) try w.print("  checks.full  {s}\n", .{set.full});
        try w.print("  budget       {d}% of one core, nice {d}, battery floor {d}%\n", .{
            set.budget_percent, set.nice, set.battery_floor,
        });
    }

    // Read-set tracing, probed here rather than assumed, since the honest
    // answer differs per filesystem.
    const av = tracer.detect(io, alloc, work, work_abs);
    const tracer_colour: ui.Color = if (av.mode.isExact()) .green else .yellow;
    try w.print("  read-sets    {s}{s}{s} ({s})\n", .{
        ui.on(tracer_colour), av.mode.label(), ui.off(), av.reason,
    });
    if (!av.mode.isExact()) {
        try ui.hint(w, "every tracked file is assumed read, which costs extra runs but is never wrong");
    }

    try w.print("  background   {s}\n", .{switch (status) {
        .installed => "on, via launchd, with no resident process",
        .not_installed => "off (`sdt grade --on`, or run `sdt watch`)",
        .unsupported => "not available here; use `sdt watch` in a terminal",
    }});

    // Deleting a worktree does not unregister the agent watching it, so this is
    // where the ones left pointing at repos that no longer exist are collected.
    const pruned = sched.prune(io, alloc);
    if (pruned != 0) {
        try w.print("               retired {d} agent{s} whose repo no longer exists\n", .{
            pruned, if (pruned == 1) "" else "s",
        });
    }

    if (work.access(io, ".git", .{})) |_| {
        if (git.colocatedSyncOn(&s, work)) {
            const branch = s.headBranch() catch try alloc.dupe(u8, "?");
            defer alloc.free(branch);
            var head_buf: [256]u8 = undefined;
            try w.writeAll("  git facade   on: ");
            if (git.colocatedHead(&s, work_abs, &head_buf)) |gh| {
                try w.print("git is on {s}, ", .{gh});
            } else {
                try w.writeAll("git HEAD is detached, ");
            }
            switch (git.colocatedState(&s, work_abs, null)) {
                .in_step => try w.print("in step with sdt {s}\n", .{branch}),
                .rewritten => try w.print("sdt rewrote {s}; the next save re-mirrors it\n", .{branch}),
                .foreign => {
                    try w.print("{s}{s} {d} commit{s} there {s} not in sdt{s}\n", .{
                        ui.on(.yellow),
                        ui.warn,
                        git.at_risk.total,
                        if (git.at_risk.total == 1) "" else "s",
                        if (git.at_risk.total == 1) "is" else "are",
                        ui.off(),
                    });
                    try ui.hint(w, "               `sdt import .` takes them; `sdt sync . --force` makes git match sdt instead");
                },
                .unavailable => try w.print("nothing saved on sdt {s} yet\n", .{branch}),
            }
            try ui.hint(w, "               commits, branches and checkouts made through git are absorbed on the next tick or command");
        } else {
            try w.writeAll("  git facade   off\n");
            try ui.hint(w, "               `sdt config git-sync on` mirrors every save into .git and absorbs what git-only apps do there");
        }
    } else |_| {
        try w.writeAll("  git facade   no colocated .git\n");
    }

    const verdicts = try verdict.readAll(&s, alloc);
    defer alloc.free(verdicts);
    var greens: usize = 0;
    var hollow: usize = 0;
    for (verdicts) |v| {
        if (v.isGreen()) greens += 1;
        if (v.isHollow()) hollow += 1;
    }
    try w.print("  verdicts     {d} recorded, {d} green", .{ verdicts.len, greens });
    if (hollow != 0) {
        try w.print(", {s}{d} green but hollow{s}", .{ ui.on(.yellow), hollow, ui.off() });
    }
    try w.writeAll("\n");

    if (lazy.census(&s, alloc)) |c| {
        var held_buf: [32]u8 = undefined;
        var full_buf: [32]u8 = undefined;
        if (c.thin) {
            try w.print("  store        {s}thin{s}: {d} of {d} chunks held, {s} on disk, about {s} in full\n", .{
                ui.on(.cyan),                           ui.off(),
                c.held,                                 c.referenced,
                ui.humanBytes(c.held_bytes, &held_buf), ui.humanBytes(c.full_bytes, &full_buf),
            });
            var srcs = lazy.sources(&s, alloc) catch null;
            defer if (srcs) |*x| x.deinit();
            if (srcs) |x| {
                if (x.items.len == 0) {
                    try w.print("               {s}{s} no source to fetch from: `sdt config sources <host:port|path|link>`{s}\n", .{
                        ui.on(.yellow), ui.warn, ui.off(),
                    });
                } else {
                    try w.writeAll("               sources: ");
                    for (x.items, 0..) |src, i| {
                        var lbuf: [96]u8 = undefined;
                        if (i != 0) try w.writeAll(", ");
                        try w.writeAll(src.label(&lbuf));
                    }
                    try w.writeAll("\n");
                }
            }
            if (c.held < c.referenced) {
                try ui.hint(w, "               `sdt fetch --all` fills it and turns thin off");
            }
        } else {
            try w.print("  store        full: {d} chunks, {s} on disk\n", .{ c.held, ui.humanBytes(c.held_bytes, &held_buf) });
        }
    } else |_| {}

    const op_heads = opdag.heads(&s, alloc) catch try alloc.alloc(Oid, 0);
    defer alloc.free(op_heads);
    try w.print("  op-log       {d} head{s}\n", .{ op_heads.len, if (op_heads.len == 1) "" else "s" });
    if (divergence(alloc, &s)) |v| {
        defer v.deinit(alloc);
        for (v.refs) |r| {
            if (!r.diverged()) continue;
            try w.print("               {s}{s} branch {s} diverged: {d} tips{s}\n", .{
                ui.on(.yellow), ui.warn, r.name, r.tips.len, ui.off(),
            });
        }
        try ui.hint(w, "               `sdt branch` lists every tip; `sdt point <ref>` keeps one");
    }

    // Every log reader skips the lines it cannot parse, so one bad byte never
    // takes the whole history down — and so the loss never surfaces anywhere
    // either. This is where it surfaces.
    if (integrity.inspect(&s, alloc)) |report| {
        defer report.deinit(alloc);
        const total = report.lines();
        if (report.clean()) {
            try w.print("  integrity    {d} log line{s}, all readable\n", .{
                total, if (total == 1) "" else "s",
            });
        } else {
            try w.print("  integrity    {s}{s} {d} of {d} log lines unreadable{s}\n", .{
                ui.on(.yellow), ui.warn, report.unreadable(), total, ui.off(),
            });
            for (report.logs) |log| {
                if (log.unreadable() == 0) continue;
                try w.print("               {s}: ", .{log.path});
                if (log.torn != 0) try w.print("{d} torn", .{log.torn});
                if (log.torn != 0 and log.malformed != 0) try w.writeAll(", ");
                if (log.malformed != 0) try w.print("{d} malformed", .{log.malformed});
                try w.print(" of {d} lines\n", .{log.lines});
                for (log.spans, 0..) |sp, i| {
                    if (i == 4) {
                        try w.print("                 and {d} more\n", .{log.spans.len - 4});
                        break;
                    }
                    if (sp.lines() == 1) {
                        try w.print("                 line {d} {s}", .{ sp.from_line, sp.kind.label() });
                    } else {
                        try w.print("                 lines {d}-{d} {s}", .{ sp.from_line, sp.to_line, sp.kind.label() });
                    }
                    const gap_ms = sp.gapMs();
                    if (gap_ms > 0) {
                        const gap_s: u64 = @intCast(@divTrunc(gap_ms, 1000));
                        if (gap_s < 3600) {
                            try w.print(", {d}m{d:0>2}s of history missing", .{ gap_s / 60, gap_s % 60 });
                        } else {
                            try w.print(", {d}h{d:0>2}m of history missing", .{ gap_s / 3600, (gap_s / 60) % 60 });
                        }
                    }
                    try w.writeAll("\n");
                }
            }
            try ui.hint(w, "               torn is an append a crash cut short; malformed is a writer bug");
        }
    } else |_| {}
}

fn cmdRecap(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();

    var as_json = false;
    var spec: []const u8 = "";
    for (rest) |a| {
        if (eq(a, "--json")) as_json = true else if (spec.len == 0 and a.len != 0 and a[0] != '-') spec = a;
    }

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    var ix = try verdict.Index.load(&s, alloc);
    defer ix.deinit();

    const all = try moment.readAll(&s, alloc);
    defer moment.freeMoments(alloc, all);
    if (all.len == 0) {
        try w.writeAll("nothing captured yet, so nothing to recap\n");
        return;
    }

    // A range narrows the window; without one the recap covers all of history.
    var from: usize = 0;
    if (spec.len != 0) {
        const range = resolveRangeOrFail(io, alloc, w, &s, spec, &ix, set);
        defer range.deinit(alloc);
        if (range.from) |f| {
            if (f.target == .at) {
                for (all, 0..) |m, i| {
                    if (std.mem.eql(u8, &m.id, &f.target.at.id)) {
                        from = i;
                        break;
                    }
                }
            }
        }
    }

    const report = try recap.build(
        &s,
        alloc,
        all[from..],
        &ix,
        verdict.commandHash(set.command(.fast)),
        verdict.commandHash(set.command(.full)),
    );
    defer report.deinit(alloc);

    if (as_json) try recap.renderJson(w, report) else try recap.render(w, report);
}

fn cmdSuper(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();

    const items = try superpose.list(&s, alloc);
    defer superpose.freeAll(alloc, items);

    if (items.len == 0) {
        try w.writeAll("nothing is superposed\n");
        return;
    }

    // renderStatus already names the path, so the caller must not repeat it.
    for (items) |sp| {
        if (rest.len != 0 and !eq(rest[0], sp.path)) continue;
        try superpose.renderStatus(w, &.{sp}, null);
    }
    try ui.hint(w, "`sdt collapse <path> A` keeps one; the other is never deleted");
}

fn cmdCollapse(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1) {
        try w.writeAll("usage: sdt collapse <path> <A|B|--greenest|--edit>\n");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    captureBefore(io, alloc, &s);
    var work = try openWork(io);
    defer work.close(io);

    const path = rest[0];
    var choice: superpose.Choice = .{ .label = 'A' };
    if (rest.len >= 2) {
        if (eq(rest[1], "--greenest")) {
            choice = .greenest;
        } else if (eq(rest[1], "--edit")) {
            // Neither candidate: whatever is in the worktree right now wins.
            const data = work.readFileAlloc(io, path, alloc, .unlimited) catch {
                try w.print("could not read {s} to use as the resolution\n", .{path});
                return;
            };
            defer alloc.free(data);
            choice = .{ .edit = data };
        } else if (rest[1].len == 1) {
            choice = .{ .label = std.ascii.toUpper(rest[1][0]) };
        }
    }

    const set = checks.settings(&s, alloc);
    defer set.deinit(alloc);
    var ix = try verdict.Index.load(&s, alloc);
    defer ix.deinit();
    const ev = superpose.Evidence{
        .index = &ix,
        .command_fast = verdict.commandHash(set.command(.fast)),
        .command_full = verdict.commandHash(set.command(.full)),
    };

    const outcome = superpose.collapse(&s, work, alloc, path, choice, ev) catch |e| switch (e) {
        superpose.Error.NotSuperposed => {
            try w.print("{s} is not superposed\n", .{path});
            return;
        },
        superpose.Error.NoSuchCandidate => {
            try w.print("no such candidate for {s}\n", .{path});
            return;
        },
        else => return e,
    };

    switch (outcome) {
        .chosen => try w.print("{s}{s}{s} collapsed {s}\n", .{ ui.on(.green), ui.check, ui.off(), path }),
        .edited => try w.print("{s}{s}{s} collapsed {s} to your own edit\n", .{ ui.on(.green), ui.check, ui.off(), path }),
        .fell_back_to_primary => {
            try w.print("{s}{s}{s} no verdict to choose by, so kept the primary for {s}\n", .{
                ui.on(.yellow), ui.warn, ui.off(), path,
            });
        },
    }
    // Accurate rather than flattering: undo puts the file back, but the path
    // does not become superposed again. Nothing is lost either way, because the
    // losing candidate is still a blob in the store.
    try ui.hint(w, "`sdt undo` puts the file back; the losing version stays in the store");
}

fn cmdNote(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 2) {
        try w.writeAll("usage: sdt note <file>:<line> <text>\n");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();

    const target = live.parseNoteTarget(rest[0]) catch {
        try w.print("expected <file>:<line>, got {s}\n", .{rest[0]});
        return;
    };

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (rest[1..], 0..) |part, i| {
        if (i != 0) try text.append(alloc, ' ');
        try text.appendSlice(alloc, part);
    }

    try live.recordNote(&s, .{
        .path = target.path,
        .line = target.line,
        .text = text.items,
    }, nowMillis(io));
    try w.print("{s}{s}{s} noted {s}:{d}\n", .{ ui.on(.green), ui.check, ui.off(), target.path, target.line });
}

fn cmdNotes(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const list = try live.notes(&s, alloc);
    defer live.freeNotes(alloc, list);
    if (list.len == 0) {
        try w.writeAll("no notes\n");
        return;
    }
    for (list) |n| {
        try w.print("{s}{s}:{d}{s}  {s}\n", .{ ui.on(.cyan), n.path, n.line, ui.off(), n.text });
    }
}

fn resolveOps(alloc: std.mem.Allocator, s: *Store) void {
    _ = opdag.resolve(s, alloc) catch {};
}

fn divergence(alloc: std.mem.Allocator, s: *Store) ?opdag.View {
    const hs = opdag.heads(s, alloc) catch return null;
    const n = hs.len;
    alloc.free(hs);
    if (n == 0) return null;

    var view = opdag.currentView(s, alloc) catch return null;
    if (!view.diverged()) {
        view.deinit(alloc);
        return null;
    }
    return view;
}

/// Capture the working tree before a command that will change it.
///
/// Not used by `save`: a save already writes an addressable change, so
/// capturing first would walk and hash the whole tree twice for nothing.
///
/// Every mutating command is a defensive capture point: whatever the command
/// then does, the state it was asked to leave stays addressable as a moment, so
/// `sdt back` and `@~1` reach it even if the command itself has no undo of its
/// own. Failure is deliberately silent — a capture that cannot happen must
/// never stop the command the user actually asked for.
fn captureBefore(io: std.Io, alloc: std.mem.Allocator, s: *Store) void {
    resolveOps(alloc, s);
    var work = openWork(io) catch return;
    defer work.close(io);
    const r = moment.capture(s, work, .command, momentSettings(s, alloc)) catch return;
    if (r == .captured) alloc.free(r.captured.branch);
}

fn cmdUndo(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);
    var undo_work = openWork(io) catch null;
    defer if (undo_work) |*d| d.close(io);
    oplog.undo(&s, undo_work) catch |e| switch (e) {
        error.NothingToUndo => {
            try w.writeAll("nothing to undo\n");
            return;
        },
        else => return e,
    };
    try w.writeAll("undone\n");
    try mirrorRewriteToGit(io, alloc, w, &s);
}

fn cmdRedo(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);
    var redo_work = openWork(io) catch null;
    defer if (redo_work) |*d| d.close(io);
    oplog.redo(&s, redo_work) catch |e| switch (e) {
        error.NothingToRedo => {
            try w.writeAll("nothing to redo\n");
            return;
        },
        else => return e,
    };
    try w.writeAll("redone\n");
    try mirrorRewriteToGit(io, alloc, w, &s);
}

const GitOp = enum { import, export_, sync };

fn cmdGit(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8, op: GitOp) !void {
    var force = false;
    var target_opt: ?[]const u8 = null;
    var branch_opt: ?[]const u8 = null;
    var gi: usize = 0;
    while (gi < rest.len) : (gi += 1) {
        const a = rest[gi];
        if (eq(a, "-f") or eq(a, "--force")) {
            force = true;
        } else if (eq(a, "--branch")) {
            gi += 1;
            if (gi < rest.len) branch_opt = rest[gi];
        } else if (a.len != 0 and a[0] == '-') {
            try w.print("unknown option '{s}'\n", .{a});
            return;
        } else if (target_opt == null) {
            target_opt = a;
        } else if (branch_opt == null) {
            branch_opt = a;
        }
    }
    const target = target_opt orelse {
        try w.writeAll("usage: sdt <import|export|sync> <path> [branch] [--force]\n");
        return;
    };
    if (force and op == .import) {
        try w.writeAll("--force applies to export and sync, not import\n");
        return;
    }
    if (branch_opt != null and op == .import) {
        try w.writeAll("a branch argument applies to export and sync, not import\n");
        return;
    }
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);

    switch (op) {
        .import => {
            git.importAll(&s, target, null) catch {
                try w.writeAll("git import failed (is that a git repo with commits?)\n");
                return;
            };
            // importAll sets HEAD to the git repo's branch, so read it afterward.
            const branch = try s.headBranch();
            defer alloc.free(branch);
            const tip: Oid = s.readRef(branch) catch Oid.zero();
            oplog.record(&s, .{ .kind = .import, .branch = branch, .prev = Oid.zero(), .new = tip, .timestamp = nowSeconds(io) }) catch {};
            var buf: [Oid.len * 2]u8 = undefined;
            try w.print("imported git repo (full history, all branches + tags); on {s} at {s}\n", .{ branch, shortHex(tip, &buf) });
        },
        .export_ => {
            // Refuse while anything is superposed. A superposed path holds more
            // than one real version, and exporting would silently pick one and
            // present it to git as the answer.
            const n = superpose.count(&s, alloc) catch 0;
            if (n != 0) {
                try w.print("{s}{s}{s} {d} path{s} still superposed\n", .{
                    ui.on(.red), ui.cross, ui.off(), n, if (n == 1) "" else "s",
                });
                try ui.hint(w, "`sdt super` lists them; `sdt collapse <path> <A|B>` picks one");
                return;
            }
            if (branch_opt) |b| {
                git.exportHeadToForced(&s, target, b, force) catch |e| {
                    if (e == git.Error.NotFastForward) {
                        try reportNotFastForward(w, git.at_risk.branch(), "sdt export <path> --force");
                        return;
                    }
                    try w.writeAll("git export failed\n");
                    try reportGitError(w);
                    return;
                };
                if (force) {
                    try w.print("exported superdetermine HEAD to git branch {s} at {s}, replacing what was there\n", .{ b, target });
                } else {
                    try w.print("exported superdetermine HEAD to git branch {s} at {s}\n", .{ b, target });
                }
            } else {
                git.exportAllForced(&s, target, force) catch |e| {
                    if (e == git.Error.NotFastForward) {
                        try reportNotFastForward(w, git.at_risk.branch(), "sdt export <path> --force");
                        return;
                    }
                    try w.writeAll("git export failed\n");
                    try reportGitError(w);
                    return;
                };
                if (force) {
                    try w.print("exported superdetermine (full history, all branches + tags) to git at {s}, replacing what was there\n", .{target});
                } else {
                    try w.print("exported superdetermine (full history, all branches + tags) to git at {s}\n", .{target});
                }
            }
        },
        .sync => {
            git.syncColocatedForced(&s, target, branch_opt, force) catch |e| {
                if (e == git.Error.NotFastForward) {
                    try reportNotFastForward(w, git.at_risk.branch(), "sdt sync <path> --force");
                    return;
                }
                try w.writeAll("sync failed\n");
                try reportGitError(w);
                return;
            };
            if (force) {
                try w.print("synced superdetermine HEAD into .git at {s}, replacing what was there\n", .{target});
            } else {
                try w.print("synced superdetermine HEAD into .git at {s}\n", .{target});
            }
        },
    }
}

fn isUrl(s: []const u8) bool {
    return std.mem.indexOf(u8, s, "://") != null or
        std.mem.startsWith(u8, s, "git@") or
        std.mem.startsWith(u8, s, "ssh://");
}

fn isApricotRemote(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "https://") or std.mem.startsWith(u8, s, "http://");
}

// Resolve a remote NAME (e.g. "origin") to a URL: a literal URL passes through;
// otherwise look it up in the colocated .git/config, then gr's own config
// (`remote.<name>.url`). Caller frees. null if it can't be resolved.
fn resolveRemote(io: std.Io, alloc: std.mem.Allocator, s: *Store, name: []const u8) !?[]u8 {
    if (isUrl(name)) return try alloc.dupe(u8, name);
    if (try gitConfigRemoteUrl(io, alloc, name)) |u| return u;
    var kbuf: [128]u8 = undefined;
    const key = std.fmt.bufPrint(&kbuf, "remote.{s}.url", .{name}) catch return null;
    return config.get(s, alloc, key) catch null;
}

// Parse `url = ...` from the `[remote "<name>"]` section of .git/config.
fn gitConfigRemoteUrl(io: std.Io, alloc: std.mem.Allocator, name: []const u8) !?[]u8 {
    const data = std.Io.Dir.cwd().readFileAlloc(io, ".git/config", alloc, .unlimited) catch return null;
    defer alloc.free(data);
    var hdr_buf: [128]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "[remote \"{s}\"]", .{name}) catch return null;
    var in_section = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            in_section = std.mem.eql(u8, line, hdr);
            continue;
        }
        if (!in_section) continue;
        if (std.mem.startsWith(u8, line, "url")) {
            if (std.mem.indexOfScalar(u8, line, '=')) |eqi| {
                const v = std.mem.trim(u8, line[eqi + 1 ..], " \t\r");
                if (v.len != 0) return try alloc.dupe(u8, v);
            }
        }
    }
    return null;
}

// The branch a colocated .git is on (from .git/HEAD), so `sdt push` targets the
// same branch git uses (e.g. `master`). Caller frees. null if not colocated.
fn colocatedGitBranch(io: std.Io, alloc: std.mem.Allocator) ?[]u8 {
    const data = std.Io.Dir.cwd().readFileAlloc(io, ".git/HEAD", alloc, .unlimited) catch return null;
    defer alloc.free(data);
    const trimmed = std.mem.trim(u8, data, " \t\r\n");
    const prefix = "ref: refs/heads/";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    return alloc.dupe(u8, trimmed[prefix.len..]) catch null;
}

// Branch to push/pull: explicit arg > colocated git branch > gr's current branch.
fn targetBranch(io: std.Io, alloc: std.mem.Allocator, s: *Store, explicit: ?[]const u8) ![]u8 {
    if (explicit) |b| return alloc.dupe(u8, b);
    if (colocatedGitBranch(io, alloc)) |b| return b;
    return s.headBranch();
}

// Print whatever libgit2 (or sdt) said about the last failure. Silence is worse
// than a raw message: it leaves the user with nothing to act on.
fn reportGitError(w: *std.Io.Writer) !void {
    const msg = git.lastError();
    if (msg.len == 0) return;
    try w.print("  {s}{s}{s}\n", .{ ui.on(.dim), msg, ui.off() });
}

// Name the commits that would have been dropped. The branch is left untouched.
fn reportNotFastForward(w: *std.Io.Writer, branch: []const u8, remedy: []const u8) !void {
    const r = &git.at_risk;
    try w.print("{s}{s}{s} refusing to move {s}{s}{s} in .git: {d} commit{s} there {s} not in superdetermine\n", .{
        ui.on(.red),  ui.cross,                      ui.off(),
        ui.on(.bold), branch,                        ui.off(),
        r.total,      if (r.total == 1) "" else "s", if (r.total == 1) "is" else "are",
    });
    var i: usize = 0;
    while (i < r.shown) : (i += 1) {
        const id = r.id(i);
        try w.print("  {s}{s}{s}  {s}\n", .{ ui.on(.cyan), id[0..12], ui.off(), r.subject(i) });
    }
    if (r.total > r.shown) try w.print("  {s}... and {d} more{s}\n", .{ ui.on(.dim), r.total - r.shown, ui.off() });
    try w.print("  {s}hint:{s} `sdt pull` brings them in; `{s}` drops them on purpose\n", .{ ui.on(.dim), ui.off(), remedy });
}

fn reportApricotFailure(w: *std.Io.Writer, operation: []const u8, remote: []const u8, err: anyerror) !void {
    switch (err) {
        error.AuthenticationRequired => try w.print("{s} {s} requires authentication. for GitHub, run `gh auth login`; for another forge, set GIT_TOKEN or GITHUB_TOKEN\n", .{ operation, remote }),
        error.PermissionDenied => try w.print("{s} {s} was denied. check that your account and token have access to this repository\n", .{ operation, remote }),
        error.RepositoryNotFound => try w.print("{s} {s} found no repository there. check the URL, and that you can see it\n", .{ operation, remote }),
        error.RateLimited => try w.print("{s} {s} was rate limited. wait a minute and try again\n", .{ operation, remote }),
        error.ServerError, error.RequestTimeout => try w.print("{s} {s} failed on the far end, after retrying. the forge is having a bad minute, not your repo\n", .{ operation, remote }),
        error.GitExecutableNotFound => try w.print("{s} {s} requires git on PATH\n", .{ operation, remote }),
        error.CredentialsInRemoteUrl => try w.print("{s} failed: remove credentials and query parameters from the remote URL and use Git credentials\n", .{operation}),
        error.AtomicPushUnsupported => try w.print("{s} {s} failed: the remote does not support atomic pushes\n", .{ operation, remote }),
        error.RemoteChanged => try w.print("{s} {s} failed: the remote refs changed during the operation. retry to use their current tips\n", .{ operation, remote }),
        error.GitCommandFailed => try w.print("{s} {s} failed: {s}\n", .{ operation, remote, apricot_bridge.lastGitError() }),
        else => try w.print("{s} {s} failed: {s}\n", .{ operation, remote, @errorName(err) }),
    }
    // Whatever the server actually said. Without this the status line and the
    // body — the two places a forge puts the reason — never reach the person
    // who has to act on them.
    const status = apricot_bridge.lastStatus();
    if (status != 0) {
        const detail = apricot_bridge.lastDetail();
        if (detail.len != 0) {
            try w.print("  {s}the server said {d}: {s}{s}\n", .{ ui.on(.dim), status, detail, ui.off() });
        } else {
            try w.print("  {s}the server said {d}, with no explanation{s}\n", .{ ui.on(.dim), status, ui.off() });
        }
    }
}

fn cmdPush(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    resolveOps(alloc, &s);

    // Positional args are remote then branch; -f/--force is a flag anywhere.
    var force = false;
    var verbose = false;
    var require_green = configTruthy(&s, alloc, "push.require_green");
    var pos: [2][]const u8 = undefined;
    var np: usize = 0;
    for (rest) |a| {
        if (eq(a, "-f") or eq(a, "--force")) {
            force = true;
        } else if (eq(a, "-v") or eq(a, "--verbose")) {
            verbose = true;
        } else if (eq(a, "--require-green")) {
            require_green = true;
        } else if (eq(a, "--no-require-green")) {
            require_green = false;
        } else if (a.len != 0 and a[0] == '-') {
            try w.print("unknown option '{s}'\n", .{a});
            return;
        } else if (np < 2) {
            pos[np] = a;
            np += 1;
        }
    }
    if (require_green and !(try gateOnGreen(io, alloc, w, &s))) return;
    const remote_name = if (np >= 1) pos[0] else "origin";
    const url = (try resolveRemote(io, alloc, &s, remote_name)) orelse {
        try w.print("unknown remote '{s}'. pass a URL, or set it in git or `sdt config remote.{s}.url`\n", .{ remote_name, remote_name });
        return;
    };
    defer alloc.free(url);
    const branch = try targetBranch(io, alloc, &s, if (np >= 2) pos[1] else null);
    defer alloc.free(branch);

    if (isApricotRemote(url)) {
        const repository_path = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(repository_path);
        const author = try config.author(&s, alloc);
        defer alloc.free(author);
        const published = apricot_bridge.publish(alloc, io, url, branch, repository_path, &s, apricot_bridge.signature(author), nowSeconds(io)) catch |e| {
            try reportApricotFailure(w, "push to", remote_name, e);
            return;
        };
        var commit_hex: [40]u8 = undefined;
        try w.print("pushed {s} → {s} ({s}) with native carrier {x} at {s}\n", .{
            branch,
            remote_name,
            url,
            published.carrier_root.bytes,
            published.commit.format(&commit_hex),
        });
        return;
    }

    // If a git repo is colocated here, push IT directly so local .git and the
    // remote stay identical. Mirror the saved states onto the target branch
    // first: dual-write is opt-in, so without this a push of an unmoved ref
    // succeeds and reports success while leaving every save behind. Otherwise
    // synthesize a history in the mirror and push that.
    const colocated = if (std.Io.Dir.cwd().access(io, ".git", .{})) |_| true else |_| false;
    // A first push of a long history mirrors every file of every saved state and
    // then packs and uploads all of it, which can run for minutes. Report it, so
    // work in progress never reads as a hang.
    var progress = git.Progress.init(io, w);
    git.live_progress = &progress;
    defer git.live_progress = null;
    if (colocated) {
        const before = git.branchTipHex(&s, ".", branch);
        git.syncColocatedForced(&s, ".", branch, force) catch |e| {
            progress.finish();
            if (e == git.Error.NotFastForward) {
                try reportNotFastForward(w, branch, "sdt push --force");
            } else {
                try w.print("cannot mirror the saved states onto {s} in .git, so nothing was pushed\n", .{branch});
                try reportGitError(w);
            }
            return;
        };
        const after = git.branchTipHex(&s, ".", branch);
        git.pushColocated(&s, ".", url, branch, force) catch {
            progress.finish();
            try w.print("push to {s} failed (diverged? try `sdt push --force`; or auth/URL)\n", .{remote_name});
            try reportGitError(w);
            return;
        };
        progress.finish();
        const moved = if (before) |b| if (after) |a| !eq(&b, &a) else false else after != null;
        if (moved) {
            if (after) |a| try w.print("mirrored {s} into .git at {s}\n", .{ branch, a[0..12] });
        }
    } else {
        git.pushRemote(&s, url, branch) catch |e| {
            progress.finish();
            if (e == git.Error.NotFastForward) {
                try reportNotFastForward(w, branch, "sdt push --force");
            } else {
                try w.print("push to {s} failed (auth? or check the URL)\n", .{remote_name});
                try reportGitError(w);
            }
            return;
        };
        progress.finish();
    }
    try w.print("pushed {s} → {s} ({s})\n", .{ branch, remote_name, url });
}

// The sdt ref the fetched remote history lands on, so a pull never overwrites
// the local branch before the two have been reconciled.
const pull_ref = "sdt-remote";

fn cmdPull(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();

    var pos: [2][]const u8 = undefined;
    var np: usize = 0;
    for (rest) |a| {
        if (eq(a, "-v") or eq(a, "--verbose")) {
            continue;
        } else if (a.len != 0 and a[0] == '-') {
            try w.print("unknown option '{s}'\n", .{a});
            return;
        } else if (np < 2) {
            pos[np] = a;
            np += 1;
        }
    }

    const remote_name = if (np >= 1) pos[0] else "origin";
    const url = (try resolveRemote(io, alloc, &s, remote_name)) orelse {
        try w.print("unknown remote '{s}'. pass a URL, or set it in git or `sdt config remote.{s}.url`\n", .{ remote_name, remote_name });
        return;
    };
    defer alloc.free(url);

    const owned_branch: ?[]u8 = if (np >= 2) null else colocatedGitBranch(io, alloc);
    defer if (owned_branch) |b| alloc.free(b);
    const want_branch: ?[]const u8 = if (np >= 2) pos[1] else owned_branch;

    const local = try s.headBranch();
    defer alloc.free(local);

    var fetched: git.Fetched = if (isApricotRemote(url)) blk: {
        const branch = want_branch orelse local;
        const tip = apricot_bridge.fetchInto(alloc, io, url, branch, &s) catch |e| {
            try reportApricotFailure(w, "pull from", remote_name, e);
            return;
        };
        break :blk .{ .tip = tip, .branch = try alloc.dupe(u8, branch) };
    } else git.fetchRemoteTip(&s, url, want_branch) catch |e| {
        try w.print("pull from {s} failed: {s}\n", .{ remote_name, @errorName(e) });
        try reportGitError(w);
        return;
    };
    defer fetched.deinit(alloc);
    try applyFetchedPull(io, alloc, w, &s, local, remote_name, url, fetched);
}

fn applyFetchedPull(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, s: *Store, local: []const u8, remote_name: []const u8, url: []const u8, fetched: git.Fetched) !void {
    const lock = try apricot_bridge.lockWorktree(s);
    defer lock.close(io);

    resolveOps(alloc, s);
    const current = try s.headBranch();
    defer alloc.free(current);
    if (!eq(current, local)) {
        try w.print("fetched {s}/{s}; the working branch changed from {s} to {s}, so nothing was applied\n", .{ remote_name, fetched.branch, local, current });
        return;
    }
    const start = s.readRef(local) catch |e| switch (e) {
        Store.Error.RefNotFound => Oid.zero(),
        else => return e,
    };
    if (start.eql(fetched.tip)) {
        try w.print("already up to date with {s}/{s}\n", .{ remote_name, fetched.branch });
        return;
    }
    const initial_base = if (start.isZero()) null else try merge.commonAncestor(s, alloc, start, fetched.tip);
    if (initial_base) |b| {
        if (b.eql(fetched.tip)) {
            try w.print("already up to date with {s}/{s}\n", .{ remote_name, fetched.branch });
            return;
        }
    }
    if (try merge.loadState(s, alloc)) |state| {
        merge.freeState(alloc, state);
        try w.writeAll("finish or abort the current merge before applying the pull\n");
        return;
    }
    captureBefore(io, alloc, s);
    try autoSaveIfDirty(io, alloc, w, s, "pull");
    const before = s.readRef(local) catch |e| switch (e) {
        Store.Error.RefNotFound => Oid.zero(),
        else => return e,
    };
    if (before.isZero()) {
        try s.updateRef(local, fetched.tip);
        try checkoutTree(io, alloc, s, before, fetched.tip);
        try w.print("pulled {s} from {s} ({s})\n", .{ fetched.branch, remote_name, url });
        return;
    }
    const base = if (before.eql(start)) initial_base else try merge.commonAncestor(s, alloc, before, fetched.tip);
    const fast_forward = if (base) |b| b.eql(before) else false;
    if (fast_forward) {
        try s.updateRef(local, fetched.tip);
        oplog.record(s, .{ .kind = .import, .branch = local, .prev = before, .new = fetched.tip, .timestamp = nowSeconds(io) }) catch {};
        try checkoutTree(io, alloc, s, before, fetched.tip);
        try w.print("fast-forwarded {s} to {s}/{s}\n", .{ local, remote_name, fetched.branch });
        return;
    }

    if (!eq(local, pull_ref)) try s.updateRef(pull_ref, fetched.tip);
    const author = try config.author(s, alloc);
    defer alloc.free(author);
    const before_tree = branches.headTree(s);
    const result = merge.mergeTip(s, alloc, local, pull_ref, fetched.tip, author, nowSeconds(io)) catch |e| {
        try w.print("pull from {s} failed to merge: {s}\n", .{ remote_name, @errorName(e) });
        return;
    };
    defer merge.freeMergeResult(alloc, result);
    const after = s.readRef(local) catch before;
    oplog.record(s, .{ .kind = .other, .branch = local, .prev = before, .new = after, .timestamp = nowSeconds(io) }) catch {};

    {
        var work = try openWork(io);
        defer work.close(io);
        workspace.checkout(s, work, before_tree, result.tree) catch {};
    }

    if (result.conflicts.len == 0) {
        try w.print("merged {s}/{s} into {s}, clean\n", .{ remote_name, fetched.branch, local });
        return;
    }
    merge.saveState(s, pull_ref, before, result.conflicts) catch {};
    try w.print("merged {s}/{s} into {s} with {d} conflict(s):\n", .{ remote_name, fetched.branch, local, result.conflicts.len });
    for (result.conflicts) |p| try w.print("  ! {s}\n", .{p});
    try w.writeAll("fix the markers, then `sdt resolve <file>` each, or `sdt resolve --abort`\n");
}

fn checkoutTree(io: std.Io, alloc: std.mem.Allocator, s: *Store, from: Oid, to: Oid) !void {
    _ = alloc;
    const to_change = s.readChange(to) catch return;
    defer object.freeChange(s.alloc, to_change);
    var from_tree: ?Oid = null;
    if (!from.eql(Oid.zero())) {
        if (s.readChange(from)) |fc| {
            defer object.freeChange(s.alloc, fc);
            from_tree = fc.tree;
        } else |_| {}
    }
    var work = try openWork(io);
    defer work.close(io);
    workspace.checkout(s, work, from_tree, to_change.tree) catch {};
}

fn defaultCloneDir(src: []const u8) ?[]const u8 {
    var t = src;
    if (std.mem.indexOfScalar(u8, t, '#')) |c| t = t[0..c];
    if (std.mem.indexOfScalar(u8, t, '?')) |c| t = t[0..c];
    while (t.len > 0 and (t[t.len - 1] == '/' or t[t.len - 1] == '\\')) t = t[0 .. t.len - 1];
    if (std.mem.endsWith(u8, t, ".git")) t = t[0 .. t.len - ".git".len];
    if (std.mem.endsWith(u8, t, ".bundle")) t = t[0 .. t.len - ".bundle".len];
    while (t.len > 0 and (t[t.len - 1] == '/' or t[t.len - 1] == '\\')) t = t[0 .. t.len - 1];
    if (std.mem.lastIndexOfAny(u8, t, "/\\:")) |c| t = t[c + 1 ..];
    if (t.len == 0 or eq(t, ".") or eq(t, "..")) return null;
    return t;
}

fn warnSealedAbsent(w: *std.Io.Writer) !void {
    try w.print("{s}{s} SEALED ENTRIES ABSENT: this clone came without a native carrier, and git never carries a sealed .env{s}\n", .{
        ui.on(.yellow), ui.warn, ui.off(),
    });
}

fn cmdClone(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var thin = false;
    var pos: [2][]const u8 = undefined;
    var np: usize = 0;
    for (rest) |a| {
        if (eq(a, "--thin")) {
            thin = true;
        } else if (np < 2) {
            pos[np] = a;
            np += 1;
        }
    }
    if (np < 1) {
        try w.writeAll("usage: sdt clone <forge-src|share-url|bundle#k=...|host:port|repo-dir> [dir] [--thin]\n");
        try ui.hint(w, "--thin takes the history and the current tree's content; older content arrives when it is read");
        return;
    }
    const src = pos[0];
    const into = if (np >= 2) pos[1] else defaultCloneDir(src) orelse {
        try w.print("cannot tell what to name the directory for {s}. pass one: sdt clone <src> <dir>\n", .{src});
        return;
    };
    try w.print("{s}cloning{s} {s}{s}{s}\n", .{
        ui.on(.dim), ui.off(), ui.on(.cyan), src, ui.off(),
    });
    try w.flush();
    if (std.mem.indexOf(u8, src, "#k=") != null) {
        return cloneShare(io, alloc, w, src, into, into, thin);
    }
    if (localRepoDir(io, src)) return cloneLocal(io, alloc, w, src, into, thin);
    if (!isUrl(src)) {
        if (parseSeed(src)) |seed| return cloneServe(io, alloc, w, seed, into, thin);
    }
    if (isApricotRemote(src)) {
        const cwd = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(cwd);
        const destination = try std.fs.path.resolve(alloc, &.{ cwd, into });
        defer alloc.free(destination);
        const fetched = apricot_bridge.fetchClone(alloc, io, src) catch |e| switch (e) {
            // No carrier there, so this repo has no native history to take —
            // only the projection git can see. Falling through to a git clone
            // is right, but doing it in silence hands somebody a flattened
            // history that looks complete and is not.
            error.MissingCarrierRef, error.MissingBranch => blk: {
                try w.print("{s}{s}{s} no native carrier at {s}: cloning the git history only\n", .{
                    ui.on(.yellow), ui.warn, ui.off(), src,
                });
                try ui.hint(w, "moments, verdicts and the op-log live in the carrier, and are not in git");
                try warnSealedAbsent(w);
                break :blk null;
            },
            error.StaleCarrier, error.UnverifiedCarrier => blk: {
                try w.writeAll(if (e == error.StaleCarrier)
                    "the native carrier is stale. Cloning current Git history.\n"
                else
                    "could not verify the native carrier. Cloning current Git history.\n");
                try warnSealedAbsent(w);
                break :blk null;
            },
            else => {
                try reportApricotFailure(w, "native clone from", src, e);
                return;
            },
        };
        if (fetched) |native| {
            defer native.deinit(alloc);
            apricot_bridge.restore(alloc, io, destination, native, src) catch |e| {
                try w.print("{s}{s}{s} native clone failed: {s}\n", .{ ui.on(.red), ui.cross, ui.off(), @errorName(e) });
                return;
            };
            if (thin) try thinAfterRestore(io, alloc, w, into, src);
            try w.print("{s}{s}{s} cloned exact native repository into {s}{s}{s}{s}\n", .{
                ui.on(.green), ui.check, ui.off(), ui.on(.cyan), into, ui.off(), if (thin) " (thin)" else "",
            });
            const arrived = try keyring.sealedPathsAt(io, alloc, destination);
            defer keyring.freePaths(alloc, arrived);
            if (arrived.len != 0) {
                try w.print("  {s}{d} sealed path(s) arrived with the carrier. `sdt unseal` writes the plaintext if you hold a key{s}\n", .{
                    ui.on(.dim), arrived.len, ui.off(),
                });
            }
            return;
        }
    } else {
        try warnSealedAbsent(w);
    }
    if (thin) {
        try w.print("{s}{s}{s} --thin needs a native source; git has no chunks to fetch later, so this clone is full\n", .{
            ui.on(.yellow), ui.warn, ui.off(),
        });
    }
    // Create the destination as a superdetermine repo, then clone git into it.
    const branch = cloneGitNative(io, alloc, w, src, into) catch |err| {
        if (err == error.Canceled) return err;
        const detail = switch (err) {
            error.GitError => git.lastError(),
            error.CheckoutPathCollision => "the checkout contains paths that differ only by case on this filesystem",
            else => "",
        };
        try w.print("{s}{s}{s} clone failed: {s}\n", .{
            ui.on(.red), ui.cross, ui.off(), if (detail.len == 0) @errorName(err) else detail,
        });
        return error.CloneFailed;
    };
    defer alloc.free(branch);
    try w.print("{s}{s}{s} cloned into {s}{s}{s}\n", .{
        ui.on(.green), ui.check, ui.off(), ui.on(.cyan), into, ui.off(),
    });
    try w.print("  {s}on{s} {s}{s}{s}  {s}·{s}  {s}sdt log{s} to read it, {s}sdt grade{s} to see what works\n", .{
        ui.on(.dim), ui.off(), ui.on(.magenta), branch,   ui.off(),
        ui.on(.dim), ui.off(), ui.on(.bold),    ui.off(), ui.on(.bold),
        ui.off(),
    });
}

fn cloneGitNative(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, source: []const u8, into: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    const current_path = try std.process.currentPathAlloc(io, alloc);
    defer alloc.free(current_path);
    const destination = try std.fs.path.resolve(alloc, &.{ current_path, into });
    defer alloc.free(destination);
    const parent_path = std.fs.path.dirname(destination) orelse return error.InvalidCloneDestination;
    const name = std.fs.path.basename(destination);
    if (name.len == 0) return error.InvalidCloneDestination;
    const parent = try cwd.createDirPathOpen(io, parent_path, .{});
    defer parent.close(io);

    const existing_permissions: ?std.Io.Dir.Permissions = existing: {
        const dir = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => break :existing null,
            else => return err,
        };
        defer dir.close(io);
        var entries = dir.iterate();
        if (try entries.next(io) != null) return error.DirNotEmpty;
        break :existing (try dir.stat(io)).permissions;
    };

    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const hex = std.fmt.bytesToHex(nonce, .lower);
    var buffer: [64]u8 = undefined;
    const scratch_name = try std.fmt.bufPrint(&buffer, ".sdt-clone-{s}", .{&hex});
    try parent.createDir(io, scratch_name, .fromMode(0o700));
    defer parent.deleteTree(io, scratch_name) catch {};
    const scratch = try parent.openDir(io, scratch_name, .{ .follow_symlinks = false });
    defer scratch.close(io);
    const source_path = try std.fs.path.join(alloc, &.{ parent_path, scratch_name, "git" });
    defer alloc.free(source_path);

    var progress = git.Progress.init(io, w);
    defer progress.finish();
    try git.cloneBareSource(alloc, source, source_path, &progress);
    try scratch.createDir(io, "repo", .default_dir);
    const stage = try scratch.openDir(io, "repo", .{ .iterate = true, .follow_symlinks = false });
    defer stage.close(io);
    var s = try Store.init(io, alloc, stage);
    defer s.deinit();
    try git.importClonedHistory(&s, source_path, &progress);
    try scratch.deleteTree(io, "git");
    progress.finish();

    const branch = try s.headBranch();
    errdefer alloc.free(branch);
    if (s.refExists(branch)) {
        const head = try s.readChange(try s.readRef(branch));
        defer object.freeChange(alloc, head);
        try workspace.materializeFresh(&s, head.tree, stage, .{
            .context = &progress,
            .update = reportNativeCheckout,
        });
    }
    progress.finish();
    try setClonedGitOrigin(io, alloc, &s, source);

    if (existing_permissions) |permissions| {
        try stage.setPermissions(io, permissions);
        try scratch.rename("repo", parent, name, io);
    } else {
        try scratch.renamePreserve("repo", parent, name, io);
    }
    return branch;
}

fn reportNativeCheckout(context: *anyopaque, done: usize, total: usize) void {
    const progress: *git.Progress = @ptrCast(@alignCast(context));
    progress.update(.checking_out, done, total);
}

fn setClonedGitOrigin(io: std.Io, alloc: std.mem.Allocator, s: *Store, source: []const u8) !void {
    if (std.mem.indexOfAny(u8, source, "\r\n") != null) return;
    if (isUrl(source)) {
        if (std.mem.startsWith(u8, source, "git@") and std.mem.indexOfAny(u8, source, "?#") == null) {
            return config.set(s, "remote.origin.url", source);
        }
        const uri = std.Uri.parse(source) catch return;
        if (uri.user == null and uri.password == null and uri.query == null and uri.fragment == null) {
            try config.set(s, "remote.origin.url", source);
        }
    } else {
        const path = std.Io.Dir.cwd().realPathFileAlloc(io, source, alloc) catch return;
        defer alloc.free(path);
        if (std.mem.indexOfAny(u8, path, "\r\n") == null) try config.set(s, "remote.origin.url", path);
    }
}

fn thinAfterRestore(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, into: []const u8, remote: []const u8) !void {
    var dest = try std.Io.Dir.cwd().openDir(io, into, .{});
    defer dest.close(io);
    var s = try Store.open(io, alloc, dest);
    defer s.deinit();
    try config.set(&s, lazy.remote_key, remote);
    try config.set(&s, lazy.thin_key, "true");
    const dropped = try lazy.thinOut(&s, alloc);
    var buf: [32]u8 = undefined;
    try w.print("{s}kept the history, dropped {d} chunk{s} ({s}) the remote holds{s}\n", .{
        ui.on(.dim), dropped.objects, if (dropped.objects == 1) "" else "s", ui.humanBytes(dropped.bytes, &buf), ui.off(),
    });
}

fn shareBranches(alloc: std.mem.Allocator, rest: []const []const u8, from: usize) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var i = from;
    while (i < rest.len) : (i += 1) {
        if (std.mem.startsWith(u8, rest[i], "-")) {
            i += 1;
            continue;
        }
        try out.append(alloc, rest[i]);
    }
    return out.toOwnedSlice(alloc);
}

const default_relay_port: u16 = 7790;

fn relayFlag(rest: []const []const u8, host: *[]const u8, port: *u16) void {
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (!eq(rest[i], "--relay") or i + 1 >= rest.len) continue;
        const spec = rest[i + 1];
        if (std.mem.lastIndexOfScalar(u8, spec, ':')) |c| {
            host.* = spec[0..c];
            port.* = std.fmt.parseInt(u16, spec[c + 1 ..], 10) catch default_relay_port;
        } else {
            host.* = spec;
        }
        i += 1;
    }
}

fn sendUsage(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\usage: sdt send                    hand it to someone on this network
        \\       sdt send <ref>              one exact state, with its check and verdict
        \\       sdt send --file <path>      one sealed file, no network at all
        \\       sdt send --link <dir>       static files you upload anywhere
        \\       sdt send --relay <host:port>  across the internet, via a relay
        \\
        \\       sdt get <code | url | file>   the other side of all of these
        \\
    );
}

const lan_wait_ms: u64 = 90_000;
const announce_every_ms: u64 = 500;
const send_port_base: u16 = 7787;

fn announceLoop(io: std.Io, slot: u16, tcp_port: u16, stop: *std.atomic.Value(bool)) void {
    var broadcaster = discovery.Broadcaster.init(io) catch return;
    defer broadcaster.deinit(io);
    while (!stop.load(.acquire)) {
        _ = broadcaster.pulse(io, slot, tcp_port);
        io.sleep(.{ .nanoseconds = announce_every_ms * std.time.ns_per_ms }, .awake) catch return;
    }
}

fn cmdSend(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len != 0 and (eq(rest[0], "-h") or eq(rest[0], "--help"))) return sendUsage(w);

    var link_dir: ?[]const u8 = null;
    var file_path: ?[]const u8 = null;
    var base: []const u8 = "https://YOUR-HOST";
    var relay_host: ?[]const u8 = null;
    var relay_port: u16 = default_relay_port;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (eq(rest[i], "--link") and i + 1 < rest.len) {
            link_dir = rest[i + 1];
            i += 1;
        } else if ((eq(rest[i], "--file") or eq(rest[i], "-o")) and i + 1 < rest.len) {
            file_path = rest[i + 1];
            i += 1;
        } else if (eq(rest[i], "--base") and i + 1 < rest.len) {
            base = rest[i + 1];
            i += 1;
        } else if (eq(rest[i], "--relay") and i + 1 < rest.len) {
            const spec = rest[i + 1];
            if (std.mem.lastIndexOfScalar(u8, spec, ':')) |c| {
                relay_host = spec[0..c];
                relay_port = std.fmt.parseInt(u16, spec[c + 1 ..], 10) catch default_relay_port;
            } else {
                relay_host = spec;
            }
            i += 1;
        }
    }

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    const wanted = try shareBranches(alloc, rest, 0);
    defer alloc.free(wanted);

    var state: ?share.State = null;
    defer if (state) |st| st.deinit(alloc);
    if (wanted.len == 1 and !s.refExists(wanted[0])) {
        state = (try stateToSend(io, alloc, w, &s, wanted[0])) orelse return;
    }

    if (file_path) |path| return sendFile(io, alloc, w, &s, path, wanted, state);
    if (link_dir) |dir| return sendLink(io, alloc, w, &s, dir, base, wanted, state);

    const code = try wormhole.generateCode(io, alloc);
    defer alloc.free(code);
    const parsed = wormhole.Code.parse(code) catch return sendUsage(w);

    if (relay_host) |host| return sendViaRelay(io, alloc, w, &s, code, host, relay_port, wanted, state);

    var server: ipnet.Server = undefined;
    var bound: u16 = 0;
    var candidate: u16 = send_port_base;
    while (candidate < send_port_base + 16) : (candidate += 1) {
        var address: ipnet.IpAddress = .{ .ip4 = ipnet.Ip4Address.unspecified(candidate) };
        server = address.listen(io, .{ .reuse_address = true }) catch continue;
        bound = candidate;
        break;
    }
    if (bound == 0) {
        try w.writeAll("could not open a port to listen on\n");
        return;
    }
    defer server.deinit(io);

    try w.print("  {s}{s}{s}\n\n", .{ ui.on(.bold), code, ui.off() });
    try w.writeAll("on the other machine, on this same network, run:\n\n");
    try w.print("  sdt get {s}\n\n", .{code});
    try ui.hint(w, "say the words out loud. they never touch the network.");
    try w.print("{s}waiting for a peer on this network...{s}\n", .{ ui.on(.dim), ui.off() });
    try w.flush();

    var stop = std.atomic.Value(bool).init(false);
    const announcer = std.Thread.spawn(.{}, announceLoop, .{ io, parsed.slot, bound, &stop }) catch null;
    defer if (announcer) |th| {
        stop.store(true, .release);
        th.join();
    };

    const stream = try server.accept(io);
    stop.store(true, .release);

    const conn = try wormhole.Conn.adopt(io, alloc, stream);
    defer conn.destroy();

    var session = wormhole.senderHandshake(io, alloc, conn.channel(), code) catch |e| {
        try reportHandshake(w, e);
        return;
    };

    const payload = try buildPayload(&s, alloc, session.key, wanted, state);
    defer alloc.free(payload);
    try session.sendStream(io, alloc, conn.channel(), payload);

    try w.print("{s}{s}{s} sent {d} bytes directly. nothing left this network.\n", .{
        ui.on(.green), ui.check, ui.off(), payload.len,
    });
}

fn buildPayload(
    s: *Store,
    alloc: std.mem.Allocator,
    key: share.ShareKey,
    wanted: []const []const u8,
    state: ?share.State,
) ![]u8 {
    if (state) |st| return share.buildStateBundle(s, alloc, key, st);
    return share.buildBundle(s, alloc, key, wanted);
}

fn stateToSend(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    spec: []const u8,
) !?share.State {
    const set = checks.settings(s, alloc);
    defer set.deinit(alloc);
    var ix = try verdict.Index.load(s, alloc);
    defer ix.deinit();

    const resolved = resolveSpecOrFail(io, alloc, w, s, spec, &ix, set);
    defer resolved.deinit(alloc);
    const m = switch (resolved.target) {
        .live => {
            try w.writeAll("@ is the live tree; `@save` sends the last save, or name a moment\n");
            return null;
        },
        .at => |m| m,
    };

    const tree = try moment.storeFullTree(s, m);

    const v = ix.best(tree, verdict.commandHash(set.command(.fast)), verdict.commandHash(set.command(.full)));
    const tier: verdict.Tier = if (v) |got| got.tier else if (set.has(.full)) .full else .fast;
    const check = set.command(tier);

    var id_hex: [16]u8 = undefined;
    _ = m.shortId(&id_hex);
    try w.print("{s}state{s} {s}@{s}{s}", .{ ui.on(.dim), ui.off(), ui.on(.cyan), id_hex[0..12], ui.off() });
    if (v) |got| {
        const colour: ui.Color = if (got.result == .green) .green else .red;
        try w.print("  {s}{s}{s} {s}{s}{s}", .{
            ui.on(colour), got.result.label(), ui.off(),
            ui.on(.dim),   got.tier.label(),   ui.off(),
        });
    } else {
        try w.print("  {s}ungraded{s}", .{ ui.on(.dim), ui.off() });
    }
    if (check.len != 0) try w.print("  {s}{s}{s}", .{ ui.on(.dim), check, ui.off() });
    try w.writeAll("\n");

    return .{
        .tree = tree,
        .check = if (check.len != 0) try alloc.dupe(u8, check) else "",
        .verdict = v,
    };
}

fn sendFile(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    path: []const u8,
    wanted: []const []const u8,
    state: ?share.State,
) !void {
    const key = share.newShareKey(io);
    const wrote = if (state) |st|
        share.writeStateBundle(s, alloc, io, key, path, st)
    else
        share.writeBundle(s, alloc, io, key, path, wanted);
    wrote catch |e| {
        try w.print("could not write {s}: {t}\n", .{ path, e });
        return;
    };
    const url = try share.encodeUrl(alloc, "file", key);
    defer alloc.free(url);
    const frag = std.mem.indexOf(u8, url, "#k=") orelse url.len;

    try w.print("{s}{s}{s} wrote {s}{s}{s}\n\n  {s}key{s}  {s}{s}{s}\n\n", .{
        ui.on(.green), ui.check, ui.off(),
        ui.on(.cyan),  path,     ui.off(),
        ui.on(.dim),   ui.off(), ui.on(.bold),
        url[frag..],   ui.off(),
    });
    try w.print("open it with:  sdt get '{s}{s}'\n", .{ path, url[frag..] });
    try ui.hint(w, "send the file and the key over different channels. either alone is useless.");
}

fn sendLink(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    dir: []const u8,
    base: []const u8,
    wanted: []const []const u8,
    state: ?share.State,
) !void {
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    var dest = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer dest.close(io);

    const key = share.newShareKey(io);
    const wrote = if (state) |st|
        share.exportStateDir(s, alloc, io, key, dest, st)
    else
        share.exportDir(s, alloc, io, key, dest, wanted);
    wrote catch |e| {
        try w.print("could not write {s}: {t}\n", .{ dir, e });
        return;
    };
    const url = try share.encodeUrl(alloc, base, key);
    defer alloc.free(url);

    try w.print("{s}{s}{s} wrote encrypted files to {s}{s}/{s}\n\n  {s}{s}{s}\n\n", .{
        ui.on(.green), ui.check, ui.off(),
        ui.on(.cyan),  dir,      ui.off(),
        ui.on(.bold),  url,      ui.off(),
    });
    try w.writeAll("upload that directory to any static host. it never receives the key:\n");
    try ui.hint(w, "the key is after the '#', which browsers and sdt never put in a request.");
}

fn sendViaRelay(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    code: []const u8,
    host: []const u8,
    port: u16,
    wanted: []const []const u8,
    state: ?share.State,
) !void {
    try w.print("  {s}{s}{s}\n\n", .{ ui.on(.bold), code, ui.off() });
    try w.print("  sdt get {s} --relay {s}:{d}\n\n", .{ code, host, port });
    try w.print("{s}waiting via {s}:{d}...{s}\n", .{ ui.on(.dim), host, port, ui.off() });
    try w.flush();

    const conn = wormhole.Conn.open(io, alloc, host, port) catch {
        try relayUnreachable(w, host, port);
        return;
    };
    defer conn.destroy();

    wormhole.join(conn.channel(), code) catch |e| {
        try reportHandshake(w, e);
        return;
    };
    var session = wormhole.senderHandshake(io, alloc, conn.channel(), code) catch |e| {
        try reportHandshake(w, e);
        return;
    };

    const payload = try buildPayload(s, alloc, session.key, wanted, state);
    defer alloc.free(payload);
    try session.sendStream(io, alloc, conn.channel(), payload);
    try w.print("{s}{s}{s} sent {d} bytes. the relay saw ciphertext and nothing else.\n", .{
        ui.on(.green), ui.check, ui.off(), payload.len,
    });
}

fn relayUnreachable(w: *std.Io.Writer, host: []const u8, port: u16) !void {
    try w.print("{s}{s}{s} cannot reach a relay at {s}{s}:{d}{s}\n", .{
        ui.on(.red), ui.cross, ui.off(), ui.on(.bold), host, port, ui.off(),
    });
    try ui.hint(w, "start one with `sdt relay`, or use `sdt send --file` instead");
}

fn looksLikeCode(text: []const u8) bool {
    _ = wormhole.Code.parse(text) catch return false;
    return true;
}

fn cmdGet(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len < 1 or eq(rest[0], "-h") or eq(rest[0], "--help")) {
        try w.writeAll("usage: sdt get <code | url | file> [dir]\n");
        return;
    }
    const source = rest[0];

    var into: []const u8 = ".";
    var named: ?[]const u8 = null;
    var relay_host: ?[]const u8 = null;
    var relay_port: u16 = default_relay_port;
    var thin = false;
    var i: usize = 1;
    while (i < rest.len) : (i += 1) {
        if (eq(rest[i], "--thin")) {
            thin = true;
        } else if (eq(rest[i], "--relay") and i + 1 < rest.len) {
            const spec = rest[i + 1];
            if (std.mem.lastIndexOfScalar(u8, spec, ':')) |c| {
                relay_host = spec[0..c];
                relay_port = std.fmt.parseInt(u16, spec[c + 1 ..], 10) catch default_relay_port;
            } else {
                relay_host = spec;
            }
            i += 1;
        } else if (!std.mem.startsWith(u8, rest[i], "-")) {
            into = rest[i];
            named = rest[i];
        }
    }

    if (std.mem.indexOf(u8, source, "#k=") != null) {
        return cloneShare(io, alloc, w, source, into, named, thin);
    }
    if (!looksLikeCode(source)) {
        try w.print("{s}{s}{s} not a code, a share url, or a bundle: {s}{s}{s}\n", .{
            ui.on(.red), ui.cross, ui.off(), ui.on(.bold), source, ui.off(),
        });
        try ui.hint(w, "codes look like 43-hydrant-hostel; links and files carry a #k=... key");
        return;
    }
    return receiveCode(io, alloc, w, source, into, named, relay_host, relay_port, thin);
}

fn receiveCode(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    code: []const u8,
    into: []const u8,
    named: ?[]const u8,
    relay_host: ?[]const u8,
    relay_port: u16,
    thin: bool,
) !void {
    const parsed = wormhole.Code.parse(code) catch {
        try w.writeAll("that does not look like an sdt code\n");
        return;
    };

    const conn = blk: {
        if (relay_host) |host| {
            const c = wormhole.Conn.open(io, alloc, host, relay_port) catch {
                try relayUnreachable(w, host, relay_port);
                return;
            };
            wormhole.join(c.channel(), code) catch |e| {
                c.destroy();
                try reportHandshake(w, e);
                return;
            };
            break :blk c;
        }
        try w.print("{s}looking for {s} on this network...{s}\n", .{ ui.on(.dim), code, ui.off() });
        try w.flush();
        const peer = discovery.discover(io, parsed.slot, lan_wait_ms) catch {
            try w.print("{s}{s}{s} nobody is sending {s} on this network\n", .{
                ui.on(.red), ui.cross, ui.off(), code,
            });
            try ui.hint(w, "same wifi? otherwise ask them for `sdt send --file`, or pass --relay host:port");
            return;
        };
        break :blk wormhole.Conn.adopt(io, alloc, try peer.address.connect(io, .{ .mode = .stream })) catch {
            try w.writeAll("found a peer but could not connect\n");
            return;
        };
    };
    defer conn.destroy();

    var session = wormhole.receiverHandshake(io, alloc, conn.channel(), code) catch |e| {
        try reportHandshake(w, e);
        return;
    };
    const payload = session.recvStream(io, alloc, conn.channel()) catch |e| {
        try w.print("transfer failed: {t}\n", .{e});
        return;
    };
    defer alloc.free(payload);

    var opened = share.openBundle(alloc, session.key, payload) catch |e| {
        try w.print("transfer failed: {t}\n", .{e});
        return;
    };
    defer opened.deinit(alloc);
    if (opened.kind() == .state) return receiveState(io, alloc, w, &opened, named);

    std.Io.Dir.cwd().createDirPath(io, into) catch {};
    var dest = try std.Io.Dir.cwd().openDir(io, into, .{});
    defer dest.close(io);
    var s = Store.init(io, alloc, dest) catch |e| switch (e) {
        Store.Error.RepoExists => try Store.open(io, alloc, dest),
        else => return e,
    };
    defer s.deinit();

    const got = try share.importOpenedWith(&s, alloc, &opened, thin);
    got.deinit(alloc);
    if (thin) {
        try config.set(&s, lazy.thin_key, "true");
        s.thin = true;
    }
    try materializeHead(alloc, &s, dest, null);

    try w.print("{s}{s}{s} received into {s}{s}{s}{s}\n", .{
        ui.on(.green), ui.check, ui.off(), ui.on(.cyan), into, ui.off(), if (thin) " (thin)" else "",
    });
    try ui.hint(w, "any sealed values are still sealed. the code moved the code, not the secrets.");
    if (thin) try ui.hint(w, "a code is one-shot, so name a source for older chunks: `sdt config sources <host:port|path|link>`");
}

fn receiveState(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    opened: *share.Opened,
    named: ?[]const u8,
) !void {
    const state = (opened.state(alloc) catch |e| {
        try w.print("could not read the state: {t}\n", .{e});
        return;
    }) orelse return;
    defer state.deinit(alloc);

    var tree_buf: [Oid.len * 2]u8 = undefined;
    const tree_hex = shortHex(state.tree, &tree_buf);

    const cwd_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", alloc);
    defer alloc.free(cwd_abs);

    if (Store.discover(io, alloc, std.Io.Dir.cwd())) |found| {
        var s = found;
        defer s.deinit();
        var work = try openWork(io);
        defer work.close(io);
        const work_abs = try work.realPathFileAlloc(io, ".", alloc);
        defer alloc.free(work_abs);

        const got = share.importOpened(&s, alloc, opened) catch |e| {
            try w.print("transfer failed: {t}\n", .{e});
            return;
        };
        got.deinit(alloc);
        if (state.verdict) |v| verdict.record(&s, v) catch {};

        const dst_abs = if (named) |n|
            (if (std.fs.path.isAbsolute(n)) try alloc.dupe(u8, n) else try std.fs.path.join(alloc, &.{ cwd_abs, n }))
        else
            try std.fmt.allocPrint(alloc, "{s}-{s}", .{ work_abs, tree_hex });
        defer alloc.free(dst_abs);

        if (std.Io.Dir.cwd().access(io, dst_abs, .{})) |_| {
            try w.print("{s} already exists\n", .{dst_abs});
            return;
        } else |_| {}

        fork.workAtTree(&s, work, dst_abs, state.tree) catch |e| {
            try reportWorktreeFailure(w, e);
            return;
        };
        try reportState(alloc, w, &s, state, tree_hex, dst_abs);
        return;
    } else |_| {}

    var default_dir: ?[]u8 = null;
    defer if (default_dir) |d| alloc.free(d);
    const dir = named orelse blk: {
        default_dir = try std.fmt.allocPrint(alloc, "state-{s}", .{tree_hex});
        break :blk default_dir.?;
    };
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    var dest = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer dest.close(io);
    var s = Store.init(io, alloc, dest) catch |e| switch (e) {
        Store.Error.RepoExists => try Store.open(io, alloc, dest),
        else => return e,
    };
    defer s.deinit();

    const got = share.importOpened(&s, alloc, opened) catch |e| {
        try w.print("transfer failed: {t}\n", .{e});
        return;
    };
    got.deinit(alloc);
    if (state.verdict) |v| verdict.record(&s, v) catch {};
    if (state.check.len != 0) {
        const tier: verdict.Tier = if (state.verdict) |v| v.tier else .full;
        config.set(&s, if (tier == .full) "checks.full" else "checks.fast", state.check) catch {};
    }
    try workspace.materialize(&s, state.tree, dest);
    try reportState(alloc, w, &s, state, tree_hex, dir);
}

fn reportState(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    state: share.State,
    tree_hex: []const u8,
    dir: []const u8,
) !void {
    if (state.verdict) |v| {
        const colour: ui.Color = if (v.result == .green) .green else .red;
        try w.print("{s}{s}{s} state {s}@{s}{s} at {s}{s}{s}\n", .{
            ui.on(colour), if (v.result == .green) ui.check else ui.cross, ui.off(),
            ui.on(.cyan),  tree_hex,                                       ui.off(),
            ui.on(.cyan),  dir,                                            ui.off(),
        });
        try warrant.render(w, tree_hex, v);
        if (v.result == .red) {
            try w.print("  exit {d} after {d}ms\n", .{ v.exit_code, v.duration_ms });
        }
        if (v.isHollow()) {
            try ui.hint(w, "green, but the warrant says this green proves little");
        }
    } else {
        try w.print("{s}@{s}{s} at {s}{s}{s}, ungraded\n", .{
            ui.on(.cyan), tree_hex, ui.off(), ui.on(.cyan), dir, ui.off(),
        });
    }
    if (state.check.len != 0) {
        try w.print("  {s}check:{s} {s}\n", .{ ui.on(.dim), ui.off(), state.check });
    }

    const set = checks.settings(s, alloc);
    defer set.deinit(alloc);
    if (state.verdict) |v| {
        const local = set.command(v.tier);
        if (eq(local, state.check)) {
            try w.writeAll("`sdt grade` there reproduces it: same check, and the verdict is recorded for this tree\n");
        } else if (local.len == 0) {
            try w.print("`sdt grade` there does not reproduce it: no {s} check is configured here\n", .{v.tier.label()});
            try ui.hint(w, "set one with `sdt config check \"...\"` to match the sender");
        } else {
            try w.print("`sdt grade` there does not reproduce it: this repo's {s} check is `{s}`, the sender's was `{s}`\n", .{
                v.tier.label(), local, state.check,
            });
        }
    } else if (state.check.len != 0) {
        try w.print("no verdict came with it; `sdt grade` there runs `{s}`\n", .{state.check});
    } else {
        try w.writeAll("no verdict and no check came with it\n");
        try ui.hint(w, "set one with `sdt config check \"...\"`, then `sdt grade` there");
    }
}

fn materializeHead(alloc: std.mem.Allocator, s: *Store, dest: std.Io.Dir, progress: ?*git.Progress) !void {
    const branch = try s.headBranch();
    defer alloc.free(branch);
    if (!s.refExists(branch)) return;
    const change = try s.readChange(try s.readRef(branch));
    defer object.freeChange(alloc, change);
    if (progress) |p| {
        return workspace.materializeFresh(s, change.tree, dest, .{
            .context = p,
            .update = reportNativeCheckout,
        });
    }
    try workspace.materialize(s, change.tree, dest);
}

fn reportHandshake(w: *std.Io.Writer, e: anyerror) !void {
    switch (e) {
        wormhole.Error.ConfirmationFailed => {
            try w.print("{s}{s}{s} the codes do not match. nothing was transferred.\n", .{
                ui.on(.red), ui.cross, ui.off(),
            });
            try ui.hint(w, "check the words, or start over: a wrong guess costs the sender a try.");
        },
        wormhole.Error.SlotBurned => {
            try w.writeAll("that code is used up. generate a fresh one with `sdt send`.\n");
        },
        wormhole.Error.BadCode => try w.writeAll("that does not look like an sdt code\n"),
        error.EndOfStream, error.ReadFailed, error.WriteFailed => {
            try w.writeAll("the peer hung up before the transfer, usually a mistyped code.\n");
            try ui.hint(w, "nothing was sent. run `sdt send` again for a fresh one.");
        },
        else => try w.print("handshake failed: {t}\n", .{e}),
    }
}

fn cmdRelay(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var port: u16 = default_relay_port;
    if (rest.len >= 1) port = std.fmt.parseInt(u16, rest[0], 10) catch default_relay_port;
    try w.print("relay on port {d} (ctrl-c to stop)\n", .{port});
    try ui.hint(w, "it pairs two connections and forwards bytes. it never sees a code or a key.");
    try w.flush();
    return wormhole.rendezvous(io, alloc, port);
}

fn cloneShare(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    source: []const u8,
    into: []const u8,
    named: ?[]const u8,
    thin: bool,
) !void {
    const is_http = std.mem.startsWith(u8, source, "http://") or
        std.mem.startsWith(u8, source, "https://");

    var bytes: ?[]u8 = null;
    defer if (bytes) |b| alloc.free(b);
    var opened = blk: {
        if (is_http) {
            break :blk share.openHttp(alloc, io, source) catch |e| {
                try w.print("clone failed: {t}\n", .{e});
                return;
            };
        }
        const cut = std.mem.indexOf(u8, source, "#k=").?;
        const encoded = source[cut + "#k=".len ..];
        var key: share.ShareKey = undefined;
        const decoder = std.base64.url_safe_no_pad.Decoder;
        const n = decoder.calcSizeForSlice(encoded) catch 0;
        if (n != share.key_len) {
            try w.writeAll("that key does not look like an sdt share key\n");
            return;
        }
        decoder.decode(&key, encoded) catch {
            try w.writeAll("that key does not look like an sdt share key\n");
            return;
        };
        bytes = std.Io.Dir.cwd().readFileAlloc(io, source[0..cut], alloc, .unlimited) catch |e| {
            try w.print("clone failed: {t}\n", .{e});
            return;
        };
        break :blk share.openBundle(alloc, key, bytes.?) catch |e| {
            try w.print("clone failed: {t}\n", .{e});
            return;
        };
    };
    defer opened.deinit(alloc);
    if (opened.kind() == .state) return receiveState(io, alloc, w, &opened, named);

    std.Io.Dir.cwd().createDirPath(io, into) catch {};
    var dest = try std.Io.Dir.cwd().openDir(io, into, .{});
    defer dest.close(io);
    var s = Store.init(io, alloc, dest) catch |e| switch (e) {
        Store.Error.RepoExists => try Store.open(io, alloc, dest),
        else => return e,
    };
    defer s.deinit();

    const got = share.importOpenedWith(&s, alloc, &opened, thin) catch |e| {
        try w.print("clone failed: {t}\n", .{e});
        return;
    };
    got.deinit(alloc);
    if (thin) {
        try config.set(&s, lazy.thin_key, "true");
        try rememberShareSource(io, alloc, &s, source, is_http);
        s.thin = true;
    }

    const branch = try s.headBranch();
    defer alloc.free(branch);
    if (s.refExists(branch)) {
        const change = try s.readChange(try s.readRef(branch));
        defer object.freeChange(alloc, change);
        try workspace.materialize(&s, change.tree, dest);
    }
    try w.print("{s}{s}{s} cloned into {s}{s}{s}{s}\n", .{
        ui.on(.green), ui.check, ui.off(), ui.on(.cyan), into, ui.off(), if (thin) " (thin)" else "",
    });
    try w.writeAll("any sealed values are still sealed. `sdt unseal` needs a key you were not given.\n");
}

fn rememberShareSource(io: std.Io, alloc: std.mem.Allocator, s: *Store, source: []const u8, is_http: bool) !void {
    if (is_http) return config.set(s, lazy.sources_key, source);
    const cut = std.mem.indexOf(u8, source, "#k=") orelse return;
    const abs = std.Io.Dir.cwd().realPathFileAlloc(io, source[0..cut], alloc) catch return;
    defer alloc.free(abs);
    const entry = try std.fmt.allocPrint(alloc, "{s}{s}", .{ abs, source[cut..] });
    defer alloc.free(entry);
    try config.set(s, lazy.sources_key, entry);
}

fn localRepoDir(io: std.Io, src: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ src, store.dir_name }) catch return false;
    std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

fn cloneLocal(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, src: []const u8, into: []const u8, thin: bool) !void {
    var from = lazy.openLocal(io, alloc, src) orelse {
        try w.print("{s}{s}{s} {s} is not a superdetermine repo\n", .{ ui.on(.red), ui.cross, ui.off(), src });
        return;
    };
    defer from.deinit();

    std.Io.Dir.cwd().createDirPath(io, into) catch {};
    var dest = try std.Io.Dir.cwd().openDir(io, into, .{ .iterate = true });
    defer dest.close(io);
    var entries = dest.iterate();
    const fresh = (try entries.next(io)) == null;
    var s = Store.init(io, alloc, dest) catch |e| switch (e) {
        Store.Error.RepoExists => try Store.open(io, alloc, dest),
        else => return e,
    };
    defer s.deinit();

    const got = try lazy.copyRepo(&from, &s, thin);
    const src_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, src, alloc);
    defer alloc.free(src_abs);
    try config.set(&s, lazy.thin_key, if (thin) "true" else "false");
    try config.set(&s, lazy.sources_key, src_abs);
    s.thin = thin;
    var progress = git.Progress.init(io, w);
    defer progress.finish();
    try materializeHead(alloc, &s, dest, if (fresh and !thin and !from.thin) &progress else null);
    progress.finish();

    var buf: [32]u8 = undefined;
    try w.print("{s}{s}{s} cloned into {s}{s}{s}{s}: {d} objects, {s}\n", .{
        ui.on(.green),                  ui.check, ui.off(),                    ui.on(.cyan),
        into,                           ui.off(), if (thin) " (thin)" else "", got.objects,
        ui.humanBytes(got.bytes, &buf),
    });
}

fn cloneServe(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, seed: mesh.Seed, into: []const u8, thin: bool) !void {
    var source = net.ThinCloneSource.connect(io, alloc, seed.host, seed.port) catch {
        try w.print("{s}{s}{s} nothing is serving at {s}:{d}\n", .{ ui.on(.red), ui.cross, ui.off(), seed.host, seed.port });
        try ui.hint(w, "`sdt serve` there first");
        return;
    };
    defer source.deinit();
    const branch = source.branch();

    std.Io.Dir.cwd().createDirPath(io, into) catch {};
    var dest = try std.Io.Dir.cwd().openDir(io, into, .{});
    defer dest.close(io);
    var s = Store.init(io, alloc, dest) catch |e| switch (e) {
        Store.Error.RepoExists => try Store.open(io, alloc, dest),
        else => return e,
    };
    defer s.deinit();

    _ = source.fetch(&s) catch |e| {
        try w.print("{s}{s}{s} clone failed: {s}\n", .{ ui.on(.red), ui.cross, ui.off(), @errorName(e) });
        return;
    };
    try s.setHeadBranch(branch);
    const entry = try std.fmt.allocPrint(alloc, "{s}:{d}", .{ seed.host, seed.port });
    defer alloc.free(entry);
    try config.set(&s, lazy.sources_key, entry);
    try config.set(&s, lazy.thin_key, "true");
    s.thin = true;
    if (!thin) {
        _ = try lazy.fetchAll(&s, alloc);
        try config.set(&s, lazy.thin_key, "false");
        lazy.forgetHydrated(&s);
        s.thin = false;
    }
    try materializeHead(alloc, &s, dest, null);
    try w.print("{s}{s}{s} cloned into {s}{s}{s}{s}\n", .{
        ui.on(.green), ui.check, ui.off(), ui.on(.cyan), into, ui.off(), if (thin) " (thin)" else "",
    });
}

fn sealUsage(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\usage: sdt seal <path>       start sealing a file
        \\       sdt seal             re-seal every tracked path now
        \\       sdt seal status      show sealed paths and who can read them
        \\       sdt unseal           write the plaintext files back out
        \\       sdt rotate           new repo key, re-wrapped to every member
        \\
    );
}

fn keyUsage(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\usage: sdt key new                 create your keypair
        \\       sdt key show                print your public key (share this)
        \\       sdt key add <name> <pubkey> grant someone access to the secrets
        \\       sdt key remove <name>       revoke (then `sdt rotate`)
        \\       sdt key list                who can read the sealed values
        \\
    );
}

fn noteSealMigration(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    work: std.Io.Dir,
) !void {
    const moved = keyring.migrateSidecar(io, alloc, s, work) catch |e| {
        try w.print("cannot convert {s}: {t}\n", .{ seal.legacy_manifest_name, e });
        return;
    };
    if (!moved) return;
    try w.print("{s}{s}{s} moved {s} into {s}/{s} and deleted the sidecar\n", .{
        ui.on(.yellow), ui.warn, ui.off(), seal.legacy_manifest_name, store.dir_name, seal.meta_name,
    });
    try ui.hint(w, "sealed values now live in sdt history only, and never reach git. `sdt save` records the change");
}

fn loadRepoManifest(
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    s: *Store,
    work: std.Io.Dir,
) !?seal.Manifest {
    return (keyring.loadManifest(io, alloc, s, work) catch |e| {
        try w.print("cannot read {s}/{s}: {t}\n", .{ store.dir_name, seal.meta_name, e });
        return null;
    }) orelse {
        try w.print("nothing is sealed here yet (run `sdt seal <path>`)\n", .{});
        return null;
    };
}

fn requireIdentity(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !?seal.Identity {
    return (try keyring.loadIdentity(io, alloc)) orelse {
        try w.print("{s}{s}{s} no keypair yet. run {s}sdt key new{s}\n", .{ ui.on(.red), ui.cross, ui.off(), ui.on(.cyan), ui.off() });
        return null;
    };
}

fn cmdKey(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    if (rest.len == 0) return keyUsage(w);
    const sub = rest[0];

    if (eq(sub, "new")) {
        const id = keyring.createIdentity(io, alloc, false) catch |e| switch (e) {
            keyring.Error.IdentityExists => {
                const path = (try keyring.identityPath(alloc)) orelse "";
                defer if (path.len != 0) alloc.free(path);
                try w.print("you already have a keypair at {s}\n", .{path});
                return;
            },
            keyring.Error.NoHome => {
                try w.writeAll("cannot locate a config directory (set HOME or XDG_CONFIG_HOME)\n");
                return;
            },
            else => return e,
        };
        try printPublicKey(alloc, w, id.publicId(), "created");
        return;
    }

    if (eq(sub, "show")) {
        const id = (try requireIdentity(io, alloc, w)) orelse return;
        try printPublicKey(alloc, w, id.publicId(), "your public key");
        return;
    }

    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);
    try noteSealMigration(io, alloc, w, &s, work);

    if (eq(sub, "list")) {
        var manifest = (try loadRepoManifest(io, alloc, w, &s, work)) orelse return;
        defer manifest.deinit();
        const mine = if (try keyring.loadIdentity(io, alloc)) |id| id.publicId() else null;
        for (manifest.members.items) |m| {
            const fp = try m.public.fingerprint(alloc);
            defer alloc.free(fp);
            const is_me = if (mine) |p| std.mem.eql(u8, &p.x, &m.public.x) else false;
            const mark = if (is_me) ui.branch_mark else ui.bullet;
            const mark_color: ui.Color = if (is_me) .cyan else .dim;
            try w.print("{s}{s}{s} {s}", .{ ui.on(mark_color), mark, ui.off(), m.name });
            try ui.pad(w, m.name, 14);
            try w.print("{s}{s}{s}{s}\n", .{ ui.on(.magenta), fp, ui.off(), if (is_me) "  (you)" else "" });
        }
        return;
    }

    if (eq(sub, "add")) {
        if (rest.len < 3) return keyUsage(w);
        const name = rest[1];
        const public = seal.PublicId.decode(rest[2]) catch {
            try w.writeAll("that does not look like an sdt public key\n");
            return;
        };
        var manifest = (try loadRepoManifest(io, alloc, w, &s, work)) orelse return;
        defer manifest.deinit();

        const key = (try keyring.repoKey(io, alloc, &manifest)) orelse {
            try w.writeAll("you cannot read this repo's secrets, so you cannot grant access\n");
            return;
        };
        if (manifest.findMember(name)) |i| {
            if (!std.mem.eql(u8, &manifest.members.items[i].public.x, &public.x)) {
                const old_fp = try manifest.members.items[i].public.fingerprint(alloc);
                defer alloc.free(old_fp);
                try w.print("warning: {s} already exists with a different key ({s})\n", .{ name, old_fp });
                try w.writeAll("if you did not expect this, stop and verify out of band\n");
            }
        }
        try manifest.putMember(io, key, name, public);
        try keyring.saveManifest(alloc, &s, &manifest);

        const fp = try public.fingerprint(alloc);
        defer alloc.free(fp);
        try w.print("{s}{s}{s} {s} can now read the sealed values\n", .{ ui.on(.green), ui.check, ui.off(), name });
        try w.print("  {s}fingerprint{s}  {s}{s}{s}\n", .{ ui.on(.dim), ui.off(), ui.on(.magenta), fp, ui.off() });
        try w.print("{s}confirm that out loud with them, then push. the grant travels in the native carrier, never in git{s}\n", .{ ui.on(.dim), ui.off() });
        return;
    }

    if (eq(sub, "remove")) {
        if (rest.len < 2) return keyUsage(w);
        var manifest = (try loadRepoManifest(io, alloc, w, &s, work)) orelse return;
        defer manifest.deinit();
        if (!manifest.removeMember(rest[1])) {
            try w.print("no member named {s}\n", .{rest[1]});
            return;
        }
        try keyring.saveManifest(alloc, &s, &manifest);
        try w.print("removed {s} from the members\n", .{rest[1]});
        try w.writeAll("they still hold the old key and every commit they already cloned.\n");
        try w.writeAll("run `sdt rotate`, then rotate the underlying secrets themselves\n");
        try w.writeAll("(new database password, new API keys). only that actually revokes them.\n");
        return;
    }

    try keyUsage(w);
}

fn printPublicKey(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    public: seal.PublicId,
    label: []const u8,
) !void {
    const enc = try public.encode(alloc);
    defer alloc.free(enc);
    const fp = try public.fingerprint(alloc);
    defer alloc.free(fp);
    try w.print("{s}{s}{s}\n\n{s}\n\n  {s}fingerprint{s}  {s}{s}{s}\n", .{
        ui.on(.bold), label, ui.off(), enc, ui.on(.dim), ui.off(), ui.on(.magenta), fp, ui.off(),
    });
}

fn pathInHistory(alloc: std.mem.Allocator, s: *Store, path: []const u8) !bool {
    const branch = try s.headBranch();
    defer alloc.free(branch);
    if (!s.refExists(branch)) return false;

    var seen = std.AutoHashMap([Oid.len]u8, void).init(alloc);
    defer seen.deinit();
    var queue: std.ArrayList(Oid) = .empty;
    defer queue.deinit(alloc);
    try queue.append(alloc, s.readRef(branch) catch return false);

    while (queue.pop()) |current| {
        if ((try seen.getOrPut(current.bytes)).found_existing) continue;
        const change = s.readChange(current) catch continue;
        defer object.freeChange(alloc, change);
        const tree = s.readTree(change.tree) catch continue;
        defer object.freeTree(alloc, tree);
        for (tree.entries) |e| {
            if (e.mode == .sealed) continue;
            if (std.mem.eql(u8, e.path, path)) return true;
        }
        for (change.parents) |p| try queue.append(alloc, p);
    }
    return false;
}

fn cmdSeal(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer, rest: []const []const u8) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);
    try noteSealMigration(io, alloc, w, &s, work);

    if (rest.len != 0 and eq(rest[0], "status")) {
        var manifest = (try loadRepoManifest(io, alloc, w, &s, work)) orelse return;
        defer manifest.deinit();
        for (manifest.files.items) |f| {
            const present = if (work.access(io, f.path, .{})) |_| true else |_| false;
            const recorded = try keyring.headSealedForm(&s, f.path);
            defer if (recorded) |r| alloc.free(r);
            const where: []const u8 = if (recorded != null) "sealed in history" else "not saved yet";
            try w.print("  {s}{s}{s} {s} {s}{s}{s} {s}{s}{s}\n", .{
                ui.on(if (present) .green else .yellow), if (present) ui.check else ui.warn, ui.off(),
                f.path,                                  ui.on(.dim),                        ui.arrow,
                ui.off(),                                ui.on(.cyan),                       where,
                ui.off(),
            });
            if (!present) try ui.hint(w, "      no local plaintext. run `sdt unseal`");
        }
        try w.print("{d} member(s) can read these values\n", .{manifest.members.items.len});
        const key = try keyring.repoKey(io, alloc, &manifest);
        if (key == null) try w.writeAll("you are not one of them\n");
        return;
    }

    if (rest.len != 0 and (eq(rest[0], "-h") or eq(rest[0], "--help"))) return sealUsage(w);

    if (rest.len != 0) {
        const path = rest[0];
        work.access(io, path, .{}) catch {
            try w.print("no such file: {s}\n", .{path});
            return;
        };
        const id = (try requireIdentity(io, alloc, w)) orelse return;

        var manifest = (try keyring.loadManifest(io, alloc, &s, work)) orelse
            seal.Manifest.empty(alloc);
        defer manifest.deinit();

        const key = if (manifest.members.items.len == 0) blk: {
            const fresh = seal.newRepoKey(io);
            var name = try config.get(&s, alloc, "user.name") orelse
                try alloc.dupe(u8, "me");
            defer alloc.free(name);
            if (name.len == 0) {
                alloc.free(name);
                name = try alloc.dupe(u8, "me");
            }
            try manifest.putMember(io, fresh, name, id.publicId());
            break :blk fresh;
        } else (try keyring.repoKey(io, alloc, &manifest)) orelse {
            try w.print("{s}{s}{s} you cannot read this repo's secrets. ask a member to `sdt key add` you\n", .{ ui.on(.red), ui.cross, ui.off() });
            return;
        };
        _ = key;

        if (!try manifest.addPath(path)) {
            try w.print("{s} is already sealed\n", .{path});
        }
        try keyring.saveManifest(alloc, &s, &manifest);
        try keyring.protectPath(io, alloc, work, path);

        if (try pathInHistory(alloc, &s, path)) {
            try w.print("warning: {s} is already committed in this repo's history.\n", .{path});
            try w.writeAll("sealing it now protects future changes only. the old plaintext is\n");
            try w.writeAll("still in past changes and in every clone. treat those values as leaked\n");
            try w.writeAll("and rotate them.\n\n");
        }
    }

    var plan = keyring.prepare(&s, work) catch |e| {
        try w.print("seal failed: {t}\n", .{e});
        return;
    };
    defer plan.deinit();

    if (plan.sources.len == 0) {
        try w.writeAll("nothing is sealed here yet (run `sdt seal <path>`)\n");
        return;
    }
    if (!plan.have_key) {
        try w.print("{s}{s}{s} you cannot read this repo's secrets. ask a member to `sdt key add` you\n", .{ ui.on(.red), ui.cross, ui.off() });
        return;
    }
    for (plan.sources) |src| {
        const ready = plan.isSealed(src);
        try w.print("  {s}{s}{s} {s} {s}{s}{s} {s}{s}{s}\n", .{
            ui.on(if (ready) .green else .yellow), if (ready) ui.check else ui.warn, ui.off(),
            src,                                   ui.on(.dim),                      ui.arrow,
            ui.off(),                              ui.on(.cyan),                     if (ready) "sealed" else "no plaintext to seal",
            ui.off(),
        });
    }
    try w.print("\n{s}`sdt save` records it sealed. the plaintext stays out of every change, and git never sees the path at all{s}\n", .{
        ui.on(.dim), ui.off(),
    });
}

fn cmdUnseal(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);
    try noteSealMigration(io, alloc, w, &s, work);

    const out = keyring.unsealAll(io, alloc, &s, work) catch |e| switch (e) {
        keyring.Error.NoManifest => {
            try w.writeAll("nothing is sealed here yet (run `sdt seal <path>`)\n");
            return;
        },
        seal.Error.NotAMember => {
            try w.print("{s}{s}{s} you cannot read this repo's secrets. ask a member to `sdt key add` you\n", .{ ui.on(.red), ui.cross, ui.off() });
            try w.writeAll("(`sdt key show` prints the public key they need)\n");
            return;
        },
        seal.Error.BadToken => {
            try w.writeAll("a sealed value failed to decrypt. the file may be corrupt or edited\n");
            return;
        },
        else => return e,
    };
    try w.print("{s}{s}{s} wrote {d} file(s)", .{ ui.on(.green), ui.check, ui.off(), out.written });
    if (out.skipped != 0) try w.print(", skipped {d} with no sealed form", .{out.skipped});
    try w.writeAll("\n");
}

fn cmdRotate(io: std.Io, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s = (try openRepo(io, alloc, w)) orelse return;
    defer s.deinit();
    var work = try openWork(io);
    defer work.close(io);
    try noteSealMigration(io, alloc, w, &s, work);

    var manifest = (try loadRepoManifest(io, alloc, w, &s, work)) orelse return;
    defer manifest.deinit();

    const old = (try keyring.repoKey(io, alloc, &manifest)) orelse {
        try w.writeAll("you cannot read this repo's secrets, so you cannot rotate them\n");
        return;
    };

    for (manifest.files.items) |f| {
        if (work.access(io, f.path, .{})) |_| continue else |_| {}
        const recorded = try keyring.headSealedForm(&s, f.path);
        defer if (recorded) |r| alloc.free(r);
        const sealed = recorded orelse f.body orelse continue;
        const plain = try seal.unsealText(alloc, old, f.path, sealed);
        defer alloc.free(plain);
        try work.writeFile(io, .{
            .sub_path = f.path,
            .data = plain,
            .flags = .{ .permissions = .fromMode(0o600) },
        });
    }

    const fresh = seal.newRepoKey(io);
    try manifest.rewrapAll(io, fresh);

    for (manifest.files.items) |f| {
        if (f.body == null) continue;
        const plain = work.readFileAlloc(io, f.path, alloc, .unlimited) catch continue;
        defer alloc.free(plain);
        const sealed = try seal.sealText(alloc, fresh, f.path, plain);
        defer alloc.free(sealed);
        _ = try manifest.setBody(f.path, sealed);
    }
    try keyring.saveManifest(alloc, &s, &manifest);

    try w.print("{s}{s}{s} rotated the repo key, re-wrapped to {d} member(s)\n", .{
        ui.on(.green), ui.check, ui.off(), manifest.members.items.len,
    });
    try ui.hint(w, "`sdt save` records every sealed value under the new key");
    try w.writeAll("anyone removed earlier still holds the OLD key and any commit they cloned.\n");
    try w.writeAll("rotate the secrets themselves too (new password, new API key), or they keep working.\n");
}

test {
    std.testing.refAllDecls(@This());
    _ = seal;
    _ = keyring;
    _ = share;
    _ = wormhole;
    _ = ui;
    _ = discovery;
    _ = oid;
    _ = cdc;
    _ = object;
    _ = store;
    _ = workspace;
    _ = oplog;
    _ = opdag;
    _ = git;
    _ = diff;
    _ = branches;
    _ = config;
    _ = merge;
    _ = watch;
    _ = net;
    _ = ignore;
    _ = provenance;
    _ = attribution;
    _ = agentscan;
    _ = update;
    _ = gc;
    _ = blame;
    _ = completions;
    _ = absorb;
    _ = lfs;
    _ = proc;
    _ = @import("applog.zig");
    _ = @import("integrity.zig");
    _ = moment;
    _ = verdict;
    _ = revspec;
    _ = checks;
    _ = readset;
    _ = warrant;
    _ = tracer;
    _ = grade;
    _ = probe;
    _ = sched;
    _ = rewind;
    _ = freshness;
    _ = fork;
    _ = recap;
    _ = flow;
    _ = superpose;
    _ = live;
    _ = mesh;
    _ = @import("index.zig");
    _ = settings;
    _ = worktrees;
    _ = transfer;
}

extern "c" fn chdir(path: [*:0]const u8) c_int;

test "joinCommand keeps a single word verbatim and quotes what the shell would split" {
    const alloc = std.testing.allocator;

    const one = try joinCommand(alloc, &.{"zig build test && ls"});
    defer alloc.free(one);
    try std.testing.expectEqualStrings("zig build test && ls", one);

    const plain = try joinCommand(alloc, &.{ "zig", "build", "test" });
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("zig build test", plain);

    const quoted = try joinCommand(alloc, &.{ "grep", "a b", "it's", "" });
    defer alloc.free(quoted);
    try std.testing.expectEqualStrings("grep 'a b' 'it'\\''s' ''", quoted);
}

test "openWorkFrom finds the repo root from a nested subdirectory" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo/native/deep");
    var root = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer root.close(io);
    var s = try Store.init(io, alloc, root);
    defer s.deinit();
    try root.writeFile(io, .{ .sub_path = "top.txt", .data = "root file" });

    var nested = try tmp.dir.openDir(io, "repo/native/deep", .{ .iterate = true });
    defer nested.close(io);

    var work = try openWorkFrom(io, nested);
    defer work.close(io);

    const got = try work.readFileAlloc(io, "top.txt", alloc, .unlimited);
    defer alloc.free(got);
    try std.testing.expectEqualStrings("root file", got);
}

test "a checkout run from a nested subdirectory writes to the repo root" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo/native");
    var root = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer root.close(io);
    var s = try Store.init(io, alloc, root);
    defer s.deinit();

    try root.writeFile(io, .{ .sub_path = "native/lib.zig", .data = "v1" });
    _ = try workspace.snapshot(&s, root, "Nico <n@x>", "main", 1_700_000_000);

    try branches.create(&s, "side");
    try branches.switchTo(&s, root, "side");
    try root.writeFile(io, .{ .sub_path = "native/lib.zig", .data = "v2" });
    _ = try workspace.snapshot(&s, root, "Nico <n@x>", "side", 1_700_000_001);

    const before_path = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", alloc);
    defer alloc.free(before_path);
    const before = try alloc.dupeSentinel(u8, before_path, 0);
    defer alloc.free(before);
    const nested_path = try tmp.dir.realPathFileAlloc(io, "repo/native", alloc);
    defer alloc.free(nested_path);
    const nested_abs = try alloc.dupeSentinel(u8, nested_path, 0);
    defer alloc.free(nested_abs);

    try std.testing.expectEqual(@as(c_int, 0), chdir(nested_abs.ptr));
    defer _ = chdir(before.ptr);

    var work = try openWork(io);
    defer work.close(io);
    try branches.switchTo(&s, work, "main");

    const got = try root.readFileAlloc(io, "native/lib.zig", alloc, .unlimited);
    defer alloc.free(got);
    try std.testing.expectEqualStrings("v1", got);
    try std.testing.expectError(error.FileNotFound, root.access(io, "native/native", .{}));
    try std.testing.expectError(error.FileNotFound, root.access(io, "native/repo", .{}));
}

fn singleTipView(alloc: std.mem.Allocator, name: []const u8, tip: Oid) !opdag.View {
    const refs = try alloc.alloc(opdag.RefState, 1);
    errdefer alloc.free(refs);
    const tips = try alloc.alloc(Oid, 1);
    errdefer alloc.free(tips);
    tips[0] = tip;
    refs[0] = .{ .name = try alloc.dupe(u8, name), .tips = tips };
    return .{ .refs = refs, .head_branch = try alloc.dupe(u8, name) };
}

fn divergeMain(io: std.Io, alloc: std.mem.Allocator, s: *Store, root: std.Io.Dir) !void {
    try root.writeFile(io, .{ .sub_path = "a.txt", .data = "v1" });
    const c1 = try workspace.snapshot(s, root, "Nico <n@x>", "main", 1_700_000_000);
    _ = try opdag.commit(s, alloc, "snapshot", 1, "main");

    try root.writeFile(io, .{ .sub_path = "a.txt", .data = "v2" });
    const c2 = try workspace.snapshot(s, root, "Nico <n@x>", "main", 1_700_000_001);

    try s.updateRef("main", c1);
    try root.writeFile(io, .{ .sub_path = "a.txt", .data = "v3" });
    const c3 = try workspace.snapshot(s, root, "Nico <n@x>", "main", 1_700_000_002);

    const base = try opdag.heads(s, alloc);
    defer alloc.free(base);

    var left = try singleTipView(alloc, "main", c2);
    defer left.deinit(alloc);
    var right = try singleTipView(alloc, "main", c3);
    defer right.deinit(alloc);

    const lv = try opdag.writeView(s, left);
    const rv = try opdag.writeView(s, right);
    _ = try opdag.commitWith(s, alloc, base, lv, "snapshot", 2, "main");
    _ = try opdag.commitWith(s, alloc, base, rv, "snapshot", 3, "main");
}

fn enterRepo(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) ![:0]u8 {
    const before_path = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", alloc);
    defer alloc.free(before_path);
    const before = try alloc.dupeSentinel(u8, before_path, 0);
    errdefer alloc.free(before);

    const here_path = try dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(here_path);
    const here = try alloc.dupeSentinel(u8, here_path, 0);
    defer alloc.free(here);

    if (chdir(here.ptr) != 0) return error.ChdirFailed;
    return before;
}

test "applying a pull preserves in-flight edits and ignores an older result" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Store.init(io, alloc, tmp.dir);
    defer s.deinit();
    const previous_dir = try enterRepo(io, alloc, tmp.dir);
    defer alloc.free(previous_dir);
    defer _ = chdir(previous_dir.ptr);

    const author = "Nico <n@x>";
    try tmp.dir.writeFile(io, .{ .sub_path = "local.txt", .data = "base" });
    const base = try workspace.snapshot(&s, tmp.dir, author, "base", 1);
    try branches.create(&s, "remote");
    try branches.switchTo(&s, tmp.dir, "remote");
    try tmp.dir.writeFile(io, .{ .sub_path = "remote.txt", .data = "update" });
    const remote = try workspace.snapshot(&s, tmp.dir, author, "remote update", 2);
    try branches.switchTo(&s, tmp.dir, "main");

    try tmp.dir.writeFile(io, .{ .sub_path = "local.txt", .data = "edited during fetch" });
    var output = std.Io.Writer.Allocating.init(alloc);
    defer output.deinit();
    var remote_branch = "remote".*;
    try applyFetchedPull(io, alloc, &output.writer, &s, "main", "origin", "fixture", .{ .branch = &remote_branch, .tip = remote });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "auto-saved your work first") != null);
    const tip = try s.readRef("main");
    const merged = try s.readChange(tip);
    defer object.freeChange(alloc, merged);
    try std.testing.expectEqual(@as(usize, 2), merged.parents.len);
    try std.testing.expect(merged.parents[1].eql(remote));
    const kept = try tmp.dir.readFileAlloc(io, "local.txt", alloc, .unlimited);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("edited during fetch", kept);
    const downloaded = try tmp.dir.readFileAlloc(io, "remote.txt", alloc, .unlimited);
    defer alloc.free(downloaded);
    try std.testing.expectEqualStrings("update", downloaded);

    try tmp.dir.writeFile(io, .{ .sub_path = "local.txt", .data = "edited again" });
    try applyFetchedPull(io, alloc, &output.writer, &s, "main", "origin", "fixture", .{ .branch = &remote_branch, .tip = base });
    try std.testing.expect((try s.readRef("main")).eql(tip));
    const latest = try tmp.dir.readFileAlloc(io, "local.txt", alloc, .unlimited);
    defer alloc.free(latest);
    try std.testing.expectEqualStrings("edited again", latest);
}

test "a single op head is left alone and never decoded" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Store.init(io, alloc, tmp.dir);
    defer s.deinit();

    const ghost = Oid.ofBytes("an operation whose object was never written");
    try opdag.addHead(&s, ghost);
    try s.updateRef("main", Oid.ofBytes("tip"));

    resolveOps(alloc, &s);

    const hs = try opdag.heads(&s, alloc);
    defer alloc.free(hs);
    try std.testing.expectEqual(@as(usize, 1), hs.len);
    try std.testing.expect(hs[0].eql(ghost));
    try std.testing.expect((try s.readRef("main")).eql(Oid.ofBytes("tip")));
    try std.testing.expect(divergence(alloc, &s) == null);
}

test "a mutating command merges two op heads down to one" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    var root = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer root.close(io);

    var s = try Store.init(io, alloc, root);
    defer s.deinit();
    try divergeMain(io, alloc, &s, root);

    {
        const hs = try opdag.heads(&s, alloc);
        defer alloc.free(hs);
        try std.testing.expectEqual(@as(usize, 2), hs.len);
    }

    const before = try enterRepo(io, alloc, root);
    defer alloc.free(before);
    defer _ = chdir(before.ptr);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var aw = std.Io.Writer.Allocating.fromArrayList(alloc, &out);
    defer out = aw.toArrayList();
    try cmdSave(io, alloc, &aw.writer, &.{});

    var after = try Store.discover(io, alloc, std.Io.Dir.cwd());
    defer after.deinit();
    const hs = try opdag.heads(&after, alloc);
    defer alloc.free(hs);
    try std.testing.expectEqual(@as(usize, 1), hs.len);

    const head_op = try opdag.readOperation(&after, alloc, hs[0]);
    defer opdag.freeOperation(alloc, head_op);
    try std.testing.expectEqual(@as(usize, 1), head_op.parents.len);

    const merged = try opdag.readOperation(&after, alloc, head_op.parents[0]);
    defer opdag.freeOperation(alloc, merged);
    try std.testing.expectEqualStrings("merge", merged.kind);
    try std.testing.expectEqual(@as(usize, 2), merged.parents.len);

    var view = try opdag.readView(&after, alloc, merged.view);
    defer view.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), view.find("main").?.tips.len);
}

test "status names a branch that holds more than one tip" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    var root = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer root.close(io);

    var s = try Store.init(io, alloc, root);
    defer s.deinit();
    try divergeMain(io, alloc, &s, root);
    resolveOps(alloc, &s);

    const before = try enterRepo(io, alloc, root);
    defer alloc.free(before);
    defer _ = chdir(before.ptr);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var aw = std.Io.Writer.Allocating.fromArrayList(alloc, &out);
    defer out = aw.toArrayList();

    try cmdStatus(io, alloc, &aw.writer, &.{});
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "branch main diverged: 2 tips") != null);

    aw.clearRetainingCapacity();
    try cmdStatus(io, alloc, &aw.writer, &.{"--json"});
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\"diverged\":[{\"branch\":\"main\",\"tips\":2}]") != null);

    aw.clearRetainingCapacity();
    try cmdDoctor(io, alloc, &aw.writer);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "branch main diverged: 2 tips") != null);

    aw.clearRetainingCapacity();
    try cmdBranch(io, alloc, &aw.writer, &.{});
    var buf: [Oid.len * 2]u8 = undefined;
    var view = try opdag.currentView(&s, alloc);
    defer view.deinit(alloc);
    for (view.find("main").?.tips) |t| {
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), shortHex(t, &buf)) != null);
    }
}

test "a damaged op-heads directory is silent and never fails a command" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Store.init(io, alloc, tmp.dir);
    defer s.deinit();

    try s.updateRef("main", Oid.ofBytes("tip"));
    try s.root.writeFile(io, .{ .sub_path = opdag.heads_dir, .data = "not a directory" });

    resolveOps(alloc, &s);
    try std.testing.expect(divergence(alloc, &s) == null);
    try std.testing.expect((try s.readRef("main")).eql(Oid.ofBytes("tip")));

    oplog.record(&s, .{
        .kind = .other,
        .branch = "main",
        .prev = Oid.zero(),
        .new = Oid.ofBytes("tip"),
        .timestamp = 1_700_000_000,
    }) catch {};
    resolveOps(alloc, &s);
    try std.testing.expect((try s.readRef("main")).eql(Oid.ofBytes("tip")));
}

const CliFixture = struct {
    tmp: std.testing.TmpDir,
    root: std.Io.Dir,
    store: Store,
    back: [:0]u8,
    out: std.ArrayList(u8),
    aw: std.Io.Writer.Allocating,

    fn init() !*CliFixture {
        const io = std.testing.io;
        const alloc = std.testing.allocator;
        const self = try alloc.create(CliFixture);
        errdefer alloc.destroy(self);

        self.tmp = std.testing.tmpDir(.{});
        try self.tmp.dir.createDirPath(io, "repo");
        self.root = try self.tmp.dir.openDir(io, "repo", .{ .iterate = true });
        self.store = try Store.init(io, alloc, self.root);
        self.back = try enterRepo(io, alloc, self.root);
        self.out = .empty;
        self.aw = std.Io.Writer.Allocating.fromArrayList(alloc, &self.out);
        return self;
    }

    fn deinit(self: *CliFixture) void {
        const io = std.testing.io;
        const alloc = std.testing.allocator;
        self.out = self.aw.toArrayList();
        self.out.deinit(alloc);
        _ = chdir(self.back.ptr);
        alloc.free(self.back);
        self.store.deinit();
        self.root.close(io);
        self.tmp.cleanup();
        alloc.destroy(self);
    }

    fn w(self: *CliFixture) *std.Io.Writer {
        return &self.aw.writer;
    }

    fn said(self: *CliFixture) []const u8 {
        return self.aw.written();
    }

    fn clear(self: *CliFixture) void {
        self.aw.clearRetainingCapacity();
    }

    fn write(self: *CliFixture, path: []const u8, data: []const u8) !void {
        try self.root.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *CliFixture, path: []const u8) ![]u8 {
        return self.root.readFileAlloc(std.testing.io, path, std.testing.allocator, .unlimited);
    }

    fn save(self: *CliFixture, message: []const u8) !Oid {
        return workspace.snapshot(&self.store, self.root, "T <t@e.com>", message, nowSeconds(std.testing.io));
    }

    fn tip(self: *CliFixture) !Oid {
        const branch = try self.store.headBranch();
        defer std.testing.allocator.free(branch);
        return self.store.readRef(branch);
    }

    fn messageOf(self: *CliFixture, change: Oid) ![]u8 {
        const c = try self.store.readChange(change);
        defer object.freeChange(std.testing.allocator, c);
        return std.testing.allocator.dupe(u8, c.message);
    }

    fn chain(self: *CliFixture) ![]Oid {
        return history.chainOf(&self.store, std.testing.allocator, try self.tip());
    }
};

test "status reports conflict markers a rewrite left inside a saved change" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("f.txt", "a\nb\nc\n");
    _ = try f.save("root");

    try branches.create(&f.store, "feature");
    try branches.switchTo(&f.store, f.root, "feature");
    try f.write("f.txt", "X\nb\nc\n");
    _ = try f.save("mine");

    try branches.switchTo(&f.store, f.root, "main");
    try f.write("f.txt", "Y\nb\nc\n");
    _ = try f.save("theirs");
    try branches.switchTo(&f.store, f.root, "feature");

    try cmdRebase(io, alloc, f.w(), &.{"main"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "came out conflicted") != null);

    const on_disk = try f.read("f.txt");
    defer alloc.free(on_disk);
    try std.testing.expect(merge.hasConflictMarkers(on_disk));

    f.clear();
    try cmdStatus(io, alloc, f.w(), &.{});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "clean, nothing to save") == null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "unresolved conflict in 1 saved file(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "f.txt") != null);

    f.clear();
    try cmdStatus(io, alloc, f.w(), &.{"--json"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "\"marked\":[\"f.txt\"]") != null);

    try f.write("f.txt", "X\nb\nc\n");
    _ = try f.save("resolved");
    f.clear();
    try cmdStatus(io, alloc, f.w(), &.{});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "unresolved conflict") == null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "clean, nothing to save") != null);
}

test "status detects edited binary and ignored tracked files after warming marker cache" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const markers = "<<<<<<< ours\nleft\n=======\nright\n>>>>>>> theirs\n";
    var f = try CliFixture.init();
    defer f.deinit();

    const binary = "\x00" ++ markers[1..];
    try f.write("data.bin", binary);
    try f.write("ignored.txt", "clean\n");
    _ = try f.save("root");

    try cmdStatus(io, alloc, f.w(), &.{"--json"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "\"marked\":[]") != null);
    var clean = merge.CleanBlobs.load(&f.store, alloc);
    defer clean.deinit();
    try std.testing.expect(clean.keepKnownClean(try f.store.hashFileContent(binary)));

    try f.root.deleteFile(io, "data.bin");
    try f.write("data.bin", markers);
    try f.write("ignored.txt", markers);
    try f.write(".grignore", "ignored.txt\n");
    f.clear();
    try cmdStatus(io, alloc, f.w(), &.{"--json"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "\"marked\":[\"data.bin\",\"ignored.txt\"]") != null);
}

test "split takes -m after the path separator instead of eating it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("keep.txt", "keep\n");
    _ = try f.save("root");
    try f.root.createDirPath(io, "docs");
    try f.write("src.zig", "code\n");
    try f.write("docs/readme.md", "docs\n");
    _ = try f.save("code and docs");

    try cmdSplit(io, alloc, f.w(), &.{ "--", "docs", "-m", "docs only" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "split") != null);

    const chain = try f.chain();
    defer alloc.free(chain);
    try std.testing.expectEqual(@as(usize, 3), chain.len);

    const extracted = try f.messageOf(chain[1]);
    defer alloc.free(extracted);
    try std.testing.expectEqualStrings("docs only", extracted);

    const remainder = try f.messageOf(chain[2]);
    defer alloc.free(remainder);
    try std.testing.expectEqualStrings("code and docs", remainder);
}

test "describe renames a change below the tip and keeps the rest" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("a.txt", "a\n");
    const root = try f.save("wip");
    try f.write("b.txt", "b\n");
    _ = try f.save("the tip");

    var hex: [Oid.len * 2]u8 = undefined;
    _ = root.toHex(&hex);
    try cmdDescribe(io, alloc, f.w(), &.{ "-m", "add the a module", "--at", hex[0..12] });

    const chain = try f.chain();
    defer alloc.free(chain);
    try std.testing.expectEqual(@as(usize, 2), chain.len);

    const renamed = try f.messageOf(chain[0]);
    defer alloc.free(renamed);
    try std.testing.expectEqualStrings("add the a module", renamed);

    const kept = try f.messageOf(chain[1]);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("the tip", kept);
}

test "drop removes a change and leaves its content in the working tree" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("a.txt", "a\n");
    _ = try f.save("root");
    try f.write("debris.txt", "debris\n");
    _ = try f.save("debris");

    try cmdDrop(io, alloc, f.w(), &.{});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "still in the working tree") != null);

    const chain = try f.chain();
    defer alloc.free(chain);
    try std.testing.expectEqual(@as(usize, 1), chain.len);

    const on_disk = try f.read("debris.txt");
    defer alloc.free(on_disk);
    try std.testing.expectEqualStrings("debris\n", on_disk);

    f.clear();
    try cmdStatus(io, alloc, f.w(), &.{});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "debris.txt") != null);

    f.clear();
    try cmdUndo(io, alloc, f.w());
    const back = try f.chain();
    defer alloc.free(back);
    try std.testing.expectEqual(@as(usize, 2), back.len);
}

test "take copies a change from another branch and one undo removes it again" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("a.txt", "a\n");
    _ = try f.save("root");
    try branches.create(&f.store, "feature");
    try branches.switchTo(&f.store, f.root, "feature");
    try f.write("feature.txt", "feature\n");
    const on_feature = try f.save("feature work");
    try branches.switchTo(&f.store, f.root, "main");

    try cmdTake(io, alloc, f.w(), &.{"feature"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "took") != null);
    const chain = try f.chain();
    defer alloc.free(chain);
    try std.testing.expectEqual(@as(usize, 2), chain.len);

    const taken = try f.store.readChange(chain[1]);
    defer object.freeChange(alloc, taken);
    const original = try f.store.readChange(on_feature);
    defer object.freeChange(alloc, original);
    try std.testing.expectEqualSlices(u8, &original.change_id, &taken.change_id);
    try std.testing.expectEqualStrings("feature work", taken.message);

    const on_disk = try f.read("feature.txt");
    defer alloc.free(on_disk);
    try std.testing.expectEqualStrings("feature\n", on_disk);
    try std.testing.expect((try f.store.readRef("feature")).eql(on_feature));

    f.clear();
    try cmdTake(io, alloc, f.w(), &.{"feature"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "already on main") != null);

    f.clear();
    try cmdUndo(io, alloc, f.w());
    const back = try f.chain();
    defer alloc.free(back);
    try std.testing.expectEqual(@as(usize, 1), back.len);
}

test "move sends a change to another branch and one undo puts both branches back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("a.txt", "a\n");
    const root = try f.save("root");
    try branches.create(&f.store, "feature");
    try f.write("stray.txt", "stray\n");
    const stray = try f.save("stray");

    try cmdMove(io, alloc, f.w(), &.{ "main", "feature" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "moved") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "from main to feature") != null);
    try std.testing.expect((try f.store.readRef("main")).eql(root));
    const feature_chain = try history.chainOf(&f.store, alloc, try f.store.readRef("feature"));
    defer alloc.free(feature_chain);
    try std.testing.expectEqual(@as(usize, 2), feature_chain.len);
    const moved = try f.store.readChange(feature_chain[1]);
    defer object.freeChange(alloc, moved);
    try std.testing.expectEqualStrings("stray", moved.message);
    try std.testing.expectError(error.FileNotFound, f.root.access(io, "stray.txt", .{}));

    f.clear();
    try cmdUndo(io, alloc, f.w());
    try std.testing.expect((try f.store.readRef("main")).eql(stray));
    try std.testing.expect((try f.store.readRef("feature")).eql(root));
}

test "work list, status, merge, remove, and restore run the worktree's whole life" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("a.txt", "a\n");
    _ = try f.save("root");

    try cmdWork(io, alloc, f.w(), &.{"../copy"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "worktree at ../copy") != null);

    f.clear();
    try cmdWork(io, alloc, f.w(), &.{"list"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "copy") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "clean") != null);

    var copy = try f.tmp.dir.openDir(io, "copy", .{ .iterate = true });
    defer copy.close(io);
    {
        var child = try Store.open(io, alloc, copy);
        defer child.deinit();
        try copy.writeFile(io, .{ .sub_path = "b.txt", .data = "b\n" });
        _ = try workspace.snapshot(&child, copy, "T <t@e.com>", "in the copy", nowSeconds(io));
    }

    f.clear();
    try cmdWork(io, alloc, f.w(), &.{ "status", "copy" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "1 ahead") != null);

    f.clear();
    try cmdWork(io, alloc, f.w(), &.{ "list", "--json" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "\"ahead\":1") != null);

    f.clear();
    try cmdWork(io, alloc, f.w(), &.{ "merge", "copy" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "merged copy into main") != null);
    const chain = try f.chain();
    defer alloc.free(chain);
    try std.testing.expectEqual(@as(usize, 2), chain.len);
    const merged = try f.read("b.txt");
    defer alloc.free(merged);
    try std.testing.expectEqualStrings("b\n", merged);

    try copy.writeFile(io, .{ .sub_path = "b.txt", .data = "edited\n" });
    f.clear();
    try cmdWork(io, alloc, f.w(), &.{ "remove", "copy" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "unsaved") != null);
    try f.tmp.dir.access(io, "copy", .{});

    f.clear();
    try cmdWork(io, alloc, f.w(), &.{ "remove", "copy", "--force" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "removed worktree copy") != null);
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(io, "copy", .{}));

    f.clear();
    try cmdWork(io, alloc, f.w(), &.{"list"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "no worktrees") != null);

    f.clear();
    try cmdWork(io, alloc, f.w(), &.{ "restore", "copy" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "restored worktree copy") != null);
    try f.tmp.dir.access(io, "copy", .{});

    f.clear();
    try cmdUndo(io, alloc, f.w());
    const back = try f.chain();
    defer alloc.free(back);
    try std.testing.expectEqual(@as(usize, 1), back.len);
}

test "branch -d refuses the current branch, refuses unmerged work, then deletes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("a.txt", "a\n");
    _ = try f.save("root");
    try branches.create(&f.store, "scratch");
    try branches.switchTo(&f.store, f.root, "scratch");
    try f.write("scratch.txt", "scratch\n");
    _ = try f.save("scratch work");
    try branches.switchTo(&f.store, f.root, "main");

    try cmdBranch(io, alloc, f.w(), &.{ "-d", "main" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "is the branch you are on") != null);
    try std.testing.expect(f.store.refExists("main"));

    f.clear();
    try cmdBranch(io, alloc, f.w(), &.{ "-d", "ghost" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "no such branch") != null);

    f.clear();
    try cmdBranch(io, alloc, f.w(), &.{ "-d", "scratch" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "no other branch reaches") != null);
    try std.testing.expect(f.store.refExists("scratch"));

    f.clear();
    try cmdBranch(io, alloc, f.w(), &.{ "-D", "scratch" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "deleted branch") != null);
    try std.testing.expect(!f.store.refExists("scratch"));

    f.clear();
    try cmdUndo(io, alloc, f.w());
    try std.testing.expect(f.store.refExists("scratch"));
}

test "amend sends a hunk of the working tree back into a named change" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    const old = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n";
    const new = "1a\n2\n3\n4\n5\n6\n7\n8\n9\n10a\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n";
    const first_only = "1a\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n";

    try f.write("app.zig", old);
    const root = try f.save("root");
    try f.write("later.txt", "later\n");
    _ = try f.save("later work");
    try f.write("app.zig", new);

    var hex: [Oid.len * 2]u8 = undefined;
    _ = root.toHex(&hex);
    try cmdAmend(io, alloc, f.w(), &.{ "--at", hex[0..12], "--hunk", "app.zig:1" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "amended") != null);

    const chain = try f.chain();
    defer alloc.free(chain);
    try std.testing.expectEqual(@as(usize, 2), chain.len);

    const folded = try f.store.readChange(chain[0]);
    defer object.freeChange(alloc, folded);
    const tree = try f.store.readTree(folded.tree);
    defer object.freeTree(alloc, tree);
    var found: ?Oid = null;
    for (tree.entries) |e| {
        if (eq(e.path, "app.zig")) found = e.blob;
    }
    const text = try f.store.readFileContent(found.?);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(first_only, text);

    const on_disk = try f.read("app.zig");
    defer alloc.free(on_disk);
    try std.testing.expectEqualStrings(new, on_disk);

    f.clear();
    try cmdStatus(io, alloc, f.w(), &.{});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "app.zig") != null);
}

test "restore --at pulls one file out of a state and leaves the rest alone" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("keep.txt", "mine\n");
    try f.write("lost.txt", "the good version\n");
    const good = try f.save("both");

    // Another agent's concurrent edit, plus the file we are about to wreck.
    try f.write("keep.txt", "someone else was here\n");
    try f.write("lost.txt", "destroyed\n");

    var hex: [Oid.len * 2]u8 = undefined;
    _ = good.toHex(&hex);
    try cmdRestore(io, alloc, f.w(), &.{ "lost.txt", "--at", hex[0..12] });

    const lost = try f.read("lost.txt");
    defer alloc.free(lost);
    try std.testing.expectEqualStrings("the good version\n", lost);

    const keep = try f.read("keep.txt");
    defer alloc.free(keep);
    try std.testing.expectEqualStrings("someone else was here\n", keep);
}

test "restore --at refuses a path the state never held rather than deleting it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("a.txt", "a\n");
    const first = try f.save("first");
    try f.write("later.txt", "added afterwards\n");
    _ = try f.save("second");

    var hex: [Oid.len * 2]u8 = undefined;
    _ = first.toHex(&hex);
    try cmdRestore(io, alloc, f.w(), &.{ "later.txt", "--at", hex[0..12] });

    try std.testing.expect(std.mem.indexOf(u8, f.said(), "is not in") != null);
    const still = try f.read("later.txt");
    defer alloc.free(still);
    try std.testing.expectEqualStrings("added afterwards\n", still);
}

test "moments JSON lists captured states and applies the file filter before the limit" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try cmdMoments(io, alloc, f.w(), &.{"--json"});
    try std.testing.expectEqualStrings("[]\n", f.said());
    f.clear();

    try config.set(&f.store, "checks.full", "true");
    try f.write("file.txt", "initial\n");
    const first = (try moment.capture(&f.store, f.root, .poll, .{})).captured;
    defer alloc.free(first.branch);
    try verdict.record(&f.store, .{
        .tree = first.full_tree,
        .tier = .full,
        .command = verdict.commandHash("true"),
        .result = .green,
        .exit_code = 0,
        .duration_ms = 1,
        .ms = first.ms,
        .readset = Oid.zero(),
    });
    try f.write("file.txt", "next\n");
    const second = (try moment.capture(&f.store, f.root, .save, .{})).captured;
    defer alloc.free(second.branch);
    try f.write("other.txt", "unrelated\n");
    const third = (try moment.capture(&f.store, f.root, .poll, .{})).captured;
    defer alloc.free(third.branch);

    try cmdMoments(io, alloc, f.w(), &.{"--json"});
    const all = try std.json.parseFromSlice(std.json.Value, alloc, f.said(), .{});
    defer all.deinit();
    try std.testing.expectEqual(@as(usize, 3), all.value.array.items.len);
    const initial = all.value.array.items[0].object;
    var id_hex: [16]u8 = undefined;
    var tree_hex: [Oid.len * 2]u8 = undefined;
    try std.testing.expectEqualStrings(first.shortId(&id_hex), initial.get("id").?.string);
    try std.testing.expectEqual(first.ms, initial.get("timestamp_ms").?.integer);
    try std.testing.expectEqualStrings(first.full_tree.toHex(&tree_hex), initial.get("tree").?.string);
    try std.testing.expectEqualStrings(first.branch, initial.get("branch").?.string);
    const recorded = initial.get("verdict").?.object;
    try std.testing.expectEqualStrings("green", recorded.get("result").?.string);
    try std.testing.expectEqualStrings("full", recorded.get("tier").?.string);

    f.clear();
    try cmdMoments(io, alloc, f.w(), &.{ "--json", "--path", "file.txt", "-n", "1" });
    const filtered = try std.json.parseFromSlice(std.json.Value, alloc, f.said(), .{});
    defer filtered.deinit();
    try std.testing.expectEqual(@as(usize, 1), filtered.value.array.items.len);
    const latest = filtered.value.array.items[0].object;
    try std.testing.expectEqualStrings(second.shortId(&id_hex), latest.get("id").?.string);
    try std.testing.expectEqualStrings("save", latest.get("cause").?.string);
    try std.testing.expect(latest.get("verdict").? == .null);

    f.clear();
    try cmdMoments(io, alloc, f.w(), &.{ "--json", "--path", "missing.txt" });
    try std.testing.expectEqualStrings("[]\n", f.said());
    f.clear();
    try cmdMoments(io, alloc, f.w(), &.{ "--json", "-n", "0" });
    try std.testing.expectEqualStrings("[]\n", f.said());
}

test "fetch accepts a repository root and reports a failed fetch" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.tmp.dir.createDirPath(io, "peer");
    var peer = try f.tmp.dir.openDir(io, "peer", .{ .iterate = true });
    defer peer.close(io);
    var source = try Store.init(io, alloc, peer);
    defer source.deinit();
    try peer.writeFile(io, .{ .sub_path = "only.txt", .data = "fetched\n" });
    const source_tip = try workspace.snapshot(&source, peer, "T <t@e.com>", "peer", 1_700_000_000);

    try std.testing.expectEqual(@as(u8, 0), try cmdFetch(io, alloc, f.w(), &.{ "../peer", "only.txt" }));
    try std.testing.expect(std.mem.startsWith(u8, f.said(), "sparse-fetched "));
    try std.testing.expect(source_tip.eql(try f.tip()));
    f.clear();
    try cmdCat(io, alloc, f.w(), &.{"@save:only.txt"});
    try std.testing.expectEqualStrings("fetched\n", f.said());

    f.clear();
    try std.testing.expectEqual(@as(u8, 0), try cmdFetch(io, alloc, f.w(), &.{ "../peer/.sdt", "only.txt" }));
    try std.testing.expect(std.mem.startsWith(u8, f.said(), "sparse-fetched "));

    f.clear();
    try std.testing.expectEqual(@as(u8, 1), try cmdFetch(io, alloc, f.w(), &.{ "../missing", "only.txt" }));
    try std.testing.expect(std.mem.startsWith(u8, f.said(), "fetch failed: "));

    f.clear();
    try std.testing.expectEqual(@as(u8, 2), try cmdFetch(io, alloc, f.w(), &.{}));
    try std.testing.expect(std.mem.startsWith(u8, f.said(), "usage: sdt fetch "));
}

test "cat reads a file out of a change without touching the working tree" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("f.txt", "old\n");
    const first = try f.save("first");
    try f.write("f.txt", "new\n");
    _ = try f.save("second");

    var hex: [Oid.len * 2]u8 = undefined;
    _ = first.toHex(&hex);
    const spec = try std.fmt.allocPrint(alloc, "{s}:f.txt", .{hex[0..12]});
    defer alloc.free(spec);
    try cmdCat(io, alloc, f.w(), &.{spec});
    try std.testing.expectEqualStrings("old\n", f.said());

    const on_disk = try f.read("f.txt");
    defer alloc.free(on_disk);
    try std.testing.expectEqualStrings("new\n", on_disk);
}

test "show prints what a change introduced, not the tree against the working copy" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("f.txt", "one\n");
    _ = try f.save("first");
    try f.write("f.txt", "one\ntwo\n");
    const second = try f.save("second");

    var hex: [Oid.len * 2]u8 = undefined;
    _ = second.toHex(&hex);
    // A clean tree: this is exactly the case where `diff` correctly says
    // nothing changed and `show` must still describe the change.
    try cmdShow(io, alloc, f.w(), &.{hex[0..12]});

    try std.testing.expect(std.mem.indexOf(u8, f.said(), "+two") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "-one") == null);
}

test "diff between two changes ignores the working tree entirely" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("f.txt", "one\n");
    const first = try f.save("first");
    try f.write("f.txt", "one\ntwo\n");
    const second = try f.save("second");
    try f.write("f.txt", "something else entirely\n");

    var a: [Oid.len * 2]u8 = undefined;
    var b: [Oid.len * 2]u8 = undefined;
    _ = first.toHex(&a);
    _ = second.toHex(&b);
    const spec = try std.fmt.allocPrint(alloc, "{s}..{s}", .{ a[0..12], b[0..12] });
    defer alloc.free(spec);
    try cmdDiff(io, alloc, f.w(), &.{spec});

    try std.testing.expect(std.mem.indexOf(u8, f.said(), "+two") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "something else") == null);
}

test "init tells a colocated git repo to ignore the repo dir, once" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git/info");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/info/exclude", .data = "# git ls-files --others\nbuild/\n" });
    var root = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer root.close(io);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var aw = std.Io.Writer.Allocating.fromArrayList(alloc, &out);
    defer out = aw.toArrayList();

    try excludeFromColocatedGit(io, alloc, &aw.writer, root);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "ignore") != null);

    const first = try root.readFileAlloc(io, ".git/info/exclude", alloc, .unlimited);
    defer alloc.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "build/\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, store.dir_name ++ "/\n") != null);

    aw.clearRetainingCapacity();
    try excludeFromColocatedGit(io, alloc, &aw.writer, root);
    try std.testing.expectEqualStrings("", aw.written());

    const again = try root.readFileAlloc(io, ".git/info/exclude", alloc, .unlimited);
    defer alloc.free(again);
    try std.testing.expectEqualStrings(first, again);
}

test "init writes the exclude file when git has none, and skips a repo without git" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "with/.git");
    try tmp.dir.createDirPath(io, "without");

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var aw = std.Io.Writer.Allocating.fromArrayList(alloc, &out);
    defer out = aw.toArrayList();

    var with = try tmp.dir.openDir(io, "with", .{ .iterate = true });
    defer with.close(io);
    try excludeFromColocatedGit(io, alloc, &aw.writer, with);
    const written = try with.readFileAlloc(io, ".git/info/exclude", alloc, .unlimited);
    defer alloc.free(written);
    try std.testing.expectEqualStrings(store.dir_name ++ "/\n", written);

    aw.clearRetainingCapacity();
    var without = try tmp.dir.openDir(io, "without", .{ .iterate = true });
    defer without.close(io);
    try excludeFromColocatedGit(io, alloc, &aw.writer, without);
    try std.testing.expectEqualStrings("", aw.written());
}

test "new stacks a branch made off a non-default branch, and stack shows the levels" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("f.txt", "a\n");
    _ = try f.save("root");

    try cmdNew(io, alloc, f.w(), &.{"api"});
    try std.testing.expectEqualStrings("on new branch api\n", f.said());
    try f.write("g.txt", "b\n");
    _ = try f.save("api work");

    f.clear();
    try cmdNew(io, alloc, f.w(), &.{"ui"});
    try std.testing.expectEqualStrings("on new branch ui, stacked on api\n", f.said());
    try f.write("h.txt", "c\n");
    _ = try f.save("ui work");

    f.clear();
    try cmdStack(io, alloc, f.w(), &.{});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "main") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "api") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "1 change") != null);

    f.clear();
    try cmdStack(io, alloc, f.w(), &.{"--json"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "\"current\":\"ui\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "\"name\":\"api\",\"parent\":\"main\"") != null);

    f.clear();
    try cmdStack(io, alloc, f.w(), &.{ "remove", "ui" });
    try std.testing.expectEqualStrings("removed ui from its stack\n", f.said());
    f.clear();
    try cmdStack(io, alloc, f.w(), &.{ "add", "ui", "--on", "api" });
    try std.testing.expectEqualStrings("stacked ui on api\n", f.said());
    f.clear();
    try cmdStack(io, alloc, f.w(), &.{ "add", "api", "--on", "ui" });
    try std.testing.expectEqualStrings("ui is already above api in this stack\n", f.said());
}

test "stack rebase replays the levels after the base moves and undo puts them back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("f.txt", "a\n");
    _ = try f.save("root");
    try cmdNew(io, alloc, f.w(), &.{"api"});
    try f.write("g.txt", "b\n");
    const api_tip = try f.save("api work");
    try cmdNew(io, alloc, f.w(), &.{"ui"});
    try f.write("h.txt", "c\n");
    const ui_tip = try f.save("ui work");
    try cmdStack(io, alloc, f.w(), &.{ "add", "api", "--on", "main" });

    try branches.switchTo(&f.store, f.root, "main");
    try f.write("f.txt", "a2\n");
    _ = try f.save("base moved");
    try branches.switchTo(&f.store, f.root, "ui");

    f.clear();
    try cmdStack(io, alloc, f.w(), &.{"rebase"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "rebased api onto main") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "rebased ui onto api") != null);
    try std.testing.expect(!(try f.store.readRef("api")).eql(api_tip));
    try std.testing.expect(!(try f.store.readRef("ui")).eql(ui_tip));
    const on_disk = try f.read("f.txt");
    defer alloc.free(on_disk);
    try std.testing.expectEqualStrings("a2\n", on_disk);

    f.clear();
    try cmdStack(io, alloc, f.w(), &.{"rebase"});
    try std.testing.expectEqualStrings("every branch is already on its parent\n", f.said());

    try cmdUndo(io, alloc, f.w());
    try std.testing.expect((try f.store.readRef("api")).eql(api_tip));
    try std.testing.expect((try f.store.readRef("ui")).eql(ui_tip));
}

test "resolve stages a merge resolution and lists it as waiting for a grade" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = try CliFixture.init();
    defer f.deinit();

    try f.write("f.txt", "a\nb\nc\n");
    _ = try f.save("root");
    try cmdNew(io, alloc, f.w(), &.{"left"});
    try f.write("f.txt", "X\nb\nc\n");
    _ = try f.save("left");
    try branches.switchTo(&f.store, f.root, "main");
    try f.write("f.txt", "Y\nb\nc\n");
    _ = try f.save("right");

    f.clear();
    try cmdMerge(io, alloc, f.w(), &.{"left"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "1 conflict(s)") != null);
    try f.write("f.txt", "Z\nb\nc\n");

    f.clear();
    try cmdResolve(io, alloc, f.w(), &.{"f.txt"});
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "resolved f.txt. all conflicts cleared") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "once this tree grades green") != null);

    f.clear();
    try cmdResolve(io, alloc, f.w(), &.{ "--list", "--json" });
    try std.testing.expectEqualStrings("{\"recorded\":[],\"pending\":[{\"path\":\"f.txt\",\"kind\":\"content\"}]}\n", f.said());

    f.clear();
    try cmdResolve(io, alloc, f.w(), &.{ "--forget", "abc" });
    try std.testing.expect(std.mem.indexOf(u8, f.said(), "no recorded resolution matches abc") != null);
}
