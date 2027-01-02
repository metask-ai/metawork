//! A Task's Conversation in the shared sessions directory, over canonical Core,
//! Product Control and a real history: the history names the session before
//! Core makes it, a crash in between is made good under the same id, and what
//! is not to be shared never reaches the directory. A restart closes everything
//! one launch owns and opens it again over the same files.
const f = @import("lifecycle_fixture");
const std = f.std;
const builtin = @import("builtin");
const wire = f.wire;
const control_api = f.product_control;
const task_api = f.product_task;
const state = task_api.testing.state_module;
const shared_session = state.shared_session;
const policy = task_api.testing.policy_module;
const machine = task_api.sharing.machine;
const options = @import("shared_session_options");
const renderer_options = @import("shared_renderer_options");
const bridge = @import("metawork_bridge");
const native_sdk = @import("native_sdk");
const shared_peer = @import("shared_sessions");
const log = @import("metawork_log_contract");
const execution_client = @import("app_execution_client");
const execution_host = @import("app_execution_host");
const http_transport = @import("metawork_http_transport");
const mcp_platform = @import("metawork_mcp_platform");
const mcp_configuration = @import("metawork_product_mcp").contract;
const image_output = @import("image_output");
const media_job_output = @import("media_job_output");
const output_file = @import("app_output_file");
const office_reader = @import("office_reader");
const fs_engine = @import("metawork_fs_engine");
const Folder = shared_peer.Folder;

const allocator = std.testing.allocator;
const io = std.testing.io;

const Provider = struct {
    child: std.process.Child,
    endpoint: []u8,

    fn start() !Provider {
        var child = try std.process.spawn(io, .{
            .argv = &.{ options.node_path, options.fixture_path },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        });
        errdefer child.kill(io);
        var storage: [1024]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(io, &storage);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        if (try reader.interface.takeByte() != '\n') return error.InvalidFixtureHandshake;
        const ready = try std.json.parseFromSlice(struct { endpoint: []const u8 }, allocator, line, .{});
        defer ready.deinit();
        return .{ .child = child, .endpoint = try allocator.dupe(u8, ready.value.endpoint) };
    }

    /// The turns of the last request the model got.
    fn expectTurns(self: *Provider, expected: []const u8) !void {
        try self.child.stdin.?.writeStreamingAll(io, "turns\n");
        var storage: [1024]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(io, &storage);
        const report = try std.json.parseFromSlice(struct { turns: []const u8 }, allocator, try reader.interface.takeDelimiterExclusive('\n'), .{ .ignore_unknown_fields = true });
        defer report.deinit();
        try std.testing.expectEqualStrings(expected, report.value.turns);
    }

    /// The last request ended with these turns. What it lacks before them was
    /// summarized for the model, which a very long conversation is.
    fn expectLastTurns(self: *Provider, expected: []const u8) !void {
        const line = try self.tell("turns");
        defer allocator.free(line);
        errdefer std.debug.print("the model got {s}\n", .{line});
        const report = try std.json.parseFromSlice(struct { turns: []const u8, summaries: usize }, allocator, line, .{});
        defer report.deinit();
        try std.testing.expect(std.mem.endsWith(u8, expected, report.value.turns) and report.value.turns.len > 0);
        try std.testing.expect(report.value.turns.len == expected.len or report.value.summaries > 0);
    }

    /// The last request held each of these turns. Only `Turn 01`, said before a
    /// very long stretch, may be missing, and then the request holds a summary
    /// made of it, and of none of the others.
    fn expectAllSinceFirst(self: *Provider, comptime since: []const u8) !void {
        const line = try self.tell("request");
        defer allocator.free(line);
        errdefer std.debug.print("the model got {s}\n", .{line});
        const report = try std.json.parseFromSlice(struct { turns: []const u8, summarized: []const u8 }, allocator, line, .{ .ignore_unknown_fields = true });
        defer report.deinit();
        if (std.mem.eql(u8, report.value.turns, "Turn 01," ++ since)) return;
        try std.testing.expectEqualStrings(since, report.value.turns);
        try std.testing.expectEqualStrings("#01", report.value.summarized);
    }

    /// The next turn first asks to write this file.
    fn write(self: *Provider, path: []const u8) !void {
        const line = try std.mem.concat(allocator, u8, &.{ "write ", path, "\n" });
        defer allocator.free(line);
        try self.child.stdin.?.writeStreamingAll(io, line);
        var storage: [1024]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(io, &storage);
        _ = try reader.interface.takeDelimiterExclusive('\n');
    }

    /// The next turn first calls the tool whose name is `tool`, or begins with
    /// that, and no turn is answered where there is none.
    fn call(self: *Provider, tool: []const u8, input: []const u8) !void {
        try self.queue("call ", tool, input);
    }

    /// And after that this one, in the same turn.
    fn then(self: *Provider, tool: []const u8, input: []const u8) !void {
        try self.queue("then ", tool, input);
    }

    fn queue(self: *Provider, command: []const u8, tool: []const u8, input: []const u8) !void {
        const line = try std.mem.concat(allocator, u8, &.{ command, tool, " ", input });
        defer allocator.free(line);
        allocator.free(try self.ask(line));
    }

    /// From now on the connection breaks in the middle of every answer, until
    /// `mend`. A tool is called all the same.
    fn cut(self: *Provider) !void {
        allocator.free(try self.tell("cut"));
    }

    fn mend(self: *Provider) !void {
        allocator.free(try self.tell("mend"));
    }

    /// Of the next answer the first words come, and then nothing more.
    fn half(self: *Provider) !void {
        allocator.free(try self.tell("half"));
    }

    /// The last request for a turn had a tool's result with this in it.
    fn expectResult(self: *Provider, text: []const u8) !void {
        const found = try self.carried(text);
        if (!found.result) std.debug.print("no tool's result had {s}; the request did: {}\n", .{ text, found.anywhere });
        try std.testing.expect(found.result);
    }

    /// The last request for a turn had this somewhere.
    fn expectCarried(self: *Provider, text: []const u8) !void {
        errdefer std.debug.print("the request had no {s}\n", .{text});
        try std.testing.expect((try self.carried(text)).anywhere);
    }

    const Carried = struct { result: bool, anywhere: bool };

    fn carried(self: *Provider, text: []const u8) !Carried {
        const line = try std.mem.concat(allocator, u8, &.{ "carried ", text });
        defer allocator.free(line);
        const reply = try self.ask(line);
        defer allocator.free(reply);
        const report = try std.json.parseFromSlice(Carried, allocator, reply, .{});
        defer report.deinit();
        return report.value;
    }

    /// From now on a turn is not answered, until `release`.
    fn hold(self: *Provider) !void {
        allocator.free(try self.tell("hold"));
    }

    /// The same once `count` more were answered.
    fn holdAfter(self: *Provider, count: usize) !void {
        var command: [32]u8 = undefined;
        allocator.free(try self.ask(try std.fmt.bufPrint(&command, "hold {d}", .{count})));
    }

    fn release(self: *Provider) !void {
        allocator.free(try self.tell("release"));
    }

    /// Waits until the model was asked for the turn `text`.
    fn untilAsked(self: *Provider, text: []const u8) !void {
        for (0..3_000) |_| {
            const report = try self.tell("turns");
            defer allocator.free(report);
            if (std.mem.indexOf(u8, report, text) != null) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.ModelNotAsked;
    }

    /// The caller's.
    fn tell(self: *Provider, comptime command: []const u8) ![]u8 {
        return self.ask(command);
    }

    /// The caller's.
    fn ask(self: *Provider, command: []const u8) ![]u8 {
        const line = try std.mem.concat(allocator, u8, &.{ command, "\n" });
        defer allocator.free(line);
        try self.child.stdin.?.writeStreamingAll(io, line);
        var storage: [1024]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(io, &storage);
        return allocator.dupe(u8, try reader.interface.takeDelimiterExclusive('\n'));
    }

    fn deinit(self: *Provider) void {
        self.child.kill(io);
        allocator.free(self.endpoint);
    }
};

const connector_id = "echoes";

/// A connector with the one tool `echo`, over HTTP. It is there for longer than
/// any launch of the app, and each connects to it anew.
const Connector = struct {
    server: std.process.Child,
    endpoint: []u8,
    engine: http_transport.Engine = undefined,
    /// What the launch there is reaches it by.
    build: ?mcp_platform.RuntimeBuild = null,

    /// What the app takes over when it starts.
    const Connection = struct {
        preparation: mcp_configuration.Preparation,
        manifest: mcp_configuration.RuntimeManifest,
        activation: *f.lifecycle.McpActivation,

        fn startup(self: *Connection) @FieldType(control_api.Configuration, "mcp") {
            return .{
                .preparation = &self.preparation,
                .activation = self.activation,
                .management = .{
                    .persistence = .{ .available = true, .commit_journal_fn = written, .commit_registry_fn = written, .clear_journal_fn = cleared },
                    .credentials = .{ .available = true },
                    .limits = .{
                        .max_servers = 8,
                        .max_tools_per_server = 32,
                        .max_namespace_bytes = 128,
                        .max_credential_locators = 64,
                        .max_runtime_secrets_per_server = (f.lifecycle.McpRuntimeLimits{}).max_secrets,
                        .max_runtime_secret_bytes_per_server = (f.lifecycle.McpRuntimeLimits{}).max_secret_bytes,
                    },
                    .runtime_manifest = &self.manifest,
                },
            };
        }

        fn written(_: ?*anyopaque, _: []const u8) mcp_configuration.PersistenceEffect {
            return .committed;
        }

        fn cleared(_: ?*anyopaque) mcp_configuration.PersistenceEffect {
            return .committed;
        }

        fn deinit(self: *Connection) void {
            self.activation.deinit();
            self.manifest.deinit();
            self.preparation.deinit();
        }
    };

    fn start(self: *Connector) !void {
        return self.startWith(&.{});
    }

    /// One that lists its tools again only once `<gate>.release` is there, and
    /// writes `<gate>.waiting` meanwhile.
    fn startGated(self: *Connector, gate: []const u8) !void {
        return self.startWith(&.{ "--refresh-gate", gate });
    }

    fn startWith(self: *Connector, more: []const []const u8) !void {
        const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ options.node_path, options.connector_path, "--transport", "http", "--protocol", "2025-11-25", "--framing", "json" }, more });
        defer allocator.free(argv);
        var server = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        });
        errdefer server.kill(io);
        var storage: [1024]u8 = undefined;
        var reader = server.stdout.?.readerStreaming(io, &storage);
        const ready = try std.json.parseFromSlice(struct { endpoint: []const u8 }, allocator, try reader.interface.takeDelimiterExclusive('\n'), .{ .ignore_unknown_fields = true });
        defer ready.deinit();
        self.* = .{ .server = server, .endpoint = try allocator.dupe(u8, ready.value.endpoint) };
        self.engine.init(allocator, io);
    }

    /// Once nothing uses it any more.
    fn deinit(self: *Connector) void {
        self.engine.deinit();
        self.server.kill(io);
        allocator.free(self.endpoint);
    }

    fn connect(self: *Connector, runtime: Stuck.RuntimePort) !Connection {
        var preparation = try self.approved(connector_id, 20_000);
        errdefer preparation.deinit();
        var manifest = (try mcp_configuration.RuntimeManifest.candidate(allocator, &preparation)).?;
        errdefer manifest.deinit();
        self.build = try mcp_platform.buildRuntime(io, allocator, &preparation, .{ .http_engine = &self.engine });
        var membership = try runtime.prepareMcpMembership(1, &self.build.?.input.?, &.{connector_id});
        defer membership.deinit();
        try std.testing.expectEqual(.applied, try runtime.applyMcpConfiguration(&membership));
        const activation = switch (try runtime.activateMcp()) {
            .activated => |value| value,
            else => return error.NotConnected,
        };
        return .{ .preparation = preparation, .manifest = manifest, .activation = activation };
    }

    /// The Runtime that was connected is gone.
    fn disconnected(self: *Connector) void {
        if (self.build) |*build| build.deinit();
        self.build = null;
    }

    /// The user has added the connector and allowed its tool.
    fn approved(self: *const Connector, id: []const u8, timeout_ms: u32) !mcp_configuration.Preparation {
        const registry_json = try std.fmt.allocPrint(
            allocator,
            "{{\"schema_version\":{d},\"generation\":1,\"oauth_operation\":null,\"servers\":[{{\"id\":\"{s}\",\"namespace\":\"{s}\",\"display_name\":\"Echoes\",\"enabled\":true,\"negotiation\":\"automatic\",\"timeout_ms\":{d},\"transport\":{{\"kind\":\"streamable_http\",\"url\":\"{s}\",\"headers\":[]}},\"auth\":{{\"kind\":\"none\",\"oauth\":null}},\"connection_approval\":{{\"fingerprint\":\"\"}},\"tools\":[\"echo\"]}}]}}",
            .{ mcp_configuration.schema_version, id, id, timeout_ms, self.endpoint },
        );
        defer allocator.free(registry_json);
        const registry = try std.json.parseFromSlice(mcp_configuration.RegistryWire, allocator, registry_json, .{ .allocate = .alloc_always });
        errdefer registry.deinit();
        const server = &registry.value.servers[0];
        const fingerprint = mcp_configuration.connectionFingerprint(server.*);
        server.connection_approval = .{ .fingerprint = try registry.arena.allocator().dupe(u8, &fingerprint) };
        const states = try allocator.alloc(mcp_configuration.ServerPreparationState, 1);
        states[0] = .eligible;
        return .{ .allocator = allocator, .state = .available, .registry = registry, .server_states = states };
    }
};

/// The service that makes pictures, sounds and films, and the server that keeps
/// the sounds. All is done as soon as it is asked for. The files are saved, and
/// read again, by the application's own code.
const Studio = struct {
    workspace: []u8,
    /// By `Kind`.
    made: [3][]u8,
    /// How many pictures the last request for one carried.
    pictures_sent: std.atomic.Value(usize) = .init(0),

    const Kind = enum(u2) { image, audio, video };
    const kept = "https://files.example.test/sound.mp3";

    fn init(root: []const u8) !Studio {
        var self: Studio = .{ .workspace = try std.fs.path.join(allocator, &.{ root, "workspace" }), .made = @splat(&.{}) };
        errdefer self.deinit();
        for (&self.made, [_][]const u8{ options.png_path, options.mp3_path, options.mp4_path }) |*bytes, path|
            bytes.* = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024));
        return self;
    }

    fn deinit(self: *Studio) void {
        for (self.made) |bytes| allocator.free(bytes);
        allocator.free(self.workspace);
    }

    fn opens(self: *Studio, control: *control_api.Runtime) void {
        control.setImageRunPreparation(.{ .context = self, .prepare_fn = image });
        control.setAudioRunPreparation(.{ .context = self, .prepare_fn = audio });
        control.setVideoRunPreparation(.{ .context = self, .prepare_fn = video });
        control.setFileDeliveryPreparation(.{ .context = self, .prepare_fn = delivery });
    }

    const Authority = f.product_workspace.TaskAuthority;

    fn image(context: *anyopaque, authority: Authority) ?task_api.OwnedImageExecution {
        const output = place(image_output.Output, image_output.Output.init(allocator, io, std.Thread.getCurrentId(), authority) catch return null) orelse return null;
        var result: task_api.OwnedImageExecution = .{
            .candidate = candidate(.image) orelse {
                release(image_output.Output)(output);
                return null;
            },
            .transport = transport(context),
            .output = output.port(),
            .output_owner = output,
            .release_output_fn = release(image_output.Output),
        };
        result.enableCredentialRenewal(allocator, io, 1) catch {
            result.deinit();
            return null;
        };
        return result;
    }

    fn audio(context: *anyopaque, authority: Authority) ?task_api.OwnedMediaJobExecution {
        return job(context, authority, .audio, media_job_output.audio);
    }

    fn video(context: *anyopaque, authority: Authority) ?task_api.OwnedMediaJobExecution {
        return job(context, authority, .video, media_job_output.videos);
    }

    fn job(context: *anyopaque, authority: Authority, kind: f.models_contract.MediaKind, where: media_job_output.Place) ?task_api.OwnedMediaJobExecution {
        const output = place(media_job_output.Output, media_job_output.Output.init(allocator, io, std.Thread.getCurrentId(), authority, where, .{}) catch return null) orelse return null;
        var result: task_api.OwnedMediaJobExecution = .{
            .candidate = candidate(kind) orelse {
                release(media_job_output.Output)(output);
                return null;
            },
            .transport = transport(context),
            .output = output.port(),
            .release_output_fn = release(media_job_output.Output),
        };
        result.authorization.enable(allocator, io, result.candidate.input().bearer, 1) catch {
            result.deinit();
            return null;
        };
        return result;
    }

    fn candidate(kind: f.models_contract.MediaKind) ?f.models_contract.OwnedMediaCandidate {
        return f.models_contract.OwnedMediaCandidate.copy(allocator, kind, "fixture-studio", "fixture-studio-key", 1) catch null;
    }

    fn place(comptime Output: type, value: Output) ?*Output {
        var given = value;
        const output = allocator.create(Output) catch {
            given.deinit();
            return null;
        };
        output.* = given;
        return output;
    }

    fn release(comptime Output: type) *const fn (*anyopaque) void {
        return struct {
            fn call(context: *anyopaque) void {
                const output: *Output = @ptrCast(@alignCast(context));
                output.deinit();
                allocator.destroy(output);
            }
        }.call;
    }

    fn transport(context: *anyopaque) f.lifecycle.CompletionTransport {
        return .{ .context = context, .perform_fn = perform };
    }

    fn perform(context: ?*anyopaque, request: f.lifecycle.CompletionHttpRequest, _: *const f.lifecycle.CompletionCancellation, buffer: []u8) f.lifecycle.CompletionTransportError!f.lifecycle.CompletionTransportResponse {
        const self: *Studio = @ptrCast(@alignCast(context.?));
        const models = f.models_contract;
        if (request.stream) |stream| {
            const sound = std.mem.eql(u8, request.url, kept);
            if (!sound and !std.mem.eql(u8, request.url, models.metask_videos_url ++ "/made-1/content")) return error.InvalidHttp;
            const bytes = self.of(if (sound) .audio else .video);
            var reader: std.Io.Reader = .fixed(bytes);
            stream.receive_fn(stream.context, if (sound) "audio/mpeg" else "video/mp4", bytes.len, &reader);
            return .{ .status = 200, .body = &.{} };
        }
        const body = if (std.mem.eql(u8, request.url, models.metask_images_generations_url)) picture: {
            self.pictures_sent.store(std.mem.count(u8, request.body, "\"data:image/"), .release);
            const picture = self.of(.image);
            const size = std.base64.standard.Encoder.calcSize(picture.len);
            const encoded = allocator.alloc(u8, size) catch return error.OutOfMemory;
            defer allocator.free(encoded);
            break :picture std.fmt.bufPrint(buffer, "{{\"data\":[{{\"b64_json\":\"{s}\"}}]}}", .{std.base64.standard.Encoder.encode(encoded, picture)});
        } else if (std.mem.eql(u8, request.url, models.metask_audio_generations_url))
            std.fmt.bufPrint(buffer, "{s}", .{"{\"id\":\"made-1\",\"status\":\"completed\",\"files\":[{\"role\":\"audio\",\"url\":\"" ++ kept ++ "\"}]}"})
        else if (std.mem.eql(u8, request.url, models.metask_videos_url))
            std.fmt.bufPrint(buffer, "{s}", .{"{\"id\":\"made-1\",\"status\":\"completed\"}"})
        else
            return error.InvalidHttp;
        return .{ .status = 200, .body = body catch return error.ResponseTooLarge };
    }

    /// A file it made, by its path in the workspace. The caller's.
    fn read(self: *const Studio, path: []const u8) ![]u8 {
        const whole = try std.fs.path.join(allocator, &.{ self.workspace, path });
        defer allocator.free(whole);
        return std.Io.Dir.cwd().readFileAlloc(io, whole, allocator, .limited(64 * 1024));
    }

    fn of(self: *const Studio, kind: Kind) []const u8 {
        return self.made[@intFromEnum(kind)];
    }

    /// What reads the files of one Run, as the application has one for each.
    fn delivery(context: *anyopaque, _: Authority) ?task_api.OwnedFileDelivery {
        const self: *const Studio = @ptrCast(@alignCast(context));
        const source = std.heap.page_allocator.create(FileSource) catch return null;
        const root = std.heap.page_allocator.dupe(u8, self.workspace) catch {
            std.heap.page_allocator.destroy(source);
            return null;
        };
        source.* = .{ .workspace = root };
        return .{
            .input = .{ .context = source, .inspect_fn = FileSource.inspect },
            .release_fn = FileSource.release,
            .stamp_fn = FileSource.stamp,
            .rename_search = .{
                .retain_fn = FileSource.retain,
                .files_of_size_fn = FileSource.filesOfSize,
                .inode_fn = FileSource.inodeOf,
            },
        };
    }

    const FileSource = struct {
        workspace: []u8,
        readings: output_file.Readings = .init(std.heap.page_allocator),
        refs: std.atomic.Value(usize) = .init(1),

        fn retain(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.refs.fetchAdd(1, .acq_rel);
        }

        fn release(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            self.readings.deinit();
            std.heap.page_allocator.free(self.workspace);
            std.heap.page_allocator.destroy(self);
        }

        fn at(self: *const @This(), path: []const u8) output_file.Request {
            return .{ .workspace_root = self.workspace, .relative_path = path, .main_thread_id = main_thread };
        }

        fn inodeOf(context: *anyopaque, path: []const u8, facts: *const task_api.OwnedFileDelivery.Facts) ?std.Io.File.INode {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.readings.inodeOf(io, path, &.{ .size_bytes = facts.size_bytes, .modified_ns = facts.modified_ns, .sha256 = facts.sha256 });
        }

        fn stamp(context: *anyopaque, path: []const u8, cancelled: *const std.atomic.Value(bool)) task_api.OwnedFileDelivery.OutputStamp {
            const self: *const @This() = @ptrCast(@alignCast(context));
            const proof = output_file.locate(io, self.at(path), cancelled) catch |err|
                return if (output_file.isGone(io, self.workspace, err)) .gone else .unknown;
            return .{ .file = .{ .size_bytes = proof.file.size, .modified_ns = proof.file.mtime.nanoseconds } };
        }

        fn filesOfSize(context: *anyopaque, arena: std.mem.Allocator, folder: []const u8, sizes: []const u64, cancelled: *const std.atomic.Value(bool)) ?[]const []const u8 {
            const self: *const @This() = @ptrCast(@alignCast(context));
            return output_file.filesOfSize(io, arena, self.at(folder), sizes, cancelled) catch null;
        }

        fn inspect(context: *anyopaque, path: []const u8, cancelled: *const std.atomic.Value(bool)) f.lifecycle.FileDeliveryInspection {
            const self: *@This() = @ptrCast(@alignCast(context));
            const found = output_file.inspect(io, self.at(path), cancelled) catch |err| return .{ .failed = switch (err) {
                error.FileNotFound => .missing,
                error.Cancelled => .cancelled,
                else => .read_failed,
            } };
            self.readings.add(io, path, &found);
            return .{ .verified = .{
                .size_bytes = found.size_bytes,
                .sha256 = found.sha256,
                .kind = switch (@import("product_control_file_preview").outputKind(found.headerView(), found.size_bytes)) {
                    .image => .image,
                    .video => .video,
                    .audio => .audio,
                    .file => .file,
                },
                .modified_ns = found.modified.nanoseconds,
            } };
        }
    };

    /// Where the app runs, which is where a file is not read.
    var main_thread: std.Thread.Id = undefined;
};

/// The model that reviews what a Task asks permission for. It allows
/// everything once, and keeps what it was sent. Anything else the app asks a
/// model outside a turn, a title, gets a short text.
const Reviewer = struct {
    mutex: std.Io.Mutex = .init,
    /// The reviews nobody has taken yet.
    sent: std.ArrayList([]u8) = .empty,

    const title = "Shared session fixture";

    fn create(context: ?*anyopaque, a: std.mem.Allocator, binding: f.lifecycle.ModelBinding) anyerror!*f.lifecycle.Completion {
        return f.lifecycle.Completion.init(a, .{ .context = context, .perform_fn = perform }, binding);
    }

    fn perform(context: ?*anyopaque, request: f.lifecycle.CompletionHttpRequest, _: *const f.lifecycle.CompletionCancellation, output: []u8) f.lifecycle.CompletionTransportError!f.lifecycle.CompletionTransportResponse {
        const self: *Reviewer = @ptrCast(@alignCast(context.?));
        const is_review = std.mem.indexOf(u8, request.body, "allow_once") != null;
        if (is_review) {
            const body = allocator.dupe(u8, request.body) catch return error.OutOfMemory;
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.sent.append(allocator, body) catch {
                allocator.free(body);
                return error.OutOfMemory;
            };
        }
        return f.completionAnswer(output, if (is_review) "{\"decision\":\"allow_once\",\"reason\":\"Asked for.\"}" else title);
    }

    /// The one review sent since the last call, which must have told of
    /// messages out of its sight, or not, and holds nothing of theirs.
    fn expectOne(self: *Reviewer, told: bool, intent: []const u8, theirs: []const []const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try std.testing.expectEqual(1, self.sent.items.len);
        const body = self.sent.pop().?;
        defer allocator.free(body);
        errdefer std.debug.print("the reviewer got {s}\n", .{body});
        for (theirs) |text| try std.testing.expect(std.mem.indexOf(u8, body, text) == null);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        const system = parsed.value.object.get("system").?.string;
        try std.testing.expectEqual(told, std.mem.indexOf(u8, system, "unseen_user_messages") != null);
        const asked = try std.json.parseFromSlice(std.json.Value, allocator, parsed.value.object.get("messages").?.array.items[0].object.get("content").?.string, .{});
        defer asked.deinit();
        try std.testing.expectEqual(told, asked.value.object.get("host").?.object.contains("unseen_user_messages"));
        const evidence = asked.value.object.get("evidence").?.object;
        try std.testing.expectEqualStrings(intent, evidence.get("user_intent").?.string);
        // MetaWork's own messages are all there, so none of them is counted.
        try std.testing.expectEqual(0, evidence.get("omitted_earlier_user_messages").?.integer);
    }

    fn deinit(self: *Reviewer) void {
        for (self.sent.items) |body| allocator.free(body);
        self.sent.deinit(allocator);
    }
};

const Vault = struct {
    key: [64]u8 = @splat(0),
    len: usize = 0,
    slots: u8 = 0,
    /// Every slot is another one, and all hold the one key there is.
    fn generate(context: *anyopaque, slot: *[f.models_ports.credential_slot_bytes]u8) anyerror!void {
        const self: *Vault = @ptrCast(@alignCast(context));
        @memcpy(slot, f.models_ports.credential_slot_prefix ++ ("4" ** 32));
        slot[slot.len - 1] = '0' + self.slots;
        self.slots += 1;
    }
    fn store(context: *anyopaque, _: []const u8, value: []const u8) anyerror!void {
        const self: *Vault = @ptrCast(@alignCast(context));
        if (value.len > self.key.len) return error.CapacityReached;
        @memcpy(self.key[0..value.len], value);
        self.len = value.len;
    }
    fn get(context: *anyopaque, _: []const u8, output: []u8) anyerror!?[]const u8 {
        const self: *Vault = @ptrCast(@alignCast(context));
        if (self.len == 0) return null;
        @memcpy(output[0..self.len], self.key[0..self.len]);
        return output[0..self.len];
    }
    fn delete(context: *anyopaque, _: []const u8) anyerror!void {
        const self: *Vault = @ptrCast(@alignCast(context));
        std.crypto.secureZero(u8, &self.key);
        self.len = 0;
    }
    fn capability(self: *Vault) f.models_ports.CredentialVault {
        return .{ .context = self, .generate_slot_fn = generate, .store_fn = store, .get_fn = get, .delete_fn = delete };
    }
};

/// Adds a source and makes its model the one a new Task starts with.
const provider_key = "shared-session-synthetic-key";

fn configureProvider(control: *control_api.Runtime, endpoint: []const u8) !void {
    const index = control.modelsView().custom_providers.len;
    try std.testing.expect(control.createCustomProviderWithCredential(provider_key, .{
        .display_name = "Shared session local provider fixture",
        .protocol = .anthropic_messages,
        .normalized_base_url = endpoint,
    }).accepted);
    const created = control.modelsView().custom_providers[index];
    const id = try allocator.dupe(u8, created.id);
    defer allocator.free(id);
    const model = "claude-sonnet-4-20250514";
    try addModel(control, index, .{ .id = model });
    try std.testing.expect(control.custom_providers.rememberPreference(.{ .source_id = id, .model_id = model }).accepted);
}

/// Adds a model to a source and has its connection tested, which is what lets
/// a Task choose it.
fn addModel(control: *control_api.Runtime, index: usize, model: f.models_contract.CustomModelInput) !void {
    const created = control.modelsView().custom_providers[index];
    const id = try allocator.dupe(u8, created.id);
    defer allocator.free(id);
    try std.testing.expect(control.submitCustomProviderCommand(.{ .add_custom_model = .{
        .source_id = id,
        .expected_provider_revision = created.provider_revision,
        .expected_catalog_generation = created.catalog_generation,
        .model = model,
    } }).accepted);
    const configured = control.modelsView().custom_providers[index];
    const command: f.models_contract.CustomModelTestCommand = .{
        .model = .{ .source_id = id, .model_id = model.id },
        .expected_provider_revision = configured.provider_revision,
        .expected_source_generation = configured.source_generation,
        .expected_catalog_generation = configured.catalog_generation,
    };
    var candidate = switch (control.beginCustomProviderProbe(command)) {
        .ready => |value| value,
        .rejected => return error.FixtureProviderRejected,
    };
    candidate.deinit();
    try std.testing.expect(control.completeCustomModelTest(command, .connected).accepted);
}

/// Text no message can be made of for `narrow_model`, and for the other one can.
const too_long = "h" ** (200 * 1024);
const narrow_model = "claude-narrow-window-fixture";

const Shown = task_api.sharing.shown.Shown;

/// Two messages each: more than the 4096 a checkpoint takes.
const long_turns = 2_100;

/// The history of a launch, which can be made to refuse its next write, or to
/// be busy for as long as a Task waits to have its conversation recorded.
const History = struct {
    inner: task_api.history.Capability,
    main_thread: std.Thread.Id,
    refuse_next: bool = false,
    /// Refuses the main thread for as long as this Task's session waits to be
    /// named.
    refuse_for: ?*const state.Task = null,
    /// Takes nothing any more, as a full disk does.
    refuse_all: std.atomic.Value(bool) = .init(false),
    /// What becomes of a write is not known, and cannot be read back either.
    unread: std.atomic.Value(bool) = .init(false),
    /// Whether such a write is there all the same.
    landed: bool = false,
    /// How often one was read back in vain.
    read_in_vain: std.atomic.Value(u32) = .init(0),
    busy_for: ?*const state.Task = null,
    /// A write in the background does not begin before `goes` lets it.
    hold: std.atomic.Value(bool) = .init(false),
    held: std.atomic.Value(bool) = .init(false),
    goes: std.Io.Semaphore = .{},
    /// A write has begun, held or not.
    writing: std.atomic.Value(bool) = .init(false),
    /// How many are there.
    written: std.atomic.Value(u32) = .init(0),

    const unread_token: task_api.history.CommitToken = @splat(0xee);

    fn capability(self: *History) task_api.history.Capability {
        var result = self.inner;
        result.context = self;
        result.restore_fn = restore;
        result.commit_fn = commit;
        result.confirmed_commit_fn = commit;
        result.resolve_commit_fn = resolve;
        return result;
    }
    fn of(context: ?*anyopaque) *History {
        return @ptrCast(@alignCast(context.?));
    }
    fn restore(context: ?*anyopaque) anyerror!?task_api.history.RecoveredState {
        const self = of(context);
        return self.inner.restore_fn.?(self.inner.context);
    }
    fn commit(context: ?*anyopaque, candidate: *task_api.history.Candidate) task_api.history.Commit {
        const self = of(context);
        // Before it is asked whether to hold it: `stopBetweenWrites` sees one
        // or the other.
        self.writing.store(true, .seq_cst);
        defer self.writing.store(false, .release);
        if (std.Thread.getCurrentId() != self.main_thread) {
            if (self.hold.load(.seq_cst)) {
                self.held.store(true, .release);
                self.goes.waitUncancelable(io);
                self.held.store(false, .release);
            }
        } else if (self.refuse_for) |task| if (task.shared_id_unrecorded) return .failed;
        if (self.refuse_all.load(.acquire)) return .failed;
        if (self.unread.load(.acquire)) {
            if (self.landed and self.inner.commit_fn(self.inner.context, candidate) != .committed) return .failed;
            candidate.token = unread_token;
            return .outcome_unknown;
        }
        if (self.refuse_next) {
            self.refuse_next = false;
            return .failed;
        }
        if (self.busy_for) |task| if (adopting(task)) return .outcome_unknown;
        const outcome = self.inner.commit_fn(self.inner.context, candidate);
        if (outcome == .committed) {
            _ = self.written.fetchAdd(1, .acq_rel);
            calls.wrote(.now(io, .awake));
        }
        return outcome;
    }
    fn resolve(context: ?*anyopaque, token: task_api.history.CommitToken) task_api.history.Commit {
        const self = of(context);
        if (std.mem.eql(u8, &token, &unread_token)) {
            if (!self.unread.load(.acquire)) return if (self.landed) .committed else .failed;
            _ = self.read_in_vain.fetchAdd(1, .acq_rel);
            return .outcome_unknown;
        }
        return self.inner.resolve_commit_fn(self.inner.context, token);
    }

    /// Lets the one write go that is held, and holds the next.
    fn letOneGo(self: *History) !void {
        self.goes.post(io);
        while (self.held.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
    }

    /// Lets the write end that has begun in the background, and no other begin,
    /// until `letGo`: the files are of one moment then.
    fn stopBetweenWrites(self: *History) !void {
        self.hold.store(true, .seq_cst);
        while (self.writing.load(.seq_cst) and !self.held.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
    }

    /// Holds none any more.
    fn letGo(self: *History) void {
        if (self.hold.swap(false, .acq_rel)) self.goes.post(io);
    }
};

const Trouble = struct {
    mutex: std.Io.Mutex = .init,
    text: [16 * 1024]u8 = undefined,
    len: usize = 0,
    /// How the openings ended that did not open it, whatever their level.
    recoveries: std.ArrayList(u8) = .empty,
    recoveries_buffer: [8 * 1024]u8 = undefined,

    fn sink(self: *Trouble) log.Sink {
        return log.testing.sink(self, collect);
    }

    fn collect(context: *anyopaque, level: log.Level, event: log.Event, fields: *const log.Fields) void {
        const self: *Trouble = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (event == .@"task.recovery_finished" and std.mem.indexOf(u8, fields.json(), "\"failure\":null") == null) {
            if (self.recoveries.capacity == 0) self.recoveries = .initBuffer(&self.recoveries_buffer);
            self.recoveries.printBounded("{t} {s}\n", .{ level, fields.json() }) catch {};
        }
        if (level != .warn and level != .@"error") return;
        const line = std.fmt.bufPrint(self.text[self.len..], "{t} {s}\n", .{ event, fields.json() }) catch return;
        self.len += line.len;
    }

    /// The one opening that did not open it was told this way.
    fn expectRecovery(self: *Trouble, level: log.Level, declined: ?[]const u8, origin: log.Origin) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const told = self.recoveries.items;
        errdefer std.debug.print("expected {t}, {?s}, {t}; told:\n{s}", .{ level, declined, origin, told });
        try std.testing.expectEqual(1, std.mem.count(u8, told, "\n"));
        try std.testing.expectEqualStrings(@tagName(level), std.mem.sliceTo(told, ' '));
        var expected: [160]u8 = undefined;
        const quote: []const u8 = if (declined == null) "" else "\"";
        const fields = try std.fmt.bufPrint(&expected, "\"failure\":\"restore_rejected\",\"declined\":{s}{s}{s},\"origin\":\"{t}\"", .{ quote, declined orelse "null", quote, origin });
        try std.testing.expect(std.mem.indexOf(u8, told, fields) != null);
    }

    fn print(self: *Trouble) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        std.debug.print("{s}", .{self.text[0..self.len]});
    }
};

/// The calls to AgentCore that may take long, each with when it began and how
/// long it took, for a wait that is over its time or was close to it.
const Calls = struct {
    mutex: std.Io.Mutex = .init,
    kept: [256]Call = undefined,
    count: usize = 0,
    /// When the turn that is waited for began, and how often it was brought
    /// further since.
    turn_began: std.Io.Timestamp = .fromNanoseconds(0),
    moved_on: u64 = 0,
    /// When that was, each at its place in time and the beginning first. Of
    /// those that no longer fit only the longest time between two is kept.
    moves: [256]std.Io.Timestamp = undefined,
    move_count: usize = 0,
    longest_before_ms: i64 = 0,
    /// The whole reads that did since its last step.
    whole_reads: [128]u64 = undefined,
    whole_read_count: usize = 0,

    /// A scan of the Skills is in here twice: while it waits for a thread, and
    /// while it is made.
    const What = enum { open, confirm, turns, read_shared, bounds, scan_queued, scan, query_skills, refresh_skills, prepare_run, export_checkpoint, answer_handoff };
    const Call = struct {
        what: What,
        began: std.Io.Timestamp,
        took_ms: ?i64 = null,
        /// How often it read the whole shared copy.
        reads: u64 = 0,
    };

    fn begin(self: *Calls, what: What) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        defer self.count += 1;
        self.kept[self.count % self.kept.len] = .{ .what = what, .began = .now(io, .awake) };
        return self.count;
    }

    fn end(self: *Calls, at: usize, reads: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.count - at > self.kept.len) return;
        const call = &self.kept[at % self.kept.len];
        call.took_ms = call.began.durationTo(.now(io, .awake)).toMilliseconds();
        call.reads = reads;
    }

    fn turnBegins(self: *Calls, at: std.Io.Timestamp) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.turn_began = at;
        self.moved_on = 0;
        self.moves[0] = at;
        self.move_count = 1;
        self.longest_before_ms = 0;
        self.whole_read_count = 0;
    }

    /// Brought further at `at`, which is when it happened: whoever asks for the
    /// pace may do so much later, and of two threads the one that was first may
    /// be here last. What was over before the turn began is none of it.
    fn move(self: *Calls, at: std.Io.Timestamp) void {
        if (self.move_count == 0 or self.moves[0].durationTo(at).toNanoseconds() < 0) return;
        if (self.move_count == self.moves.len) {
            self.longest_before_ms = @max(self.longest_before_ms, self.moves[0].durationTo(self.moves[1]).toMilliseconds());
            std.mem.copyForwards(std.Io.Timestamp, self.moves[0 .. self.moves.len - 1], self.moves[1..]);
            self.move_count -= 1;
        }
        var place = self.move_count;
        while (place > 1 and self.moves[place - 1].durationTo(at).toNanoseconds() < 0) : (place -= 1) self.moves[place] = self.moves[place - 1];
        self.moves[place] = at;
        self.move_count += 1;
        self.moved_on += 1;
    }

    /// The turn reached a step it had not been at.
    fn stepped(self: *Calls, at: std.Io.Timestamp) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.move(at);
        self.whole_read_count = 0;
    }

    /// A write of the history is there.
    fn wrote(self: *Calls, at: std.Io.Timestamp) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.move(at);
    }

    /// All of the shared copy was read for `what`. That brings a turn further
    /// once: the same read made again before its next step does not.
    fn readWhole(self: *Calls, what: []const u8, at: std.Io.Timestamp) void {
        const read = std.hash.Wyhash.hash(0, what);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (std.mem.indexOfScalar(u64, self.whole_reads[0..self.whole_read_count], read) != null) return;
        if (self.whole_read_count == self.whole_reads.len) return;
        self.whole_reads[self.whole_read_count] = read;
        self.whole_read_count += 1;
        self.move(at);
    }

    /// From when the turn began until `now`.
    const Pace = struct {
        now_ms: i64,
        moved_on: u64,
        moved_on_ms: i64,
        /// The longest it did not get further, also when it did since.
        longest_still_ms: i64,
    };

    fn pace(self: *Calls, now: std.Io.Timestamp) Pace {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const moves = self.moves[0..self.move_count];
        const last = if (moves.len == 0) self.turn_began else moves[moves.len - 1];
        var longest = @max(self.longest_before_ms, last.durationTo(now).toMilliseconds());
        if (moves.len != 0) for (moves[0 .. moves.len - 1], moves[1..]) |one, next| {
            longest = @max(longest, one.durationTo(next).toMilliseconds());
        };
        return .{
            .now_ms = self.turn_began.durationTo(now).toMilliseconds(),
            .moved_on = self.moved_on,
            .moved_on_ms = self.turn_began.durationTo(last).toMilliseconds(),
            .longest_still_ms = longest,
        };
    }

    /// How long the calls of one kind took since `since`, one under way as far
    /// as it is.
    fn spent(self: *Calls, what: What, since: std.Io.Timestamp) i64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var sum: i64 = 0;
        for (self.kept[0..@min(self.count, self.kept.len)]) |*call| {
            if (call.what != what or since.durationTo(call.began).toMilliseconds() < 0) continue;
            sum += call.took_ms orelse call.began.durationTo(.now(io, .awake)).toMilliseconds();
        }
        return sum;
    }

    const Whole = struct { reads: u64 = 0, ms: i64 = 0 };

    /// What reading the whole shared copy came to from `since` until `limit_ms`
    /// later. One under way counts as far as it is.
    fn whole(self: *Calls, since: std.Io.Timestamp, limit_ms: i64) Whole {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var sum: Whole = .{};
        for (self.kept[0..@min(self.count, self.kept.len)]) |*call| {
            const at = since.durationTo(call.began).toMilliseconds();
            if (at < 0 or at > limit_ms) continue;
            const under_way = call.took_ms == null and (call.what == .open or call.what == .turns or call.what == .read_shared);
            if (call.reads == 0 and !under_way) continue;
            sum.reads += call.reads;
            sum.ms += call.took_ms orelse call.began.durationTo(.now(io, .awake)).toMilliseconds();
        }
        return sum;
    }

    /// Those since `since`, and whatever is still under way.
    fn tell(self: *Calls, since: std.Io.Timestamp) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const first = self.count -| self.kept.len;
        for (first..self.count) |at| {
            const call = &self.kept[at % self.kept.len];
            const after = since.durationTo(call.began).toMilliseconds();
            if (after < 0 and call.took_ms != null) continue;
            if (call.took_ms) |took| {
                if (call.reads != 0 or took >= 100) std.debug.print("  {d} ms  {t} took {d} ms, {d} whole reads\n", .{ after, call.what, took, call.reads });
            } else std.debug.print("  {d} ms  {t} is under way, for {d} ms\n", .{ after, call.what, call.began.durationTo(.now(io, .awake)).toMilliseconds() });
        }
    }
};

/// Outlives every Rig, as `stuck` does.
var calls: Calls = .{};

/// Scans of the Skills on their way through the Host's workers: how long each
/// waits for one, and how long it takes then.
const Scans = struct {
    const ports = @FieldType(@FieldType(control_api.Runtime, "skill"), "ports");
    const Executor = @FieldType(ports, "executor");
    const Job = @typeInfo(@typeInfo(@FieldType(Executor, "enqueue_fn")).pointer.child).@"fn".params[1].type.?;
    const Enqueued = @typeInfo(@typeInfo(@FieldType(Executor, "enqueue_fn")).pointer.child).@"fn".return_type.?;
    const Slot = struct { job: ?Job = null, queued: usize = 0 };

    mutex: std.Io.Mutex = .init,
    executor: Executor = undefined,
    slots: [8]Slot = @splat(.{}),

    fn around(self: *Scans, executor: Executor) Executor {
        self.* = .{ .executor = executor };
        return .{ .context = self, .enqueue_fn = enqueue, .cancel_fn = cancel };
    }

    fn enqueue(context: *anyopaque, job: Job) Enqueued {
        const self: *Scans = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(io);
        const unused = for (&self.slots) |*slot| {
            if (slot.job == null) break slot;
        } else null;
        if (unused) |slot| slot.* = .{ .job = job, .queued = calls.begin(.scan_queued) };
        self.mutex.unlock(io);
        const slot = unused orelse return self.executor.enqueue(job);
        self.executor.enqueue(.{ .identity = job.identity, .context = slot, .execute_fn = execute, .cancel_fn = cancelled }) catch |err| {
            _ = take(slot);
            return err;
        };
    }

    fn cancel(context: *anyopaque, identity: *anyopaque) bool {
        const self: *Scans = @ptrCast(@alignCast(context));
        return self.executor.cancel(identity);
    }

    fn taken(self: *Scans) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var count: usize = 0;
        for (&self.slots) |*slot| count += @intFromBool(slot.job != null);
        return count;
    }

    fn take(slot: *Slot) Job {
        scans.mutex.lockUncancelable(io);
        defer scans.mutex.unlock(io);
        defer slot.job = null;
        calls.end(slot.queued, 0);
        return slot.job.?;
    }

    fn execute(context: *anyopaque) void {
        const job = take(@ptrCast(@alignCast(context)));
        const call = calls.begin(.scan);
        defer calls.end(call, 0);
        job.execute_fn(job.context);
    }

    fn cancelled(context: *anyopaque) void {
        const job = take(@ptrCast(@alignCast(context)));
        job.cancel_fn(job.context);
    }
};

/// Outlives every Rig, as `stuck` does.
var scans: Scans = .{};

/// Tells of every whole read of the shared copy when it ends. AgentCore reads
/// all of it for each page, and one call on the Session asks for many.
const WholeReads = struct {
    var api: wire.ApiV1 = undefined;
    var transcript: wire.TranscriptApiV1 = undefined;
    var read_messages: wire.JsonRequestFnV1 = notWatched;

    /// Until `watch` there is nothing to ask.
    fn notWatched(_: ?*wire.RuntimeHandle, _: wire.BytesViewV1, _: ?*wire.OwnedBytesV1, _: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        return wire.STATUS_INVALID_STATE;
    }

    fn watch(runtime: *f.lifecycle.Runtime) void {
        api = runtime.api.raw.*;
        transcript = api.transcript.?.*;
        read_messages = transcript.read_messages.?;
        transcript.read_messages = read;
        api.transcript = &transcript;
        runtime.api = .{ .raw = &api };
    }

    fn read(runtime: ?*wire.RuntimeHandle, request: wire.BytesViewV1, result: ?*wire.OwnedBytesV1, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const status = read_messages(runtime, request, result, diagnostic);
        if (status == wire.STATUS_OK) calls.readWhole(f.sdk.borrowedBytes(request) catch "", .now(io, .awake));
        return status;
    }
};

/// How long a turn is waited for. One over a shared copy near its limit reads
/// all of it many times, so it has longer in all, but only for as long as it
/// gets further: a whole read ended, a step was reached or the history was
/// written. A call that does not come back is none of that, nor is anything
/// that is tried again. What `Progress.Seen` has is no measure of it either:
/// much of that goes back and forth.
const Patience = struct {
    in_all_ms: i64 = 30_000,

    const heavy: Patience = .{ .in_all_ms = 120_000 };
    const without_progress_ms = 30_000;
    const Over = enum { no_progress, limit_in_all };

    /// One that got further at last was over its time all the same.
    fn over(self: Patience, pace: Calls.Pace) ?Over {
        if (pace.longest_still_ms > without_progress_ms) return .no_progress;
        return if (pace.now_ms > self.in_all_ms) .limit_in_all else null;
    }
};

test "a turn over a large shared copy is waited for while it gets further, and not for what is tried again and again" {
    const Turn = enum { scan_fails_again_and_again, scan_does_not_come_back, same_read_again_and_again, same_step_again_and_again, reads_on, reads_on_and_stops, small_and_reads_on };
    for ([_]struct { turn: Turn, over: Patience.Over, after_s: i64 }{
        .{ .turn = .scan_fails_again_and_again, .over = .no_progress, .after_s = 31 },
        .{ .turn = .scan_does_not_come_back, .over = .no_progress, .after_s = 31 },
        .{ .turn = .same_read_again_and_again, .over = .no_progress, .after_s = 31 },
        .{ .turn = .same_step_again_and_again, .over = .no_progress, .after_s = 31 },
        .{ .turn = .reads_on, .over = .limit_in_all, .after_s = 121 },
        .{ .turn = .reads_on_and_stops, .over = .no_progress, .after_s = 71 },
        .{ .turn = .small_and_reads_on, .over = .limit_in_all, .after_s = 31 },
    }) |case| {
        errdefer std.debug.print("the turn: {t}\n", .{case.turn});
        const began: std.Io.Timestamp = .now(io, .awake);
        var made: Calls = .{};
        made.turnBegins(began);
        var progress: Progress = .{ .calls = &made, .asked = began, .began = began, .operation_id = "", .run_before = 0 };
        const patience: Patience = if (case.turn == .small_and_reads_on) .{} else .heavy;
        var second: i64 = 0;
        // No time passes here: `at` is what the turn is told it is.
        const over = while (second < 200) : (second += 1) {
            const at = began.addDuration(.fromSeconds(second));
            switch (case.turn) {
                .scan_fails_again_and_again => for ([_]Calls.What{ .scan_queued, .scan, .query_skills }) |what| made.end(made.begin(what), 0),
                .scan_does_not_come_back => if (second == 0) {
                    _ = made.begin(.scan);
                },
                .same_read_again_and_again => {
                    made.end(made.begin(.turns), 1);
                    made.readWhole("from the first message on", at);
                },
                .same_step_again_and_again => progress.reach(.opened, true),
                .reads_on, .reads_on_and_stops, .small_and_reads_on => if (@mod(second, 20) == 0 and (case.turn != .reads_on_and_stops or second <= 40)) made.readWhole(std.mem.asBytes(&second), at),
            }
            if (patience.over(made.pace(at))) |over| break over;
        } else return error.WaitedOnAndOn;
        try std.testing.expectEqual(case.over, over);
        try std.testing.expectEqual(case.after_s, second);
    }
}

/// What the wrappers around AgentCore, the history and the Host's workers are
/// given here instead: it answers at once, as it is told to.
const Answering = struct {
    var status: u32 = wire.STATUS_OK;
    var commit: task_api.history.Commit = .committed;
    var full = false;
    var queued: ?Scans.Job = null;
    var ran: u32 = 0;
    var called_off: u32 = 0;

    fn readMessages(_: ?*wire.RuntimeHandle, _: wire.BytesViewV1, _: ?*wire.OwnedBytesV1, _: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        return status;
    }

    fn commitHistory(_: ?*anyopaque, _: *task_api.history.Candidate) task_api.history.Commit {
        return commit;
    }

    fn enqueue(_: *anyopaque, job: Scans.Job) Scans.Enqueued {
        if (full) return error.QueueFull;
        queued = job;
    }

    fn cancel(_: *anyopaque, identity: *anyopaque) bool {
        const job = queued orelse return false;
        if (job.identity != identity) return false;
        queued = null;
        job.cancel_fn(job.context);
        return true;
    }

    fn run(_: *anyopaque) void {
        ran += 1;
    }

    fn callOff(_: *anyopaque) void {
        called_off += 1;
    }

    fn read(request: []const u8) u32 {
        return WholeReads.read(null, f.sdk.bytesView(request), null, null);
    }
};

test "a whole read or a write of the history that ends too late does not make up for the time without progress" {
    const told = WholeReads.read_messages;
    WholeReads.read_messages = Answering.readMessages;
    defer WholeReads.read_messages = told;
    Answering.status = wire.STATUS_OK;
    Answering.commit = .committed;
    var history: History = .{ .inner = .{ .commit_fn = Answering.commitHistory }, .main_thread = std.Thread.getCurrentId() };
    var candidate: task_api.history.Candidate = undefined;
    for ([_]enum { read, write }{ .read, .write }) |what| for ([_]struct { after_s: i64, over: ?Patience.Over }{
        .{ .after_s = 25, .over = null },
        .{ .after_s = 35, .over = .no_progress },
    }) |case| {
        errdefer std.debug.print("a {t} that ends after {d} s\n", .{ what, case.after_s });
        // The turn began that long ago, and nobody has looked since.
        calls.turnBegins(std.Io.Timestamp.now(io, .awake).subDuration(.fromSeconds(case.after_s)));
        switch (what) {
            .read => try std.testing.expectEqual(wire.STATUS_OK, Answering.read("a page")),
            .write => try std.testing.expectEqual(.committed, History.commit(&history, &candidate)),
        }
        const pace = calls.pace(.now(io, .awake));
        try std.testing.expectEqual(1, pace.moved_on);
        try std.testing.expectEqual(case.over, Patience.heavy.over(pace));
    };
}

test "progress that is noted late counts from when it was made, whatever was noted before it" {
    const began: std.Io.Timestamp = .now(io, .awake);
    const Noted = struct { ms: []const i64, now_ms: i64, longest_ms: i64, last_ms: i64, over: ?Patience.Over };
    for ([_]Noted{
        // Each was made in time, and the second is noted first.
        .{ .ms = &.{ 30_001, 29_999 }, .now_ms = 30_002, .longest_ms = 29_999, .last_ms = 30_001, .over = null },
        .{ .ms = &.{ 50_000, 25_000, 40_000, 10_000 }, .now_ms = 50_001, .longest_ms = 15_000, .last_ms = 50_000, .over = null },
        // That does not make up for a time in which there was none.
        .{ .ms = &.{ 45_000, 10_000 }, .now_ms = 45_001, .longest_ms = 35_000, .last_ms = 45_000, .over = .no_progress },
    }) |case| {
        var made: Calls = .{};
        made.turnBegins(began);
        for (case.ms) |ms| made.wrote(began.addDuration(.fromMilliseconds(ms)));
        const pace = made.pace(began.addDuration(.fromMilliseconds(case.now_ms)));
        try std.testing.expectEqual(case.ms.len, pace.moved_on);
        try std.testing.expectEqual(case.longest_ms, pace.longest_still_ms);
        try std.testing.expectEqual(case.last_ms, pace.moved_on_ms);
        try std.testing.expectEqual(case.over, Patience.heavy.over(pace));
    }

    // More of them than are kept: the longest time without any is known still.
    var made: Calls = .{};
    made.turnBegins(began);
    const count = 3 * made.moves.len;
    for (0..count) |at| made.wrote(began.addDuration(.fromMilliseconds(35_000 + @as(i64, @intCast(at)))));
    const pace = made.pace(began.addDuration(.fromMilliseconds(40_000)));
    try std.testing.expectEqual(count, pace.moved_on);
    try std.testing.expectEqual(35_000, pace.longest_still_ms);
}

test "the timer that has the history read back runs out when it was asked to, and not once it is called off" {
    var rig: Rig = undefined;
    rig.reads_back = false;
    try std.testing.expect(!rig.readsBackBy(.now(io, .awake)));
    for ([_]u64{ 1_000, 4_000 }) |delay_ms| {
        const before: std.Io.Timestamp = .now(io, .awake);
        try std.testing.expect(Rig.readBackLater(&rig, delay_ms));
        const after: std.Io.Timestamp = .now(io, .awake);
        // The second time it is put off: what it was asked for first is over.
        try std.testing.expect(!rig.readsBackBy(before.addDuration(.fromMilliseconds(@intCast(delay_ms - 1)))));
        try std.testing.expect(rig.readsBackBy(after.addDuration(.fromMilliseconds(@intCast(delay_ms)))));
    }
    Rig.readBackNever(&rig);
    try std.testing.expect(!rig.readsBackBy(std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(60))));
}

test "only a whole read that succeeded, and once, and a write that is there bring a turn further" {
    const told = WholeReads.read_messages;
    WholeReads.read_messages = Answering.readMessages;
    defer WholeReads.read_messages = told;
    calls.turnBegins(.now(io, .awake));
    Answering.status = wire.STATUS_INVALID_ARGUMENT;
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, Answering.read("a page"));
    try std.testing.expectEqual(0, calls.pace(.now(io, .awake)).moved_on);
    Answering.status = wire.STATUS_OK;
    for ([_][]const u8{ "a page", "a page", "the next page", "a page" }, [_]u64{ 1, 1, 2, 2 }) |request, moved_on| {
        try std.testing.expectEqual(wire.STATUS_OK, Answering.read(request));
        try std.testing.expectEqual(moved_on, calls.pace(.now(io, .awake)).moved_on);
    }

    var history: History = .{ .inner = .{ .commit_fn = Answering.commitHistory }, .main_thread = std.Thread.getCurrentId() };
    var candidate: task_api.history.Candidate = undefined;
    for ([_]task_api.history.Commit{ .failed, .outcome_unknown, .committed }, [_]u64{ 2, 2, 3 }) |outcome, moved_on| {
        Answering.commit = outcome;
        try std.testing.expectEqual(outcome, History.commit(&history, &candidate));
        try std.testing.expectEqual(moved_on, calls.pace(.now(io, .awake)).moved_on);
    }
    // Neither is one there that was refused before it was made.
    history.refuse_next = true;
    try std.testing.expectEqual(.failed, History.commit(&history, &candidate));
    try std.testing.expectEqual(3, calls.pace(.now(io, .awake)).moved_on);
}

test "a scan of the Skills gives its place back when it is refused, called off or made" {
    Answering.queued = null;
    Answering.ran = 0;
    Answering.called_off = 0;
    defer Answering.full = false;
    var owner: u8 = 0;
    const executor = scans.around(.{ .context = &owner, .enqueue_fn = Answering.enqueue, .cancel_fn = Answering.cancel });
    const job: Scans.Job = .{ .identity = &owner, .context = &owner, .execute_fn = Answering.run, .cancel_fn = Answering.callOff };
    // More often than there are places.
    for (0..2 * scans.slots.len) |_| {
        Answering.full = true;
        try std.testing.expectError(error.QueueFull, executor.enqueue(job));
        try std.testing.expectEqual(0, scans.taken());
        Answering.full = false;
        try executor.enqueue(job);
        try std.testing.expectEqual(1, scans.taken());
        try std.testing.expect(executor.cancel(job.identity));
        try std.testing.expectEqual(0, scans.taken());
        try executor.enqueue(job);
        const begun = Answering.queued.?;
        begun.execute_fn(begun.context);
        try std.testing.expectEqual(0, scans.taken());
    }
    try std.testing.expectEqual(2 * scans.slots.len, Answering.called_off);
    try std.testing.expectEqual(2 * scans.slots.len, Answering.ran);
}

/// How far a turn got: every change of what the app knows of it, and when. It
/// says nothing of what was said, and names no path.
const Progress = struct {
    calls: *Calls = &calls,
    /// When the message was given to the app, which took it at `began`. What is
    /// waited for begins there.
    asked: std.Io.Timestamp,
    began: std.Io.Timestamp,
    operation_id: []const u8,
    run_before: u64,
    seen: ?Seen = null,
    /// When it was last looked at, and when anything was last different.
    looked_ms: i64 = 0,
    changed_ms: i64 = 0,
    passes: u32 = 0,
    longest_pass_ms: i64 = 0,
    steps: std.EnumArray(Step, ?i64) = .initFill(null),
    waited: std.EnumArray(state.InputWaitReason, i64) = .initFill(0),
    storage: [6 * 1024]u8 = undefined,
    len: usize = 0,
    left_out: u32 = 0,

    /// The model is asked once AgentCore says that it generates, and has
    /// answered once that is over. As the app is told of it.
    const Step = enum { opened, confirmed, recorded, begun, asked, answered, run_done, checkpoint_settled, history_written, ended };

    const Seen = struct {
        conversation: []const u8,
        operation: std.meta.Tag(@FieldType(@FieldType(state.Task, "runtime"), "active_operation")),
        /// What the message still waits for.
        waits_for: ?state.InputWaitReason,
        /// The call on the shared Session that is under way.
        asks: ?std.meta.Tag(@FieldType(@typeInfo(@typeInfo(@FieldType(state.Task, "sharing_job")).optional.child).pointer.child, "work")),
        workers: usize,
        run: ?u64,
        phase: @FieldType(state.RunRecord, "agent_phase"),
        run_done: bool,
        events_taken: bool,
        checkpoint: ?@TypeOf(@as(state.RunRecord, undefined).checkpoint.state.raw),
        shared_copy: ?shared_session.RunCopy,
        last_message: enum { read, wanted, reading },
        history_writes: u32,
        history_unknown: bool,
    };

    fn start(asked: std.Io.Timestamp, operation_id: []const u8, run_before: u64) Progress {
        const began: std.Io.Timestamp = .now(io, .awake);
        calls.turnBegins(began);
        return .{ .asked = asked, .began = began, .operation_id = operation_id, .run_before = run_before };
    }

    fn sinceBegan(self: *const Progress) i64 {
        return self.began.durationTo(.now(io, .awake)).toMilliseconds();
    }

    fn conversationOf(task: *const state.Task) []const u8 {
        return switch (task.sharing) {
            .closed => "closed",
            .viewer => |*viewer| if (viewer.opening != null) "being opened" else "watched",
            .writer => |*writer| switch (writer.*) {
                .syncing => |*syncing| @tagName(syncing.stage),
                .busy => |reason| @tagName(reason),
                .idle => "idle",
                .yielding => "let go of",
            },
        };
    }

    fn look(self: *const Progress, rig: *Rig, task_id: u64) Seen {
        const task = rig.task(task_id);
        const id = Rig.latestRun(task);
        const run = if (id == self.run_before) null else state.findRun(task.durable.runs, id);
        return .{
            .conversation = conversationOf(task),
            .operation = task.runtime.active_operation,
            .waits_for = for (task.input_submissions.items) |*submission| {
                if (submission.state == .waiting and std.mem.eql(u8, submission.submission.operationId(), self.operation_id)) break submission.waiting_reason;
            } else null,
            .asks = if (task.sharing_job) |job| job.work else null,
            .workers = task.runtime.worker_leases.liveCount(),
            .run = if (run != null) id else null,
            .phase = if (run) |one| one.agent_phase else null,
            .run_done = if (run) |one| state.terminalPayload(one) != null else false,
            .events_taken = if (run) |one| one.event_stream_finalized else false,
            .checkpoint = if (run) |one| one.checkpoint.state.load(.acquire) else null,
            .shared_copy = if (run) |one| one.shared_copy else null,
            .last_message = if (task.shared_tail_reading) .reading else if (task.shared_tail != null) .wanted else .read,
            .history_writes = rig.host.refusing.written.load(.acquire),
            .history_unknown = rig.host.control.history_writer.blocked(),
        };
    }

    /// After each pass.
    fn note(self: *Progress, rig: *Rig, task_id: u64) void {
        const now = self.sinceBegan();
        self.passes += 1;
        self.longest_pass_ms = @max(self.longest_pass_ms, now - self.looked_ms);
        if (self.seen) |*seen| if (seen.waits_for) |reason| {
            self.waited.getPtr(reason).* += now - self.looked_ms;
        };
        self.looked_ms = now;
        const seen = self.look(rig, task_id);
        defer self.seen = seen;
        inline for (std.meta.fields(Seen)) |field| {
            const value = @field(seen, field.name);
            const same = if (self.seen) |*before| if (field.type == []const u8) std.mem.eql(u8, @field(before, field.name), value) else std.meta.eql(@field(before, field.name), value) else false;
            if (!same) {
                self.changed_ms = now;
                const line = switch (@typeInfo(field.type)) {
                    .pointer => std.fmt.bufPrint(self.storage[self.len..], "  {d} ms  {s}: {s}\n", .{ now, field.name, value }),
                    .@"enum" => std.fmt.bufPrint(self.storage[self.len..], "  {d} ms  {s}: {t}\n", .{ now, field.name, value }),
                    .optional => |optional| std.fmt.bufPrint(self.storage[self.len..], if (@typeInfo(optional.child) == .@"enum") "  {d} ms  {s}: {?t}\n" else "  {d} ms  {s}: {?d}\n", .{ now, field.name, value }),
                    else => std.fmt.bufPrint(self.storage[self.len..], "  {d} ms  {s}: {any}\n", .{ now, field.name, value }),
                } catch "";
                self.len += line.len;
                if (line.len == 0) self.left_out += 1;
            }
        }
        const writer = rig.task(task_id).sharing == .writer;
        const syncing = writer and rig.task(task_id).sharing.writer == .syncing;
        self.reach(.opened, writer);
        self.reach(.confirmed, writer and (!syncing or rig.task(task_id).sharing.writer.syncing.stage == .adopting));
        self.reach(.recorded, writer and !syncing);
        self.reach(.begun, seen.run != null);
        self.reach(.asked, if (seen.phase) |phase| phase != .starting and phase != .waiting else false);
        self.reach(.answered, seen.run_done or if (seen.phase) |phase| phase == .finalizing or phase == .completed else false);
        self.reach(.run_done, seen.run_done);
        self.reach(.checkpoint_settled, seen.checkpoint == .settled);
        // The first write that ends after the Run did is not told from one that
        // was under way: `history_writes` has them all.
        self.reach(.history_written, seen.events_taken and self.seen != null and self.seen.?.events_taken and self.seen.?.history_writes != seen.history_writes);
    }

    fn reach(self: *Progress, step: Step, reached: bool) void {
        if (!reached or self.steps.get(step) != null) return;
        self.steps.set(step, self.looked_ms);
        self.calls.stepped(.now(io, .awake));
    }

    /// One line: when each step was seen, what the message waited for, and what
    /// reading the whole shared copy took before the Run began and after.
    fn tellSteps(self: *Progress) void {
        const print = std.debug.print;
        const sent_ms = self.asked.durationTo(self.began).toMilliseconds();
        print("{d} ms, after {d} ms until the message was taken;", .{ self.looked_ms, sent_ms });
        for (std.enums.values(Step)) |step| if (self.steps.get(step)) |at| print(" {t} {d}", .{ step, at });
        print("; waited for:", .{});
        for (std.enums.values(state.InputWaitReason)) |reason| if (self.waited.get(reason) != 0) print(" {t} {d}", .{ reason, self.waited.get(reason) });
        print("; Skill scans waited {d} ms for a thread and took {d} ms", .{ self.calls.spent(.scan_queued, self.asked), self.calls.spent(.scan, self.asked) });
        const before = self.calls.whole(self.asked, if (self.steps.get(.begun)) |at| at + sent_ms else std.math.maxInt(i64));
        const all = self.calls.whole(self.asked, std.math.maxInt(i64));
        print("; whole reads before the Run {d} in {d} ms, after it {d} in {d} ms; {d} passes, the longest {d} ms; last change at {d}\n", .{ before.reads, before.ms, all.reads - before.reads, all.ms - before.ms, self.passes, self.longest_pass_ms, self.changed_ms });
    }

    /// A turn that took long, though it ended: how near it came to its limit,
    /// and with what.
    fn tellIfSlow(self: *Progress) void {
        self.reach(.ended, true);
        if (self.looked_ms < 10_000) return;
        std.debug.print("slow turn: ", .{});
        self.tellSteps();
    }

    /// All that is known of a turn that did not end in time.
    fn tell(self: *Progress, rig: *Rig, task_id: u64) void {
        const print = std.debug.print;
        const control = &rig.host.control;
        const task = rig.task(task_id);
        print("how far it got: ", .{});
        self.tellSteps();
        print("{s}", .{self.storage[0..self.len]});
        if (self.left_out != 0) print("  and {d} more changes\n", .{self.left_out});
        print("calls to AgentCore since the message was given to the app, those that read the whole copy or took 100 ms:\n", .{});
        self.calls.tell(self.asked);
        print("workers that have the Task: {d}, a restore {}, shared call {}, letting go {?t}; events waiting: {d}\n", .{ task.runtime.worker_leases.liveCount(), task.runtime.restore_job != null, task.sharing_job != null, task.runtime.let_go, control.agent_runtime.pendingEventCount(task.runtime.routeId()) });
        for (control.skill.workspaces) |*entry| if (entry.*) |*workspace|
            print("skills of workspace {d}: job {?t}, asked {d}, done {d}, to be asked again {}\n", .{ workspace.id, if (workspace.job) |job| job.state.load(.acquire) else null, workspace.control.request_generation, workspace.control.completed_generation, workspace.reschedule_pending });
        const writer = &control.history_writer;
        print("history: {t}, blocked {}, being read back {?t}, again after {d} ms, dirty {}, a write under way {}\n", .{ writer.health, writer.blocked(), writer.readback, writer.readback_backoff_ms, writer.dirty, rig.host.refusing.writing.load(.acquire) });
        rig.tellCopy(task_id);
        rig.trouble.print();
    }
};

/// A call that does not come back until the execution process is ended, as one
/// that waits for a disk. AgentCore itself is not touched by it.
const Stuck = struct {
    what: enum { nothing, open, look, poll, confirm, turns, yield, title } = .nothing,
    waiting: std.atomic.Value(bool) = .init(false),
    ended: std.Io.Event = .unset,
    port: RuntimePort = undefined,
    ports: RuntimePort.VTable = undefined,
    session: ?*const SessionPort.VTable = null,
    sessions: SessionPort.VTable = undefined,
    /// What goes wrong with the next edit.
    fault: ?*Fault = null,
    /// A title being written into the shared copy is not done before `title_goes`.
    hold_title: bool = false,
    title_waiting: std.atomic.Value(bool) = .init(false),
    title_goes: std.Io.Event = .unset,
    /// What is told of a title instead of writing it.
    title_answer: ?Return(RuntimePort, "change_saved") = null,
    /// It is told that once only.
    title_answer_once: bool = false,
    /// What a look is told instead of what it would find.
    look_answer: enum { truth, failure, none, without_writer } = .truth,
    /// What reading the turns from this message on is answered instead: nothing,
    /// or as of another version.
    turns_answer: ?struct { from: u64, how: enum { none, other_version } } = null,
    /// What a look found is not told before `look_goes`.
    hold_look: std.atomic.Value(bool) = .init(false),
    look_waiting: std.atomic.Value(bool) = .init(false),
    look_goes: std.Io.Event = .unset,
    /// Stops before AgentCore looks, so another holder can open first.
    hold_look_before: std.atomic.Value(bool) = .init(false),
    look_before_waiting: std.atomic.Value(bool) = .init(false),
    look_before_goes: std.Io.Event = .unset,
    look_mutex: std.Io.Mutex = .init,
    last_look: LastLook = .none,
    /// The shared page has been read, but its answer has not reached Control.
    hold_shared_read: std.atomic.Value(bool) = .init(false),
    shared_read_waiting: std.atomic.Value(bool) = .init(false),
    shared_read_goes: std.Io.Event = .unset,
    shared_reads: std.atomic.Value(u32) = .init(0),
    /// How often a Session was asked to be opened, how often it was, and why
    /// not the last time that it was not.
    opens: std.atomic.Value(u32) = .init(0),
    opened: std.atomic.Value(u32) = .init(0),
    not_opened: ?anyerror = null,
    /// What the next one that is asked for is refused with.
    refuse_opening: ?OpenError = null,
    /// The next one that is asked for is not opened before `open_goes`.
    hold_open: std.atomic.Value(bool) = .init(false),
    open_waiting: std.atomic.Value(bool) = .init(false),
    open_goes: std.Io.Event = .unset,
    /// How often an open Session was given other connectors, and how many of
    /// the next times it does not take them.
    selections: std.atomic.Value(u32) = .init(0),
    refuse_selections: u32 = 0,
    /// A checkpoint is not made before `export_goes`: the turn has ended, and
    /// nothing has been read of the shared copy since.
    hold_export: bool = false,
    export_waiting: std.atomic.Value(bool) = .init(false),
    export_goes: std.Io.Event = .unset,
    /// The next reading of a last message does not come back before `last_goes`,
    /// or before quitting ends it. It has read the file by then, or not yet.
    hold_last: std.atomic.Value(enum(u8) { no, unread, answered }) = .init(.no),
    last_waiting: std.atomic.Value(bool) = .init(false),
    last_goes: std.Io.Event = .unset,
    /// What each reading of a last message comes to.
    last_says: enum { as_it_is, nothing, another_version, failed } = .as_it_is,
    /// A conversation was saved under another name of its folder than the Task
    /// has. AgentCore then finds it by the folder itself, and not at all while
    /// that is gone.
    needs_folder: bool = false,
    /// Once AgentCore has taken the conversation back the file is in use
    /// (`Rig.holdCopy`).
    hold_after_rewind: ?Held = null,
    /// The same once AgentCore has made the conversation: its directory is
    /// there then, and nothing was saved in it.
    hold_after_making: ?Held = null,
    /// How often one message of a shared copy was asked for.
    last_reads: std.atomic.Value(u32) = .init(0),
    /// Last messages wait for a quiet moment, as in the app (`Rig.waitsToRead`).
    tail_waits: bool = false,
    /// How often a Session was asked to let go.
    yields: std.atomic.Value(u32) = .init(0),
    /// How long the next one that is asked to takes for it.
    yield_takes_ms: i64 = 0,
    /// Asking a holder to let go gets no answer before `request_goes`.
    hold_request: bool = false,
    request_goes: std.Io.Event = .unset,
    /// AgentCore has answered it, and that is not told before `answer_goes`.
    hold_answer: bool = false,
    answer_waiting: std.atomic.Value(bool) = .init(false),
    answer_goes: std.Io.Event = .unset,
    refuse_handoff: bool = false,
    /// How often a holder was asked to let go; taking that back is not counted.
    requests: std.atomic.Value(u32) = .init(0),

    const Held = struct { rig: *Rig, id: *const [24]u8 };
    const RuntimePort = @typeInfo(@TypeOf(f.lifecycle.Runtime.runtimePort)).@"fn".return_type.?;
    const SessionPort = @FieldType(@typeInfo(Return(RuntimePort, "create_session_route")).error_union.payload, "session");

    fn Function(comptime Port: type, comptime name: []const u8) type {
        return @typeInfo(@FieldType(Port.VTable, name)).pointer.child;
    }
    fn Return(comptime Port: type, comptime name: []const u8) type {
        return @typeInfo(Function(Port, name)).@"fn".return_type.?;
    }
    fn Parameter(comptime Port: type, comptime name: []const u8, comptime index: usize) type {
        return @typeInfo(Function(Port, name)).@"fn".params[index].type.?;
    }

    const OpenError = @typeInfo(Return(RuntimePort, "restore_session_route")).error_union.error_set;
    const Looked = @typeInfo(@typeInfo(@typeInfo(Return(RuntimePort, "look_at_shared")).error_union.payload).optional.child).pointer.child;
    const LookPresent = @FieldType(Looked, "present");
    const LookProduct = @FieldType(@typeInfo(@FieldType(LookPresent, "holder")).optional.child, "product");
    const LastLook = union(enum) {
        none,
        null_answer,
        failed: anyerror,
        empty,
        absent: struct { deleted: bool },
        present: struct {
            has_holder: bool,
            holder_self: bool,
            holder_product: ?LookProduct,
            has_request: bool,
            request_product: ?LookProduct,
            request_mine: bool,
            messages: u64,
            bytes: u64,
        },
    };

    fn recordLook(self: *Stuck, found: ?[]const Looked) void {
        const value: LastLook = if (found) |looked| (if (looked.len == 0) .empty else switch (looked[0]) {
            .absent => |absent| .{ .absent = .{ .deleted = absent.deleted } },
            .present => |present| .{ .present = .{
                .has_holder = present.holder != null,
                .holder_self = if (present.holder) |holder| holder.self else false,
                .holder_product = if (present.holder) |holder| holder.product else null,
                .has_request = present.request != null,
                .request_product = if (present.request) |request| request.product else null,
                .request_mine = if (present.request) |request| request.mine else false,
                .messages = present.messages,
                .bytes = present.bytes,
            } },
        }) else .null_answer;
        self.look_mutex.lockUncancelable(io);
        defer self.look_mutex.unlock(io);
        self.last_look = value;
    }

    fn recordLookError(self: *Stuck, err: anyerror) void {
        self.look_mutex.lockUncancelable(io);
        defer self.look_mutex.unlock(io);
        self.last_look = .{ .failed = err };
    }

    fn lastLook(self: *Stuck) LastLook {
        self.look_mutex.lockUncancelable(io);
        defer self.look_mutex.unlock(io);
        return self.last_look;
    }

    fn around(self: *Stuck, port: RuntimePort) RuntimePort {
        self.* = .{ .what = self.what, .last_says = self.last_says, .needs_folder = self.needs_folder, .port = port, .ports = port.vtable.* };
        self.ports.change_saved = change;
        self.ports.create_session_route = create;
        self.ports.restore_session_route = restore;
        self.ports.look_at_shared = look;
        self.ports.read_shared = readShared;
        self.ports.poll_handoffs = poll;
        self.ports.query_skill_catalog = querySkills;
        self.ports.request_shared_handoff = askHolder;
        return .{ .context = port.context, .vtable = &self.ports };
    }

    fn sessionAround(self: *Stuck, port: SessionPort) SessionPort {
        if (self.session == null) {
            self.session = port.vtable;
            self.sessions = port.vtable.*;
            self.sessions.confirm_synced = confirm;
            self.sessions.saved_turns = turns;
            self.sessions.answer_handoff = answer;
            self.sessions.prepare_run_with_tools = prepare;
            self.sessions.rewind_to_user_message = rewind;
            self.sessions.export_checkpoint = exportCheckpoint;
            self.sessions.conversation_bounds = bounds;
            self.sessions.refresh_skill_catalog = refreshSkills;
            self.sessions.update_mcp_selection = selectConnectors;
        }
        return .{ .context = port.context, .vtable = &self.sessions };
    }

    fn misses(cwd: []const u8) bool {
        if (!stuck.needs_folder) return false;
        std.Io.Dir.cwd().access(io, cwd, .{}) catch return true;
        return false;
    }

    fn pass(self: *Stuck, what: @FieldType(Stuck, "what")) error{CoreCallFailed}!void {
        if (self.what != what) return;
        self.waiting.store(true, .release);
        self.ended.waitUncancelable(io);
        return error.CoreCallFailed;
    }

    fn end(_: ?*anyopaque) void {
        stuck.ended.set(io);
        stuck.last_goes.set(io);
        stuck.shared_read_goes.set(io);
        stuck.look_before_goes.set(io);
        stuck.open_goes.set(io);
    }

    fn selectConnectors(context: ?*anyopaque, selection: Parameter(SessionPort, "update_mcp_selection", 1)) Return(SessionPort, "update_mcp_selection") {
        _ = stuck.selections.fetchAdd(1, .acq_rel);
        if (stuck.refuse_selections != 0) {
            stuck.refuse_selections -= 1;
            return error.McpSelectionUpdateFailed;
        }
        return stuck.session.?.update_mcp_selection(context, selection);
    }

    fn querySkills(context: ?*anyopaque, query: Parameter(RuntimePort, "query_skill_catalog", 1)) Return(RuntimePort, "query_skill_catalog") {
        const call = calls.begin(.query_skills);
        defer calls.end(call, 0);
        return stuck.port.vtable.query_skill_catalog(context, query);
    }

    fn refreshSkills(context: ?*anyopaque, lease: Parameter(SessionPort, "refresh_skill_catalog", 1), given: Parameter(SessionPort, "refresh_skill_catalog", 2)) Return(SessionPort, "refresh_skill_catalog") {
        const call = calls.begin(.refresh_skills);
        defer calls.end(call, 0);
        return stuck.session.?.refresh_skill_catalog(context, lease, given);
    }

    fn bounds(context: ?*anyopaque) Return(SessionPort, "conversation_bounds") {
        const call = calls.begin(.bounds);
        defer calls.end(call, 0);
        return stuck.session.?.conversation_bounds(context);
    }

    fn readCopy(context: ?*anyopaque, arena: std.mem.Allocator, request: Parameter(RuntimePort, "read_shared", 2)) Return(RuntimePort, "read_shared") {
        const call = calls.begin(.read_shared);
        defer calls.end(call, 1);
        if (request.limit != 1) _ = stuck.shared_reads.fetchAdd(1, .acq_rel);
        const result = try stuck.port.vtable.read_shared(context, arena, request);
        if (request.limit != 1 and stuck.hold_shared_read.load(.acquire)) {
            stuck.shared_read_waiting.store(true, .release);
            stuck.shared_read_goes.waitUncancelable(io);
        }
        return result;
    }

    fn readShared(context: ?*anyopaque, arena: std.mem.Allocator, request: Parameter(RuntimePort, "read_shared", 2)) Return(RuntimePort, "read_shared") {
        const read = readCopy;
        if (request.limit != 1) return read(context, arena, request);
        _ = stuck.last_reads.fetchAdd(1, .acq_rel);
        const held = stuck.hold_last.swap(.no, .acq_rel);
        switch (stuck.last_says) {
            .as_it_is => {},
            .failed => return error.CoreCallFailed,
            .nothing => return .missing,
            .another_version => {
                var page = try read(context, arena, request);
                if (page == .page) page.page.content_id = "1:ab:cd";
                return page;
            },
        }
        if (held == .no) return read(context, arena, request);
        const answered: ?@typeInfo(Return(RuntimePort, "read_shared")).error_union.payload = if (held == .answered) try read(context, arena, request) else null;
        stuck.last_waiting.store(true, .release);
        stuck.last_goes.waitUncancelable(io);
        stuck.last_waiting.store(false, .release);
        if (stuck.ended.isSet()) return error.CoreCallFailed;
        return answered orelse read(context, arena, request);
    }

    fn change(context: ?*anyopaque, target: Parameter(RuntimePort, "change_saved", 1), wanted: Parameter(RuntimePort, "change_saved", 2)) Return(RuntimePort, "change_saved") {
        if (misses(target.place.cwd)) return .workspace_missing;
        if (wanted == .rename) stuck.pass(.title) catch return .unknown;
        if (wanted == .rename and stuck.hold_title) {
            stuck.title_waiting.store(true, .release);
            defer stuck.title_waiting.store(false, .release);
            stuck.title_goes.waitUncancelable(io);
        }
        if (wanted == .rename) if (stuck.title_answer) |answered| {
            if (stuck.title_answer_once) stuck.title_answer = null;
            return answered;
        };
        return stuck.port.vtable.change_saved(context, target, wanted);
    }

    /// While it writes a title AgentCore says at once that the conversation is
    /// open, to its own process too.
    fn opening(_: *Stuck) OpenError!void {
        _ = stuck.opens.fetchAdd(1, .acq_rel);
        if (stuck.refuse_opening) |err| {
            stuck.refuse_opening = null;
            return err;
        }
        if (stuck.title_waiting.load(.acquire)) return error.LogicalSessionConflict;
        if (stuck.hold_open.swap(false, .acq_rel)) {
            stuck.open_waiting.store(true, .release);
            defer stuck.open_waiting.store(false, .release);
            stuck.open_goes.waitUncancelable(io);
        }
    }

    fn create(context: ?*anyopaque, given: Parameter(RuntimePort, "create_session_route", 1)) Return(RuntimePort, "create_session_route") {
        try stuck.pass(.open);
        errdefer |err| stuck.not_opened = err;
        try stuck.opening();
        const call = calls.begin(.open);
        // A new one has nothing to read.
        var reads: u64 = 0;
        defer calls.end(call, reads);
        var route = try stuck.port.vtable.create_session_route(context, given);
        // Where it could not be held, `Rig.letCopyGo` finds nothing and says so.
        if (stuck.hold_after_making) |*held| held.rig.holdCopy(held.id) catch {};
        stuck.hold_after_making = null;
        if (given.saved_session == .open) {
            reads = 1;
            calls.readWhole("to open it", .now(io, .awake));
        }
        _ = stuck.opened.fetchAdd(1, .acq_rel);
        route.session = stuck.sessionAround(route.session);
        return route;
    }
    fn restore(context: ?*anyopaque, given: Parameter(RuntimePort, "restore_session_route", 1)) Return(RuntimePort, "restore_session_route") {
        try stuck.pass(.open);
        errdefer |err| stuck.not_opened = err;
        try stuck.opening();
        const call = calls.begin(.open);
        var reads: u64 = 0;
        defer calls.end(call, reads);
        var route = try stuck.port.vtable.restore_session_route(context, given);
        if (given.session.saved_session == .open) {
            reads = 1;
            calls.readWhole("to open it", .now(io, .awake));
        }
        _ = stuck.opened.fetchAdd(1, .acq_rel);
        route.session = stuck.sessionAround(route.session);
        return route;
    }
    fn look(context: ?*anyopaque, arena: std.mem.Allocator, request: Parameter(RuntimePort, "look_at_shared", 2)) Return(RuntimePort, "look_at_shared") {
        try stuck.pass(.look);
        if (stuck.hold_look_before.load(.acquire)) {
            stuck.look_before_waiting.store(true, .release);
            stuck.look_before_goes.waitUncancelable(io);
        }
        const answer_instead = stuck.look_answer;
        if (answer_instead == .failure) {
            stuck.recordLookError(error.CoreCallFailed);
            return error.CoreCallFailed;
        }
        if (answer_instead == .none or misses(request.workspace)) {
            stuck.recordLook(null);
            return null;
        }
        const found = stuck.port.vtable.look_at_shared(context, arena, request) catch |err| {
            stuck.recordLookError(err);
            return err;
        };
        stuck.recordLook(found);
        if (answer_instead == .without_writer) if (found) |looked| {
            const told = try arena.dupe(@TypeOf(looked[0]), looked);
            for (told) |*one| if (one.* == .present) {
                one.present.writer = null;
            };
            return told;
        };
        if (stuck.hold_look.load(.acquire)) {
            stuck.look_waiting.store(true, .release);
            stuck.look_goes.waitUncancelable(io);
        }
        return found;
    }
    fn poll(context: ?*anyopaque, routes: []const u64, memory: std.mem.Allocator) Return(RuntimePort, "poll_handoffs") {
        try stuck.pass(.poll);
        return stuck.port.vtable.poll_handoffs(context, routes, memory);
    }
    fn askHolder(context: ?*anyopaque, arena: std.mem.Allocator, given: Parameter(RuntimePort, "request_shared_handoff", 2)) Return(RuntimePort, "request_shared_handoff") {
        if (given.withdraw == null) {
            _ = stuck.requests.fetchAdd(1, .acq_rel);
            if (stuck.hold_request) stuck.request_goes.waitUncancelable(io);
        }
        if (given.withdraw == null and stuck.refuse_handoff) {
            if (stuck.hold_answer) {
                stuck.answer_waiting.store(true, .release);
                stuck.answer_goes.waitUncancelable(io);
            }
            return .{ .refused = .failed };
        }
        const answered = try stuck.port.vtable.request_shared_handoff(context, arena, given);
        if (given.withdraw == null and stuck.hold_answer) {
            stuck.answer_waiting.store(true, .release);
            stuck.answer_goes.waitUncancelable(io);
        }
        return answered;
    }
    fn confirm(context: ?*anyopaque, content_id: []const u8) Return(SessionPort, "confirm_synced") {
        try stuck.pass(.confirm);
        const call = calls.begin(.confirm);
        defer calls.end(call, 0);
        return stuck.session.?.confirm_synced(context, content_id);
    }
    fn turns(context: ?*anyopaque, memory: std.mem.Allocator, session_id: []const u8, from: u64) Return(SessionPort, "saved_turns") {
        try stuck.pass(.turns);
        const call = calls.begin(.turns);
        var pages: u64 = 1;
        defer calls.end(call, pages);
        var found = try stuck.session.?.saved_turns(context, memory, session_id, from);
        // AgentCore reads all of it again for each page of 500.
        if (found) |*read| pages = @max(1, std.math.divCeil(u64, read.count -| (from -| 1), 500) catch unreachable);
        if (stuck.turns_answer) |wrong| if (wrong.from == from) if (found) |*read| switch (wrong.how) {
            .none => {
                read.deinit(memory);
                return null;
            },
            .other_version => read.content_id = @TypeOf(read.content_id).from("1:ab:cd").?,
        };
        return found;
    }
    fn answer(context: ?*anyopaque, given: Parameter(SessionPort, "answer_handoff", 1)) Return(SessionPort, "answer_handoff") {
        if (given == .prepare_yield) {
            _ = stuck.yields.fetchAdd(1, .acq_rel);
            const takes_ms = stuck.yield_takes_ms;
            stuck.yield_takes_ms = 0;
            if (takes_ms != 0) io.sleep(.fromMilliseconds(takes_ms), .awake) catch {};
        }
        try stuck.pass(.yield);
        const call = calls.begin(.answer_handoff);
        defer calls.end(call, 0);
        return stuck.session.?.answer_handoff(context, given);
    }

    const Prepared = "prepare_run_with_tools";
    fn prepare(
        context: ?*anyopaque,
        input: Parameter(SessionPort, Prepared, 1),
        image: Parameter(SessionPort, Prepared, 2),
        delivery: Parameter(SessionPort, Prepared, 3),
        mcp: Parameter(SessionPort, Prepared, 4),
        video: Parameter(SessionPort, Prepared, 5),
        audio: Parameter(SessionPort, Prepared, 6),
        vision: Parameter(SessionPort, Prepared, 7),
        office: Parameter(SessionPort, Prepared, 8),
        scheduled: Parameter(SessionPort, Prepared, 9),
        memory: Parameter(SessionPort, Prepared, 10),
        knowledge: Parameter(SessionPort, Prepared, 11),
    ) Return(SessionPort, Prepared) {
        if (stuck.fault) |fault| if (fault.at == .prepare) {
            stuck.fault = null;
            return error.InvalidRunInput;
        };
        const call = calls.begin(.prepare_run);
        defer calls.end(call, 0);
        return stuck.session.?.prepare_run_with_tools(context, input, image, delivery, mcp, video, audio, vision, office, scheduled, memory, knowledge);
    }
    fn exportCheckpoint(
        context: ?*anyopaque,
        limits: Parameter(SessionPort, "export_checkpoint", 1),
        sink: Parameter(SessionPort, "export_checkpoint", 2),
        last_run_id: u64,
        last_compact_id: u64,
        model: []const u8,
    ) Return(SessionPort, "export_checkpoint") {
        if (stuck.hold_export) {
            stuck.export_waiting.store(true, .release);
            stuck.export_goes.waitUncancelable(io);
        }
        const call = calls.begin(.export_checkpoint);
        defer calls.end(call, 0);
        return stuck.session.?.export_checkpoint(context, limits, sink, last_run_id, last_compact_id, model);
    }
    fn rewind(context: ?*anyopaque, position: u64, prepared: u64) Return(SessionPort, "rewind_to_user_message") {
        const outcome = try stuck.session.?.rewind_to_user_message(context, position, prepared);
        if (stuck.hold_after_rewind) |*held| held.rig.holdCopy(held.id) catch return error.RewindFailed;
        stuck.hold_after_rewind = null;
        const fault = stuck.fault orelse return outcome;
        if (fault.at == .prepare) return outcome;
        stuck.fault = null;
        return if (fault.begin()) outcome else error.RewindFailed;
    }
};

/// Something goes wrong with an edit, once. Everything but `prepare` does after
/// AgentCore has taken the conversation back.
const Fault = struct {
    at: At,
    rig: *Rig,
    task_id: u64,
    title: ?[]u8 = null,
    queue: ?@FieldType(@typeInfo(@FieldType(control_api.Runtime, "executor")).pointer.child, "queue") = null,
    failed: bool = false,

    const At = enum {
        /// The Run cannot be prepared.
        prepare,
        /// AgentCore's answer to the rewind is lost.
        answer,
        /// The history refuses what it is given.
        history,
        /// The history cannot be written just then, and the machine stops
        /// before it is.
        crash,
        /// Nobody can take the Run.
        queue,
        /// The execution process is gone.
        process,
    };

    /// False: the rewind is said to have failed.
    fn begin(self: *Fault) bool {
        const control = &self.rig.host.control;
        switch (self.at) {
            .prepare, .answer => return false,
            .history => {
                const task = self.rig.task(self.task_id);
                self.title = task.durable.title;
                task.durable.title = @constCast("\xff");
            },
            .crash => {
                self.rig.host.refusing.refuse_next = true;
                self.rig.copyStore("shared", "kept-shared") catch {
                    self.failed = true;
                };
            },
            .queue => {
                self.queue = control.executor.queue;
                control.executor.queue = &.{};
            },
            .process => execution_client.TestSupport.killCurrent(&self.rig.host.core.there),
        }
        return true;
    }

    fn end(self: *Fault) void {
        if (self.title) |title| self.rig.task(self.task_id).durable.title = title;
        self.title = null;
        if (self.queue) |queue| self.rig.host.control.executor.queue = queue;
        self.queue = null;
    }
};

/// AgentCore has confirmed the conversation, and the history does not know yet.
fn adopting(task: *const state.Task) bool {
    return task.sharing == .writer and task.sharing.writer == .syncing and task.sharing.writer.syncing.stage == .adopting;
}

/// Outlives every Rig: what an app that quits still asks goes through it.
var stuck: Stuck = .{};

const Rig = struct {
    /// What `Stopped.not_begun` keeps the app's one worker with.
    busy: Busy = .{},
    dir: std.Io.Dir,
    root: [:0]u8,
    home: [:0]u8,
    shared: []u8,
    /// What closes it to the tools.
    shared_patterns: [1][]const u8,
    /// Its name with a link on the way, when that is what the execution half
    /// is started with. For `across_link`.
    linked: ?struct { given: []const u8, closed: [2][]const u8 } = null,
    place_wait_ms: i64 = 10_000,
    /// `makeHeavy` made its shared copy.
    heavy: bool = false,
    provider: Provider,
    vault: Vault = .{},
    /// Whether a Task created now is to be shared.
    new_tasks_share: bool = true,
    /// Whether the window knows the shared directory, and whether the
    /// execution half was given it.
    window_knows: bool = true,
    /// What the window says it is, when that is not the one there was.
    window_root: ?[]const u8 = null,
    core_shares: bool = true,
    /// From how many bytes on the shared copy is too large to be gone on with,
    /// from the app's next start on.
    large_copy_bytes: u64 = 48 * 1024 * 1024,
    /// Whether a last message is read once nothing follows for a moment, as in
    /// the app, or at once. Set by `waitsToRead`.
    tail_waits: bool = false,
    /// What `readsNoneByItself` found.
    usual_quiet_ms: i64 = 0,
    usual_limit_ms: i64 = 0,
    max_runs: usize = 8,
    /// Whether the app has Skills, from its next start on.
    skills: bool = false,
    /// Whether the app takes files with a message, from its next start on.
    takes_files: bool = false,
    /// Who reviews what a Task asks permission for, from the app's next start on.
    reviewer: ?*Reviewer = null,
    /// A connector the app has, from its next start on. It outlives the Rig.
    connector: ?*Connector = null,
    /// Who makes pictures, sounds and films for the app, from its next start on.
    /// It outlives the Rig.
    studio: ?*Studio = null,
    /// Whether Office files can be read, from the app's next start on.
    reads_office: bool = false,
    /// Whether the app has a memory, from its next start on.
    remembers: bool = false,
    /// Whether AgentCore runs in a process of its own, as in the application,
    /// and all that is said to it crosses the link.
    across_link: bool = false,
    /// What starts that process, where it is not the program alone.
    started_by: ?[7][]const u8 = null,
    /// What went wrong by the app's own account, for a test that fails.
    trouble: Trouble = .{},
    /// While `slow`, the closing of a Session does not end before `close_goes`.
    slow: bool = false,
    close_goes: std.Io.Event = .unset,
    /// The app's time, for a test that has some pass at once. Null leaves the
    /// app without any.
    ahead_ms: ?u64 = null,
    /// After so many more looks at it, the time is this much further on.
    leap: ?struct { looks: u32, ms: u64 } = null,
    /// When the app asked to be woken, for what waits.
    wake_at: ?u64 = null,
    /// Whether it asked to be woken to read the history back.
    reads_back: bool = false,
    /// When the timer that has it read back runs out.
    reads_back_at: std.Io.Timestamp = .fromNanoseconds(0),
    /// The wakes that a pass has followed.
    passed: u32 = 0,
    host: Host = undefined,
    host_open: bool = false,

    /// Everything one launch of the app owns. A restart replaces all of it.
    const Host = struct {
        wakes: f.ControlWakes,
        core: union(enum) { here: *f.lifecycle.Runtime, there: execution_client.Owner },
        history: task_api.history.FileStore,
        configuration: f.config_file.testing.Directory,
        enablement: f.product_skill.enablement.FileStore,
        typed_history: f.TypedHistory,
        refusing: History,
        checkpoints: task_api.checkpoint_store.FileStore,
        attachments: control_api.AttachmentFileStore,
        automatic_root: control_api.AutomaticWorkspaceRoot,
        control: control_api.Runtime,
        connector: ?*Connector,
        /// What the memory is kept with, where there is one.
        remembers: bool,
        files: fs_engine.Engine,

        fn open(self: *Host, rig: *Rig) !void {
            self.wakes = .{};
            self.connector = rig.connector;
            self.remembers = rig.remembers;
            if (self.remembers) self.files.init(io);
            errdefer if (self.remembers) self.files.deinit();
            try self.startCore(rig);
            errdefer self.stopCore();
            const store = try std.fs.path.join(allocator, &.{ rig.root, "store" });
            defer allocator.free(store);
            self.history = try task_api.history.FileStore.init(io, store);
            errdefer self.history.deinit();
            const persisted = try self.history.loadAlloc(allocator);
            defer if (persisted) |bytes| allocator.free(bytes);
            self.typed_history = .{ .file_store = &self.history, .fixture_restore = persisted };
            errdefer self.typed_history.deinit();
            self.refusing = .{ .inner = self.typed_history.capability(), .main_thread = std.Thread.getCurrentId() };
            self.checkpoints = try task_api.checkpoint_store.FileStore.init(io, store);
            errdefer self.checkpoints.deinit();
            const attachments = try std.fs.path.join(allocator, &.{ rig.root, "attachments" });
            defer allocator.free(attachments);
            self.attachments = try .init(io, allocator, attachments);
            errdefer self.attachments.deinit();
            const automatic = try std.fs.path.join(allocator, &.{ rig.root, "automatic" });
            defer allocator.free(automatic);
            self.automatic_root = try control_api.AutomaticWorkspaceRoot.open(io, allocator, automatic);
            errdefer self.automatic_root.deinit();
            var configuration = f.productControlConfiguration();
            configuration.change_notifier = .{ .context = &self.wakes, .wake = f.ControlWakes.changed };
            configuration.directories.canonical_user_home = rig.home;
            configuration.directories.testing_automatic_workspace_root = &self.automatic_root;
            configuration.task_persistence = self.refusing.capability();
            configuration.checkpoint_store = .{ .file_store = &self.checkpoints };
            if (rig.takes_files) {
                configuration.attachment_store = &self.attachments;
                configuration.attachment_images = .{ .decode_fn = control_api.TestSupport.attachment_images.decode };
            }
            if (rig.reads_office) configuration.file_readers = .{
                .transport = .{ .perform_fn = notAsked },
                .decoder = .{ .decode_fn = control_api.TestSupport.attachment_images.decode },
                .open_file = output_file.openImageSource,
                .office_reader = office_reader.read,
            };
            if (rig.reviewer) |reviewer| configuration.completion_factory = .{ .context = reviewer, .create_fn = Reviewer.create };
            configuration.log_sink = rig.trouble.sink();
            configuration.history_readback_timer = .{ .context = rig, .enabled = true, .arm_after = readBackLater, .cancel = readBackNever };
            configuration.end_execution = .{ .end_fn = Stuck.end, .patience_ms = 300 };
            configuration.close_threads = .{ .context = rig, .start_fn = startClose };
            if (rig.ahead_ms != null) {
                configuration.run_clock = .{ .context = rig, .now_unix_ms_fn = nowUnixMs };
                configuration.unattended_wait_timer = .{ .context = rig, .enabled = true, .arm_at = wakeAt, .cancel = wakeNever };
            }
            self.configuration = .at(store);
            self.enablement = .{ .file = self.configuration.file(.skill_enablement) };
            if (rig.skills) configuration.skill_enablement = .{ .file_store = &self.enablement };
            configuration.shared_watch = .{ .root_context = rig, .root_fn = watchedRoot, .place_wait_ms = rig.place_wait_ms };
            var connection: ?Connector.Connection = if (self.connector) |connector| try connector.connect(self.port()) else null;
            errdefer if (connection) |*value| value.deinit();
            if (connection) |*value| configuration.mcp = value.startup();
            self.control = try control_api.Runtime.init(allocator, io, stuck.around(self.port()), .{
                .worker_count = 1,
                .queue_capacity = 4,
                .max_tasks = 4,
                .max_runs_per_task = rig.max_runs,
            }, configuration);
            // Control has it from here on.
            connection = null;
            errdefer self.control.deinit();
            self.control.skill.ports.executor = scans.around(self.control.skill.ports.executor);
            self.typed_history.fixture_restore = null;
            self.control.setSharingPort(.{ .context = rig, .new_task_root_fn = newTaskRoot, .directory_fn = directoryNow });
            if (!rig.tail_waits) {
                self.control.task_runtime.shared_tail_quiet_ms = 0;
                self.control.task_runtime.shared_tail_limit_ms = 0;
            }
            stuck.tail_waits = rig.tail_waits;
            if (rig.studio) |studio| studio.opens(&self.control);
            if (self.remembers) {
                const files = self.files.files(0);
                self.control.openMemory(files, files.ensureDir(io, rig.dir, "memory", null), self.configuration.file(.memory));
            }
            try self.control.startCustomProviders(f.models_ports.testing.files(self.configuration.path()), rig.vault.capability());
        }

        fn port(self: *Host) Stuck.RuntimePort {
            return switch (self.core) {
                .here => |runtime| runtime.runtimePort(),
                .there => |*owner| owner.runtimePort(),
            };
        }

        fn close(self: *Host) void {
            self.control.setSharingPort(null);
            self.control.stopCustomProviders();
            self.refusing.letGo();
            self.control.shutdownExecutor();
            self.control.deinit();
            if (self.remembers) self.files.deinit();
            self.automatic_root.deinit();
            self.attachments.deinit();
            self.checkpoints.deinit();
            self.typed_history.deinit();
            self.history.deinit();
            self.stopCore();
        }

        fn startCore(self: *Host, rig: *Rig) !void {
            const notifier: @FieldType(execution_client.Options, "wake") = .{ .context = &self.wakes, .notify_fn = f.ControlWakes.eventReady };
            if (rig.across_link) {
                self.core = .{ .there = undefined };
                return self.core.there.init(io, allocator, .{
                    .identity = .{ .version = "fixture-0", .core_manifest_sha256 = @splat('1'), .core_abi_revision = 28 },
                    .message_limits = .{ .event = 1 << 20, .request = 4 << 20, .response = 4 << 20, .ui_request = 1 << 16, .ui_response = 1 << 16 },
                    .queue_limits = .{ .data_bytes = 4 << 20 },
                    .spawn = .{ .explicit = if (rig.started_by) |*arguments| arguments else &.{ options.execution_path, "--with-runtime", "--canonical-core", "--large-messages" } },
                    .wake = notifier,
                    .data_root = rig.root,
                    .shared_sessions = .{ .context = rig, .settle_fn = sharedSessions },
                });
            }
            const state_directory = try std.fs.path.join(allocator, &.{ rig.root, "agentcore" });
            defer allocator.free(state_directory);
            const runtime = try f.lifecycle.Runtime.init(io, allocator, .{
                .max_sessions = 4,
                .state_dir = state_directory,
                .shared_sessions = .{ .directory = rig.shared, .writer_product = "metawork", .write_patterns = &rig.shared_patterns },
                .large_copy_bytes = rig.large_copy_bytes,
                .event_ready_notifier = notifier,
            });
            Folder.runtimeCreated();
            // AgentCore's settings are the process's, so what a Runtime without
            // the directory answers is had from the one that has it.
            runtime.shares_sessions = rig.core_shares;
            if (rig.heavy) WholeReads.watch(runtime);
            self.core = .{ .here = runtime };
        }

        /// No model looks at a picture here.
        fn notAsked(_: ?*anyopaque, _: f.lifecycle.CompletionHttpRequest, _: *const f.lifecycle.CompletionCancellation, _: []u8) f.lifecycle.CompletionTransportError!f.lifecycle.CompletionTransportResponse {
            return error.InvalidHttp;
        }

        fn stopCore(self: *Host) void {
            switch (self.core) {
                .here => |runtime| {
                    runtime.shutdown() catch unreachable;
                    runtime.deinit();
                    Folder.runtimeDestroyed();
                },
                .there => |*owner| owner.deinit(),
            }
            if (self.connector) |connector| connector.disconnected();
        }
    };

    const CloseWork = @typeInfo(@typeInfo(@FieldType(task_api.CloseThreads, "start_fn")).pointer.child).@"fn".params[1].type.?;

    fn startClose(context: ?*anyopaque, work: CloseWork) std.Thread.SpawnError!std.Thread {
        const self: *Rig = @ptrCast(@alignCast(context.?));
        return std.Thread.spawn(.{}, closeSession, .{ self, work, self.slow });
    }

    fn closeSession(self: *Rig, work: CloseWork, slow: bool) void {
        if (slow) self.close_goes.waitUncancelable(io);
        work.run();
    }

    fn nowUnixMs(context: ?*anyopaque) ?u64 {
        const self: *Rig = @ptrCast(@alignCast(context.?));
        if (self.leap) |*leap| if (leap.looks == 0) {
            self.ahead_ms.? += leap.ms;
            self.leap = null;
        } else {
            leap.looks -= 1;
        };
        return @as(u64, @intCast(std.Io.Timestamp.now(io, .real).toMilliseconds())) + self.ahead_ms.?;
    }

    fn wakeAt(context: ?*anyopaque, at: u64) bool {
        const self: *Rig = @ptrCast(@alignCast(context.?));
        self.wake_at = at;
        return true;
    }

    fn readBackLater(context: ?*anyopaque, delay_ms: u64) bool {
        const self: *Rig = @ptrCast(@alignCast(context.?));
        self.reads_back_at = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(@intCast(delay_ms)));
        self.reads_back = true;
        return true;
    }

    fn readsBackBy(self: *const Rig, now: std.Io.Timestamp) bool {
        return self.reads_back and self.reads_back_at.durationTo(now).toNanoseconds() >= 0;
    }

    fn readBackNever(context: ?*anyopaque) void {
        const self: *Rig = @ptrCast(@alignCast(context.?));
        self.reads_back = false;
    }

    fn wakeNever(context: ?*anyopaque) void {
        const self: *Rig = @ptrCast(@alignCast(context.?));
        self.wake_at = null;
    }

    fn sharedSessions(context: *anyopaque) ?execution_host.SharedSessions {
        const self: *Rig = @ptrCast(@alignCast(context));
        if (self.linked) |*linked| return .{ .given = linked.given, .closed = &linked.closed };
        return .{ .given = self.shared, .closed = &self.shared_patterns };
    }

    fn newTaskRoot(context: *anyopaque) ?[]const u8 {
        const self: *Rig = @ptrCast(@alignCast(context));
        return if (self.new_tasks_share) self.window_root orelse self.shared else null;
    }

    fn directoryNow(context: *anyopaque) control_api.SharedDirectory {
        const self: *Rig = @ptrCast(@alignCast(context));
        return .{ .named = self.shared, .real = self.shared };
    }

    fn watchedRoot(context: ?*anyopaque) ?[]const u8 {
        const self: *Rig = @ptrCast(@alignCast(context.?));
        return if (self.window_knows) self.window_root orelse self.shared else null;
    }

    fn init(self: *Rig) !void {
        return self.initWith(false);
    }

    fn initWith(self: *Rig, across_link: bool) !void {
        self.* = .{ .across_link = across_link, .dir = try Folder.take(), .root = undefined, .home = undefined, .shared = undefined, .shared_patterns = undefined, .provider = undefined };
        errdefer Folder.give();
        for ([_][]const u8{ "home", "workspace", "automatic", "store", "agentcore", "shared" }) |name| try self.dir.createDirPath(io, name);
        self.root = try self.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(self.root);
        self.home = try self.dir.realPathFileAlloc(io, "home", allocator);
        errdefer allocator.free(self.home);
        self.shared = try std.fs.path.join(allocator, &.{ self.root, "shared" });
        errdefer allocator.free(self.shared);
        const pattern = try std.mem.concat(allocator, u8, &.{ self.shared, "/**" });
        errdefer allocator.free(pattern);
        std.mem.replaceScalar(u8, pattern, '\\', '/');
        self.shared_patterns = .{pattern};
        self.provider = try .start();
        errdefer self.provider.deinit();
        try self.open();
        errdefer self.close();
        try configureProvider(&self.host.control, self.provider.endpoint);
    }

    fn open(self: *Rig) !void {
        try self.host.open(self);
        self.host_open = true;
    }

    fn close(self: *Rig) void {
        self.close_goes.set(io);
        self.busy.goes.set(io);
        if (self.host_open) self.host.close();
        self.host_open = false;
    }

    fn deinit(self: *Rig) void {
        self.close();
        self.provider.deinit();
        allocator.free(self.shared_patterns[0]);
        allocator.free(self.shared);
        allocator.free(self.home);
        allocator.free(self.root);
        Folder.give();
    }

    /// Settings' reason why new Tasks are not shared, as the snapshot has it.
    fn expectNotShared(self: *Rig, reason: ?[]const u8) !void {
        var storage: [256 * 1024]u8 = undefined;
        const snapshot = try self.host.control.writeAggregateFixture(&storage);
        const wanted = reason orelse return std.testing.expect(std.mem.indexOf(u8, snapshot, "newTasksNotShared") == null);
        var buffer: [128]u8 = undefined;
        const field = try std.fmt.bufPrint(&buffer, "\"newTasksNotShared\":{{\"reason\":\"{s}\",\"path\":\"", .{wanted});
        if (std.mem.indexOf(u8, snapshot, field) == null) return error.NotSaid;
    }

    /// Passes until the Task's first turn has ended, whatever becomes of its
    /// checkpoint.
    fn untilAnswered(self: *Rig, task_id: u64) !void {
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) : (try self.passSince(began, task_id, "the turn to end")) {
            for (self.task(task_id).input_submissions.items) |*submission| if (submission.state == .failed) {
                std.debug.print("the message was given back: {?t}, last restore {?t}\n", .{ submission.reason, self.task(task_id).runtime.last_restore_failure });
                return error.MessageNotSent;
            };
            const run_id = latestRun(self.task(task_id));
            if (run_id == 0) continue;
            const facts = state.productTerminalFacts(self.runOf(task_id, run_id)) orelse continue;
            return std.testing.expectEqual(task_api.RunOutcome.completed, facts.outcome);
        }
    }

    /// The Task shares nothing: its view says so, and the log does, once.
    fn expectNotSharedTold(self: *Rig, task_id: u64) !void {
        errdefer self.trouble.print();
        try std.testing.expectEqual(.none, std.meta.activeTag(self.task(task_id).durable.shared));
        const storage = try allocator.alloc(u8, 2 * 1024 * 1024);
        defer allocator.free(storage);
        const view = try self.host.control.writeViewFixture(storage, .{ .task_id = task_id });
        try std.testing.expect(std.mem.indexOf(u8, view, "\"sharingEnded\":true") != null);
        self.trouble.mutex.lockUncancelable(io);
        defer self.trouble.mutex.unlock(io);
        try std.testing.expectEqual(1, std.mem.count(u8, self.trouble.text[0..self.trouble.len], "\"kind\":\"not_shared\""));
    }

    fn restart(self: *Rig) !void {
        self.close();
        try self.open();
    }

    fn create(self: *Rig) !u64 {
        return self.createIn(.full_access);
    }

    fn createIn(self: *Rig, mode: control_api.ApprovalMode) !u64 {
        const workspace = try std.fs.path.join(allocator, &.{ self.root, "workspace" });
        defer allocator.free(workspace);
        return self.host.control.createTask(.{
            .workspace_root = workspace,
            .trust = .explicitly_trusted,
            .approval_mode = mode,
        }, try control_api.TestSupport.fixtureModelSelection(&self.host.control));
    }

    /// One in the Workspace of `other`. That is known, so the next write is the
    /// one with the new Task.
    fn createBeside(self: *Rig, other: u64) !u64 {
        const facts = &self.task(other).durable;
        return self.host.control.createTaskInWorkspace(facts.workspace_id, facts.workspace_epoch, try control_api.TestSupport.fixtureModelSelection(&self.host.control), null, null, .{ .interactive = .full_access });
    }

    /// Something has changed, and is being written in the background, which does
    /// not come to its end.
    fn holdHistory(self: *Rig, task_id: u64) !void {
        self.host.refusing.hold.store(true, .release);
        self.host.control.history_writer.noteDurableChange();
        const began = std.Io.Timestamp.now(io, .awake);
        while (!self.host.refusing.held.load(.acquire)) try self.passSince(began, task_id, "the history to be written");
    }

    fn task(self: *Rig, task_id: u64) *state.Task {
        return self.host.control.testTask(task_id).?;
    }

    fn binding(self: *Rig, task_id: u64) ?*shared_session.Binding {
        return self.task(task_id).durable.shared.binding();
    }

    /// Sends one turn and waits until its Run, its checkpoint and what both
    /// said of the shared copy are in the history.
    fn say(self: *Rig, task_id: u64, text: []const u8) !void {
        const before = latestRun(self.task(task_id));
        var operation: [48]u8 = undefined;
        const operation_id = try std.fmt.bufPrint(&operation, "send-{d}-{x}", .{ task_id, std.hash.Wyhash.hash(0, text) });
        const asked: std.Io.Timestamp = .now(io, .awake);
        const sent = try self.host.control.sendInput(operation_id, task_id, .{ .text = text });
        try std.testing.expectEqual(.accepted, sent.outcome);
        var progress: Progress = .start(asked, operation_id, before);
        const patience: Patience = if (self.heavy) .heavy else .{};
        while (true) : (try self.nextPass()) {
            try self.host.control.drainAgentEvents();
            self.host.control.syncLifecycle();
            progress.note(self, task_id);
            const current = self.task(task_id);
            for (current.input_submissions.items) |*submission| if (submission.state == .failed and std.mem.eql(u8, submission.submission.operationId(), operation_id)) {
                std.debug.print("the message was given back: {?t}, last restore {?t}; the conversation: {any}\n", .{ submission.reason, current.runtime.last_restore_failure, current.sharing });
                return error.MessageNotSent;
            };
            var pace = calls.pace(.now(io, .awake));
            // Something may have been made in time and be about to be noted.
            if (patience.over(pace) == .no_progress) {
                try io.sleep(.fromMilliseconds(100), .awake);
                pace = calls.pace(.now(io, .awake));
            }
            if (patience.over(pace)) |over| {
                switch (over) {
                    .no_progress => std.debug.print("no progress for {d} ms, the last of it at {d} ms; ", .{ pace.longest_still_ms, pace.moved_on_ms }),
                    .limit_in_all => std.debug.print("the limit of {d} ms in all is over, the last progress was at {d} ms; ", .{ patience.in_all_ms, pace.moved_on_ms }),
                }
                std.debug.print("the turn did not end: operation {any}, last restore {?t}; the conversation: {any}\n", .{ current.runtime.active_operation, current.runtime.last_restore_failure, current.sharing });
                progress.tell(self, task_id);
                return error.TurnNotSettled;
            }
            const run_id = latestRun(current);
            if (run_id == before) continue;
            const run = state.findRun(current.durable.runs, run_id).?;
            const facts = state.productTerminalFacts(run) orelse continue;
            // Without a checkpoint of it a Run stays pending.
            const checkpointed = run.coverage != .pending or run.checkpoint.state.load(.acquire) == .settled;
            if (!run.event_stream_finalized or !checkpointed or current.runtime.active_operation != .none or current.runtime.worker_leases.hasLive()) continue;
            if (reads(current)) continue;
            progress.tellIfSlow();
            return std.testing.expectEqual(task_api.RunOutcome.completed, facts.outcome);
        }
    }

    /// Whether the last message of what a turn left in the shared copy is still
    /// to be read, or waits for a title that is written first. Nothing in the
    /// app waits for that; a test that goes on from what is confirmed does. Not
    /// where the test itself keeps the one or the other from ending.
    fn reads(current: *const state.Task) bool {
        const titled = if (current.shared_progress.asking) |asking| asking.change == .rename else false;
        if (stuck.last_waiting.load(.acquire) or (titled and stuck.title_waiting.load(.acquire))) return false;
        // Of a copy that is about to be left nothing is read any more.
        const left = current.large_copy != null or current.leaves_large_copy;
        return titled or (current.shared_tail != null and !stuck.tail_waits and !left) or current.shared_tail_reading;
    }

    /// From now on a last message is read when the app would.
    fn waitsToRead(self: *Rig) !void {
        self.tail_waits = true;
        try self.restart();
    }

    /// Longer than any case takes, however slow the machine is.
    const long_ms = 10 * std.time.ms_per_min;

    /// No last message is read because a moment has gone by without another one,
    /// before `readsAsUsual`. For a case that is about what is not read yet.
    fn readsNoneByItself(self: *Rig) void {
        const tasks = &self.host.control.task_runtime;
        self.usual_quiet_ms = tasks.shared_tail_quiet_ms;
        self.usual_limit_ms = tasks.shared_tail_limit_ms;
        tasks.shared_tail_quiet_ms = long_ms;
        tasks.shared_tail_limit_ms = long_ms;
    }

    fn readsAsUsual(self: *Rig) void {
        const tasks = &self.host.control.task_runtime;
        tasks.shared_tail_quiet_ms = self.usual_quiet_ms;
        tasks.shared_tail_limit_ms = self.usual_limit_ms;
    }

    /// Passes until what was read of the Task's shared copy is taken in.
    fn untilRead(self: *Rig, task_id: u64) !void {
        const began = std.Io.Timestamp.now(io, .awake);
        while (self.task(task_id).shared_tail != null or self.task(task_id).shared_tail_reading) try self.passSince(began, task_id, "the last message to be read");
    }

    /// The same for a turn that first writes `name` beside the workspace, for
    /// which the Task asks permission.
    fn sayAndWrite(self: *Rig, task_id: u64, text: []const u8, name: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, name });
        defer allocator.free(path);
        try self.provider.write(path);
        try self.say(task_id, text);
        // It was allowed, and so it was done.
        try self.dir.access(io, name, .{});
    }

    /// Sends another message in place of the one of `run_id`, and waits for its
    /// turn. The Run it has.
    fn edit(self: *Rig, task_id: u64, run_id: u64, text: []const u8) !u64 {
        const before = latestRun(self.task(task_id));
        var operation: [48]u8 = undefined;
        const operation_id = try std.fmt.bufPrint(&operation, "edit-{d}", .{before});
        try std.testing.expectEqual(.accepted, (try self.host.control.editTaskInput(operation_id, task_id, run_id, .{ .text = text })).outcome);
        if (!try self.settled(task_id, operation_id, before)) return error.MessageNotSent;
        const edited = latestRun(self.task(task_id));
        try std.testing.expectEqual(edited, self.runOf(task_id, run_id).superseded_by_run_id);
        try self.expectAnswered(task_id, edited, text);
        return edited;
    }

    /// The Run has ended as it should: the user sees its message and the answer
    /// last, and so does whoever reads the shared copy, unless that could not be
    /// written.
    fn expectAnswered(self: *Rig, task_id: u64, run_id: u64, text: []const u8) !void {
        errdefer self.tellWhere(task_id, "the turn is not there as it should be");
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const run = self.runOf(task_id, run_id);
        const facts = state.productTerminalFacts(run) orelse return error.NotEnded;
        try std.testing.expectEqual(.completed, facts.phase);
        try std.testing.expectEqual(.completed, facts.outcome);

        const view = try self.host.control.writeViewFixture(try arena.alloc(u8, 2 * 1024 * 1024), .{ .task_id = task_id });
        const page = (try std.json.parseFromSliceLeaky(std.json.Value, arena, view, .{})).object.get("taskPage").?.object;
        const runs = page.get("task").?.object.get("runs").?.array.items;
        if (runs.len == 0) return error.NothingOnScreen;
        const shown = runs[runs.len - 1].object;
        try std.testing.expectEqual(run_id, try std.fmt.parseInt(u64, shown.get("id").?.string, 10));
        const words = try std.json.Stringify.valueAlloc(arena, .{ .input = shown.get("input").?, .output = shown.get("output").? }, .{});
        errdefer std.debug.print("on screen: {s}\n", .{words});
        try std.testing.expect(std.mem.indexOf(u8, words, text) != null and std.mem.indexOf(u8, words, "Answered.") != null);

        if (self.binding(task_id) == null) return;
        if (run.shared_copy != .saved) return std.testing.expectEqual(.unsaved, run.shared_copy);
        const all = try self.readCopy(arena, task_id, 0);
        const last = try self.readCopy(arena, task_id, all.total -| 2);
        try std.testing.expectEqual(2, last.messages.len);
        try std.testing.expect(last.messages[0].role == .user and last.messages[1].role == .assistant);
        for (last.messages, [_][]const u8{ text, "Answered." }) |message, expected| {
            for (message.parts) |part| {
                if (part == .text and std.mem.indexOf(u8, part.text, expected) != null) break;
            } else return error.NotInTheSharedCopy;
        }
    }

    fn readCopy(self: *Rig, arena: std.mem.Allocator, task_id: u64, offset: u64) !@FieldType(@typeInfo(@typeInfo(@TypeOf(Stuck.RuntimePort.readShared)).@"fn".return_type.?).error_union.payload, "page") {
        return switch (try self.host.control.agent_runtime.readShared(arena, .{
            .workspace = self.task(task_id).durable.workspace_root,
            .session_id = &self.binding(task_id).?.session_id,
            .offset = offset,
            .limit = 2,
        })) {
            .page => |page| page,
            .missing => error.SessionMissing,
            .unreadable => error.SessionUnreadable,
        };
    }

    /// How far the latest Run and the conversation have come, for a test that
    /// waits in vain.
    fn tellWhere(self: *Rig, task_id: u64, what: []const u8) void {
        const current = self.task(task_id);
        const print = std.debug.print;
        print("{s}: operation {any}, last restore {?t}; the conversation: {any}\n", .{ what, current.runtime.active_operation, current.runtime.last_restore_failure, current.sharing });
        for (current.input_submissions.items) |*submission|
            print("message {s}: {t}, {?t}\n", .{ submission.submission.operationId(), submission.state, submission.reason });
        if (state.findRun(current.durable.runs, latestRun(current))) |run| {
            print("Run {d}: phase {t}, outcome {?t}, handed over {t}, coverage {t}, checkpoint {t}, shared copy {t}\n", .{
                run.id,                                                               state.runPhase(run),
                if (state.productTerminalFacts(run)) |facts| facts.outcome else null, run.agent_handoff.load(.acquire),
                run.coverage,                                                         run.checkpoint.state.load(.acquire),
                run.shared_copy,
            });
            print("events: {d} waiting, all taken in {}, {d} activities, {d} bytes answered\n", .{ self.host.control.agent_runtime.pendingEventCount(current.runtime.routeId()), run.event_stream_finalized, run.next_activity_order - 1, run.assistant.committed_len });
        }
        print("last checkpoint: {t}\n", .{current.durable.checkpoint_attempt});
        if (self.binding(task_id)) |bound| {
            if (bound.own) |own| print("the history: {s}, {d} messages\n", .{ own.content_id, own.count }) else print("the history: nothing confirmed\n", .{});
            var arena_state: std.heap.ArenaAllocator = .init(allocator);
            defer arena_state.deinit();
            if (self.readCopy(arena_state.allocator(), task_id, 0)) |page|
                print("the shared copy: {s}, {d} messages\n", .{ page.content_id, page.total })
            else |err|
                print("the shared copy: {t}\n", .{err});
        }
        self.trouble.print();
    }

    /// How large the shared copy is, and whether that changes. Only for a test
    /// that fails: it looks at the file AgentCore may be about to replace.
    fn tellCopy(self: *Rig, task_id: u64) void {
        const bound = self.binding(task_id) orelse return std.debug.print("the shared copy: none\n", .{});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const directory = self.sessionDirectory(arena, &bound.session_id) catch |err| return std.debug.print("the shared copy: {t}\n", .{err});
        const path = std.fs.path.join(arena, &.{ directory, "transcript.jsonl" }) catch return;
        for (0..2) |again| {
            if (again != 0) io.sleep(.fromMilliseconds(1_000), .awake) catch return;
            const now = self.dir.statFile(io, path, .{}) catch |err| return std.debug.print("the shared copy: {t}\n", .{err});
            std.debug.print("the shared copy{s}: {d} bytes, changed {d} ms ago\n", .{ if (again == 0) "" else " a second later", now.size, now.mtime.durationTo(.now(io, .real)).toMilliseconds() });
        }
    }

    fn runOf(self: *Rig, task_id: u64, run_id: u64) *state.RunRecord {
        return state.findRun(self.task(task_id).durable.runs, run_id).?;
    }

    /// Changes the Task to a model `too_long` does not fit.
    fn chooseNarrowModel(self: *Rig, task_id: u64) !void {
        const control = &self.host.control;
        try addModel(control, 0, .{ .id = narrow_model, .metadata = .{ .max_input_tokens = 60_000, .max_output_tokens = 4_096 } });
        const provider = control.modelsView().custom_providers[0];
        _ = try self.chooseModel(task_id, .{ .source_id = provider.id, .model_id = narrow_model }, provider.source_generation, provider.catalog_generation);
    }

    /// Chooses as the user does, whatever is being read or written just then:
    /// once is enough. Whether the choice had to wait.
    fn chooseModel(self: *Rig, task_id: u64, target: f.models_contract.ModelRef, source_generation: u64, catalog_generation: u64) !bool {
        const control = &self.host.control;
        const intent = self.task(task_id).durable.model_intent;
        const ticket = switch (try control.chooseTaskModel(task_id, .{ .model = .{
            .expected_selection_revision = if (intent) |value| value.revision else 0,
            .target = target,
            .expected_source_generation = source_generation,
            .expected_catalog_generation = catalog_generation,
        } })) {
            .done => return false,
            .waiting => |ticket| ticket,
        };
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) : (try self.passSince(began, task_id, "the model to be changed")) {
            const answer = control.takeModelChoiceAnswer() orelse continue;
            try std.testing.expectEqual(ticket, answer.ticket);
            _ = try answer.result;
            return true;
        }
    }

    /// The Run that follows `before`, once it failed and nothing works any more.
    fn failedRun(self: *Rig, task_id: u64, before: u64) !u64 {
        const began = std.Io.Timestamp.now(io, .awake);
        while (began.durationTo(.now(io, .awake)).toMilliseconds() < 30_000) : (try self.nextPass()) {
            try self.host.control.drainAgentEvents();
            self.host.control.syncLifecycle();
            const current = self.task(task_id);
            const run_id = latestRun(current);
            if (run_id == before) continue;
            const run = self.runOf(task_id, run_id);
            const facts = state.productTerminalFacts(run) orelse continue;
            const checkpointed = run.coverage != .pending or run.checkpoint.state.load(.acquire) == .settled;
            if (!run.event_stream_finalized or !checkpointed or current.runtime.active_operation != .none or current.runtime.worker_leases.hasLive()) continue;
            try std.testing.expectEqual(task_api.RunOutcome.failed, facts.outcome);
            return run_id;
        }
        self.tellWhere(task_id, "the turn did not end");
        return error.TurnNotSettled;
    }

    /// Sends one turn that is to fail. The Run it had.
    fn sayAndFail(self: *Rig, task_id: u64, operation_id: []const u8, text: []const u8) !u64 {
        const before = latestRun(self.task(task_id));
        try std.testing.expectEqual(.accepted, (try self.host.control.sendInput(operation_id, task_id, .{ .text = text })).outcome);
        return self.failedRun(task_id, before);
    }

    /// The same of one AgentCore takes nothing of in.
    fn sayTooLong(self: *Rig, task_id: u64, operation_id: []const u8, text: []const u8) !u64 {
        const run_id = try self.sayAndFail(task_id, operation_id, text);
        try self.expectNotTakenIn(task_id, run_id);
        return run_id;
    }

    /// It is no turn, and cannot be edited where it is.
    fn expectNotTakenIn(self: *Rig, task_id: u64, run_id: u64) !void {
        errdefer self.tellWhere(task_id, "the message was to be left out");
        const current = self.task(task_id);
        const run = self.runOf(task_id, run_id);
        try std.testing.expect(!policy.turnTakenIn(run));
        try std.testing.expectEqual(.excluded, run.coverage);
        try std.testing.expect(run.shared_copy != .saved);
        try std.testing.expectEqual(policy.EditablePosition{ .unavailable = .not_in_conversation }, policy.editablePosition(current, run));
        // It was never known, so it is not said to be forgotten.
        try std.testing.expect(!policy.turnForgotten(current, run));
    }

    /// What a view says of a Run whose message AgentCore did not take in.
    fn expectRefusedShown(self: *Rig, task_id: u64, run_id: u64, expected: ?[]const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const view = try self.host.control.writeViewFixture(try arena.alloc(u8, 4 * 1024 * 1024), .{ .task_id = task_id });
        const page = (try std.json.parseFromSliceLeaky(std.json.Value, arena, view, .{})).object.get("taskPage").?.object;
        for (page.get("task").?.object.get("runs").?.array.items) |run| {
            if (try std.fmt.parseInt(u64, run.object.get("id").?.string, 10) != run_id) continue;
            const refused = run.object.get("refusedInput") orelse return std.testing.expectEqual(expected, null);
            const shown = try std.json.Stringify.valueAlloc(arena, refused, .{});
            return std.testing.expectEqualStrings(expected orelse return error.SaidToBeRefused, shown);
        }
        return error.NotOnScreen;
    }

    /// Sends one turn that cannot take place, and waits until it is given back:
    /// it must be, with a reason, and no Run may have begun.
    fn sayInVain(self: *Rig, task_id: u64, text: []const u8) !Shown {
        try std.testing.expectEqual(.shared_conversation_unavailable, try self.sayRefused(task_id, text));
        return self.task(task_id).shared_shown orelse error.NothingShown;
    }

    /// Sends a message that starts no Run and comes back. Why.
    fn sayRefused(self: *Rig, task_id: u64, text: []const u8) !state.SendInputReason {
        const before = latestRun(self.task(task_id));
        var operation: [48]u8 = undefined;
        const operation_id = try std.fmt.bufPrint(&operation, "send-{d}-{x}", .{ task_id, std.hash.Wyhash.hash(0, text) });
        const sent = try self.host.control.sendInput(operation_id, task_id, .{ .text = text });
        try std.testing.expectEqual(.accepted, sent.outcome);
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) : (try self.nextPass()) {
            try self.host.control.drainAgentEvents();
            self.host.control.syncLifecycle();
            const current = self.task(task_id);
            try std.testing.expectEqual(before, latestRun(current));
            for (current.input_submissions.items) |*submission| if (submission.state == .failed and std.mem.eql(u8, submission.submission.operationId(), operation_id)) {
                try std.testing.expectEqualStrings(text, submission.input.text.value);
                return submission.reason.?;
            };
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) {
                std.debug.print("the message is still waiting: operation {any}; the conversation: {any}\n", .{ current.runtime.active_operation, current.sharing });
                return error.MessageStillWaiting;
            }
        }
    }

    /// Waits for what makes the app look again: a wake, the timer that has the
    /// history read back, or a second later the one that runs while a shared Task
    /// is open.
    fn nextPass(self: *Rig) !void {
        const count = &self.host.wakes.count;
        const seen = self.passed;
        for (0..200) |_| {
            // First of all: wakes that follow one another do not put it off.
            if (self.readsBackBy(.now(io, .awake))) {
                self.reads_back = false;
                return self.host.control.onHistoryReadbackTimer();
            }
            self.passed = count.load(.seq_cst);
            if (self.passed != seen) return;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        // As the application's own timer does, a second after it was asked for.
        self.host.control.onSharedWatchTimer();
    }

    /// Sends a message into the Run under way, which AgentCore accepts and takes
    /// in once it comes to it.
    fn insert(self: *Rig, task_id: u64, operation_id: []const u8, text: []const u8) !void {
        const control = &self.host.control;
        const run_id = self.task(task_id).runtime.active_operation.run;
        try std.testing.expectEqual(.accepted, (try control.sendInput(operation_id, task_id, .{ .text = text })).outcome);
        try std.testing.expect(control.insertTaskInput(task_id, operation_id) == .accepted);
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) : (try self.passSince(began, task_id, "the message to join the Run under way")) {
            for (self.runOf(task_id, run_id).additional_inputs) |*entry| if (entry.*) |*record| {
                if (record.sequence != null and std.mem.eql(u8, record.text, text)) return;
            };
        }
    }

    /// The user has the turn of `run_id` stopped, for a message that waits or
    /// for none, and it ends as stopped.
    fn stopFor(self: *Rig, task_id: u64, run_id: u64, message: ?[]const u8) !void {
        if (message) |operation_id|
            try std.testing.expect(try self.host.control.interruptWithTaskInput(task_id, run_id, operation_id) == .accepted)
        else
            try self.host.control.stopTask(task_id);
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) : (try self.passSince(began, task_id, "the turn to stop")) {
            const facts = state.productTerminalFacts(self.runOf(task_id, run_id)) orelse continue;
            try std.testing.expectEqual(.cancelled, facts.outcome);
            return std.testing.expectEqual(.user_cancel, facts.cause.?);
        }
    }

    /// Passes until the turn `text`, the last one there is to be, was answered
    /// and is counted as far as it can be. The Run it had.
    fn untilTurn(self: *Rig, task_id: u64, text: []const u8) !u64 {
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) : (try self.passSince(began, task_id, text)) {
            const current = self.task(task_id);
            const run_id = self.runSaying(task_id, text) orelse continue;
            const run = self.runOf(task_id, run_id);
            const facts = state.productTerminalFacts(run) orelse continue;
            // As in `say`: without a checkpoint of it a Run stays pending.
            const checkpointed = run.coverage != .pending or run.checkpoint.state.load(.acquire) == .settled;
            if (!run.event_stream_finalized or !checkpointed or current.runtime.active_operation != .none or current.runtime.worker_leases.hasLive()) continue;
            if (reads(current)) continue;
            try std.testing.expectEqual(run_id, latestRun(current));
            try std.testing.expectEqual(task_api.RunOutcome.completed, facts.outcome);
            return run_id;
        }
    }

    /// The Run whose message is `text`.
    fn runSaying(self: *Rig, task_id: u64, text: []const u8) ?u64 {
        for (self.task(task_id).durable.runs) |*entry| if (entry.*) |*run| {
            if (run.input == .text and std.mem.eql(u8, run.input.text.value, text)) return run.id;
        };
        return null;
    }

    /// The shared copy is these messages and no others, each as whoever opens
    /// it reads it: `>` and what a person said, or `<` and what was answered.
    /// Of what a step was called with or gave there is only who it was from.
    fn expectCopy(self: *Rig, task_id: u64, expected: []const []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        var at: usize = 0;
        while (at < expected.len) {
            const page = try self.readCopy(arena_state.allocator(), task_id, at);
            try std.testing.expectEqual(expected.len, page.total);
            if (page.messages.len == 0) return error.NotInTheSharedCopy;
            for (page.messages) |message| {
                const wanted = expected[at];
                errdefer std.debug.print("message {d} is not {s}\n", .{ at, wanted });
                try std.testing.expect(if (wanted[0] == '>') message.role == .user else message.role == .assistant);
                var there = wanted.len == 1;
                for (message.parts) |part| {
                    if (part == .text and std.mem.indexOf(u8, part.text, wanted[1..]) != null) there = true;
                }
                try std.testing.expect(there);
                at += 1;
            }
        }
    }

    /// The app is closed, MetaCodes goes on in the conversation by one turn,
    /// and the app starts again.
    fn goOnElsewhere(self: *Rig, id: *const [24]u8, text: []const u8) !void {
        self.close();
        const written = self.writeElsewhere(id, text);
        try self.open();
        return written;
    }

    fn writeElsewhere(self: *Rig, id: *const [24]u8, text: []const u8) !void {
        const workspace = try std.fs.path.join(allocator, &.{ self.root, "workspace" });
        defer allocator.free(workspace);
        var metacodes: shared_peer.Peer = try .start(options.peer_path, self.root, workspace, self.provider.endpoint);
        defer metacodes.deinit();
        try self.openElsewhere(&metacodes, id);
        try metacodes.run(1, text);
        try metacodes.close();
        // Everything it wrote is on disk once it has ended.
        try metacodes.finish();
    }

    /// The other application opens the conversation. When it cannot, what
    /// AgentCore says about it and what lies in the session's directory.
    fn openElsewhere(self: *Rig, metacodes: *shared_peer.Peer, id: *const [24]u8) !void {
        const status = try metacodes.open(id, .transcript, false);
        if (status == wire.STATUS_OK) return;
        metacodes.refused.print();
        self.printSessionFiles(id);
        return std.testing.expectEqual(wire.STATUS_OK, status);
    }

    /// Names, sizes and ages only, and who made a lock that is there.
    fn printSessionFiles(self: *Rig, id: *const [24]u8) void {
        self.listSessionFiles(id) catch |err| std.debug.print("the session's directory cannot be listed: {t}\n", .{err});
    }

    fn listSessionFiles(self: *Rig, id: *const [24]u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var directory = try self.dir.openDir(io, try self.sessionDirectory(arena, id), .{ .iterate = true });
        defer directory.close(io);
        var entries = directory.iterate();
        while (try entries.next(io)) |entry| {
            const stat = directory.statFile(io, entry.name, .{}) catch |err| {
                std.debug.print("  {s}: {t}\n", .{ entry.name, err });
                continue;
            };
            std.debug.print("  {s}: {d} bytes, {d} ms old\n", .{ entry.name, stat.size, @divFloor(std.Io.Timestamp.now(io, .real).nanoseconds - stat.mtime.nanoseconds, std.time.ns_per_ms) });
            if (!std.mem.eql(u8, entry.name, "transcript.jsonl.lock")) continue;
            const lock = directory.readFileAlloc(io, entry.name, arena, .limited(64)) catch |err| {
                std.debug.print("    unreadable: {t}\n", .{err});
                continue;
            };
            std.debug.print("    process and time: {s}; this process is {d}\n", .{ lock, processId() });
        }
    }

    /// MetaCodes, running. The caller's.
    fn startElsewhere(self: *Rig) !shared_peer.Peer {
        const workspace = try std.fs.path.join(allocator, &.{ self.root, "workspace" });
        defer allocator.free(workspace);
        return .start(options.peer_path, self.root, workspace, self.provider.endpoint);
    }

    /// One pass of an app whose timers have just fired.
    fn pass(self: *Rig) !void {
        const control = &self.host.control;
        control.onSharedSessionTimer();
        control.onSharedWatchTimer();
        if (self.reads_back) {
            self.reads_back = false;
            control.onHistoryReadbackTimer();
        }
        try control.drainAgentEvents();
        control.syncLifecycle();
        try io.sleep(.fromMilliseconds(10), .awake);
    }

    /// One pass more for something that began to be waited for at `began`.
    fn passSince(self: *Rig, began: std.Io.Timestamp, task_id: u64, what: []const u8) !void {
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) {
            const current = self.task(task_id);
            const entry = self.host.control.shared_watch.entries.getPtr(task_id);
            std.debug.print("still waiting for {s}: a look under way {any}, asked to change the copy {any}; last look: {any}; the conversation: {any}\n", .{ what, if (entry) |value| value.looking else null, current.shared_progress.asking, stuck.lastLook(), current.sharing });
            calls.tell(began);
            return error.WaitedTooLong;
        }
        try self.pass();
    }

    /// One pass of an app none of whose timers fires.
    fn passWithoutTimers(self: *Rig) !void {
        try self.host.control.drainAgentEvents();
        self.host.control.syncLifecycle();
        try io.sleep(.fromMilliseconds(5), .awake);
    }

    /// Looks at rows of the list, none of them on screen, all in one go.
    fn lookAtRows(self: *Rig, rows: []const u64) !void {
        const control = &self.host.control;
        try control.watchShared(null, rows);
        for (rows) |row| if (control.shared_watch.entries.getPtr(row)) |entry| {
            entry.looked_at = null;
        };
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) : (try self.passWithoutTimers()) {
            control.onSharedWatchTimer();
            for (rows) |row| {
                const entry = control.shared_watch.entries.getPtr(row) orelse break;
                if (entry.looking or entry.looked_at == null) break;
            } else return;
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NeverLooked;
        }
    }

    /// A look has read the shared copy, and what it found is not here yet.
    fn holdLook(self: *Rig, task_id: u64) !void {
        _ = try self.look(task_id);
        stuck.look_waiting.store(false, .release);
        stuck.hold_look.store(true, .release);
        try std.testing.expect(self.host.control.actOnShared(task_id, .retry));
        const began = std.Io.Timestamp.now(io, .awake);
        while (!stuck.look_waiting.load(.acquire)) try self.passSince(began, task_id, "a look to read the shared copy");
        stuck.hold_look.store(false, .release);
    }

    /// Now it is; and so is the look that follows it.
    fn letLookGo(self: *Rig, task_id: u64, check: *const fn (*const state.Task) anyerror!void) !void {
        stuck.look_goes.set(io);
        const entry = self.host.control.shared_watch.entries.getPtr(task_id).?;
        const began = std.Io.Timestamp.now(io, .awake);
        while (entry.looking) {
            try self.passWithoutTimers();
            try check(self.task(task_id));
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NeverLooked;
        }
    }

    /// Another application changes the shared copy: MetaWork knows nothing of it.
    fn changeElsewhere(self: *Rig, task_id: u64, wanted: Stuck.Parameter(Stuck.RuntimePort, "change_saved", 2)) !void {
        const bound = self.binding(task_id).?;
        const outcome = stuck.port.vtable.change_saved(stuck.port.context, .{
            .place = .{ .cwd = self.task(task_id).durable.workspace_root, .id = bound.session_id },
            .root = bound.root,
        }, wanted);
        try std.testing.expect(outcome == .done);
    }

    /// Gives a Task nobody has a title, until the shared copy has it.
    fn nameAndWait(self: *Rig, task_id: u64, title: []const u8) !void {
        try self.host.control.renameTask(task_id, title);
        try self.untilTitled(task_id);
        try std.testing.expectEqualStrings(title, self.binding(task_id).?.synced.?.title);
    }

    /// Until the shared copy has the Task's title. That is written behind the
    /// turn, and an app that closes before begins with it after its next start.
    fn untilTitled(self: *Rig, task_id: u64) !void {
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) : (try self.pass()) {
            const title = task_api.sharing.manage.sharedTitle(self.task(task_id).durable.title);
            const synced = if (self.binding(task_id).?.synced) |synced| synced.title else null;
            if (synced != null and std.mem.eql(u8, synced.?, title)) return;
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) {
                std.debug.print("the title is \"{s}\", and the shared copy was given \"{?s}\"; {any}; the conversation: {any}\n", .{ title, synced, self.task(task_id).shared_progress, self.task(task_id).sharing });
                return error.TitleNotWritten;
            }
        }
    }

    /// Until AgentCore has answered every change of a shared copy.
    fn untilNothingAsked(self: *Rig) !void {
        const began = std.Io.Timestamp.now(io, .awake);
        while (for (self.host.control.testTaskSlots()) |slot| {
            if (slot) |current| if (current.shared_progress.asking != null) break true;
        } else false) : (try self.pass()) {
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.ChangeNotSettled;
        }
    }

    /// The other application asks for the conversation until it is told that
    /// its request waits, then opens it once MetaWork has let go.
    fn takeElsewhere(self: *Rig, metacodes: *shared_peer.Peer, id: *const [24]u8) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const began = std.Io.Timestamp.now(io, .awake);
        var asked = false;
        while (began.durationTo(.now(io, .awake)).toMilliseconds() < 30_000) {
            try self.pass();
            if (!asked) {
                const reply = try metacodes.askFor(arena.allocator(), id);
                asked = reply.status == wire.STATUS_OK and std.mem.indexOf(u8, reply.answer, "\"requested\"") != null;
            } else if (std.mem.eql(u8, (try metacodes.look(arena.allocator(), id)).occupancy.?.state, "free"))
                return self.openElsewhere(metacodes, id);
        }
        std.debug.print("asked for {}, the conversation here: {any}\n", .{ asked, self.host.control.testTask(1) == null });
        return error.NotHandedOver;
    }

    /// The other application asks for the conversation and waits for the reply
    /// that says why it does not get it. The caller's, and how long it took.
    fn refusedElsewhere(self: *Rig, arena: std.mem.Allocator, metacodes: *shared_peer.Peer, id: *const [24]u8) !struct { reason: []const u8, waited_ms: i64 } {
        const began = std.Io.Timestamp.now(io, .awake);
        const reply = reply: while (true) {
            // Whether it can be asked for shows a moment after it is taken up.
            const reply = try metacodes.askFor(arena, id);
            if (reply.status == wire.STATUS_OK) break :reply reply;
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 10_000) {
                std.debug.print("could not ask: {s}\n", .{reply.answer});
                return error.NotAsked;
            }
            try self.pass();
        };
        const asked = try std.json.parseFromSliceLeaky(struct { outcome: []const u8, request_id: ?[]const u8 = null }, arena, reply.answer, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqualStrings("requested", asked.outcome);
        const since = std.Io.Timestamp.now(io, .awake);
        var rung = since;
        while (true) {
            const waited_ms: i64 = @intCast(since.durationTo(.now(io, .awake)).toMilliseconds());
            try self.host.control.drainAgentEvents();
            self.host.control.syncLifecycle();
            const seen = try metacodes.look(arena, id);
            if (seen.handoff_reply) |told| {
                try std.testing.expectEqualStrings(asked.request_id.?, told.request_id);
                return .{ .reason = told.reason, .waited_ms = waited_ms };
            }
            // What the other application says when it hears nothing.
            if (waited_ms > 10_000) {
                std.debug.print("no reply; the conversation: {s} {?s}\n", .{ seen.occupancy.?.state, seen.occupancy.?.phase });
                return error.NeverAnswered;
            }
            try io.sleep(.fromMilliseconds(100), .awake);
            // The timers as the app runs them: once a second, however long the
            // look took.
            if (rung.durationTo(.now(io, .awake)).toMilliseconds() >= 1_000) {
                rung = .now(io, .awake);
                self.host.control.onSharedSessionTimer();
                self.host.control.onSharedWatchTimer();
            }
        }
    }

    /// The app is closed, and the saved conversation gets more messages than a
    /// checkpoint takes, as if it had gone on for very long.
    fn makeLong(self: *Rig, arena: std.mem.Allocator, id: *const [24]u8) !void {
        const path = try std.fs.path.join(arena, &.{ try self.sessionDirectory(arena, id), "transcript.jsonl" });
        const text = try self.dir.readFileAlloc(io, path, arena, .limited(1024 * 1024));
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
        const input = lines.next().?;
        const answer = lines.next().?;
        try std.testing.expect(std.mem.indexOf(u8, input, "Turn 01") != null and std.mem.indexOf(u8, answer, "Answered.") != null);
        var written: std.ArrayList(u8) = .empty;
        try written.appendSlice(arena, text);
        for (0..long_turns) |index| {
            const said = try std.fmt.allocPrint(arena, "Filler {d:0>4}", .{index});
            try written.appendSlice(arena, try std.mem.replaceOwned(u8, arena, input, "Turn 01", said));
            try written.append(arena, '\n');
            try written.appendSlice(arena, try std.mem.replaceOwned(u8, arena, answer, "Answered.", "Replied."));
            try written.append(arena, '\n');
        }
        try self.dir.writeFile(io, .{ .sub_path = path, .data = written.items });
    }

    /// A Task whose conversation has become too long for a checkpoint, with
    /// "Turn 02" said since and in the shared copy.
    fn createLong(self: *Rig, arena: std.mem.Allocator) !struct { u64, [24]u8 } {
        const task_id = try self.create();
        const id = self.binding(task_id).?.session_id;
        try self.say(task_id, "Turn 01");
        self.close();
        const made = self.makeLong(arena, &id);
        try self.open();
        try made;
        _ = try self.watch(task_id, canSend);
        try self.say(task_id, "Turn 02");
        const current = self.task(task_id);
        try std.testing.expectEqual(.export_size_limit, current.durable.checkpoint_attempt);
        const run = state.findRun(current.durable.runs, latestRun(current)).?;
        try std.testing.expectEqual(.saved, run.shared_copy);
        try std.testing.expectEqual(.pending, run.coverage);
        return .{ task_id, id };
    }

    /// Two turns, each of which reads something first: 48 KB of text, and a
    /// picture of 190 KB.
    fn readTwice(self: *Rig, task_id: u64) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        while (text.items.len < 48 * 1024) try text.print(allocator, "    const field_{d} = \"{x}\";\n", .{ text.items.len, std.hash.Wyhash.hash(0, text.items) });
        const drawn = try std.Io.Dir.cwd().readFileAlloc(io, options.png_path, allocator, .limited(64 * 1024));
        defer allocator.free(drawn);
        var picture: std.ArrayList(u8) = .empty;
        defer picture.deinit(allocator);
        // What no reader of pictures knows is passed over.
        const end = drawn.len - 12;
        try picture.appendSlice(allocator, drawn[0..end]);
        const filled = 190 * 1024 - drawn.len;
        try picture.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(filled))));
        const chunk = picture.items.len;
        try picture.appendSlice(allocator, "fiLl");
        var random: std.Random.DefaultPrng = .init(1);
        random.random().bytes(try picture.addManyAsSlice(allocator, filled));
        try picture.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToBig(u32, std.hash.Crc32.hash(picture.items[chunk..]))));
        try picture.appendSlice(allocator, drawn[end..]);
        for ([_]struct { []const u8, []const u8, []const u8 }{ .{ "workspace/source.txt", text.items, "Turn 01" }, .{ "workspace/picture.png", picture.items, "Turn 02" } }) |one| {
            const path, const bytes, const said = one;
            try self.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
            const whole = try std.fs.path.join(allocator, &.{ self.root, path });
            defer allocator.free(whole);
            const argument = try std.json.Stringify.valueAlloc(allocator, .{ .file_path = whole }, .{});
            defer allocator.free(argument);
            try self.provider.call("Read", argument);
            try self.say(task_id, said);
        }
    }

    /// The app is closed, and the saved conversation, which `readTwice` began,
    /// gets the same two turns again and again until it has `size` bytes. A
    /// conversation of that length was summed up on the way, unless nobody did.
    /// What it is then: `said` tells the Task that MetaWork wrote all of it.
    fn makeHeavy(self: *Rig, arena: std.mem.Allocator, id: *const [24]u8, size: u64, summed_up: bool) !Heavy {
        self.heavy = true;
        const directory = try self.sessionDirectory(arena, id);
        const path = try std.fs.path.join(arena, &.{ directory, "transcript.jsonl" });
        const text = try self.dir.readFileAlloc(io, path, arena, .limited(4 * 1024 * 1024));
        try std.testing.expect(std.mem.endsWith(u8, text, "\n") and std.mem.count(u8, text, "switch_read_") >= 4);
        const said = try std.mem.replaceOwned(u8, arena, try std.mem.replaceOwned(u8, arena, text, "Turn 0", "Filler "), "Answered.", "Replied.");
        const messages = std.mem.count(u8, text, "\n");
        var file = try self.dir.openFile(io, path, .{ .mode = .write_only });
        defer file.close(io);
        var written: u64 = text.len;
        var digest: std.crypto.hash.sha2.Sha256 = .init(.{});
        digest.update(text);
        var count = messages;
        while (written + said.len <= size) : (count += messages) {
            var name: [32]u8 = undefined;
            // Every call has a name of its own.
            const again = try std.mem.replaceOwned(u8, allocator, said, "switch_read_", try std.fmt.bufPrint(&name, "switch_read_{d}_", .{count}));
            defer allocator.free(again);
            if (written + again.len > size) break;
            try file.writePositionalAll(io, again, written);
            digest.update(again);
            written += again.len;
        }
        // One more turn, whose answer takes what is left of `size`.
        const asked = said[0 .. std.mem.indexOfScalar(u8, said, '\n').? + 1];
        const answer = said[std.mem.lastIndexOfScalar(u8, said[0 .. said.len - 1], '\n').? + 1 ..];
        const replied = std.mem.indexOf(u8, answer, "Replied.").? + "Replied.".len;
        if (written + asked.len + answer.len <= size) {
            const last = try allocator.alloc(u8, size - written);
            defer allocator.free(last);
            @memset(last, 'x');
            @memcpy(last[0..asked.len], asked);
            @memcpy(last[asked.len..][0..replied], answer[0..replied]);
            @memcpy(last[last.len - (answer.len - replied) ..], answer[replied..]);
            try file.writePositionalAll(io, last, written);
            digest.update(last);
            written = size;
            count += 2;
        }
        const summary = "Summary of the older turns. #01 #02";
        var compaction: std.crypto.hash.sha2.Sha256 = .init(.{});
        compaction.update(if (summed_up) try std.fmt.allocPrint(arena, "{d}\x00{s}", .{ count, summary }) else "0\x00");
        const heavy: Heavy = .{ .count = count, .content_id = try std.fmt.allocPrint(arena, "{d}:{x}:{x}", .{ written, &digest.finalResult(), &compaction.finalResult() }) };
        if (!summed_up) return heavy;
        const meta_path = try std.fs.path.join(arena, &.{ directory, "meta.json" });
        const meta = try self.dir.readFileAlloc(io, meta_path, arena, .limited(1024 * 1024));
        const nothing = "\"compact_boundary\":0,\"compact_summary\":null";
        try std.testing.expectEqual(1, std.mem.count(u8, meta, nothing));
        const something = try std.fmt.allocPrint(arena, "\"compact_boundary\":{d},\"compact_summary\":\"{s}\"", .{ count, summary });
        try self.dir.writeFile(io, .{ .sub_path = meta_path, .data = try std.mem.replaceOwned(u8, arena, meta, nothing, something) });
        return heavy;
    }

    const Heavy = struct {
        count: u64,
        content_id: []const u8,

        /// Before anybody looks at it. What others wrote would all be read, to
        /// be shown.
        fn said(self: *const Heavy, rig: *Rig, task_id: u64) !void {
            try rig.binding(task_id).?.setOwn(allocator, self.content_id, self.count, null);
        }
    };

    /// The same as `expectConversation` for one that `makeHeavy` made: these
    /// turns, each once and in this order, whatever fills the space between.
    fn expectHeavy(self: *Rig, arena: std.mem.Allocator, id: *const [24]u8, expected: []const []const u8) !void {
        const path = try std.fs.path.join(arena, &.{ try self.sessionDirectory(arena, id), "transcript.jsonl" });
        const text = try self.dir.readFileAlloc(io, path, allocator, .limited(256 * 1024 * 1024));
        defer allocator.free(text);
        var at: usize = 0;
        for (expected) |turn| at = 1 + (std.mem.indexOfPos(u8, text, at, turn) orelse return error.TurnOutOfOrder);
        try std.testing.expectEqual(expected.len, std.mem.count(u8, text, "Turn "));
        try std.testing.expectEqual(std.mem.count(u8, text, "Filler "), std.mem.count(u8, text, "Replied."));
    }

    fn expectFillers(self: *Rig, arena: std.mem.Allocator, id: *const [24]u8) !void {
        const path = try std.fs.path.join(arena, &.{ try self.sessionDirectory(arena, id), "transcript.jsonl" });
        const text = try self.dir.readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024));
        try std.testing.expectEqual(long_turns, std.mem.count(u8, text, "Filler "));
        try std.testing.expectEqual(long_turns, std.mem.count(u8, text, "Replied."));
    }

    /// The transcript can be neither written to nor replaced. Everything beside
    /// it can, so requests and replies go on.
    fn setTranscriptWritable(self: *Rig, arena: std.mem.Allocator, id: *const [24]u8, writable: bool) !void {
        const path = try std.fs.path.join(arena, &.{ self.root, try self.sessionDirectory(arena, id), "transcript.jsonl" });
        const result = try std.process.run(arena, io, .{ .argv = &.{ "/usr/bin/chflags", if (writable) "nouchg" else "uchg", path } });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    }

    /// Passes until the Task is archived or its archiving was given up.
    fn archive(self: *Rig, task_id: u64) !bool {
        self.host.control.setTaskArchived(task_id, true) catch |err| {
            try std.testing.expectEqual(error.TaskBusy, err);
            return false;
        };
        const began = std.Io.Timestamp.now(io, .awake);
        while (began.durationTo(.now(io, .awake)).toMilliseconds() < 30_000) {
            const current = self.task(task_id);
            if (current.durable.archived) return true;
            if (current.shared_progress.archive == null and current.shared_progress.asking == null) return false;
            try self.pass();
        }
        return error.ArchiveNotSettled;
    }

    /// The user presses "continue here", and the other application, which looks
    /// for requests, lets go.
    fn takeBack(self: *Rig, metacodes: *shared_peer.Peer, task_id: u64) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try std.testing.expect(self.host.control.actOnShared(task_id, .take_over));
        const began = std.Io.Timestamp.now(io, .awake);
        while (began.durationTo(.now(io, .awake)).toMilliseconds() < 30_000) {
            try self.pass();
            if (try metacodes.poll(arena.allocator(), 0)) |request_id| {
                try metacodes.yield(arena.allocator(), request_id);
                _ = try self.watch(task_id, struct {
                    fn has(shown: *const Shown) bool {
                        return shown.state == .idle;
                    }
                }.has);
                return;
            }
        }
        std.debug.print("the view: {any}\n", .{self.task(task_id).shared_shown});
        return error.NeverAsked;
    }

    fn canSend(shown: *const Shown) bool {
        return shown.state == .free and shown.controls.send;
    }

    fn canTakeOver(shown: *const Shown) bool {
        return shown.state == .held_idle and shown.controls.take_over == true and shown.content != null;
    }

    /// Where AgentCore keeps this session; below the test's own directory.
    fn sessionDirectory(self: *Rig, arena: std.mem.Allocator, id: *const [24]u8) ![]const u8 {
        var projects = try self.dir.openDir(io, "shared/projects", .{ .iterate = true });
        defer projects.close(io);
        var entries = projects.iterate();
        while (try entries.next(io)) |entry| {
            const path = try std.fs.path.join(arena, &.{ "shared", "projects", entry.name, id });
            self.dir.access(io, path, .{}) catch continue;
            return path;
        }
        return error.SessionNotMade;
    }

    /// A directory nothing can be written to. AgentCore's own lock file is never
    /// caught in it: it could not be put away, and everybody would wait for it.
    fn setWritable(self: *Rig, path: []const u8, writable: bool) !void {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        const directory = try self.dir.openDir(io, path, .{ .iterate = true });
        defer directory.close(io);
        for (0..1_000) |_| {
            try directory.setPermissions(io, .fromMode(if (writable) 0o755 else 0o555));
            if (writable) return;
            directory.access(io, "transcript.jsonl.lock", .{}) catch |err| return if (err == error.FileNotFound) {} else err;
            try directory.setPermissions(io, .fromMode(0o755));
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.AlwaysLocked;
    }

    /// Passes until the Task shares nothing any more.
    fn untilAlone(self: *Rig, task_id: u64) !void {
        const began = std.Io.Timestamp.now(io, .awake);
        while (self.binding(task_id) != null) try self.passSince(began, task_id, "the Task to go on alone");
    }

    /// The conversation has been idle for as long as it is kept for.
    fn passIdleTime(self: *Rig, task_id: u64) !void {
        const current = self.task(task_id);
        const began = std.Io.Timestamp.now(io, .awake);
        while (current.sharing == .writer) {
            if (current.sharing.writer == .idle) current.sharing.writer.idle.since_ms -= machine.idle_release_ms;
            try self.pass();
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) {
                std.debug.print("the conversation was not let go of: {any}\n", .{current.sharing});
                calls.tell(began);
                self.tellCopy(task_id);
                return error.NotLetGo;
            }
        }
    }

    /// Waits for a message's Run to end, or for the message to come back.
    /// Whether there was one.
    fn settled(self: *Rig, task_id: u64, operation_id: []const u8, before: u64) !bool {
        const began = std.Io.Timestamp.now(io, .awake);
        while (began.durationTo(.now(io, .awake)).toMilliseconds() < 30_000) {
            try self.pass();
            const current = self.task(task_id);
            for (current.input_submissions.items) |*submission| if (submission.state == .failed and std.mem.eql(u8, submission.submission.operationId(), operation_id)) return false;
            const run_id = latestRun(current);
            if (run_id == before) continue;
            const run = state.findRun(current.durable.runs, run_id).?;
            const facts = state.productTerminalFacts(run) orelse continue;
            // As in `say`: without a checkpoint of it a Run stays pending.
            const checkpointed = run.coverage != .pending or run.checkpoint.state.load(.acquire) == .settled;
            if (!run.event_stream_finalized or !checkpointed or current.runtime.active_operation != .none or current.runtime.worker_leases.hasLive()) continue;
            if (reads(current)) continue;
            try std.testing.expectEqual(task_api.RunOutcome.completed, facts.outcome);
            return true;
        }
        std.debug.print("the Run before was {d}\n", .{before});
        self.tellWhere(task_id, operation_id);
        return error.MessageStillWaiting;
    }

    /// The history as it is on disk now, for a crash at this point. What it is
    /// about to write without anybody waiting for it is there.
    fn keepStore(self: *Rig) !void {
        try self.untilWritten();
        try self.copyStore("store", "kept");
    }

    /// Passes until the history has all there is, and nothing writes it.
    fn untilWritten(self: *Rig) !void {
        const control = &self.host.control;
        const began = std.Io.Timestamp.now(io, .awake);
        while (control.task_runtime.approvalHistoryWorkerActive() or control.history_writer.dirty) {
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.HistoryNotWritten;
            try self.pass();
        }
    }

    /// Somebody else uses the file of the conversation. AgentCore waits only a
    /// moment for it in the middle of a turn, and leaves what it was to save to
    /// the next save: until `letCopyGo` nothing of that turn is there.
    fn holdCopy(self: *Rig, id: *const [24]u8) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const now = std.Io.Timestamp.now(io, .real).toMilliseconds();
        try self.dir.writeFile(io, .{ .sub_path = try self.lockOfCopy(arena.allocator(), id), .data = try std.fmt.allocPrint(arena.allocator(), "{d} {d}", .{ processId(), now }) });
    }

    fn letCopyGo(self: *Rig, id: *const [24]u8) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try self.dir.deleteFile(io, try self.lockOfCopy(arena.allocator(), id));
    }

    fn lockOfCopy(self: *Rig, arena: std.mem.Allocator, id: *const [24]u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ try self.sessionDirectory(arena, id), "transcript.jsonl.lock" });
    }

    /// The same, and nothing of the Task's shared copy is being read or written
    /// either: the next command would take the answer in, and with that begin
    /// another write.
    fn untilQuiet(self: *Rig, task_id: u64) !void {
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) {
            try self.untilWritten();
            if (!reads(self.task(task_id))) return;
            try self.passSince(began, task_id, "the shared copy to be read");
        }
    }

    /// What an app that ended there would find.
    fn crashedThen(self: *Rig) !void {
        self.close();
        try self.dir.deleteTree(io, "store");
        try self.copyStore("kept", "store");
        try self.open();
    }

    /// Sends a turn and waits until its result is in the history, while its
    /// checkpoint is kept from being made (`stuck.hold_export`). The Run it has.
    fn sayUnread(self: *Rig, task_id: u64, text: []const u8) !u64 {
        const before = latestRun(self.task(task_id));
        stuck.hold_export = true;
        try std.testing.expectEqual(.accepted, (try self.host.control.sendInput("unread", task_id, .{ .text = text })).outcome);
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) : (try self.passSince(began, task_id, "the turn to end before its checkpoint")) {
            const run_id = latestRun(self.task(task_id));
            if (run_id == before or !stuck.export_waiting.load(.acquire)) continue;
            const run = self.runOf(task_id, run_id);
            if (state.productTerminalFacts(run) == null or !run.event_stream_finalized or run.shared_copy != .saved) continue;
            try std.testing.expect(run.checkpoint.state.load(.acquire) == .exporting);
            return run_id;
        }
    }

    /// Sends one turn, and ends the app as a crash does while the model has
    /// said nothing of an answer yet. The Run it had.
    fn cutShort(self: *Rig, task_id: u64, comptime text: []const u8, with_file: bool) !u64 {
        const control = &self.host.control;
        const before = latestRun(self.task(task_id));
        try self.provider.hold();
        const sent = if (with_file) sent: {
            var descriptors: [1]control_api.AttachmentDescriptor = undefined;
            const staged = try control.stageAttachments(&.{.{ .display_name = "a.png", .bytes = control_api.TestSupport.attachment_images.png }}, &descriptors);
            break :sent try control.sendInput("cut-short", task_id, .{ .multimodal = .{ .text = text, .attachment_ids = &.{staged[0].id} } });
        } else try control.sendInput("cut-short", task_id, .{ .text = text });
        try std.testing.expectEqual(.accepted, sent.outcome);
        const began = std.Io.Timestamp.now(io, .awake);
        while (self.task(task_id).runtime.active_operation != .run) try self.passSince(began, task_id, "the turn to begin");
        try self.provider.untilAsked(text);
        // The history has the turn by now, and the shared copy what was asked.
        // A picture is not there before the model's service has taken it.
        try self.keepStore();
        try self.copyStore("shared", "kept-shared");
        try self.provider.release();
        self.close();
        try self.copyStore("kept-shared", "shared");
        try self.crashedThen();
        const cut = latestRun(self.task(task_id));
        try std.testing.expect(cut != before);
        const run = self.runOf(task_id, cut);
        try std.testing.expectEqual(.interrupted, state.productTerminalFacts(run).?.outcome);
        try std.testing.expectEqual(.excluded, run.coverage);
        try std.testing.expectEqual(.unknown, run.shared_copy);
        return cut;
    }

    fn copyStore(self: *Rig, from: []const u8, to: []const u8) !void {
        try self.dir.deleteTree(io, to);
        try self.dir.createDirPath(io, to);
        var source = try self.dir.openDir(io, from, .{ .iterate = true });
        defer source.close(io);
        var target = try self.dir.openDir(io, to, .{});
        defer target.close(io);
        var walker = try source.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| switch (entry.kind) {
            .directory => try target.createDirPath(io, entry.path),
            // The database makes its shared memory anew from its log.
            .file => if (!std.mem.endsWith(u8, entry.path, "-shm")) source.copyFile(entry.path, target, entry.path, io, .{}) catch |err| {
                // A lock and a file not yet under its own name are there only
                // while they are written, by an app that goes on meanwhile.
                if (err == error.FileNotFound and
                    (std.mem.endsWith(u8, entry.path, ".lock") or std.mem.endsWith(u8, entry.path, ".tmp"))) continue;
                std.debug.print("copyStore failed: from={s} path={s} err={t}\n", .{ from, entry.path, err });
                return err;
            },
            else => {},
        };
    }

    /// Writes on where another application stopped.
    fn append(self: *Rig, path: []const u8, bytes: []const u8) !void {
        const file = try self.dir.openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, bytes, try file.length(io));
    }

    /// Eight turns, after which Core accepts a compaction.
    fn sayEnough(self: *Rig, task_id: u64) !void {
        for (1..8) |turn| {
            var text: [8]u8 = undefined;
            try self.say(task_id, try std.fmt.bufPrint(&text, "Turn {d:0>2}", .{turn}));
        }
        allocator.free(try self.provider.tell("usage 120000"));
        try self.say(task_id, "Turn 08");
        allocator.free(try self.provider.tell("usage 1"));
    }

    fn compact(self: *Rig, task_id: u64) !void {
        _ = try self.host.control.compactTaskAtBinding(task_id, self.task(task_id).durable.binding_epoch);
        try self.untilCompacted(task_id);
    }

    fn untilCompacted(self: *Rig, task_id: u64) !void {
        const began = std.Io.Timestamp.now(io, .awake);
        while (self.task(task_id).runtime.active_operation != .none or self.task(task_id).runtime.worker_leases.hasLive()) {
            try self.pass();
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.CompactionNotSettled;
        }
        try std.testing.expect(self.task(task_id).durable.checkpoint.?.session.last_compact_id != 0);
    }

    /// The last turns the model was given, whatever was summed up before them.
    fn expectLastTurns(self: *Rig, expected: []const u8) !void {
        const report = try self.provider.tell("turns");
        defer allocator.free(report);
        const told = try std.json.parseFromSlice(struct { turns: []const u8 }, allocator, report, .{ .ignore_unknown_fields = true });
        defer told.deinit();
        if (std.mem.endsWith(u8, told.value.turns, expected)) return;
        std.debug.print("the model was given {s}\n", .{told.value.turns});
        return error.TurnsForgotten;
    }

    /// Every file of the shared directory and what is in it. The caller's.
    fn sharedFiles(self: *Rig, arena: std.mem.Allocator) ![]const SharedFile {
        var found: std.ArrayList(SharedFile) = .empty;
        var shared = try self.dir.openDir(io, "shared", .{ .iterate = true });
        defer shared.close(io);
        var walker = try shared.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| if (entry.kind == .file) {
            var file: SharedFile = .{ .path = try arena.dupe(u8, entry.path), .digest = undefined };
            std.crypto.hash.sha2.Sha256.hash(try shared.readFileAlloc(io, entry.path, arena, .limited(16 * 1024 * 1024)), &file.digest, .{});
            try found.append(arena, file);
        };
        std.mem.sort(SharedFile, found.items, {}, struct {
            fn before(_: void, a: SharedFile, b: SharedFile) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.before);
        return found.items;
    }

    /// Changes the Task to the model of the source configured last.
    fn chooseLastSource(self: *Rig, task_id: u64) !void {
        const chosen = try control_api.TestSupport.fixtureModelSelection(&self.host.control);
        _ = try self.chooseModel(task_id, chosen.target, chosen.expected_source_generation, chosen.expected_catalog_generation);
    }

    fn changeMode(self: *Rig, task_id: u64, mode: control_api.ApprovalMode) !void {
        errdefer {
            self.trouble.print();
            std.debug.print("to {t}: {any}\n", .{ mode, self.task(task_id).approval_result });
        }
        const changing = self.task(task_id);
        _ = try self.host.control.setApprovalMode(task_id, mode, changing.durable.binding_epoch, changing.durable.approval_revision);
        const began = std.Io.Timestamp.now(io, .awake);
        while (changing.approval_change != null) {
            try self.pass();
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.ChangeNotSettled;
        }
        try std.testing.expectEqual(.completed, changing.approval_result.?.outcome);
        try std.testing.expectEqual(mode, state.ApprovalMode.fromFacts(changing.durable.permission_profile, changing.durable.permission_review_delegated));
    }

    /// The saved conversation has these turns, each once and in this order,
    /// and nothing between them but their answers.
    fn expectConversation(self: *Rig, id: *const [24]u8, expected: []const []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const text = for (try self.saved(arena)) |path| {
            if (std.mem.eql(u8, std.fs.path.basename(path), id))
                break try self.dir.readFileAlloc(io, try std.fs.path.join(arena, &.{ "shared", "projects", path, "transcript.jsonl" }), arena, .limited(16 * 1024 * 1024));
        } else return error.SessionNotSaved;
        errdefer std.debug.print("{s}\n", .{text});
        var at: usize = 0;
        for (expected) |turn| {
            try std.testing.expectEqual(1, std.mem.count(u8, text, turn));
            at = std.mem.indexOfPos(u8, text, at, turn) orelse return error.TurnOutOfOrder;
        }
        try std.testing.expectEqual(expected.len, std.mem.count(u8, text, "Turn "));
        try std.testing.expectEqual(expected.len, std.mem.count(u8, text, "Answered."));
    }

    /// Sends a turn with one step in it that waits for a person, who allows it.
    fn sayAndAllow(self: *Rig, task_id: u64, text: []const u8) !void {
        const control = &self.host.control;
        const before = latestRun(self.task(task_id));
        try std.testing.expectEqual(.accepted, (try control.sendInput("allowed", task_id, .{ .text = text })).outcome);
        const began = std.Io.Timestamp.now(io, .awake);
        while (self.task(task_id).runtime.pending_ui_request_id == 0) try self.passSince(began, task_id, "the step to ask for approval");
        try control.respondUi(task_id, latestRun(self.task(task_id)), self.task(task_id).runtime.pending_ui_request_id, .{ .permission = .allow_once });
        try std.testing.expect(try self.settled(task_id, "allowed", before));
    }

    /// The app starts again, and the Task goes on from the shared copy with
    /// `next`. All that is there is still MetaWork's own, and each turn is there
    /// once.
    fn goesOnAfterRestart(self: *Rig, task_id: u64, said: []const []const u8, next: []const u8) !void {
        const id = self.binding(task_id).?.session_id;
        try self.expectAllOwn(task_id);
        try self.restart();
        try std.testing.expectEqualStrings(&id, &self.binding(task_id).?.session_id);
        try self.say(task_id, next);
        try self.expectAllOwn(task_id);
        const turns = try std.mem.concat(allocator, []const u8, &.{ said, &.{next} });
        defer allocator.free(turns);
        try self.expectConversation(&id, turns);
    }

    /// The one file in this folder of the workspace, as a tool names it. The
    /// caller's.
    fn onlyFile(self: *Rig, folder: []const u8) ![]u8 {
        const whole = try std.fs.path.join(allocator, &.{ self.root, "workspace", folder });
        defer allocator.free(whole);
        var directory = try std.Io.Dir.openDirAbsolute(io, whole, .{ .iterate = true });
        defer directory.close(io);
        var entries = directory.iterate();
        const entry = (try entries.next(io)) orelse return error.NothingMade;
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ folder, entry.name });
        errdefer allocator.free(path);
        try std.testing.expect(try entries.next(io) == null);
        return path;
    }

    /// Every message of the shared copy is counted, and none is somebody else's.
    /// How much of the shared copy is known to be MetaWork's own.
    fn confirmed(self: *Rig, task_id: u64) !u64 {
        const bound = self.binding(task_id) orelse return error.NotShared;
        return (bound.own orelse return error.NothingConfirmed).count;
    }

    fn expectAllOwn(self: *Rig, task_id: u64) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try std.testing.expectEqual((try self.readCopy(arena.allocator(), task_id, 0)).total, try self.confirmed(task_id));
        try std.testing.expectEqual(0, self.task(task_id).durable.foreign_segments.items.len);
    }

    fn deleteElsewhere(self: *Rig, id: *const [24]u8, content_id: []const u8) !void {
        const workspace = try std.fs.path.join(allocator, &.{ self.root, "workspace" });
        defer allocator.free(workspace);
        var metacodes: shared_peer.Peer = try .start(options.peer_path, self.root, workspace, self.provider.endpoint);
        defer metacodes.deinit();
        try metacodes.delete(id, content_id);
        try metacodes.finish();
    }

    fn makeAndDeleteElsewhere(self: *Rig, id: *const [24]u8) !void {
        const workspace = try std.fs.path.join(allocator, &.{ self.root, "workspace" });
        defer allocator.free(workspace);
        var metacodes: shared_peer.Peer = try .start(options.peer_path, self.root, workspace, self.provider.endpoint);
        defer metacodes.deinit();
        try std.testing.expectEqual(wire.STATUS_OK, try metacodes.open(id, .fresh, false));
        try metacodes.run(1, "Turn 02");
        try metacodes.close();
        try metacodes.delete(id, "");
        try metacodes.finish();
    }

    /// Opens the Task on screen and waits until its view tells `wanted`.
    fn watch(self: *Rig, task_id: u64, wanted: *const fn (*const Shown) bool) !Shown {
        try self.host.control.watchShared(task_id, &.{});
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) {
            self.host.control.onSharedWatchTimer();
            try self.host.control.drainAgentEvents();
            self.host.control.syncLifecycle();
            if (self.task(task_id).shared_shown) |*shown| if (wanted(shown)) return shown.*;
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) {
                self.trouble.print();
                std.debug.print("the view stayed at {any}; last restore {?t}\n", .{ self.task(task_id).shared_shown, self.task(task_id).runtime.last_restore_failure });
                calls.tell(began);
                return error.ViewNotReached;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    /// Opens the Task on screen and waits until one look has come back.
    fn look(self: *Rig, task_id: u64) !Shown {
        try self.host.control.watchShared(task_id, &.{});
        try std.testing.expect(self.host.control.actOnShared(task_id, .retry));
        const began = std.Io.Timestamp.now(io, .awake);
        while (self.host.control.shared_watch.entries.getPtr(task_id).?.looking) {
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NeverLooked;
            try io.sleep(.fromMilliseconds(5), .awake);
            try self.host.control.drainAgentEvents();
            self.host.control.syncLifecycle();
        }
        return self.task(task_id).shared_shown orelse error.NothingShown;
    }

    fn expectText(self: *Rig, task_id: u64, version: u64, expected: []const []const u8, absent: []const []const u8) !void {
        var storage: [64 * 1024]u8 = undefined;
        const page = try self.host.control.writeSharedPage(&storage, task_id, version, 0);
        try std.testing.expectEqual(.ready, page.state);
        for (expected) |text| try std.testing.expect(std.mem.indexOf(u8, page.json, text) != null);
        for (absent) |text| try std.testing.expect(std.mem.indexOf(u8, page.json, text) == null);
    }

    fn latestRun(current: *const state.Task) u64 {
        var latest: u64 = 0;
        for (current.durable.runs) |entry| if (entry) |run| {
            latest = @max(latest, run.id);
        };
        return latest;
    }

    /// The ids with a Conversation saved in the shared directory, the project
    /// each is in before it. The caller's.
    fn saved(self: *Rig, arena: std.mem.Allocator) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        var projects = self.dir.openDir(io, "shared/projects", .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) &.{} else err;
        defer projects.close(io);
        var walker = try projects.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| if (std.mem.eql(u8, entry.basename, "transcript.jsonl"))
            try found.append(arena, try arena.dupe(u8, std.fs.path.dirname(entry.path).?));
        return found.toOwnedSlice(arena);
    }

    fn expectSaved(self: *Rig, expected: []const []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const paths = try self.saved(arena.allocator());
        try std.testing.expectEqual(expected.len, paths.len);
        for (expected) |id| for (paths) |path| {
            if (std.mem.eql(u8, std.fs.path.basename(path), id)) break;
        } else return error.SessionNotSaved;
    }
};

/// The interface in a process of its own (tests/fixtures/renderer_app.mjs, or
/// its client alone in renderer_commands.mjs and renderer_pages.mjs), over the Bridge's own table of commands. What it asks for is answered by the
/// application's Dispatcher, and it is told of changes as the window is.
const Interface = struct {
    rig: *Rig,
    child: std.process.Child,
    dispatcher: bridge.Dispatcher,
    /// Timers that are to fire at the next pass.
    armed: [8]?u64 = @splat(null),
    /// How many passes a Session that is not to be opened yet has waited.
    held: u32 = 0,
    /// The folder a person picks when asked for one, and the files.
    folder: []const u8,
    files: []const u8,

    const sep = std.fs.path.sep_str;
    const attached_names = [_][]const u8{ "note.txt", "picture.png" };
    const window: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };

    /// Answers all the interface asks for until it is done. The caller's: what
    /// was asked and answered.
    fn serve(self: *Interface, rig: *Rig, script: []const u8, arguments: []const []const u8) !std.json.Parsed(Report) {
        const workspace = try std.fs.path.join(allocator, &.{ rig.root, "workspace" });
        defer allocator.free(workspace);
        self.* = .{ .rig = rig, .child = undefined, .dispatcher = undefined, .folder = workspace, .files = "" };
        const files = try std.mem.concat(allocator, u8, &.{ rig.root, sep ++ attached_names[0] ++ "\n", rig.root, sep ++ attached_names[1] });
        defer allocator.free(files);
        self.files = files;
        const nothing = struct {
            fn wake(_: ?*anyopaque) anyerror!void {}
            fn main(_: ?*anyopaque) bool {
                return true;
            }
            fn now(_: ?*anyopaque) u64 {
                return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
            }
            fn random(_: ?*anyopaque, out: []u8) bool {
                io.random(out);
                return true;
            }
        };
        self.dispatcher = try .init(allocator, &rig.host.control, undefined, undefined, .{
            .context = self,
            .wake_fn = nothing.wake,
            .emit_fn = emit,
            .start_timer_fn = arm,
            .cancel_timer_fn = disarm,
            .request_dialog_fn = pick,
            .random_fn = nothing.random,
            .now_fn = nothing.now,
            .on_main_thread_fn = nothing.main,
            .canonicalize_directory_fn = canonical,
            .window_chrome_connect_fn = undefined,
            .window_chrome_refresh_fn = undefined,
            .window_chrome_control_fn = undefined,
        }, .{}, window.window_id);
        defer self.dispatcher.deinit();
        const native = self.dispatcher.register(bridge.policy.product(.release));
        const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ options.node_path, script }, arguments });
        defer allocator.free(argv);
        self.child = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        });
        defer self.child.kill(io);
        const storage = try allocator.alloc(u8, 2 * native_sdk.bridge.max_message_bytes);
        defer allocator.free(storage);
        const response = try allocator.alloc(u8, native_sdk.bridge.max_response_bytes);
        defer allocator.free(response);
        var reader = self.child.stdout.?.readerStreaming(io, storage);
        while (true) {
            var line = try reader.interface.takeDelimiterInclusive('\n');
            line = line[0 .. line.len - 1];
            const kind = std.mem.sliceTo(line, ' ');
            const rest = line[@min(line.len, kind.len + 1)..];
            if (std.mem.eql(u8, kind, "invoke")) {
                const id = std.mem.sliceTo(rest, ' ');
                const command = std.mem.sliceTo(rest[id.len + 1 ..], ' ');
                const payload = rest[id.len + 1 + command.len + 1 ..];
                // Whoever deletes a Task does not do so while its first title
                // is being written: one change of a shared copy at a time.
                if (std.mem.eql(u8, command, "metawork.tasks.delete")) try rig.untilNothingAsked();
                // Nor does whoever makes one while the history is being written:
                // it would take the new Task's session only with the first
                // message, and until then the Task reads otherwise.
                if (std.mem.eql(u8, command, bridge.commands.create_task)) try rig.untilWritten();
                if (native.async_registry.find(command)) |handler| {
                    try handler.invoke_fn(handler.context, .{ .request = .{ .id = id, .command = command, .payload = payload }, .source = window }, .{ .context = self, .source = window, .respond_fn = respond });
                } else {
                    const request = try std.fmt.allocPrint(allocator, "{{\"id\":\"{s}\",\"command\":\"{s}\",\"payload\":{s}}}", .{ id, command, payload });
                    defer allocator.free(request);
                    try self.tell("reply", native.dispatch(request, window, response));
                }
            } else if (!std.mem.eql(u8, kind, "pass")) {
                errdefer {
                    std.debug.print("the interface: {s}\n", .{rest});
                    rig.trouble.print();
                }
                self.dispatcher.breakConnection();
                if (!std.mem.eql(u8, kind, "done")) return error.InterfaceFailed;
                return std.json.parseFromSlice(Report, allocator, rest, .{ .allocate = .alloc_always });
            }
            try self.pass();
        }
    }

    const Report = struct {
        exchanged: []const struct { command: []const u8, payload: std.json.Value, reply: std.json.Value },
        screen: []const u8,
        /// Of each thing asked in turn, its name and what came of it.
        outcomes: []const struct { []const u8, std.json.Value } = &.{},

        /// The one time this was asked for.
        fn only(self: *const Report, command: []const u8) !@typeInfo(@FieldType(Report, "exchanged")).pointer.child {
            var found: ?@typeInfo(@FieldType(Report, "exchanged")).pointer.child = null;
            for (self.exchanged) |one| if (std.mem.eql(u8, one.command, command)) {
                if (found != null) return error.AskedTwice;
                found = one;
            };
            return found orelse error.NeverAsked;
        }
    };

    fn pass(self: *Interface) !void {
        const control = &self.rig.host.control;
        for (&self.armed) |*slot| if (slot.*) |id| {
            slot.* = null;
            _ = self.dispatcher.onTimer(id);
        };
        // Long enough for the page to have shown it in every state it has.
        if (stuck.open_waiting.load(.acquire)) self.held += 1;
        if (self.held == 100) stuck.open_goes.set(io);
        control.onSharedSessionTimer();
        control.onSharedWatchTimer();
        try control.drainAgentEvents();
        control.syncLifecycle();
        control.drainFilePreviewCompletions(self.dispatcher.filePreviewSink());
        control.drainAttachmentStagingCompletions(self.dispatcher.attachmentStagingSink());
        self.dispatcher.deliverModelChoices();
        if (self.dispatcher.connectedWindow() != null) try self.dispatcher.emitProductChanged();
    }

    fn tell(self: *Interface, kind: []const u8, what: []const u8) !void {
        const line = try std.mem.concat(allocator, u8, &.{ kind, " ", what, "\n" });
        defer allocator.free(line);
        try self.child.stdin.?.writeStreamingAll(io, line);
    }

    fn respond(context: *anyopaque, _: native_sdk.bridge.Source, response: []const u8) anyerror!void {
        const self: *Interface = @ptrCast(@alignCast(context));
        try self.tell("reply", response);
    }

    fn emit(context: ?*anyopaque, _: u64, name: []const u8, detail: []const u8) anyerror!void {
        const self: *Interface = @ptrCast(@alignCast(context.?));
        const event = try std.mem.concat(allocator, u8, &.{ name, " ", detail });
        defer allocator.free(event);
        try self.tell("event", event);
    }

    fn arm(context: ?*anyopaque, id: u64, _: u64, _: bool) anyerror!void {
        const self: *Interface = @ptrCast(@alignCast(context.?));
        for (&self.armed) |*slot| if (slot.* == null or slot.*.? == id) {
            slot.* = id;
            return;
        };
        return error.TooManyTimers;
    }

    fn disarm(context: ?*anyopaque, id: u64) anyerror!void {
        const self: *Interface = @ptrCast(@alignCast(context.?));
        for (&self.armed) |*slot| if (slot.* != null and slot.*.? == id) {
            slot.* = null;
        };
    }

    fn pick(context: ?*anyopaque, id: u64, _: u64, asked: control_api.NativeDialog.Options, completion: *const control_api.NativeDialog.Completion) anyerror!u64 {
        const self: *Interface = @ptrCast(@alignCast(context.?));
        const folder = asked.open.allow_directories;
        completion.result_fn(completion.context, id, .{ .files = .{ .paths = if (folder) self.folder else self.files, .count = if (folder) 1 else attached_names.len } });
        return id;
    }

    fn canonical(_: ?*anyopaque, path: []const u8, output: []u8) anyerror![]const u8 {
        return output[0..try std.Io.Dir.cwd().realPathFile(io, path, output)];
    }
};

/// A person's first message in a new Task that shares its conversation, from
/// the interface to the model and back to the screen.
fn firstMessage(folder: []const u8, kind: []const u8, with_files: bool) !void {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try firstMessageFrom(&rig, folder, kind, with_files);
}

fn firstMessageFrom(rig: *Rig, folder: []const u8, kind: []const u8, with_files: bool) !void {
    if (with_files) {
        try rig.dir.writeFile(io, .{ .sub_path = Interface.attached_names[0], .data = "A note to go with it.\n" });
        try rig.dir.writeFile(io, .{ .sub_path = Interface.attached_names[1], .data = control_api.TestSupport.attachment_images.png });
        rig.takes_files = true;
        try rig.restart();
    }
    var interface: Interface = undefined;
    const report = try interface.serve(rig, renderer_options.app_path, if (with_files) &.{ folder, "Turn 01", "Answered.", Interface.attached_names[0], Interface.attached_names[1] } else &.{ folder, "Turn 01", "Answered." });
    defer report.deinit();
    const created = try report.value.only(bridge.commands.create_task);
    errdefer std.debug.print("asked: {f}\nanswered: {f}\n", .{ std.json.fmt(created.payload, .{}), std.json.fmt(created.reply, .{}) });
    try std.testing.expectEqualStrings(kind, created.payload.object.get("workspace").?.object.get("kind").?.string);
    const reply = created.reply.object;
    try std.testing.expect(reply.get("accepted").?.bool);
    // No Session is open yet, so nothing is known of its MCP servers.
    try std.testing.expect(reply.get("mcpAuthority").? == .null);
    const sent = try report.value.only("metawork.tasks.sendInput");
    try std.testing.expectEqualStrings(reply.get("taskId").?.string, sent.payload.object.get("taskId").?.string);
    try std.testing.expectEqualStrings("accepted", sent.reply.object.get("outcome").?.string);
    if (with_files) try std.testing.expectEqual(Interface.attached_names.len, sent.payload.object.get("input").?.object.get("attachmentTokens").?.array.items.len);
    const task_id = try std.fmt.parseInt(u64, reply.get("taskId").?.string, 10);
    try rig.provider.expectTurns("Turn 01");
    try rig.expectSaved(&.{&rig.binding(task_id).?.session_id});
}

test "the first message of a new shared Task is sent and answered from the interface, in a folder of MetaWork's own" {
    try firstMessage("none", "automatic", false);
}

test "the first message of a new shared Task is sent and answered from the interface, in a folder the person chose" {
    try firstMessage("chosen", "manual", false);
}

test "the first message of a new shared Task takes files along from the interface, in a folder of MetaWork's own" {
    try firstMessage("none", "automatic", true);
}

test "the first message of a new shared Task takes files along from the interface, in a folder the person chose" {
    try firstMessage("chosen", "manual", true);
}

/// What comes of all the interface can ask about a new Task, then about its
/// first messages. The caller's.
fn aboutNewTask(shared: bool) !std.json.Parsed(Interface.Report) {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.new_tasks_share = shared;
    try rig.dir.createDirPath(io, "home/.agents/skills/first-probe");
    try rig.dir.writeFile(io, .{ .sub_path = "home/.agents/skills/first-probe/SKILL.md", .data = "---\nname: first-probe\ndescription: Say one thing\n---\nTurn 03\n" });
    rig.skills = true;
    try rig.restart();
    var interface: Interface = undefined;
    return interface.serve(&rig, renderer_options.commands_path, &.{});
}

test "the interface has every command about a new shared Task answered as about one that is not shared" {
    const shared = try aboutNewTask(true);
    defer shared.deinit();
    const alone = try aboutNewTask(false);
    defer alone.deinit();
    try std.testing.expectEqual(alone.value.outcomes.len, shared.value.outcomes.len);
    for (alone.value.outcomes, shared.value.outcomes) |one, other| {
        const name = one[0];
        try std.testing.expectEqualStrings(name, other[0]);
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const wanted = try std.json.Stringify.valueAlloc(arena.allocator(), one[1], .{});
        const got = try std.json.Stringify.valueAlloc(arena.allocator(), other[1], .{});
        errdefer std.debug.print("{s}\n  alone:  {s}\n  shared: {s}\n", .{ name, wanted, got });
        if (std.mem.endsWith(u8, name, " create")) {
            // Without a Session nothing is known of its MCP servers.
            try std.testing.expect(other[1].object.get("accepted").?.bool);
            try std.testing.expect(other[1].object.get("mcpAuthority").? == .null);
        } else if (std.mem.endsWith(u8, name, " view")) {
            // It has no Session yet, which its next message opens. Nothing else
            // tells the two apart.
            const differs = .{
                .compactBlocker = "\"unavailable\"",
                .mcpAuthority = "null",
                .continuationAvailable = "false",
                .continuationUnavailableReason = "\"session_recovery_required\"",
                .continuationRecoveryAvailable = "true",
            };
            var fields = one[1].object.iterator();
            fields: while (fields.next()) |field| {
                const value = try std.json.Stringify.valueAlloc(arena.allocator(), other[1].object.get(field.key_ptr.*).?, .{});
                inline for (@typeInfo(@TypeOf(differs)).@"struct".fields) |known| if (std.mem.eql(u8, known.name, field.key_ptr.*)) {
                    try std.testing.expectEqualStrings(@field(differs, known.name), value);
                    continue :fields;
                };
                try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(arena.allocator(), field.value_ptr.*, .{}), value);
            }
        } else if (std.mem.indexOf(u8, name, " actOnShared ") != null) {
            try std.testing.expect(!one[1].bool and other[1].bool);
        } else try std.testing.expectEqualStrings(wanted, got);
    }
}

/// Every page of the Task as the interface reads it, the latest turns first and
/// each page in its own order: `expected` has a line for each turn.
fn expectPages(rig: *Rig, task_id: u64, expected: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var interface: Interface = undefined;
    const report = try interface.serve(rig, renderer_options.pages_path, &.{try std.fmt.allocPrint(arena, "{d}", .{task_id})});
    defer report.deinit();
    var read: std.ArrayList([]const u8) = .empty;
    for (report.value.outcomes) |turn| {
        const page = try std.json.parseFromValueLeaky(struct {
            page: []const u8,
            phase: []const u8,
            groups: []const struct { calls: usize, read: usize },
            added: []const []const u8,
            waits: bool,
            approvals: usize,
        }, arena, turn[1], .{});
        var line: std.Io.Writer.Allocating = .init(arena);
        try line.writer.print("{s} {s} {s}", .{ page.page, turn[0], page.phase });
        // Every call a group counts is there once it is opened.
        for (page.groups) |group| {
            try std.testing.expectEqual(group.calls, group.read);
            try line.writer.print(", {d} calls", .{group.calls});
        }
        for (page.added) |became| try line.writer.print(", added {s}", .{became});
        if (page.approvals != 0) try line.writer.print(", {d} asked", .{page.approvals});
        if (page.waits) try line.writer.writeAll(", asks");
        try read.append(arena, line.written());
    }
    errdefer for (read.items) |line| std.debug.print("  {s}\n", .{line});
    try std.testing.expectEqual(expected.len, read.items.len);
    for (expected, read.items) |wanted, line| try std.testing.expectEqualStrings(wanted, line);
}

test "the interface reads a turn of any number of calls while it works, once it ended and on an earlier page" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.new_tasks_share = false;
    const task_id = try rig.create();
    try rig.dir.writeFile(io, .{ .sub_path = "workspace/page.html", .data = "<p>line</p>\n" ** 60 });
    const path = try std.fs.path.join(allocator, &.{ rig.root, "workspace", "page.html" });
    defer allocator.free(path);
    // Nothing is said between the calls of a turn, so they are one group. Each
    // reads one line more: AgentCore stops a turn whose calls all find the same.
    const readsOf = struct {
        fn queue(provider: *Provider, file: []const u8, count: usize) !void {
            for (0..count) |index| {
                const input = try std.json.Stringify.valueAlloc(allocator, .{ .file_path = file, .limit = index + 1 }, .{});
                defer allocator.free(input);
                if (index == 0) try provider.call("Read", input) else try provider.then("Read", input);
            }
        }
    }.queue;

    try readsOf(&rig.provider, path, 21);
    try rig.say(task_id, "Turn 01");
    try expectPages(&rig, task_id, &.{"latest Turn 01 completed, 21 calls"});

    // All its calls are done, and the model has not answered yet.
    try readsOf(&rig.provider, path, 60);
    try rig.provider.holdAfter(60);
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("long", task_id, .{ .text = "Turn 02" })).outcome);
    const began = std.Io.Timestamp.now(io, .awake);
    while (true) : (try rig.passSince(began, task_id, "the calls to be made")) {
        const run_id = rig.runSaying(task_id, "Turn 02") orelse continue;
        var done: usize = 0;
        for (rig.runOf(task_id, run_id).tools) |*slot| if (slot.*) |*tool| {
            done += @intFromBool(tool.state == .completed);
        };
        if (done == 60) break;
    }
    try expectPages(&rig, task_id, &.{ "latest Turn 01 completed, 21 calls", "latest Turn 02 running, 60 calls" });
    try rig.provider.release();
    _ = try rig.untilTurn(task_id, "Turn 02");
    try expectPages(&rig, task_id, &.{ "latest Turn 01 completed, 21 calls", "latest Turn 02 completed, 60 calls" });

    for ([_][]const u8{ "Turn 03", "Turn 04", "Turn 05", "Turn 06" }) |text| try rig.say(task_id, text);
    const pages = [_][]const u8{
        "latest Turn 03 completed",
        "latest Turn 04 completed",
        "latest Turn 05 completed",
        "latest Turn 06 completed",
        "earlier Turn 01 completed, 21 calls",
        "earlier Turn 02 completed, 60 calls",
    };
    try expectPages(&rig, task_id, &pages);
    try rig.restart();
    try expectPages(&rig, task_id, &pages);
}

/// Sends a turn the model is asked for and does not answer until `release`.
/// The Run it has.
fn beginTurn(rig: *Rig, task_id: u64, operation_id: []const u8, text: []const u8) !u64 {
    try rig.provider.hold();
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput(operation_id, task_id, .{ .text = text })).outcome);
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.runSaying(task_id, text) == null) try rig.passSince(began, task_id, "the turn to begin");
    try rig.provider.untilAsked(text);
    return rig.runSaying(task_id, text).?;
}

/// Passes until nothing works in the Task any more, however its last turn ended.
fn untilOver(rig: *Rig, task_id: u64, text: []const u8) !void {
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.runSaying(task_id, text) == null or rig.task(task_id).runtime.active_operation != .none or rig.task(task_id).runtime.worker_leases.hasLive())
        try rig.passSince(began, task_id, "the turn to be over");
}

/// The latest turn asks for approval, is given it, and ends.
fn allowOnce(rig: *Rig, task_id: u64, text: []const u8) !void {
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).runtime.pending_ui_request_id == 0) try rig.passSince(began, task_id, "the step to ask for approval");
    try rig.host.control.respondUi(task_id, rig.runSaying(task_id, text).?, rig.task(task_id).runtime.pending_ui_request_id, .{ .permission = .allow_once });
    try untilOver(rig, task_id, text);
}

test "the interface reads a Task after a turn that took over an added message, and asked for approval, was edited" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.new_tasks_share = false;
    const task_id = try rig.createIn(.manual);
    const asked = try std.fs.path.join(allocator, &.{ rig.root, "asked.txt" });
    defer allocator.free(asked);
    // The answer was on its way already, so the message goes on in a turn of
    // its own, which writes a file.
    _ = try beginTurn(&rig, task_id, "first", "Turn 01");
    try rig.insert(task_id, "added", "Turn 02");
    try rig.provider.write(asked);
    try rig.provider.release();
    try allowOnce(&rig, task_id, "Turn 02");
    try expectPages(&rig, task_id, &.{ "latest Turn 01 completed, added transferred", "latest Turn 02 completed, 1 calls, 1 asked" });

    // The edited turn is gone from the conversation, and what it asked with
    // it. What the new one asks still waits for its answer.
    try rig.provider.write(asked);
    try std.testing.expectEqual(.accepted, (try rig.host.control.editTaskInput("edited", task_id, rig.runSaying(task_id, "Turn 02").?, .{ .text = "Edited 02" })).outcome);
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).runtime.pending_ui_request_id == 0) try rig.passSince(began, task_id, "the edited turn to ask");
    try expectPages(&rig, task_id, &.{ "latest Turn 01 completed, added transferred", "latest Edited 02 waiting_ui, asks" });
    try allowOnce(&rig, task_id, "Edited 02");
    try expectPages(&rig, task_id, &.{ "latest Turn 01 completed, added transferred", "latest Edited 02 completed, 1 calls, 1 asked" });
}

test "the interface reads turns however they ended" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.new_tasks_share = false;
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    allocator.free(try rig.provider.tell("fail"));
    _ = try rig.sayAndFail(task_id, "fails", "Turn 02");
    allocator.free(try rig.provider.tell("answer"));

    // Every call finds the same, which AgentCore does not let go on.
    try rig.dir.writeFile(io, .{ .sub_path = "workspace/page.html", .data = "<p>line</p>\n" });
    const path = try std.fs.path.join(allocator, &.{ rig.root, "workspace", "page.html" });
    defer allocator.free(path);
    const input = try std.json.Stringify.valueAlloc(allocator, .{ .file_path = path }, .{});
    defer allocator.free(input);
    try rig.provider.call("Read", input);
    for (0..30) |_| try rig.provider.then("Read", input);
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("goes-nowhere", task_id, .{ .text = "Turn 03" })).outcome);
    try untilOver(&rig, task_id, "Turn 03");
    // How many it lets pass is AgentCore's to say.
    var made: usize = 0;
    for (rig.runOf(task_id, rig.runSaying(task_id, "Turn 03").?).tools) |tool| made += @intFromBool(tool != null);
    const stopped = try std.fmt.allocPrint(allocator, "latest Turn 03 stopped, {d} calls", .{made});
    defer allocator.free(stopped);

    // One the user stops, and one the app is closed on.
    try rig.stopFor(task_id, try beginTurn(&rig, task_id, "stopped", "Turn 04"), null);
    try untilOver(&rig, task_id, "Turn 04");
    try rig.provider.release();
    _ = try beginTurn(&rig, task_id, "left", "Turn 05");
    try rig.restart();
    try rig.provider.release();
    try expectPages(&rig, task_id, &.{
        "latest Turn 02 failed",
        stopped,
        "latest Turn 04 cancelled",
        "latest Turn 05 interrupted",
        "earlier Turn 01 completed",
    });
}

test "a shared Task's session is made under the id its history already had, also after a crash in between" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try std.testing.expect(!rig.binding(task_id).?.published);
    try std.testing.expectEqualStrings(rig.shared, rig.binding(task_id).?.root);
    try rig.expectSaved(&.{});

    // The app is gone between saving the id and making the session.
    try rig.restart();
    try std.testing.expectEqualStrings(&id, &rig.binding(task_id).?.session_id);
    try std.testing.expect(!rig.binding(task_id).?.published);
    // Nothing is amiss with a Task nobody wrote in, so nothing looks for it.
    {
        const unmade = try rig.host.control.unmadeSharedSessions(allocator);
        defer allocator.free(unmade);
        try std.testing.expectEqual(0, unmade.len);
    }

    try rig.say(task_id, "Turn 01");
    try rig.expectSaved(&.{&id});
    try std.testing.expectEqual(.saved, state.findRun(rig.task(task_id).durable.runs, Rig.latestRun(rig.task(task_id))).?.shared_copy);
    try std.testing.expectEqualStrings(&id, rig.task(task_id).durable.checkpoint.?.session.logical_session_id);
    const own = rig.binding(task_id).?.own.?;
    try std.testing.expect(rig.binding(task_id).?.published);
    try std.testing.expectEqual(2, own.count);
    const digest = own.tail_digest.?;
    const content_id = try allocator.dupe(u8, own.content_id);
    defer allocator.free(content_id);

    // The next start still knows which version it left, and whose its end is.
    try rig.restart();
    const after = rig.binding(task_id).?;
    try std.testing.expect(after.published);
    try std.testing.expectEqualStrings(content_id, after.own.?.content_id);
    try std.testing.expectEqual(digest, after.own.?.tail_digest.?);
    try std.testing.expectEqual(.saved, state.findRun(rig.task(task_id).durable.runs, Rig.latestRun(rig.task(task_id))).?.shared_copy);
}

test "each turn is confirmed, also where no checkpoint can be stored, and is after a crash" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id, const id = try rig.createLong(arena);
    const own = rig.binding(task_id).?.own.?;
    try std.testing.expectEqual(2 * long_turns + 4, own.count);
    const digest = own.tail_digest.?;
    const content_id = try arena.dupe(u8, own.content_id);
    // It is the last message there.
    const page = try rig.readCopy(arena, task_id, own.count - 1);
    try std.testing.expectEqual(own.count, page.total);
    try std.testing.expectEqualStrings(content_id, page.content_id);
    try std.testing.expectEqual(digest, page.messages[0].digest);

    try rig.keepStore();
    try rig.crashedThen();
    const after = rig.binding(task_id).?.own.?;
    try std.testing.expectEqual(2 * long_turns + 4, after.count);
    try std.testing.expectEqual(digest, after.tail_digest.?);
    try std.testing.expectEqualStrings(content_id, after.content_id);
    // All of it is known, and it goes on.
    const before = rig.task(task_id).durable.foreign_segments.items.len;
    _ = try rig.watch(task_id, Rig.canSend);
    try rig.say(task_id, "Turn 03");
    try std.testing.expectEqual(before, rig.task(task_id).durable.foreign_segments.items.len);
    try std.testing.expectEqual(2 * long_turns + 6, rig.binding(task_id).?.own.?.count);
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
}

test "a turn that ended is shown so before its checkpoint is made, and MetaWork keeps the conversation until then" {
    for ([_]enum { goes_on, quits }{ .goes_on, .quits }) |then| {
        errdefer std.debug.print("{t}\n", .{then});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.export_goes.set(io);
        const task_id, const id = try rig.createLong(arena);
        const count = rig.binding(task_id).?.own.?.count;
        const run_id = try rig.sayUnread(task_id, "Turn 03");
        // It is over for the user, who has nothing left to stop.
        try std.testing.expectEqual(.completed, state.productTerminalFacts(rig.runOf(task_id, run_id)).?.outcome);
        try std.testing.expect(rig.task(task_id).runtime.active_operation == .none);
        try std.testing.expectEqual(count, rig.binding(task_id).?.own.?.count);
        // Whoever asks for the conversation is told that it is busy.
        try std.testing.expectEqual(.host_busy, task_api.holding.activityOf(rig.task(task_id)));
        switch (then) {
            .goes_on => {
                // The next message waits for it, and is sent once.
                try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("next", task_id, .{ .text = "Turn 04" })).outcome);
                for (0..20) |_| try rig.pass();
                try std.testing.expectEqual(run_id, Rig.latestRun(rig.task(task_id)));
                stuck.hold_export = false;
                stuck.export_goes.set(io);
                try std.testing.expect(try rig.settled(task_id, "next", run_id));
                try std.testing.expectEqual(count + 4, rig.binding(task_id).?.own.?.count);
                try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });
            },
            .quits => {
                // What is read as MetaWork quits is in the last write.
                stuck.export_goes.set(io);
                try rig.restart();
                try std.testing.expectEqual(count + 2, rig.binding(task_id).?.own.?.count);
                try std.testing.expect(rig.binding(task_id).?.own.?.tail_digest != null);
                try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
            },
        }
        try std.testing.expectEqual(.saved, rig.runOf(task_id, run_id).shared_copy);
    }
}

test "each turn is confirmed while the checkpoint store is out of use" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    const first = Rig.latestRun(rig.task(task_id));
    rig.host.control.checkpoint_store_health.store(.outcome_unknown, .release);
    for ([_][]const u8{ "Turn 02", "Turn 03" }, 2..) |text, turns| {
        try rig.say(task_id, text);
        const own = rig.binding(task_id).?.own.?;
        try std.testing.expectEqual(2 * turns, own.count);
        try std.testing.expect(own.tail_digest != null);
    }
    // The checkpoint there is stays, and so does what is said of it.
    try std.testing.expectEqual(first, rig.task(task_id).durable.checkpoint.?.session.last_run_id);
    try std.testing.expectEqual(.none, rig.task(task_id).durable.checkpoint_attempt);
}

test "a last message that is never read keeps nobody from quitting, and nothing of it is taken" {
    for ([_]bool{ false, true }) |long| {
        errdefer std.debug.print("long: {}\n", .{long});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.last_goes.set(io);
        const task_id = if (long) (try rig.createLong(arena_state.allocator()))[0] else short: {
            const created = try rig.create();
            for ([_][]const u8{ "Turn 01", "Turn 02" }) |text| try rig.say(created, text);
            break :short created;
        };
        const id = rig.binding(task_id).?.session_id;
        const count = rig.binding(task_id).?.own.?.count;
        const segments = rig.task(task_id).durable.foreign_segments.items.len;
        stuck.hold_last.store(.unread, .release);
        try rig.say(task_id, "Turn 03");
        try std.testing.expect(stuck.last_waiting.load(.acquire));
        try std.testing.expectEqual(count, rig.binding(task_id).?.own.?.count);

        const quitting = std.Io.Timestamp.now(io, .awake);
        rig.close();
        try std.testing.expect(stuck.ended.isSet());
        try std.testing.expect(quitting.durationTo(.now(io, .awake)).toMilliseconds() < 15_000);

        try rig.open();
        try std.testing.expectEqual(count, rig.binding(task_id).?.own.?.count);
        try std.testing.expectEqual(.saved, rig.runOf(task_id, Rig.latestRun(rig.task(task_id))).shared_copy);
        // The turn is MetaWork's own all the same, and is counted from here on.
        _ = try rig.watch(task_id, Rig.canSend);
        try rig.say(task_id, "Turn 04");
        try std.testing.expectEqual(count + 4, rig.binding(task_id).?.own.?.count);
        try std.testing.expectEqual(segments, rig.task(task_id).durable.foreign_segments.items.len);
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });
    }
}

test "the next messages do not wait for a last message that is not read, and no second one is asked for meanwhile" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    defer stuck.last_goes.set(io);
    const task_id = try rig.create();
    const other = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    stuck.hold_last.store(.unread, .release);
    try rig.say(task_id, "Turn 02");
    try std.testing.expect(stuck.last_waiting.load(.acquire));
    const asked = stuck.last_reads.load(.acquire);
    for ([_][]const u8{ "Turn 03", "Turn 04", "Turn 05" }) |text| try rig.say(task_id, text);
    // Another conversation goes on as well, and waits its turn to be read. Its
    // title does not: that is another file. The title of the one that is read
    // would have to wait for it, and is not asked for.
    for ([_][]const u8{ "Turn 11", "Turn 12" }) |text| try rig.say(other, text);
    try rig.nameAndWait(other, "Another name");
    try rig.host.control.renameTask(task_id, "A name of my own");
    for (0..10) |_| try rig.pass();
    try std.testing.expectEqual(null, rig.task(task_id).shared_progress.asking);
    try std.testing.expect(stuck.last_waiting.load(.acquire));
    try std.testing.expectEqual(asked, stuck.last_reads.load(.acquire));
    try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);
    try std.testing.expect(rig.binding(other).?.own == null);
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04", "Turn 05" });

    // What comes back is of no version there is any more. The last one is read
    // then, and those between never are.
    stuck.last_goes.set(io);
    try rig.untilRead(task_id);
    try rig.untilRead(other);
    try std.testing.expectEqual(10, rig.binding(task_id).?.own.?.count);
    try std.testing.expectEqual(4, rig.binding(other).?.own.?.count);
    try std.testing.expectEqual(asked + 2, stuck.last_reads.load(.acquire));
    try rig.untilTitled(task_id);
}

test "messages one after the other have the last one read once or twice, and every turn is MetaWork's own" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.max_runs = 32;
    try rig.waitsToRead();
    const task_id = try rig.create();
    var text: [16]u8 = undefined;
    for (1..21) |turn| try rig.say(task_id, try std.fmt.bufPrint(&text, "Turn {d:0>2}", .{turn}));
    try rig.untilRead(task_id);
    const reads = stuck.last_reads.load(.acquire);
    errdefer std.debug.print("read {d} times\n", .{reads});
    try std.testing.expect(reads == 1 or reads == 2);
    try std.testing.expectEqual(40, try rig.confirmed(task_id));
    try rig.expectAllOwn(task_id);
    for (rig.task(task_id).durable.runs) |entry| if (entry) |run| try std.testing.expectEqual(.saved, run.shared_copy);
}

test "what was said just before others get the conversation is known as MetaWork's own, unless the disk does not answer" {
    for ([_]bool{ true, false }) |answers| {
        errdefer std.debug.print("the disk answers: {}\n", .{answers});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.last_goes.set(io);
        try rig.waitsToRead();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        if (!answers) stuck.hold_last.store(.unread, .release);
        rig.readsNoneByItself();
        // Only a disk that does not answer is to be waited for in vain.
        if (answers) rig.host.control.task_runtime.shared_tail_wait_ms = Rig.long_ms;
        try rig.say(task_id, "Turn 01");
        try std.testing.expectEqual(0, stuck.last_reads.load(.acquire));
        try std.testing.expect(rig.binding(task_id).?.own == null);
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        const asked = std.Io.Timestamp.now(io, .awake);
        try rig.takeElsewhere(&metacodes, &id);
        const waited = asked.durationTo(.now(io, .awake)).toMilliseconds();
        try std.testing.expect(waited < 5_000);
        try std.testing.expectEqual(1, stuck.last_reads.load(.acquire));
        if (answers) try std.testing.expectEqual(2, try rig.confirmed(task_id)) else {
            try std.testing.expect(waited >= rig.host.control.task_runtime.shared_tail_wait_ms - 100 and stuck.last_waiting.load(.acquire));
        }
        try metacodes.run(1, "Turn 02");
        try metacodes.close();
        try metacodes.finish();
        // What comes back now is of no version there is any more.
        stuck.last_goes.set(io);
        while (rig.task(task_id).shared_tail_reading) try rig.pass();
        try std.testing.expectEqual(@as(?u64, if (answers) 2 else null), if (rig.binding(task_id).?.own) |own| own.count else null);
        _ = try rig.watch(task_id, news);
        try rig.say(task_id, "Turn 03");
        try rig.expectLastTurns("Turn 01,Turn 02,Turn 03");
        const segments = rig.task(task_id).durable.foreign_segments.items;
        try std.testing.expectEqual(1, segments.len);
        try std.testing.expect(segments[0].kind == .metacodes and segments[0].first_message == 2 and segments[0].last_message == 3);
    }
}

test "a turn nothing was read of yet is MetaWork's own after quitting, a crash, a new title, and a night's sleep" {
    for ([_]enum { quits, crashes, crashes_and_others_go_on, renamed, slept }{ .quits, .crashes, .crashes_and_others_go_on, .renamed, .slept }) |next| {
        errdefer std.debug.print("{t}\n", .{next});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.last_goes.set(io);
        try rig.waitsToRead();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        rig.readsNoneByItself();
        for ([_][]const u8{ "Turn 01", "Turn 02" }) |text| try rig.say(task_id, text);
        try std.testing.expectEqual(0, stuck.last_reads.load(.acquire));
        try rig.untilWritten();
        switch (next) {
            .quits => {
                try rig.restart();
                // It was read before the history was written for the last time.
                try std.testing.expectEqual(4, try rig.confirmed(task_id));
            },
            .crashes, .crashes_and_others_go_on => {
                try rig.keepStore();
                rig.close();
                try rig.dir.deleteTree(io, "store");
                try rig.copyStore("kept", "store");
                if (next == .crashes_and_others_go_on) try rig.writeElsewhere(&id, "Turn 03");
                try rig.open();
                _ = try rig.watch(task_id, if (next == .crashes) Rig.canSend else news);
            },
            .renamed => {
                try rig.nameAndWait(task_id, "A name of my own");
                try std.testing.expectEqual(0, stuck.last_reads.load(.acquire));
                rig.readsAsUsual();
                try rig.untilRead(task_id);
                try rig.expectAllOwn(task_id);
            },
            .slept => {
                stuck.hold_last.store(.unread, .release);
                rig.host.control.shared_tails.slept_ms += 8 * std.time.ms_per_hour;
                try rig.pass();
                // While awake nothing would ask for it for ten minutes.
                const began = std.Io.Timestamp.now(io, .awake);
                while (!stuck.last_waiting.load(.acquire)) try rig.passSince(began, task_id, "the last message to be asked for");
                // The next message does not wait for a disk that is not back.
                try rig.say(task_id, "Turn 03");
                try std.testing.expect(stuck.last_waiting.load(.acquire));
                stuck.last_goes.set(io);
            },
        }
        rig.readsAsUsual();
        try rig.say(task_id, "Turn 04");
        const others = rig.task(task_id).durable.foreign_segments.items;
        try std.testing.expectEqual(@as(usize, if (next == .crashes_and_others_go_on) 1 else 0), others.len);
        if (others.len == 1) try std.testing.expect(others[0].first_message == 4 and others[0].last_message == 5);
        try rig.untilRead(task_id);
        try std.testing.expectEqual(@as(u64, if (next == .crashes_and_others_go_on or next == .slept) 8 else 6), try rig.confirmed(task_id));
    }
}

test "a turn nothing was read of yet is read on quitting, also where no time was left to let go of its conversation" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.waitsToRead();
    const tasks = [_]u64{ try rig.create(), try rig.create() };
    rig.readsNoneByItself();
    for (tasks, [_][]const u8{ "Turn 01", "Turn 11" }) |task_id, text| try rig.say(task_id, text);
    for (tasks) |task_id| try std.testing.expect(rig.binding(task_id).?.own == null);
    // All of it goes to the first one (`shared_holder.quit_limit_ms`).
    stuck.yield_takes_ms = 3_100;
    try rig.restart();
    for (tasks) |task_id| {
        errdefer std.debug.print("Task {d}\n", .{task_id});
        try std.testing.expectEqual(2, try rig.confirmed(task_id));
    }
}

test "an edit begins no reading, waits a moment for one under way, and is not held up by one that does not end" {
    for ([_]enum { not_begun, ends, never_ends }{ .not_begun, .ends, .never_ends }) |reading| {
        errdefer std.debug.print("the reading: {t}\n", .{reading});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.last_goes.set(io);
        try rig.waitsToRead();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        const tasks = &rig.host.control.task_runtime;
        if (reading == .not_begun) rig.readsNoneByItself();
        // How long an edit waits is the app's own where the reading never ends.
        // Where it does the case says when, and no edit gives up before.
        if (reading == .ends) tasks.shared_tail_wait_ms = Rig.long_ms;
        for ([_][]const u8{ "Turn 01", "Turn 02" }) |text| try rig.say(task_id, text);
        const edited = Rig.latestRun(rig.task(task_id));
        if (reading != .not_begun) {
            stuck.hold_last.store(.unread, .release);
            const began = std.Io.Timestamp.now(io, .awake);
            while (!stuck.last_waiting.load(.acquire)) try rig.passSince(began, task_id, "the last message to be asked for");
        }
        const asked = std.Io.Timestamp.now(io, .awake);
        try std.testing.expectEqual(.accepted, (try rig.host.control.editTaskInput("edit", task_id, edited, .{ .text = "Turn 03" })).outcome);
        switch (reading) {
            .not_begun => {},
            .ends => {
                for (0..20) |_| try rig.pass();
                try std.testing.expectEqual(edited, Rig.latestRun(rig.task(task_id)));
                stuck.last_goes.set(io);
            },
            // Not before its time, by the clock the app goes by.
            .never_ends => {
                while (Rig.latestRun(rig.task(task_id)) == edited) try rig.passSince(asked, task_id, "the edit to begin");
                const waited = tasks.shared_tail_ms - rig.task(task_id).shared_tail_began_ms;
                errdefer std.debug.print("it began {d} ms after the reading\n", .{waited});
                try std.testing.expect(waited >= tasks.shared_tail_wait_ms and stuck.last_waiting.load(.acquire));
            },
        }
        try std.testing.expect(try rig.settled(task_id, "edit", edited));
        const took = asked.durationTo(.now(io, .awake)).toMilliseconds();
        errdefer std.debug.print("it took {d} ms\n", .{took});
        try std.testing.expect(took < 5_000);
        if (reading == .never_ends) try std.testing.expect(stuck.last_waiting.load(.acquire));
        if (reading == .not_begun) try std.testing.expectEqual(0, stuck.last_reads.load(.acquire));
        try rig.expectLastTurns("Turn 01,Turn 03");
        stuck.last_goes.set(io);
        if (reading == .not_begun) rig.readsAsUsual();
        try rig.untilRead(task_id);
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03" });
        try rig.expectAllOwn(task_id);
    }
}

test "an edit, a turn tried again and a Task that leaves a large copy come out the same whatever the last reading said" {
    for ([_]@FieldType(Stuck, "last_says"){ .as_it_is, .nothing, .another_version, .failed }) |says| {
        for ([_]enum { edited, tried_again, too_large }{ .edited, .tried_again, .too_large }) |next| {
            errdefer std.debug.print("the reading: {t}, then {t}\n", .{ says, next });
            var rig: Rig = undefined;
            try rig.init();
            defer rig.deinit();
            // Opening a conversation reads one message too: none is opened from
            // here on. The long turn is what crosses the line.
            if (next == .too_large) {
                rig.large_copy_bytes = 8 * 1024;
                try rig.restart();
            }
            stuck.last_says = says;
            defer stuck.last_says = .as_it_is;
            const task_id = try rig.create();
            const id = rig.binding(task_id).?.session_id;
            try rig.say(task_id, "Turn 01");
            try std.testing.expectEqual(says == .as_it_is, rig.binding(task_id).?.own != null);
            switch (next) {
                .edited => {
                    try rig.say(task_id, "Turn 02");
                    _ = try rig.edit(task_id, Rig.latestRun(rig.task(task_id)), "Turn 03");
                    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03" });
                },
                .tried_again => {
                    try rig.provider.call("Bash", "{\"command\":\"echo once\"}");
                    try rig.provider.cut();
                    const failed = try rig.sayAndFail(task_id, "breaks-off", "Turn 03");
                    try rig.provider.mend();
                    try std.testing.expectEqual(.accepted, (try rig.host.control.recoverTaskRun(task_id, failed, "again", .retry)).outcome);
                    try std.testing.expect(try rig.settled(task_id, "again", failed));
                },
                .too_large => {
                    try rig.say(task_id, "Turn 03" ++ " and a good deal more" ** 500);
                    try rig.untilAlone(task_id);
                    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03" });
                },
            }
            try rig.say(task_id, "Turn 04");
            try rig.expectLastTurns("Turn 01,Turn 03,Turn 04");
            try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
        }
    }
}

test "a shared copy that is about to be left is not read" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.large_copy_bytes = 1;
    try rig.waitsToRead();
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    try rig.untilAlone(task_id);
    for (0..20) |_| try rig.pass();
    try std.testing.expectEqual(0, stuck.last_reads.load(.acquire));
    try rig.say(task_id, "Turn 02");
    try rig.expectLastTurns("Turn 01,Turn 02");
}

test "a model is changed at once while a last message is still being read" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    defer stuck.last_goes.set(io);
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    stuck.hold_last.store(.unread, .release);
    try rig.say(task_id, "Turn 02");
    try std.testing.expect(stuck.last_waiting.load(.acquire));
    // The turn itself is in the history. Only the reading goes on, and may for
    // long: it keeps nothing from being written.
    try rig.untilWritten();
    const control = &rig.host.control;
    try addModel(control, 0, .{ .id = narrow_model, .metadata = .{ .max_input_tokens = 60_000, .max_output_tokens = 4_096 } });
    const provider = control.modelsView().custom_providers[0];
    try std.testing.expect(!try rig.chooseModel(task_id, .{ .source_id = provider.id, .model_id = narrow_model }, provider.source_generation, provider.catalog_generation));
    try std.testing.expect(stuck.last_waiting.load(.acquire));
    try std.testing.expectEqualStrings(narrow_model, rig.task(task_id).durable.model_intent.?.model_id);
}

test "a message added to a turn is part of that turn, also where neither was counted yet" {
    for ([_]enum { nobody, metacodes }{ .nobody, .metacodes }) |goes_on| {
        errdefer std.debug.print("goes on: {t}\n", .{goes_on});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.last_goes.set(io);
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        const first = Rig.latestRun(rig.task(task_id));
        // Where nobody else writes, a checkpoint would say whose it all is.
        if (goes_on == .nobody) rig.host.control.checkpoint_store_health.store(.outcome_unknown, .release);
        stuck.hold_last.store(.unread, .release);
        // The turn asks to write a file. The message comes before that is done,
        // and so before the answer.
        try rig.provider.write(try std.fs.path.join(arena, &.{ rig.root, "added.txt" }));
        try rig.provider.hold();
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("under-way", task_id, .{ .text = "Turn 02" })).outcome);
        const sent = std.Io.Timestamp.now(io, .awake);
        while (rig.task(task_id).runtime.active_operation != .run) try rig.passSince(sent, task_id, "the turn to begin");
        try rig.provider.untilAsked("Turn 02");
        try rig.insert(task_id, "added", "Turn 03");
        try rig.provider.release();
        try std.testing.expect(try rig.settled(task_id, "under-way", first));
        const second = Rig.latestRun(rig.task(task_id));
        try std.testing.expectEqual(.adopted, rig.runOf(task_id, second).additional_inputs[0].?.state);
        try rig.say(task_id, "Turn 04");
        const fourth = Rig.latestRun(rig.task(task_id));
        try std.testing.expect(fourth != second);
        // Both turns are saved, and neither is counted.
        try std.testing.expect(stuck.last_waiting.load(.acquire));
        try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);
        const total = (try rig.readCopy(arena, task_id, 0)).total;

        // As a crash leaves it: quitting reads what is left, and counts it.
        try rig.keepStore();
        switch (goes_on) {
            .nobody => {
                try rig.crashedThen();
                _ = try rig.watch(task_id, Rig.canSend);
            },
            .metacodes => {
                rig.close();
                try rig.writeElsewhere(&id, "Turn 05");
                try rig.crashedThen();
                _ = try rig.watch(task_id, news);
            },
        }
        try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);
        try rig.say(task_id, "Turn 06");
        const segments: []const shared_session.Segment = rig.task(task_id).durable.foreign_segments.items;
        if (goes_on == .nobody)
            try std.testing.expectEqual(0, segments.len)
        else
            try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{.{ .after_run_id = fourth, .first_message = total, .last_message = total + 1, .kind = .metacodes }}), segments);
        for ([_]u64{ first, second, fourth }) |run_id| try std.testing.expectEqual(.saved, rig.runOf(task_id, run_id).shared_copy);
        try std.testing.expectEqual((try rig.readCopy(arena, task_id, 0)).total, rig.binding(task_id).?.own.?.count);
    }
}

test "whoever asks for the conversation has it before its last message is read, and what comes back late is taken only while it is true" {
    for ([_]enum { nothing_new, gone_on, gone_on_and_shown }{ .nothing_new, .gone_on, .gone_on_and_shown }) |then| {
        errdefer std.debug.print("{t}\n", .{then});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.last_goes.set(io);
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        // Before anybody wrote behind it, or only now.
        stuck.hold_last.store(if (then == .gone_on) .unread else .answered, .release);
        try rig.say(task_id, "Turn 02");
        const second = Rig.latestRun(rig.task(task_id));
        const asked = std.Io.Timestamp.now(io, .awake);
        try rig.takeElsewhere(&metacodes, &id);
        try std.testing.expect(asked.durationTo(.now(io, .awake)).toMilliseconds() < 15_000);
        try std.testing.expect(stuck.last_waiting.load(.acquire));
        try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);
        if (then != .nothing_new) try metacodes.run(1, "Turn 03");
        if (then == .gone_on_and_shown) {
            // Until it has asked whether somebody waits it cannot be asked itself.
            var arena: std.heap.ArenaAllocator = .init(allocator);
            defer arena.deinit();
            try std.testing.expectEqual(null, try metacodes.poll(arena.allocator(), 0));
            const seen = try rig.watch(task_id, Rig.canTakeOver);
            try std.testing.expectEqual(6, seen.content.?.total);
        }
        stuck.last_goes.set(io);
        try rig.untilRead(task_id);
        const known: u64 = if (then == .nothing_new) 4 else 2;
        try std.testing.expectEqual(known, rig.binding(task_id).?.own.?.count);
        // What they wrote stays on screen.
        if (then == .gone_on_and_shown) {
            for (0..5) |_| try rig.pass();
            try std.testing.expectEqual(6, rig.task(task_id).shared_shown.?.content.?.total);
        }
        try metacodes.close();
        try metacodes.finish();

        // However much of it was known, each has what it wrote.
        if (then == .nothing_new) _ = try rig.watch(task_id, free) else _ = try rig.watch(task_id, news);
        try rig.say(task_id, "Turn 04");
        const total: u64 = if (then == .nothing_new) 6 else 8;
        try std.testing.expectEqual(total, rig.binding(task_id).?.own.?.count);
        try std.testing.expectEqual(.saved, rig.runOf(task_id, second).shared_copy);
        const segments: []const shared_session.Segment = rig.task(task_id).durable.foreign_segments.items;
        if (then == .nothing_new) {
            try std.testing.expectEqual(0, segments.len);
            try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 04" });
        } else {
            try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{.{ .after_run_id = second, .first_message = 4, .last_message = 5, .kind = .metacodes }}), segments);
            try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });
        }
    }
}

test "what was read of a turn is not taken once that turn is edited" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    defer stuck.last_goes.set(io);
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    // The answer is there, and says four messages. Nobody has heard it yet.
    stuck.hold_last.store(.answered, .release);
    try rig.say(task_id, "Turn 02");
    const second = Rig.latestRun(rig.task(task_id));
    try std.testing.expect(stuck.last_waiting.load(.acquire));
    try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);

    try rig.provider.hold();
    // The edited turn is not saved before its end.
    stuck.hold_after_rewind = .{ .rig = &rig, .id = &id };
    try std.testing.expectEqual(.accepted, (try rig.host.control.editTaskInput("edited-meanwhile", task_id, second, .{ .text = "Turn 12" })).outcome);
    const began = std.Io.Timestamp.now(io, .awake);
    while (Rig.latestRun(rig.task(task_id)) == second) try rig.passSince(began, task_id, "the edited turn to begin");
    try rig.provider.untilAsked("Turn 12");
    try rig.expectConversation(&id, &.{"Turn 01"});
    try rig.letCopyGo(&id);
    stuck.last_goes.set(io);
    try rig.untilRead(task_id);
    // The copy has two messages, and that is what is said of it.
    try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);
    try std.testing.expectEqual(.rewound, rig.runOf(task_id, second).shared_copy);
    try rig.provider.release();
    try std.testing.expect(try rig.settled(task_id, "edited-meanwhile", second));
    try std.testing.expectEqual(4, rig.binding(task_id).?.own.?.count);
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 12" });
}

test "a session that never held more than its lock is made again under the same id" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // Where Core puts this Workspace's sessions, by one that is whole.
    const first = try rig.create();
    try rig.say(first, "Turn 01");
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const whole = try rig.saved(arena.allocator());
    try std.testing.expectEqual(1, whole.len);
    const project = std.fs.path.dirname(whole[0]).?;

    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    const directory = try std.fs.path.join(arena.allocator(), &.{ "shared", "projects", project, &id });
    try rig.dir.createDirPath(io, directory);
    try rig.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(arena.allocator(), &.{ directory, "session.lock" }), .data = "" });
    try rig.restart();
    try std.testing.expectEqualStrings(&id, &rig.binding(task_id).?.session_id);
    try rig.say(task_id, "Turn 02");
    try std.testing.expect(rig.binding(task_id).?.published);
    try rig.expectSaved(&.{ std.fs.path.basename(whole[0]), &id });
}

test "a session whose first Run was cut short is given up only when the directory was read not to have it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    // As the crash would have left the record: the Run is there, the word that
    // it was saved is not, and no checkpoint has it.
    rig.binding(task_id).?.published = false;
    rig.task(task_id).durable.checkpoint_anchor = .none;
    const unmade = try rig.host.control.unmadeSharedSessions(allocator);
    defer {
        for (unmade) |session| allocator.free(session.root);
        allocator.free(unmade);
    }
    try std.testing.expectEqual(1, unmade.len);
    try std.testing.expectEqualStrings(&id, &unmade[0].session_id);
    try std.testing.expectEqualStrings(rig.shared, unmade[0].root);

    rig.host.control.settleUnmadeSharedSession(&unmade[0], .unknown);
    try std.testing.expect(!rig.binding(task_id).?.published);
    // Its Session is open: a look that began before that says nothing of it.
    rig.host.control.settleUnmadeSharedSession(&unmade[0], .absent);
    try std.testing.expect(rig.binding(task_id) != null);
    rig.host.control.settleUnmadeSharedSession(&unmade[0], .present);
    try std.testing.expect(rig.binding(task_id).?.published);

    rig.task(task_id).durable.checkpoint_anchor = .available;

    const draftless = try rig.create();
    rig.new_tasks_share = false;
    try rig.restart();
    // Closed now, read to be gone, and with no checkpoint to make it from. The
    // Task and its Run stay, and whoever has it on screen is told.
    rig.binding(task_id).?.published = false;
    rig.task(task_id).durable.checkpoint_anchor = .none;
    _ = try rig.look(task_id);
    rig.host.control.settleUnmadeSharedSession(&unmade[0], .absent);
    try std.testing.expectEqual(.none, std.meta.activeTag(rig.task(task_id).durable.shared));
    try std.testing.expect(rig.task(task_id).sharing == .closed and rig.task(task_id).sharing_ended);
    try std.testing.expect(rig.host.control.actOnShared(task_id, .dismiss));
    try std.testing.expect(!rig.task(task_id).sharing_ended and !rig.host.control.actOnShared(task_id, .dismiss));
    try std.testing.expect(Rig.latestRun(rig.task(task_id)) != 0);
    try std.testing.expect(rig.binding(draftless) != null);
}

test "a shared Task whose checkpoint is gone goes on from the shared copy, and only one without a copy is said to be lost" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const shared = try rig.create();
    const id = rig.binding(shared).?.session_id;
    rig.new_tasks_share = false;
    const alone = try rig.create();
    var paths: [2][160]u8 = undefined;
    var gone: [2][]const u8 = undefined;
    for ([_]u64{ shared, alone }, &paths, &gone) |task_id, *storage, *path| {
        for ([_][]const u8{ "Turn 01", "Turn 02" }) |text| try rig.say(task_id, text);
        const blob = rig.task(task_id).durable.checkpoint.?.blob;
        path.* = try std.fmt.bufPrint(storage, "store/{d}/{d}-{s}.ckpt", .{ task_id, blob.generation, std.fmt.bytesToHex(blob.digest, .lower) });
    }
    rig.close();
    for (gone) |path| try rig.dir.deleteFile(io, path);
    try rig.open();

    // As the Renderer's own test reads it.
    const lost = std.mem.trim(u8, options.conversation_lost, "{}\r\n");
    const buffer = try allocator.alloc(u8, 1024 * 1024);
    defer allocator.free(buffer);
    // The start reads neither: each finds it out when it goes on.
    for ([_]u64{ shared, alone }) |task_id| {
        try std.testing.expectEqual(.available, rig.task(task_id).durable.checkpoint_anchor);
        const view = try rig.host.control.writeViewFixture(buffer, .{ .task_id = task_id });
        try std.testing.expect(std.mem.indexOf(u8, view, lost) == null);
    }
    try std.testing.expectEqual(.checkpoint_unavailable, try rig.sayRefused(alone, "Turn 03"));
    try std.testing.expectEqual(.blob_missing, rig.task(alone).durable.checkpoint_anchor);
    const view = try rig.host.control.writeViewFixture(buffer, .{ .task_id = alone });
    try std.testing.expect(std.mem.indexOf(u8, view, lost) != null);
    try rig.say(shared, "Turn 03");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
}

test "a Task from before sharing goes on from its checkpoint and never reaches the shared directory" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.new_tasks_share = false;
    const old = try rig.create();
    try rig.say(old, "Turn 01");
    try rig.expectSaved(&.{});
    // The next version shares new Tasks.
    rig.new_tasks_share = true;
    try rig.restart();
    try rig.say(old, "Turn 02");
    const task = rig.task(old);
    try std.testing.expectEqual(.none, std.meta.activeTag(task.durable.shared));
    for (task.durable.runs) |entry| if (entry) |run| {
        try std.testing.expectEqual(.unknown, run.shared_copy);
        try std.testing.expect(!run.shared_copy.awaitsSave());
    };
    try rig.expectSaved(&.{});
}

test "new Tasks keep out of the shared directory when told to, while a shared one goes on in it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const shared = try rig.create();
    const id = rig.binding(shared).?.session_id;
    rig.new_tasks_share = false;
    const alone = try rig.create();
    try std.testing.expect(rig.binding(alone) == null);
    try rig.say(alone, "Turn 01");
    try rig.say(shared, "Turn 02");
    try rig.say(shared, "Turn 03");
    try rig.expectSaved(&.{&id});
    try std.testing.expectEqual(4, rig.binding(shared).?.own.?.count);
    try std.testing.expectEqual(.none, std.meta.activeTag(rig.task(alone).durable.shared));
}

test "a Task a schedule creates is not shared" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const person = try rig.create();
    try std.testing.expect(rig.binding(person) != null);
    const facts = &rig.task(person).durable;
    const scheduled = try rig.host.control.createTaskInWorkspace(
        facts.workspace_id,
        facts.workspace_epoch,
        try control_api.TestSupport.fixtureModelSelection(&rig.host.control),
        null,
        null,
        .{ .noninteractive = .full_access },
    );
    try std.testing.expectEqual(.none, std.meta.activeTag(rig.task(scheduled).durable.shared));
    // It has its Session at once, as before.
    try std.testing.expect(rig.task(scheduled).runtime.hasAttachedSession());
    try rig.expectSaved(&.{});
}

test "a Task whose session id was not saved is created all the same, sharing nothing" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // Its Workspace is known, so the next write is the one with the id.
    const facts = &rig.task(try rig.create()).durable;
    const workspace: struct { id: u64, epoch: u64 } = .{ .id = facts.workspace_id, .epoch = facts.workspace_epoch };
    rig.host.refusing.refuse_next = true;
    const task_id = try rig.host.control.createTaskInWorkspace(workspace.id, workspace.epoch, try control_api.TestSupport.fixtureModelSelection(&rig.host.control), null, null, .{ .interactive = .full_access });
    try std.testing.expect(!rig.host.refusing.refuse_next);
    try std.testing.expectEqual(.none, std.meta.activeTag(rig.task(task_id).durable.shared));
    try rig.expectSaved(&.{});
}

test "a Task made while the history is being written is shared, and its session is made once the history names it" {
    for ([_]bool{ false, true }) |ends_before| {
        errdefer std.debug.print("ends before its id is saved: {}\n", .{ends_before});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const first = try rig.create();
        try rig.keepStore();
        try rig.holdHistory(first);
        const task_id = try rig.createBeside(first);
        const id = (rig.binding(task_id) orelse return error.NotShared).session_id;
        try std.testing.expect(!rig.task(task_id).sharing_ended);
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("waits", task_id, .{ .text = "Turn 01" })).outcome);
        for (0..50) |_| try rig.pass();
        // No session is there that no Task names.
        try rig.expectSaved(&.{});
        if (ends_before) {
            try rig.crashedThen();
            try std.testing.expect(rig.host.control.testTask(task_id) == null);
            try rig.expectSaved(&.{});
            continue;
        }
        rig.host.refusing.letGo();
        // The very moment it is there the history on the disk names it.
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) : (try rig.passSince(began, task_id, "the session to be made")) {
            var arena: std.heap.ArenaAllocator = .init(allocator);
            defer arena.deinit();
            if ((try rig.saved(arena.allocator())).len != 0) break;
        }
        try rig.host.refusing.stopBetweenWrites();
        try rig.copyStore("store", "kept");
        rig.host.refusing.letGo();
        try std.testing.expect(try rig.settled(task_id, "waits", 0));
        try rig.expectConversation(&id, &.{"Turn 01"});
        try rig.crashedThen();
        try std.testing.expectEqualStrings(&id, &rig.binding(task_id).?.session_id);
        try rig.expectSaved(&.{&id});
    }
}

test "a Task made while another one's approval mode changes is shared" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const first = try rig.create();
    try rig.say(first, "Turn 01");
    try rig.restart();
    // Nobody has its conversation open, so the change waits for that.
    const changing = rig.task(first);
    _ = try rig.host.control.setApprovalMode(first, .manual, changing.durable.binding_epoch, changing.durable.approval_revision);
    const task_id = try rig.createBeside(first);
    try std.testing.expect(changing.approval_change != null);
    const id = (rig.binding(task_id) orelse return error.NotShared).session_id;
    try rig.say(task_id, "Turn 11");
    try rig.expectConversation(&id, &.{"Turn 11"});
    const began = std.Io.Timestamp.now(io, .awake);
    while (changing.approval_change != null) try rig.passSince(began, first, "the mode to change");
    try std.testing.expectEqual(.completed, changing.approval_result.?.outcome);
}

test "a Task made while the history takes what opened another one is shared" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const first = try rig.create();
    const first_id = rig.binding(first).?.session_id;
    try rig.say(first, "Turn 01");
    try rig.restart();
    const history = &rig.host.refusing;
    const before = Rig.latestRun(rig.task(first));
    history.hold.store(true, .release);
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("goes-on", first, .{ .text = "Turn 02" })).outcome);
    const began = std.Io.Timestamp.now(io, .awake);
    while (true) : (try rig.passSince(began, first, "what opened it to be written")) {
        if (!history.held.load(.acquire)) continue;
        if (rig.task(first).runtime.restore_job) |job| if (job.binding_commit != .not_started) break;
        try history.letOneGo();
    }
    const task_id = try rig.createBeside(first);
    const id = (rig.binding(task_id) orelse return error.NotShared).session_id;
    history.letGo();
    try std.testing.expect(try rig.settled(first, "goes-on", before));
    try rig.expectConversation(&first_id, &.{ "Turn 01", "Turn 02" });
    try rig.say(task_id, "Turn 11");
    try rig.expectConversation(&id, &.{"Turn 11"});
}

test "a Task whose session the history cannot name shares nothing, says so, and can be written in at once" {
    for ([_]enum { refused, unread }{ .refused, .unread }) |why| {
        errdefer std.debug.print("{t}\n", .{why});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const first = try rig.create();
        const control = &rig.host.control;
        switch (why) {
            .refused => rig.host.refusing.refuse_all.store(true, .release),
            .unread => control.history_writer.health = .corrupt,
        }
        const task_id = try rig.createBeside(first);
        try rig.expectNotSharedTold(task_id);
        // The history has nothing to do with whether it can be written in.
        try std.testing.expectEqual(.accepted, (try control.sendInput("alone", task_id, .{ .text = "Turn 01" })).outcome);
        try rig.untilAnswered(task_id);
        try rig.expectSaved(&.{});
        try std.testing.expect(control.actOnShared(task_id, .dismiss) and !rig.task(task_id).sharing_ended);
        if (why != .refused) continue;
        // A separate Task is made anew as well, and still has all it starts with.
        const separate = try control.createSeparateTask(try control_api.TestSupport.fixtureModelSelection(control), .full_access, .{ .by_task = first, .by_run = 1, .reasoning_effort = .unset, .title = "Beside", .first = .{ .text = "Turn 01" } });
        try std.testing.expect(rig.binding(separate) == null);
        try std.testing.expectEqualStrings("Beside", rig.task(separate).durable.title);
        try std.testing.expectEqual(first, rig.task(separate).durable.started_by.?.task_id);
        try rig.untilAnswered(separate);
    }
}

test "a Task whose id the history was too busy for, and then refuses, goes on alone with its first message" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const first = try rig.create();
    try rig.holdHistory(first);
    const task_id = try rig.createBeside(first);
    try std.testing.expect(rig.binding(task_id) != null);
    rig.host.refusing.refuse_for = rig.task(task_id);
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("alone", task_id, .{ .text = "Turn 01" })).outcome);
    rig.host.refusing.letGo();
    try std.testing.expect(try rig.settled(task_id, "alone", 0));
    try rig.expectNotSharedTold(task_id);
    try rig.expectSaved(&.{});
}

/// The history takes nothing from before a Task is made, or from when it is
/// made as a shared one. Its first message is answered all the same, and once
/// the history takes writes again it has the Task, which goes on.
fn goesOnAlone(fault: enum { full_before, full_since }) !void {
    errdefer std.debug.print("{t}\n", .{fault});
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const first = try rig.create();
    const history = &rig.host.refusing;
    const writer = &rig.host.control.history_writer;
    // The next write is the one with the new Task.
    try rig.untilWritten();
    switch (fault) {
        .full_before => history.refuse_all.store(true, .release),
        .full_since => try rig.holdHistory(first),
    }
    const task_id = try rig.createBeside(first);
    try std.testing.expectEqual(fault != .full_before, rig.binding(task_id) != null);
    if (fault == .full_since) history.refuse_all.store(true, .release);
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("alone", task_id, .{ .text = "Turn 01" })).outcome);
    history.letGo();
    try rig.untilAnswered(task_id);
    try rig.expectNotSharedTold(task_id);
    try std.testing.expect(!writer.health.operational());

    history.refuse_all.store(false, .release);
    try rig.say(task_id, "Turn 02");
    try std.testing.expectEqual(.ready, writer.health);
    try rig.restart();
    try std.testing.expectEqual(.none, std.meta.activeTag(rig.task(task_id).durable.shared));
    try rig.say(task_id, "Turn 03");
    try rig.expectLastTurns("Turn 01,Turn 02,Turn 03");
    try rig.expectSaved(&.{});
}

test "a Task made on a full disk is answered, and is kept and goes on once there is room" {
    try goesOnAlone(.full_before);
}

test "a Task made just before the disk is full is answered, and is kept and goes on once there is room" {
    try goesOnAlone(.full_since);
}

test "the first message of a Task waits while nobody can tell whether the history has that, and goes out by itself into a shared conversation" {
    for ([_]bool{ false, true }) |landed| {
        errdefer std.debug.print("the history has it: {}\n", .{landed});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const first = try rig.create();
        // The next write is the one with the new Task.
        try rig.untilWritten();
        const history = &rig.host.refusing;
        history.landed = landed;
        history.unread.store(true, .release);
        const task_id = try rig.createBeside(first);
        const id = (rig.binding(task_id) orelse return error.NotShared).session_id;
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("waits", task_id, .{ .text = "Turn 01" })).outcome);
        const began = std.Io.Timestamp.now(io, .awake);
        while (history.read_in_vain.load(.acquire) < 3) try rig.passSince(began, task_id, "the history to be read back");
        for (0..20) |_| try rig.pass();
        // It says what it waits for, and nothing was given up.
        const message = try messageOf(&rig, task_id, "waits");
        try std.testing.expectEqual(.waiting, message.state);
        try std.testing.expectEqual(.history_blocked, message.waiting_reason.?);
        try std.testing.expectEqual(.outcome_unknown, rig.host.control.history_writer.health);
        try std.testing.expect(rig.binding(task_id) != null and !rig.task(task_id).sharing_ended);
        try rig.expectSaved(&.{});

        history.unread.store(false, .release);
        try std.testing.expect(try rig.settled(task_id, "waits", 0));
        try rig.expectConversation(&id, &.{"Turn 01"});
        try rig.goesOnAfterRestart(task_id, &.{"Turn 01"}, "Turn 02");
    }
}

test "a connector's tool is used in a shared Task, and what it answered is there after a restart, as the connector is" {
    var connector: Connector = undefined;
    try connector.start();
    defer connector.deinit();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.connector = &connector;
    try rig.restart();
    const task_id = try rig.create();
    try rig.provider.call("mcp__echoes__", "{\"text\":\"echoed first\"}");
    try rig.say(task_id, "Turn 01");
    try rig.provider.expectResult("echoed first");
    try rig.provider.call("mcp__echoes__", "{\"text\":\"echoed next\"}");
    try rig.goesOnAfterRestart(task_id, &.{"Turn 01"}, "Turn 02");
    for ([_][]const u8{ "echoed first", "echoed next" }) |text| try rig.provider.expectResult(text);
}

/// The connector's tools being listed again, which does not end by itself.
const Listing = struct {
    folder: std.testing.TmpDir,
    gate: []u8,

    fn init(self: *Listing) !void {
        self.folder = std.testing.tmpDir(.{});
        errdefer self.folder.cleanup();
        const root = try self.folder.dir.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(root);
        self.gate = try std.fs.path.join(allocator, &.{ root, "listing" });
        errdefer allocator.free(self.gate);
        try self.folder.dir.writeFile(io, .{ .sub_path = "listing.release", .data = "" });
    }

    fn deinit(self: *Listing) void {
        allocator.free(self.gate);
        self.folder.cleanup();
    }

    const Cause = enum { due, no_longer_good };

    fn begin(self: *Listing, rig: *Rig, cause: Cause) !void {
        try self.folder.dir.deleteFile(io, "listing.release");
        self.folder.dir.deleteFile(io, "listing.waiting") catch |err| if (err != error.FileNotFound) return err;
        const control = &rig.host.control;
        switch (cause) {
            .due => control.onMcpRefreshTimer(),
            .no_longer_good => try std.testing.expect(control.mcp.?.recoverExpiredCatalog()),
        }
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) {
            if (self.folder.dir.access(io, "listing.waiting", .{})) |_| break else |err| if (err != error.FileNotFound) return err;
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NotListedAgain;
            try rig.pass();
        }
        try expectUnderWay(rig);
    }

    fn expectUnderWay(rig: *Rig) !void {
        try std.testing.expect(rig.host.control.mcp.?.hasRefreshJob());
    }

    fn end(self: *Listing, rig: *Rig) !void {
        try self.folder.dir.writeFile(io, .{ .sub_path = "listing.release", .data = "" });
        const began = std.Io.Timestamp.now(io, .awake);
        while (rig.host.control.mcp.?.hasRefreshJob()) {
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.StillListed;
            try rig.pass();
        }
    }
};

test "the first message of a new shared Task stays in the conversation, as the interface shows it, while its Session does not open and a connector does not answer" {
    var listing: Listing = undefined;
    try listing.init();
    defer listing.deinit();
    var connector: Connector = undefined;
    try connector.startGated(listing.gate);
    defer connector.deinit();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.connector = &connector;
    try rig.restart();
    try listing.begin(&rig, .no_longer_good);
    stuck.hold_open.store(true, .release);
    try firstMessageFrom(&rig, "none", "automatic", false);
    try std.testing.expect(stuck.open_goes.isSet());
    try Listing.expectUnderWay(&rig);
}

/// Where AgentCore runs: in this process, or, as in the application, in one of
/// its own.
const wheres = [_]bool{ false, true };

/// What the names a turn has for what the connector offers begin with.
const connector_tool = "mcp__echoes__";
/// How the tool is described that it has from `listing.extra` on.
const added_tool = "Newly discovered tool";

test "the first message of a new shared Task, and the first after a restart, are answered with the connector's tools while those are listed again" {
    for (wheres) |across_link| try answeredWhileListed(across_link);
}

fn answeredWhileListed(across_link: bool) !void {
    errdefer std.debug.print("across the link: {}\n", .{across_link});
    var listing: Listing = undefined;
    try listing.init();
    defer listing.deinit();
    var connector: Connector = undefined;
    try connector.startGated(listing.gate);
    defer connector.deinit();
    var rig: Rig = undefined;
    try rig.initWith(across_link);
    defer rig.deinit();
    rig.connector = &connector;
    var made: ?u64 = null;
    for ([_][]const u8{ "Turn 01", "Turn 03" }, [_][]const u8{ "Turn 02", "Turn 04" }, [_][]const u8{ "echoed first", "echoed next" }) |turn, then, text| {
        errdefer std.debug.print("{s}\n", .{turn});
        try rig.restart();
        try listing.begin(&rig, .due);
        const task_id = made orelse try rig.create();
        made = task_id;
        const call = try std.fmt.allocPrint(allocator, "{{\"text\":\"{s}\"}}", .{text});
        defer allocator.free(call);
        try rig.provider.call("mcp__echoes__", call);
        try rig.say(task_id, turn);
        try rig.provider.expectResult(text);
        // A Session is opened without connectors, and given them once.
        try std.testing.expectEqual(1, stuck.selections.load(.acquire));
        try rig.say(task_id, then);
        try std.testing.expectEqual(1, stuck.selections.load(.acquire));
        try Listing.expectUnderWay(&rig);
        try listing.end(&rig);
    }
}

test "no message waits for a connector that does not answer, and the turn after it has answered has its tools" {
    for (wheres) |across_link| try connectorDoesNotAnswer(across_link);
}

fn connectorDoesNotAnswer(across_link: bool) !void {
    errdefer std.debug.print("across the link: {}\n", .{across_link});
    var listing: Listing = undefined;
    try listing.init();
    defer listing.deinit();
    var connector: Connector = undefined;
    try connector.startGated(listing.gate);
    defer connector.deinit();
    var rig: Rig = undefined;
    try rig.initWith(across_link);
    defer rig.deinit();
    rig.connector = &connector;
    var made: ?u64 = null;
    // The first of a new Task and the one after it, then the first after a
    // restart.
    for ([_][]const []const u8{ &.{ "Turn 01", "Turn 02" }, &.{"Turn 04"} }, [_][]const u8{ "Turn 03", "Turn 05" }) |meanwhile, then| {
        errdefer std.debug.print("before {s}\n", .{then});
        try rig.restart();
        // What was listed before is no longer good, and nothing else is there.
        try listing.begin(&rig, .no_longer_good);
        const task_id = made orelse try rig.create();
        for (meanwhile) |turn| {
            try rig.say(task_id, turn);
            try Listing.expectUnderWay(&rig);
            if (made == null) try std.testing.expect(!(try rig.provider.carried(connector_tool)).anywhere);
        }
        made = task_id;
        try listing.end(&rig);
        const text = if (std.mem.eql(u8, then, "Turn 03")) "echoed late" else "echoed later";
        const call = try std.fmt.allocPrint(allocator, "{{\"text\":\"{s}\"}}", .{text});
        defer allocator.free(call);
        try rig.provider.call("mcp__echoes__", call);
        try rig.say(task_id, then);
        try rig.provider.expectResult(text);
    }
}

/// The user turns the connector off.
fn turnOff(rig: *Rig) !void {
    const control = &rig.host.control;
    try std.testing.expectEqual(.saved, try control.setMcpServerEnabled(control.inspectMcpDesiredConfiguration().?.desired_generation.?, .{ .server_id = connector_id, .enabled = false }));
}

/// The connectors' configuration being applied, which does not end by itself:
/// one of them does not answer.
const Applying = struct {
    listing: Listing,
    silent: Connector,
    preparation: mcp_configuration.Preparation,
    membership: f.lifecycle.McpRuntimeInput,
    port: Stuck.RuntimePort,
    thread: ?std.Thread = null,
    over: std.atomic.Value(bool) = .init(false),

    fn init(self: *Applying) !void {
        self.thread = null;
        try self.listing.init();
        errdefer self.listing.deinit();
        try self.listing.folder.dir.writeFile(io, .{ .sub_path = "listing.armed", .data = "" });
        try self.silent.startGated(self.listing.gate);
    }

    /// Once the app that was launched last is gone.
    fn deinit(self: *Applying) void {
        self.silent.disconnected();
        self.silent.deinit();
        self.listing.deinit();
    }

    /// Of what was applied before, `stays` is still in it. Once for a launch.
    fn begin(self: *Applying, rig: *Rig, stays: []const []const u8) !void {
        const folder = self.listing.folder.dir;
        for ([_][]const u8{ "listing.release", "listing.waiting" }) |name| folder.deleteFile(io, name) catch |err| if (err != error.FileNotFound) return err;
        self.silent.disconnected();
        self.port = rig.host.port();
        self.preparation = try self.silent.approved("silent", 120_000);
        errdefer self.preparation.deinit();
        self.silent.build = try mcp_platform.buildRuntime(io, allocator, &self.preparation, .{ .http_engine = &self.silent.engine });
        const members = try std.mem.concat(allocator, []const u8, &.{ stays, &.{"silent"} });
        defer allocator.free(members);
        self.membership = try self.port.prepareMcpMembership(2, &self.silent.build.?.input.?, members);
        errdefer self.membership.deinit();
        self.over.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, apply, .{self});
        const began = std.Io.Timestamp.now(io, .awake);
        while (true) {
            if (folder.access(io, "listing.waiting", .{})) |_| break else |err| if (err != error.FileNotFound) return err;
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NotApplied;
            try rig.pass();
        }
        try self.expectUnderWay();
    }

    fn apply(self: *Applying) void {
        _ = self.port.applyMcpConfiguration(&self.membership) catch {};
        self.over.store(true, .release);
    }

    fn expectUnderWay(self: *Applying) !void {
        try std.testing.expect(!self.over.load(.acquire));
    }

    /// The connector answers. Also where nothing is applied.
    fn end(self: *Applying) void {
        const thread = self.thread orelse return;
        self.thread = null;
        self.listing.folder.dir.writeFile(io, .{ .sub_path = "listing.release", .data = "" }) catch {};
        thread.join();
        self.membership.deinit();
        self.preparation.deinit();
    }
};

/// Makes room for another Session, for which the one of `task_id` is let go: no
/// other has been idle for longer.
fn letSessionGo(rig: *Rig, task_id: u64) !void {
    const task = rig.task(task_id);
    try std.testing.expect(try rig.host.control.task_runtime.releaseIdleSession(null, .{ .context = &rig.host.wakes, .notify_fn = f.ControlWakes.changed }));
    try std.testing.expect(task.runtime.close_thread != null);
    const began = std.Io.Timestamp.now(io, .awake);
    while (task.runtime.attachment != .detached or task.runtime.close_thread != null) try rig.passSince(began, task_id, "the Session to be let go");
    try std.testing.expect(task.runtime.parked_capabilities != null);
}

test "right after a launch no message waits for the first configuration of the connectors to be applied" {
    for (wheres) |across_link| for ([_]bool{ true, false }) |shared| {
        errdefer std.debug.print("across the link: {}, shared: {}\n", .{ across_link, shared });
        var applying: Applying = undefined;
        try applying.init();
        defer applying.deinit();
        var rig: Rig = undefined;
        try rig.initWith(across_link);
        defer rig.deinit();
        defer applying.end();
        rig.new_tasks_share = shared;
        try applying.begin(&rig, &.{});
        // A new Task, and one more message in it.
        const task_id = try rig.create();
        try rig.say(task_id, "Turn 01");
        try rig.say(task_id, "Turn 02");
        try applying.expectUnderWay();
        applying.end();
        // One there was before the launch.
        try rig.restart();
        try applying.begin(&rig, &.{});
        try rig.say(task_id, "Turn 03");
        try rig.provider.expectTurns("Turn 01,Turn 02,Turn 03");
        try applying.expectUnderWay();
    };
}

test "a Session is opened, restored, given connectors and relieved of them while others are applied" {
    for (wheres) |across_link| {
        errdefer std.debug.print("across the link: {}\n", .{across_link});
        var applying: Applying = undefined;
        try applying.init();
        defer applying.deinit();
        var connector: Connector = undefined;
        try connector.start();
        defer connector.deinit();
        var rig: Rig = undefined;
        try rig.initWith(across_link);
        defer rig.deinit();
        defer applying.end();
        rig.connector = &connector;
        try rig.restart();
        rig.new_tasks_share = false;
        const open = try rig.create();
        const away = try rig.create();
        for ([_]u64{ away, open }) |task_id| try rig.say(task_id, "Turn 01");
        try letSessionGo(&rig, away);
        try applying.begin(&rig, &.{connector_id});
        rig.new_tasks_share = true;
        const fresh = try rig.create();
        for ([_]u64{ fresh, away, open }, [_][]const u8{ "in a new Task", "restored", "still open" }) |task_id, text| {
            errdefer std.debug.print("{s}\n", .{text});
            const call = try std.fmt.allocPrint(allocator, "{{\"text\":\"{s}\"}}", .{text});
            defer allocator.free(call);
            try rig.provider.call(connector_tool, call);
            try rig.say(task_id, "Turn 02");
            try rig.provider.expectResult(text);
        }
        // The Session of a new Task was given them, once; now all go without.
        try turnOff(&rig);
        const given = stuck.selections.load(.acquire);
        for ([_]u64{ fresh, away, open }) |task_id| {
            try rig.say(task_id, "Turn 03");
            try std.testing.expect(!try offered(&rig));
        }
        try std.testing.expectEqual(given + 3, stuck.selections.load(.acquire));
        try applying.expectUnderWay();
    }
}

/// Whether the last turn could use the connector, whatever turns before it did.
fn offered(rig: *Rig) !bool {
    const reply = try rig.provider.ask("offered " ++ connector_tool);
    defer allocator.free(reply);
    return std.mem.eql(u8, reply, "true");
}

test "a connector is in no turn from when the user turns it off or removes it, while that is being applied too" {
    for (wheres) |across_link| for (std.enums.values(TakenAway)) |way| for ([_]bool{ true, false }) |before| {
        errdefer std.debug.print("across the link: {}, {t}, a Session of before: {}\n", .{ across_link, way, before });
        try takenAway(across_link, way, before);
    };
}

const TakenAway = enum { turned_off, removed };

fn takenAway(across_link: bool, way: TakenAway, before: bool) !void {
    var applying: Applying = undefined;
    try applying.init();
    defer applying.deinit();
    var connector: Connector = undefined;
    try connector.start();
    defer connector.deinit();
    var rig: Rig = undefined;
    try rig.initWith(across_link);
    defer rig.deinit();
    defer applying.end();
    rig.connector = &connector;
    try rig.restart();
    const control = &rig.host.control;
    rig.new_tasks_share = false;
    const again = try rig.create();
    try rig.say(again, "Turn 01");
    try std.testing.expect(try offered(&rig));
    try letSessionGo(&rig, again);
    var others: [2]u64 = undefined;
    if (before) {
        // A Session that has had a turn with the connector, one restored with
        // it, and one made with it; the last two without a turn since.
        others[0] = try rig.create();
        try rig.say(others[0], "Turn 01");
        _ = try control.restoreTaskConversation(again, rig.task(again).durable.binding_epoch);
        const began = std.Io.Timestamp.now(io, .awake);
        while (!rig.task(again).runtime.hasAttachedSession() or rig.task(again).runtime.active_operation != .none) try rig.passSince(began, again, "the Session to be restored");
        others[1] = try rig.create();
        try std.testing.expectEqual(.ready_with_selection, (try control.taskMcpAuthority(others[1])).?);
    }
    const generation = control.inspectMcpDesiredConfiguration().?.desired_generation.?;
    try std.testing.expectEqual(.saved, switch (way) {
        .turned_off => try control.setMcpServerEnabled(generation, .{ .server_id = connector_id, .enabled = false }),
        .removed => try control.removeMcpServer(generation, connector_id),
    });
    try applying.begin(&rig, &.{});
    // Otherwise the first is restored only now, and the others are made.
    if (!before) for (&others, [_]bool{ false, true }) |*task_id, shared| {
        rig.new_tasks_share = shared;
        task_id.* = try rig.create();
    };
    for ([_]u64{ again, others[0], others[1] }, 0..) |task_id, index| {
        errdefer std.debug.print("Task {d} of them\n", .{index});
        try rig.say(task_id, "Turn 02");
        try std.testing.expect(!try offered(&rig));
        try applying.expectUnderWay();
    }
}

test "what happens to the connectors while a conversation is opened again keeps no message back, and one turned off meanwhile is not in its turn" {
    const Change = enum {
        /// Their tools were listed again.
        listed,
        /// AgentCore no longer has what the Session was to be opened with.
        gone,
        turned_off,
    };
    for (std.enums.values(Change)) |change| for ([_]bool{ false, true }) |restarted| {
        // One that is given no connectors has none that can be gone.
        if (change == .gone and restarted) continue;
        errdefer std.debug.print("{t}, after a restart: {}\n", .{ change, restarted });
        var listing: Listing = undefined;
        try listing.init();
        defer listing.deinit();
        var connector: Connector = undefined;
        try connector.startGated(listing.gate);
        defer connector.deinit();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        rig.connector = &connector;
        try rig.restart();
        const task_id = try rig.create();
        const control = &rig.host.control;
        try rig.say(task_id, "Turn 01");
        try std.testing.expect((try rig.provider.carried(connector_tool)).anywhere);
        // The conversation is opened again: by an app that has just started,
        // which gives the Session no connectors, or for another model, with
        // those there are.
        if (restarted) try rig.restart() else {
            const other = try std.mem.replaceOwned(u8, allocator, rig.provider.endpoint, "/v1/", "/other/v1/");
            defer allocator.free(other);
            try configureProvider(control, other);
            try rig.chooseLastSource(task_id);
        }
        if (change == .listed) try listing.begin(&rig, .due);
        const opens = stuck.opens.load(.acquire);
        switch (change) {
            .listed, .turned_off => stuck.hold_open.store(true, .release),
            .gone => stuck.refuse_opening = error.InvalidMcpSelection,
        }
        const before = Rig.latestRun(rig.task(task_id));
        try std.testing.expectEqual(.accepted, (try control.sendInput("opens", task_id, .{ .text = "Turn 02" })).outcome);
        if (change != .gone) {
            const began = std.Io.Timestamp.now(io, .awake);
            while (!stuck.open_waiting.load(.acquire)) try rig.passSince(began, task_id, "the conversation to be opened");
        }
        switch (change) {
            .listed => try listing.end(&rig),
            .gone => {},
            .turned_off => try turnOff(&rig),
        }
        stuck.open_goes.set(io);
        try std.testing.expect(try rig.settled(task_id, "opens", before));
        try std.testing.expectEqual(opens + @as(u32, if (change == .gone) 2 else 1), stuck.opens.load(.acquire));
        // Tools that were gone are listed again, for which no turn waits: this
        // one has them if that was quick, and the next one has them.
        if (change == .gone) {
            try listing.end(&rig);
            try rig.say(task_id, "Turn 03");
        }
        try std.testing.expectEqual(change != .turned_off, (try rig.provider.carried(connector_tool)).anywhere);
    };
}

test "a turn whose Session does not take other connectors goes on with those it has, or with none where it has, or may have, one that was turned off" {
    const Case = struct {
        /// What the Session does not take: a tool more, one turned off, or, in
        /// one opened a moment ago, the first there are.
        change: enum { added, turned_off, opened },
        refuses: u32 = 1,
        /// Whether the turn has the connector's tool. Null: there is no turn.
        has: ?bool,
    };
    for ([_]Case{
        .{ .change = .added, .has = true },
        .{ .change = .turned_off, .has = false },
        .{ .change = .turned_off, .refuses = 2, .has = null },
        .{ .change = .opened, .has = false },
        .{ .change = .opened, .refuses = 2, .has = null },
    }) |case| {
        errdefer std.debug.print("{t}, not taken {d} times\n", .{ case.change, case.refuses });
        var listing: Listing = undefined;
        try listing.init();
        defer listing.deinit();
        var connector: Connector = undefined;
        try connector.startGated(listing.gate);
        defer connector.deinit();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        rig.connector = &connector;
        try rig.restart();
        const control = &rig.host.control;
        const task_id = try rig.create();
        if (case.change != .opened) {
            try rig.say(task_id, "Turn 01");
            try std.testing.expect((try rig.provider.carried(connector_tool)).anywhere);
        }
        const generation = control.inspectMcpDesiredConfiguration().?.desired_generation.?;
        switch (case.change) {
            .added => {
                try listing.folder.dir.writeFile(io, .{ .sub_path = "listing.extra", .data = "" });
                try listing.begin(&rig, .due);
                try listing.end(&rig);
                try std.testing.expectEqual(.saved, try control.setMcpAllowedTools(generation, .{ .server_id = connector_id, .tools = &.{ "echo", "new_echo" } }));
            },
            .turned_off => try turnOff(&rig),
            .opened => {},
        }
        stuck.refuse_selections = case.refuses;
        const before = Rig.latestRun(rig.task(task_id));
        try std.testing.expectEqual(.accepted, (try control.sendInput("changed", task_id, .{ .text = "Turn 02" })).outcome);
        // It is given back, not kept waiting.
        try std.testing.expectEqual(case.has != null, try rig.settled(task_id, "changed", before));
        try std.testing.expectEqual(0, stuck.refuse_selections);
        if (case.has) |has| try std.testing.expectEqual(has, (try rig.provider.carried(connector_tool)).anywhere);
        try std.testing.expect(!(try rig.provider.carried(added_tool)).anywhere);
        // The next turn takes what there is.
        try rig.say(task_id, "Turn 03");
        try std.testing.expectEqual(case.change != .turned_off, (try rig.provider.carried(connector_tool)).anywhere);
        if (case.change == .added) try std.testing.expect((try rig.provider.carried(added_tool)).anywhere);
    }
}

test "a message is stopped while its conversation is opened, and is there to be sent again" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const control = &rig.host.control;
    const task_id = try rig.create();
    const task = rig.task(task_id);
    stuck.hold_open.store(true, .release);
    try std.testing.expectEqual(.accepted, (try control.sendInput("opening", task_id, .{ .text = "Turn 01" })).outcome);
    const began = std.Io.Timestamp.now(io, .awake);
    while (!stuck.open_waiting.load(.acquire)) try rig.passSince(began, task_id, "the conversation to be opened");
    try control.stopTask(task_id);
    try std.testing.expectEqual(.cancelled, task.input_submissions.items[0].state);
    stuck.open_goes.set(io);
    for (0..20) |_| try rig.pass();
    // It does not begin by itself, and nothing is lost.
    try std.testing.expectEqual(0, Rig.latestRun(task));
    try std.testing.expectEqual(1, task.input_submissions.items.len);
    try std.testing.expectEqual(.accepted, (try control.retryTaskInput(task_id, "opening", "opening-again")).outcome);
    try std.testing.expect(try rig.settled(task_id, "opening-again", 0));
    try rig.provider.expectTurns("Turn 01");
}

test "a picture, a sound and a film made in a shared Task are there after a restart, and so is what was said of them" {
    var rig: Rig = undefined;
    try rig.init();
    var studio: Studio = Studio.init(rig.root) catch |err| {
        rig.deinit();
        return err;
    };
    defer studio.deinit();
    defer rig.deinit();
    Studio.main_thread = std.Thread.getCurrentId();
    rig.studio = &studio;
    // What a picture is made from is read as Office files are.
    rig.reads_office = true;
    try rig.restart();
    const task_id = try rig.createIn(.manual);
    const turns = [_][]const u8{ "Turn 01", "Turn 02", "Turn 03" };
    const tools = [_][]const u8{ "GenerateImage", "GenerateAudio", "GenerateVideo" };
    const folders = [_][]const u8{ "generated-images", "generated-audio", "generated-videos" };
    var paths: [3][]u8 = @splat(&.{});
    defer for (paths) |path| allocator.free(path);
    for (turns, tools, folders, &paths, studio.made) |turn, tool, folder, *path, made| {
        errdefer std.debug.print("{s}\n", .{tool});
        try rig.provider.call(tool, "{\"prompt\":\"Something small and red.\"}");
        // A film costs more, and this step waits for a person.
        if (std.mem.eql(u8, tool, "GenerateVideo")) try rig.sayAndAllow(task_id, turn) else try rig.say(task_id, turn);
        path.* = try rig.onlyFile(folder);
        const saved = try studio.read(path.*);
        defer allocator.free(saved);
        try std.testing.expectEqualSlices(u8, made, saved);
        try rig.provider.expectResult(path.*);
    }
    try rig.goesOnAfterRestart(task_id, &turns, "Turn 04");
    // The page shows each beside its turn, and the model is told where it is.
    const last = Rig.latestRun(rig.task(task_id));
    for (paths, [_]u64{ last - 3, last - 2, last - 1 }) |path, run_id| {
        errdefer std.debug.print("{s}\n", .{path});
        try rig.provider.expectResult(path);
        const outputs = rig.runOf(task_id, run_id).outputs.items;
        try std.testing.expectEqual(1, outputs.len);
        try std.testing.expectEqualStrings(path, outputs[0].locator);
        const saved = try studio.read(path);
        allocator.free(saved);
    }

    // One of them is changed into another picture. The first stays as it is, and
    // both are there after the next start.
    try std.testing.expectEqual(0, studio.pictures_sent.load(.acquire));
    const change = try std.fmt.allocPrint(allocator, "{{\"prompt\":\"The same in blue.\",\"images\":[\"{s}\"]}}", .{paths[0]});
    defer allocator.free(change);
    try rig.provider.call("GenerateImage", change);
    try rig.say(task_id, "Turn 05");
    try std.testing.expectEqual(1, studio.pictures_sent.load(.acquire));
    const changing = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(1, rig.runOf(task_id, changing).outputs.items.len);
    const changed = try allocator.dupe(u8, rig.runOf(task_id, changing).outputs.items[0].locator);
    defer allocator.free(changed);
    try std.testing.expect(!std.mem.eql(u8, paths[0], changed));
    try rig.provider.expectResult(changed);
    try rig.goesOnAfterRestart(task_id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04", "Turn 05" }, "Turn 06");
    try rig.provider.expectResult(changed);
    try std.testing.expectEqualStrings(changed, rig.runOf(task_id, changing).outputs.items[0].locator);
    for ([_][]const u8{ paths[0], changed }) |path| {
        const kept = try studio.read(path);
        defer allocator.free(kept);
        try std.testing.expectEqualSlices(u8, studio.made[0], kept);
    }
}

/// An output as the turn that made it has it: one, with this identity, here.
fn expectMade(rig: *Rig, task_id: u64, run_id: u64, id: [16]u8, path: []const u8) !void {
    const outputs = rig.runOf(task_id, run_id).outputs.items;
    errdefer std.debug.print("run {d}, to be at {s}, has {d}\n", .{ run_id, path, outputs.len });
    try std.testing.expectEqual(1, outputs.len);
    try std.testing.expectEqualStrings(path, outputs[0].locator);
    try std.testing.expectEqual(id, outputs[0].id);
}

test "what a shared Task made stays with the turn that made it, whatever becomes of the files, through a stay elsewhere, an edit and a restart" {
    var rig: Rig = undefined;
    try rig.init();
    var studio: Studio = Studio.init(rig.root) catch |err| {
        rig.deinit();
        return err;
    };
    defer studio.deinit();
    defer rig.deinit();
    Studio.main_thread = std.Thread.getCurrentId();
    rig.studio = &studio;
    try rig.restart();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.host.control.watchShared(task_id, &.{});
    // The picture, the sound and the film, each by the turn that makes it.
    var runs: [3]u64 = undefined;
    var ids: [3][16]u8 = undefined;
    var paths: [3][]u8 = @splat(&.{});
    defer for (paths) |path| allocator.free(path);
    const makes = struct {
        fn turn(of: *Rig, task: u64, text: []const u8, tool: []const u8, run: *u64, output: *[16]u8, path: *[]u8) !void {
            try of.provider.call(tool, "{\"prompt\":\"Something small and red.\"}");
            try of.say(task, text);
            try known(of, task, run, output, path);
        }
        fn known(of: *Rig, task: u64, run: *u64, output: *[16]u8, path: *[]u8) !void {
            run.* = Rig.latestRun(of.task(task));
            const outputs = of.runOf(task, run.*).outputs.items;
            try std.testing.expectEqual(1, outputs.len);
            output.* = outputs[0].id;
            path.* = try allocator.dupe(u8, outputs[0].locator);
        }
    };
    try makes.turn(&rig, task_id, "Turn 01", "GenerateImage", &runs[0], &ids[0], &paths[0]);
    try makes.turn(&rig, task_id, "Turn 02", "GenerateAudio", &runs[1], &ids[1], &paths[1]);
    const ours = rig.binding(task_id).?.own.?.count;

    // While the other application goes on, the sound is deleted.
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 03");
    // It can be asked from the first time it looks whether anybody does.
    {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try std.testing.expectEqual(null, try metacodes.poll(arena.allocator(), 0));
    }
    var workspace = try rig.dir.openDir(io, "workspace", .{});
    defer workspace.close(io);
    try workspace.deleteFile(io, paths[1]);
    _ = try rig.watch(task_id, Rig.canTakeOver);
    try rig.takeBack(&metacodes, task_id);
    const theirs: shared_session.Segment = .{ .after_run_id = runs[1], .first_message = ours, .last_message = ours + 1, .kind = .metacodes };

    // MetaWork's next turn gives the picture another name, and looks after the
    // files of all before it as it ends.
    try rig.provider.call("Bash", "{\"command\":\"mv generated-images/*.png generated-images/menu.png\"}");
    try rig.provider.then("GenerateVideo", "{\"prompt\":\"Something small and red.\"}");
    try rig.say(task_id, "Turn 04");
    try makes.known(&rig, task_id, &runs[2], &ids[2], &paths[2]);
    try expectMade(&rig, task_id, runs[0], ids[0], "generated-images/menu.png");
    // Nothing earlier is given up, also when its file is nowhere.
    try expectMade(&rig, task_id, runs[1], ids[1], paths[1]);
    try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{theirs}), @as([]const shared_session.Segment, rig.task(task_id).durable.foreign_segments.items));
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });
    try metacodes.finish();

    // The turn after theirs is said in other words. The film stays with the turn
    // that made it, which is no longer shown, and the new one has nothing. The
    // name somebody gave the picture before it is not known to be the picture's.
    try workspace.rename("generated-images/menu.png", workspace, "generated-images/last.png", io);
    const edited = try rig.edit(task_id, runs[2], "Turn 05");
    try rig.untilRead(task_id);
    for ([_]bool{ false, true }) |restarted| {
        errdefer std.debug.print("restarted: {}\n", .{restarted});
        if (restarted) try rig.restart();
        try expectMade(&rig, task_id, runs[0], ids[0], "generated-images/menu.png");
        try expectMade(&rig, task_id, runs[1], ids[1], paths[1]);
        try expectMade(&rig, task_id, runs[2], ids[2], paths[2]);
        try std.testing.expectEqual(0, rig.runOf(task_id, edited).outputs.items.len);
        try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{theirs}), @as([]const shared_session.Segment, rig.task(task_id).durable.foreign_segments.items));
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 05" });
    }
}

test "a picture a turn makes, renames and shows again is one output, and is followed past copies of it, not to them" {
    for ([_]bool{ false, true }) |across_link| {
        errdefer std.debug.print("across the link: {}\n", .{across_link});
        var rig: Rig = undefined;
        try rig.initWith(across_link);
        var studio: Studio = Studio.init(rig.root) catch |err| {
            rig.deinit();
            return err;
        };
        defer studio.deinit();
        defer rig.deinit();
        Studio.main_thread = std.Thread.getCurrentId();
        rig.studio = &studio;
        try rig.restart();
        const task_id = try rig.create();
        try rig.provider.call("GenerateImage", "{\"prompt\":\"Something small and red.\"}");
        try rig.provider.then("Bash", "{\"command\":\"mv generated-images/*.png generated-images/menu.png\"}");
        try rig.provider.then("PresentFiles", "{\"paths\":[\"generated-images/menu.png\"]}");
        try rig.say(task_id, "Turn 01");
        const made = Rig.latestRun(rig.task(task_id));
        // One output, with the identity and the place it got when it was made.
        const run = rig.runOf(task_id, made);
        const tools = [_]state.ToolView{ run.tools[0].?, run.tools[1].?, run.tools[2].? };
        for ([_][]const u8{ "GenerateImage", "Bash", "PresentFiles" }, tools) |name, tool| try std.testing.expectEqualStrings(name, tool.name);
        const id = run.outputs.items[0].id;
        try std.testing.expectEqualStrings(&std.fmt.bytesToHex(id, .lower), tools[0].file_refs.?[0].?.id);
        try expectMade(&rig, task_id, made, id, "generated-images/menu.png");
        const anchor = run.outputs.items[0].anchor.?;
        try std.testing.expect(anchor.presentation_order < tools[1].order);

        // A later turn renames it, gives its name to another file and shows
        // both: each is the output of the turn that showed it first.
        try rig.provider.call("Bash", "{\"command\":\"mv generated-images/menu.png generated-images/first.png; echo another > generated-images/menu.png\"}");
        try rig.provider.then("PresentFiles", "{\"paths\":[\"generated-images/menu.png\",\"generated-images/first.png\"]}");
        try rig.say(task_id, "Turn 02");
        try expectMade(&rig, task_id, made, id, "generated-images/first.png");
        const both = rig.runOf(task_id, Rig.latestRun(rig.task(task_id)));
        try std.testing.expectEqual(2, both.outputs.items.len);
        try std.testing.expectEqual(0, both.updated_outputs.len);
        for ([_][]const u8{ "generated-images/menu.png", "generated-images/first.png" }, both.outputs.items) |path, *output| {
            try std.testing.expectEqualStrings(path, output.locator);
            try std.testing.expect(output.renamed == null);
        }

        // The next renames it with a copy before it and one after it, by name.
        try rig.provider.call("Bash", "{\"command\":\"cp generated-images/first.png generated-images/a.png; cp generated-images/first.png generated-images/z.png; mv generated-images/first.png generated-images/last.png\"}");
        try rig.say(task_id, "Turn 03");
        try expectMade(&rig, task_id, made, id, "generated-images/last.png");
        // The next deletes it, and the copies stay.
        try rig.provider.call("Bash", "{\"command\":\"rm generated-images/last.png\"}");
        try rig.goesOnAfterRestart(task_id, &.{ "Turn 01", "Turn 02", "Turn 03" }, "Turn 04");
        try std.testing.expectError(error.FileNotFound, studio.read("generated-images/last.png"));
        for ([_][]const u8{ "generated-images/a.png", "generated-images/z.png" }) |path| allocator.free(try studio.read(path));
        for ([_]bool{ false, true }) |restarted| {
            if (restarted) try rig.restart();
            try expectMade(&rig, task_id, made, id, "generated-images/last.png");
            const output = &rig.runOf(task_id, made).outputs.items[0];
            try std.testing.expectEqual(anchor, output.anchor.?);
            // Its reply still knows it by the name it gave it.
            try std.testing.expectEqualStrings("generated-images/menu.png", output.nameAsRunEnded(made).?);
        }
    }
}

test "an Office file read in a shared Task is still known after a restart, and can be read again" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, options.docx_path, allocator, .limited(1024 * 1024));
        defer allocator.free(bytes);
        try rig.dir.writeFile(io, .{ .sub_path = "workspace/pages.docx", .data = bytes });
    }
    rig.reads_office = true;
    try rig.restart();
    const task_id = try rig.create();
    try rig.provider.call("ReadOffice", "{\"path\":\"pages.docx\"}");
    try rig.say(task_id, "Turn 01");
    try rig.provider.expectResult("表前");
    try rig.goesOnAfterRestart(task_id, &.{"Turn 01"}, "Turn 02");
    try rig.provider.expectResult("表前");
    try rig.provider.call("ReadOffice", "{\"path\":\"pages.docx\"}");
    try rig.say(task_id, "Turn 03");
    try rig.expectAllOwn(task_id);
}

test "what a shared Task remembers, and the instructions a person wrote, are there after a restart" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const everywhere = "Answer in short lines.";
    const here = "Indent with tabs in this project.";
    const note = "- table-format (user): Tables as xlsx files";
    try rig.dir.createDirPath(io, "home/.metawork");
    try rig.dir.writeFile(io, .{ .sub_path = "home/.metawork/AGENTS.md", .data = everywhere });
    try rig.dir.writeFile(io, .{ .sub_path = "workspace/AGENTS.md", .data = here });
    rig.remembers = true;
    try rig.restart();
    const task_id = try rig.create();
    try rig.provider.call("ManageMemory", "{\"action\":\"save\",\"scope\":\"global\",\"id\":\"table-format\",\"type\":\"user\",\"description\":\"Tables as xlsx files\",\"text\":\"Send tables as .xlsx, not CSV.\"}");
    try rig.say(task_id, "Turn 01");
    try rig.provider.expectResult("\"saved\":\"table-format\"");
    for ([_][]const u8{ everywhere, here }) |text| try rig.provider.expectCarried(text);

    try rig.goesOnAfterRestart(task_id, &.{"Turn 01"}, "Turn 02");
    try rig.provider.expectResult("\"saved\":\"table-format\"");
    for ([_][]const u8{ everywhere, here, note }) |text| try rig.provider.expectCarried(text);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    try std.testing.expectEqual(.ready, std.meta.activeTag(try rig.host.control.viewMemory(arena.allocator(), .global, "table-format.md")));
}

test "a turn that broke off after a tool is tried again in a shared Task, and the tool ran once" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.provider.call("Bash", "{\"command\":\"echo ran >> count.txt; echo written once\"}");
    try rig.provider.cut();
    const failed = try rig.sayAndFail(task_id, "breaks-off", "Turn 01");
    try std.testing.expectEqual(.stream_interrupted, rig.runOf(task_id, failed).terminal_payload.model_error.?.detail.category);
    try rig.provider.mend();
    try std.testing.expectEqual(.accepted, (try rig.host.control.recoverTaskRun(task_id, failed, "again", .retry)).outcome);
    try std.testing.expect(try rig.settled(task_id, "again", failed));
    try rig.goesOnAfterRestart(task_id, &.{"Turn 01"}, "Turn 02");
    try rig.provider.expectResult("written once");
    // One line, in whichever encoding the platform's shell writes.
    const written = try rig.dir.readFileAlloc(io, "workspace/count.txt", allocator, .limited(1024));
    defer allocator.free(written);
    try std.testing.expectEqual(1, std.mem.count(u8, written, "r"));
}

test "a shared directory nothing can be written to leaves a new Task in MetaWork alone, and working" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try std.testing.expect(rig.binding(task_id) != null);
    try rig.dir.setFilePermissions(io, "shared", .fromMode(0o500), .{});
    defer rig.dir.setFilePermissions(io, "shared", .fromMode(0o700), .{}) catch {};
    // Whoever may write anywhere shows nothing here.
    if (rig.dir.createDir(io, "shared/probe", .default_dir)) |_| return error.SkipZigTest else |_| {}
    try rig.say(task_id, "Turn 01");
    try std.testing.expectEqual(.none, std.meta.activeTag(rig.task(task_id).durable.shared));
    try rig.say(task_id, "Turn 02");
    try rig.expectSaved(&.{});
    try rig.restart();
    try std.testing.expectEqual(.none, std.meta.activeTag(rig.task(task_id).durable.shared));
    try rig.say(task_id, "Turn 03");
}

test "what MetaCodes wrote is still there after MetaWork went on and was started again" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    const before = Rig.latestRun(rig.task(task_id));
    const wanted = struct {
        fn latest(shown: *const Shown) bool {
            return if (shown.content) |content| content.total == 4 and shown.controls.send else false;
        }
        fn adopted(shown: *const Shown) bool {
            return shown.content == null and shown.adopted.state == .ready and shown.adopted.version != null;
        }
        /// After a start the whole conversation is read as well, and the two
        /// readings come back in either order or at once. With both here there
        /// is nothing new behind what MetaWork had: that is where it stays.
        fn readBack(shown: *const Shown) bool {
            const content = shown.content orelse return false;
            return shown.adopted.state == .ready and shown.adopted.version != null and content.begins == content.total;
        }
        fn failed(shown: *const Shown) bool {
            return shown.adopted.state == .failed;
        }
    };

    try rig.goOnElsewhere(&id, "Turn 02");
    const seen = try rig.watch(task_id, wanted.latest);
    try std.testing.expectEqual(2, seen.content.?.begins);
    try std.testing.expectEqual(before, seen.content.?.after_run.?);
    try rig.expectText(task_id, seen.content.?.version, &.{ "Turn 02", "Answered." }, &.{ "Turn 01", "system-reminder" });
    try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);

    try rig.say(task_id, "Turn 03");
    try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{
        .{ .after_run_id = before, .first_message = 2, .last_message = 3, .kind = .metacodes },
    }), rig.task(task_id).durable.foreign_segments.items);
    const taken_in = try rig.watch(task_id, wanted.adopted);
    try rig.expectText(task_id, taken_in.adopted.version.?, &.{"Turn 02"}, &.{ "Turn 01", "Turn 03" });

    try rig.restart();
    const again = try rig.watch(task_id, wanted.readBack);
    try std.testing.expectEqual(6, again.content.?.total);
    try std.testing.expect(again.controls.send);
    try rig.expectText(task_id, again.adopted.version.?, &.{ "Turn 02", "Answered." }, &.{ "Turn 01", "Turn 03" });

    // The folder is away: the places stay, and the view says it has no text.
    rig.close();
    const moved = rig.dir.rename("shared", rig.dir, "away", io);
    try rig.open();
    try moved;
    const lost = try rig.watch(task_id, wanted.failed);
    try std.testing.expectEqual(null, lost.adopted.version);
    try std.testing.expectEqual(1, rig.task(task_id).durable.foreign_segments.items.len);
}

test "a round toward a goal stays MetaWork's own after a restart, and the goal pauses where others went on" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.say(task_id, "/goal Go on");
    const atRest = struct {
        fn in(task: *const state.Task, where: state.Goal.State) bool {
            const goal = task.goal orelse return false;
            return goal.state == where and task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive() and !Rig.reads(task);
        }
    }.in;
    // There is no model here to ask whether the goal is reached, so each round
    // is the user's to begin.
    var began = std.Io.Timestamp.now(io, .awake);
    while (!atRest(rig.task(task_id), .unconfirmed)) try rig.passSince(began, task_id, "the first turn to end");
    const set_by = Rig.latestRun(rig.task(task_id));
    try std.testing.expect(rig.host.control.controlTaskGoal(task_id, .@"resume"));
    began = .now(io, .awake);
    while (Rig.latestRun(rig.task(task_id)) == set_by or !atRest(rig.task(task_id), .unconfirmed)) try rig.passSince(began, task_id, "the round to end");
    const round = Rig.latestRun(rig.task(task_id));
    try std.testing.expect(rig.runOf(task_id, round).input == .goal);
    try expectPages(&rig, task_id, &.{ "latest Turn 01 completed", "latest /goal Go on completed", "latest goal completed" });

    // Its message is AgentCore's, so only its place says whose it is.
    try rig.expectAllOwn(task_id);
    try rig.restart();
    try std.testing.expectEqual(.restarted, rig.task(task_id).goal.?.state);
    try rig.say(task_id, "Turn 02");
    try rig.expectAllOwn(task_id);
    try std.testing.expect(rig.runOf(task_id, round).input == .goal);
    try std.testing.expectEqual(.saved, rig.runOf(task_id, round).shared_copy);
    try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
    // Only "continue" has it go on after a restart.
    try std.testing.expectEqual(.restarted, rig.task(task_id).goal.?.state);

    // One written elsewhere sets none here.
    try rig.goOnElsewhere(&id, "/goal Turn 03");
    _ = try rig.watch(task_id, struct {
        fn latest(shown: *const Shown) bool {
            return if (shown.content) |content| content.begins < content.total and shown.controls.send else false;
        }
    }.latest);
    const current = rig.task(task_id);
    const goal = &current.goal.?;
    try std.testing.expectEqual(set_by, goal.run_id);
    try std.testing.expectEqualStrings("Go on", goal.objective);
    // Did it still go on here, with its question under way, it would now wait
    // for the user.
    goal.state = .active;
    goal.seen_run_id = Rig.latestRun(current);
    goal.check = .{ .phase = .asking };
    try rig.say(task_id, "Turn 04");
    try std.testing.expect(current.durable.foreign_segments.items.len > 0);
    try std.testing.expectEqual(.paused, current.goal.?.state);
    try std.testing.expect(rig.runOf(task_id, Rig.latestRun(current)).input == .text);
}

test "the conversation of an application that died is free, and nothing it saved is lost" {
    // At rest, and in the middle of a turn, which it then never saved: the file
    // was in use when it was to.
    for ([_]bool{ false, true }) |answering| {
        errdefer std.debug.print("in the middle of a turn: {}\n", .{answering});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        rig.close();
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        try std.testing.expectEqual(wire.STATUS_OK, try metacodes.open(&id, .transcript, false));
        try metacodes.run(1, "Turn 02");
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try std.testing.expectEqual(null, try metacodes.poll(arena.allocator(), 0));
        if (answering) {
            try rig.provider.hold();
            try rig.holdCopy(&id);
            try metacodes.beginRun(2, "Turn 09");
            try rig.provider.untilAsked("Turn 09");
            try rig.letCopyGo(&id);
        }
        try rig.open();
        const wanted = struct {
            fn held(shown: *const Shown) bool {
                return (shown.state == .held_idle or shown.state == .held_busy) and shown.content != null;
            }
            fn free(shown: *const Shown) bool {
                return shown.state == .free and shown.controls.send;
            }
        };
        const held = try rig.watch(task_id, wanted.held);
        try std.testing.expectEqual(@as(@TypeOf(held.state), if (answering) .held_busy else .held_idle), held.state);
        try std.testing.expectEqual(.metacodes, held.product);
        try std.testing.expect(!held.controls.send);

        try metacodes.die();
        const died = std.Io.Timestamp.now(io, .awake);
        _ = try rig.watch(task_id, wanted.free);
        // It is looked at every two seconds: two looks, and time to take them.
        try std.testing.expect(died.durationTo(.now(io, .awake)).toMilliseconds() < 8_000);
        if (answering) try rig.provider.release();

        try rig.say(task_id, "Turn 03");
        try rig.provider.expectTurns("Turn 01,Turn 02,Turn 03");
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
        try std.testing.expectEqual(6, rig.binding(task_id).?.own.?.count);
    }
}

test "a conversation handed back and forth has every turn once and in order, on both sides" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    const turns = [_][]const u8{ "Turn 01", "Turn 02", "Turn 03", "Turn 04", "Turn 05", "Turn 06", "Turn 07", "Turn 08", "Turn 09" };
    try rig.host.control.watchShared(task_id, &.{});
    try rig.say(task_id, turns[0]);
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    var said: usize = 1;
    while (said < turns.len) : (said += 2) {
        errdefer std.debug.print("after {d} turns\n", .{said});
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try rig.takeElsewhere(&metacodes, &id);
        try metacodes.run(1, turns[said]);
        try std.testing.expectEqual(null, try metacodes.poll(arena.allocator(), 0));
        try rig.expectConversation(&id, turns[0 .. said + 1]);
        const seen = try rig.watch(task_id, Rig.canTakeOver);
        try std.testing.expectEqual(2 * (said + 1), seen.content.?.total);

        try rig.takeBack(&metacodes, task_id);
        // Taking it over sends nothing by itself.
        try rig.expectConversation(&id, turns[0 .. said + 1]);
        try rig.say(task_id, turns[said + 1]);
        const so_far = try std.mem.join(arena.allocator(), ",", turns[0 .. said + 2]);
        try rig.provider.expectTurns(so_far);
        try rig.expectConversation(&id, turns[0 .. said + 2]);
        try std.testing.expectEqual(2 * (said + 2), rig.binding(task_id).?.own.?.count);
        // Each stay elsewhere is one place in the Task's history.
        try std.testing.expectEqual((said + 1) / 2, rig.task(task_id).durable.foreign_segments.items.len);
        for (rig.task(task_id).durable.runs) |entry| if (entry) |run| try std.testing.expectEqual(.saved, run.shared_copy);
    }
    try metacodes.finish();
}

/// Reads a conversation over and over, as an application does that shows it.
const Reading = struct {
    port: Stuck.RuntimePort,
    workspace: []const u8,
    id: *const [24]u8,
    stopped: std.atomic.Value(bool) = .init(false),
    reads: std.atomic.Value(usize) = .init(0),

    fn run(self: *Reading) void {
        while (!self.stopped.load(.acquire)) {
            var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
            defer arena.deinit();
            _ = self.port.readShared(arena.allocator(), .{ .workspace = self.workspace, .session_id = self.id, .offset = 0, .limit = 200 }) catch return;
            _ = self.reads.fetchAdd(1, .monotonic);
        }
    }
};

// Whoever opens a conversation and whoever reads one take the same lock file.
// A process started in between must not keep it: each round starts one while
// the conversation is read, and has that very process open it.
test "a process started while a conversation is read can open it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.passIdleTime(task_id);
    const workspace = try std.fs.path.join(allocator, &.{ rig.root, "workspace" });
    defer allocator.free(workspace);
    var kept_out: usize = 0;
    var reads: usize = 0;
    for (0..24) |round| {
        var reading: Reading = .{ .port = rig.host.core.here.runtimePort(), .workspace = workspace, .id = &id };
        const thread = try std.Thread.spawn(.{}, Reading.run, .{&reading});
        const started = started: {
            defer {
                reading.stopped.store(true, .release);
                thread.join();
            }
            for (0..5_000) |_| {
                if (reading.reads.load(.monotonic) != 0) break;
                try io.sleep(.fromMilliseconds(1), .awake);
            } else return error.NeverRead;
            break :started rig.startElsewhere();
        };
        reads += reading.reads.load(.monotonic);
        var metacodes = try started;
        defer metacodes.deinit();
        if (rig.openElsewhere(&metacodes, &id)) |_| {
            try metacodes.close();
        } else |_| {
            std.debug.print("in round {d}\n", .{round + 1});
            kept_out += 1;
        }
        try metacodes.finish();
        // One of these can take ten seconds.
        if (kept_out == 3) break;
    }
    errdefer std.debug.print("{d} were kept out; {d} readings while processes started\n", .{ kept_out, reads });
    try std.testing.expectEqual(0, kept_out);
}

test "a conversation too long for a checkpoint is handed over with every turn, and archived" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id, const id = try rig.createLong(arena);
    {
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        try rig.takeElsewhere(&metacodes, &id);
        try metacodes.run(1, "Turn 03");
        try rig.provider.expectLastTurns("Turn 01,Turn 02,Turn 03");
        try metacodes.close();
        try metacodes.finish();
    }
    _ = try rig.watch(task_id, Rig.canSend);
    try rig.say(task_id, "Turn 04");
    try rig.provider.expectLastTurns("Turn 01,Turn 02,Turn 03,Turn 04");
    // It is still too long, and nothing else keeps the Task from archiving.
    try std.testing.expectEqual(.export_size_limit, rig.task(task_id).durable.checkpoint_attempt);
    try std.testing.expect(try rig.archive(task_id));
    try std.testing.expect(rig.task(task_id).durable.archived and rig.task(task_id).runtime.liveConst() == null);
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });
    try rig.expectFillers(arena, &id);
    for (rig.task(task_id).durable.runs) |entry| if (entry) |run| try std.testing.expectEqual(.saved, run.shared_copy);
}

/// From here on a turn makes the shared copy too large, whatever was said.
fn startWithLittleRoom(rig: *Rig) !void {
    rig.close();
    rig.large_copy_bytes = 1;
    try rig.open();
}

fn viewHas(rig: *Rig, task_id: u64, field: []const u8) !bool {
    const storage = try allocator.alloc(u8, 8 * 1024 * 1024);
    defer allocator.free(storage);
    return std.mem.indexOf(u8, try rig.host.control.writeViewFixture(storage, .{ .task_id = task_id }), field) != null;
}

test "a conversation that gets too large to be shared goes on in MetaWork alone, and what was shared stays as it is" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.expectAllOwn(task_id);
    try startWithLittleRoom(&rig);
    try rig.say(task_id, "Turn 02");
    try rig.untilAlone(task_id);
    try std.testing.expect(try viewHas(&rig, task_id, "\"sharingOutgrown\":true") and try viewHas(&rig, task_id, "\"savedHereOnly\":true"));
    const left = try rig.sharedFiles(arena);

    try rig.say(task_id, "Turn 03");
    try rig.expectLastTurns("Turn 01,Turn 02,Turn 03");
    try rig.restart();
    // It says for good where it is saved, and once that this has changed.
    try std.testing.expect(try viewHas(&rig, task_id, "\"savedHereOnly\":true") and !try viewHas(&rig, task_id, "\"sharingOutgrown\""));
    try rig.say(task_id, "Turn 04");
    try rig.expectLastTurns("Turn 01,Turn 02,Turn 03,Turn 04");
    _ = try rig.edit(task_id, Rig.latestRun(rig.task(task_id)), "Turn 05");
    try rig.expectLastTurns("Turn 01,Turn 02,Turn 03,Turn 05");
    try rig.host.control.renameTask(task_id, "A name of my own");
    try rig.host.control.setTaskArchived(task_id, true);
    const began = std.Io.Timestamp.now(io, .awake);
    while (!rig.task(task_id).durable.archived) try rig.passSince(began, task_id, "the Task to be archived");
    try std.testing.expectEqualDeep(left, try rig.sharedFiles(arena));
    try rig.host.control.deleteTask(task_id);
    while (rig.host.control.testTask(task_id) != null) try rig.pass();
    try std.testing.expectEqualDeep(left, try rig.sharedFiles(arena));

    // It is MetaCodes' to go on with.
    try rig.writeElsewhere(&id, "Turn 06");
    try rig.provider.expectTurns("Turn 01,Turn 02,Turn 06");
}

test "a Task that leaves its shared copy remembers what others wrote in it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    rig.large_copy_bytes = 1;
    try rig.goOnElsewhere(&id, "Turn 02");
    _ = try rig.watch(task_id, news);
    try rig.say(task_id, "Turn 03");
    try rig.untilAlone(task_id);
    for ([_][]const u8{ "Turn 04", "Turn 05" }) |text| {
        try std.testing.expect(try viewHas(&rig, task_id, "\"sharedSegments\":{\"state\":\"gone\""));
        try rig.say(task_id, text);
        try rig.restart();
    }
    try rig.say(task_id, "Turn 06");
    try rig.expectLastTurns("Turn 01,Turn 02,Turn 03,Turn 04,Turn 05,Turn 06");
}

test "a conversation of more messages than a checkpoint takes leaves its shared copy with a summary of them" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id, _ = try rig.createLong(arena_state.allocator());
    try startWithLittleRoom(&rig);
    _ = try rig.watch(task_id, Rig.canSend);
    try rig.say(task_id, "Turn 03");
    if (rig.binding(task_id) != null and rig.task(task_id).durable.checkpoint_attempt == .export_size_limit) {
        // Not summed up yet, it has no smaller checkpoint, and stays shared.
        _ = try rig.host.control.compactTaskAtBinding(task_id, rig.task(task_id).durable.binding_epoch);
    }
    try rig.untilAlone(task_id);
    try std.testing.expectEqual(.none, rig.task(task_id).durable.checkpoint_attempt);
    try rig.restart();
    try rig.say(task_id, "Turn 04");
    try rig.expectLastTurns("Turn 04");
    try std.testing.expectEqual(.covered, rig.runOf(task_id, Rig.latestRun(rig.task(task_id))).coverage);
}

test "a crash before a Task has left its shared copy leaves it shared, with all that was said, also by others" {
    for ([_]bool{ false, true }) |others_wrote| {
        errdefer std.debug.print("others wrote: {}\n", .{others_wrote});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try startWithLittleRoom(&rig);
        try sayAndStopLeaving(&rig, task_id, "Turn 02");
        try rig.keepStore();
        rig.close();
        try rig.dir.deleteTree(io, "store");
        try rig.copyStore("kept", "store");
        if (others_wrote) try rig.writeElsewhere(&id, "Turn 03");
        try rig.open();
        try std.testing.expect(rig.binding(task_id) != null);
        if (others_wrote) _ = try rig.watch(task_id, news);
        try rig.say(task_id, "Turn 04");
        const said = if (others_wrote) "Turn 01,Turn 02,Turn 03,Turn 04" else "Turn 01,Turn 02,Turn 04";
        try rig.expectLastTurns(said);
        try rig.untilAlone(task_id);
        try rig.restart();
        try rig.say(task_id, "Turn 05");
        try rig.expectLastTurns(if (others_wrote) "Turn 01,Turn 02,Turn 03,Turn 04,Turn 05" else "Turn 01,Turn 02,Turn 04,Turn 05");
    }
}

/// Says a turn that makes the shared copy too large, and keeps AgentCore's
/// Session from closing: the checkpoint is in the history, and the Task is
/// about to leave.
fn sayAndStopLeaving(rig: *Rig, task_id: u64, text: []const u8) !void {
    rig.slow = true;
    rig.close_goes = .unset;
    try rig.say(task_id, text);
    const began = std.Io.Timestamp.now(io, .awake);
    while (!rig.task(task_id).runtime.hasClosingSession()) try rig.passSince(began, task_id, "the Session to be closed");
    try std.testing.expect(rig.binding(task_id) != null);
    rig.slow = false;
}

test "a Task stays shared for as long as the history has not taken that it left its shared copy" {
    for ([_]enum { full, busy, unknown, unknown_and_there }{ .full, .busy, .unknown, .unknown_and_there }) |trouble| {
        errdefer std.debug.print("the history: {t}\n", .{trouble});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try startWithLittleRoom(&rig);
        try sayAndStopLeaving(&rig, task_id, "Turn 02");
        try rig.untilQuiet(task_id);
        const history = &rig.host.refusing;
        switch (trouble) {
            .full => history.refuse_all.store(true, .release),
            .busy => try rig.holdHistory(task_id),
            .unknown, .unknown_and_there => {
                history.landed = trouble == .unknown_and_there;
                history.unread.store(true, .release);
            },
        }
        const before = Rig.latestRun(rig.task(task_id));
        rig.close_goes.set(io);
        const began = std.Io.Timestamp.now(io, .awake);
        while (rig.task(task_id).sharing == .writer) try rig.passSince(began, task_id, "the Session to be let go");
        for (0..50) |_| try rig.pass();
        if (trouble != .full) {
            try std.testing.expect(rig.task(task_id).leaves_large_copy);
            try std.testing.expect(rig.task(task_id).sharing == .viewer);
        }
        try std.testing.expect(rig.binding(task_id) != null and !try viewHas(&rig, task_id, "\"sharingOutgrown\""));
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("send-03", task_id, .{ .text = "Turn 03" })).outcome);

        if (trouble == .full) {
            // As ever, a shared conversation is not gone on with while the
            // history cannot take that: the message comes back, and when the
            // power goes now nothing is lost.
            try std.testing.expect(!try rig.settled(task_id, "send-03", before));
            try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
            try rig.restart();
            try std.testing.expect(rig.binding(task_id) != null);
            try rig.say(task_id, "Turn 03");
            try rig.expectLastTurns("Turn 01,Turn 02,Turn 03");
            try rig.untilAlone(task_id);
            continue;
        }
        // Until then nothing opens it again, and the message waits.
        for (0..50) |_| try rig.pass();
        try std.testing.expect(rig.binding(task_id) != null and rig.task(task_id).sharing == .viewer);
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
        history.unread.store(false, .release);
        history.letGo();
        try rig.untilAlone(task_id);
        try std.testing.expect(rig.binding(task_id) == null);
        try std.testing.expect(try viewHas(&rig, task_id, "\"sharingOutgrown\":true"));
        try std.testing.expect(try rig.settled(task_id, "send-03", before));
        try rig.expectLastTurns("Turn 01,Turn 02,Turn 03");
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
        try rig.restart();
        try std.testing.expect(rig.binding(task_id) == null);
        try rig.say(task_id, "Turn 04");
        try rig.expectLastTurns("Turn 01,Turn 02,Turn 03,Turn 04");
    }
}

test "a conversation summed up before it got too large is known by its newest version when a crash comes before the Task left it" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |to_the_line| {
        errdefer std.debug.print("as large as in the app: {}\n", .{to_the_line});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.readTwice(task_id);
        if (!to_the_line) try rig.compact(task_id);
        try rig.untilRead(task_id);
        const count = (try rig.readCopy(arena, task_id, 0)).total;
        if (to_the_line) {
            rig.close();
            const made = rig.makeHeavy(arena, &id, task_api.sharing.facts.max_copy_bytes * 3 / 8 + 1024 * 1024, true);
            try rig.open();
            try (try made).said(&rig, task_id);
            _ = try rig.watch(task_id, Rig.canSend);
        } else try startWithLittleRoom(&rig);
        const confirmed = try rig.confirmed(task_id);
        try sayAndStopLeaving(&rig, task_id, "Turn 03");
        // AgentCore counts what was summed up as well, or the version would not
        // be taken down. How much of it is MetaWork's was not read any more.
        const own = rig.binding(task_id).?.own orelse return error.NothingConfirmed;
        const there = try rig.readCopy(arena, task_id, 0);
        try std.testing.expect(own.count == confirmed and confirmed >= count and there.total == confirmed + 2);
        try std.testing.expectEqualStrings(there.content_id, own.content_id);
        try rig.keepStore();
        try rig.crashedThen();

        try std.testing.expectEqualStrings(there.content_id, rig.binding(task_id).?.own.?.content_id);
        _ = try rig.watch(task_id, Rig.canSend);
        // The checkpoint is none that could be bound to it, and with the line as
        // it is in the app that is known beforehand.
        if (to_the_line) try std.testing.expectEqual(.transcript, rig.host.control.task_runtime.planSharedOpening(task_id, false).open.way);
        try rig.say(task_id, "Turn 04");
        try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
        for (rig.task(task_id).durable.runs) |entry| if (entry) |run| try std.testing.expectEqual(.saved, run.shared_copy);
        try rig.expectLastTurns("Turn 03,Turn 04");
        try rig.untilAlone(task_id);
        try rig.restart();
        try rig.say(task_id, "Turn 05");
        try rig.expectLastTurns("Turn 03,Turn 04,Turn 05");
    }
}

test "messages that wait while a Task leaves its shared copy go out behind it, each once and in order" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try startWithLittleRoom(&rig);
    for ([_][]const u8{ "send-02", "send-03", "send-04" }, [_][]const u8{ "Turn 02", "Turn 03", "Turn 04" }) |operation_id, text|
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput(operation_id, task_id, .{ .text = text })).outcome);
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).input_submissions.items.len != 0 or Rig.latestRun(rig.task(task_id)) < 4 or rig.task(task_id).runtime.active_operation != .none)
        try rig.passSince(began, task_id, "every message to be answered");
    try rig.expectLastTurns("Turn 01,Turn 02,Turn 03,Turn 04");
    try std.testing.expectEqual(4, Rig.latestRun(rig.task(task_id)));
    try std.testing.expectEqual(null, rig.binding(task_id));
    // The first of them was the last to be shared.
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
}

test "a Task whose turn the shared copy could not take stays shared until that is there" {
    // As in the test of a turn that is in neither.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |starts_again| {
        errdefer std.debug.print("starts again: {}\n", .{starts_again});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try startWithLittleRoom(&rig);
        {
            try rig.setTranscriptWritable(arena, &id, false);
            defer rig.setTranscriptWritable(arena, &id, true) catch {};
            try rig.say(task_id, "Turn 02");
            for (0..50) |_| try rig.pass();
            try std.testing.expect(rig.binding(task_id) != null);
            // The turn is in the checkpoint alone then.
            if (starts_again) rig.close();
        }
        if (starts_again) try rig.open();
        try rig.say(task_id, "Turn 03");
        try rig.expectLastTurns("Turn 01,Turn 02,Turn 03");
        try rig.untilAlone(task_id);
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
        try rig.say(task_id, "Turn 04");
        try rig.expectLastTurns("Turn 01,Turn 02,Turn 03,Turn 04");
    }
}

test "a shared copy too large for anybody to open is said to be so, and the Task goes on from what MetaWork saved" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.readTwice(task_id);
    rig.close();
    const made = rig.makeHeavy(arena_state.allocator(), &id, task_api.sharing.facts.max_copy_bytes + 1024 * 1024, true);
    try rig.open();
    _ = try made;
    const TooLarge = struct {
        fn told(shown: *const Shown) bool {
            return shown.state == .too_large and shown.controls.archive;
        }
    };
    _ = try rig.watch(task_id, TooLarge.told);
    // It can be put away, and brought back, all the same.
    try std.testing.expect(try rig.archive(task_id));
    try rig.host.control.setTaskArchived(task_id, false);
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).durable.archived) try rig.passSince(began, task_id, "the Task to be brought back");
    const shown = try rig.watch(task_id, TooLarge.told);
    try std.testing.expect(!shown.controls.send and !shown.loading and !shown.load_failed);
    try std.testing.expect(try viewHas(&rig, task_id, "\"state\":\"too_large\"") and try viewHas(&rig, task_id, "\"canKeep\":true"));
    try rig.host.control.keepTaskUnshared(task_id);
    try rig.say(task_id, "Turn 03");
    try rig.expectLastTurns("Turn 01,Turn 02,Turn 03");
}

test "a turn that makes the shared copy larger than anybody can open is not the last one" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.readTwice(task_id);
    rig.close();
    const made = rig.makeHeavy(arena_state.allocator(), &id, task_api.sharing.facts.max_copy_bytes - 1024, true);
    try rig.open();
    try (try made).said(&rig, task_id);
    _ = try rig.watch(task_id, Rig.canSend);
    try rig.say(task_id, "Turn 03" ++ " and a good deal more" ** 100);
    try rig.passIdleTime(task_id);
    // Nobody has it open now, and nobody could open it.
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try std.testing.expect(try metacodes.open(&id, .transcript, false) != wire.STATUS_OK);
    try metacodes.finish();
    try rig.say(task_id, "Turn 04");
    try rig.restart();
    try rig.say(task_id, "Turn 05");
    try rig.expectLastTurns("Turn 03,Turn 04,Turn 05");
}

test "a turn neither a checkpoint nor the shared copy has keeps the conversation here, and says so at once" {
    // Only here one file can be kept from being replaced in a directory that
    // takes others.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id, const id = try rig.createLong(arena);
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    {
        try rig.setTranscriptWritable(arena, &id, false);
        defer rig.setTranscriptWritable(arena, &id, true) catch {};
        try rig.say(task_id, "Turn 03");
        const task = rig.task(task_id);
        try std.testing.expectEqual(.unsaved, state.findRun(task.durable.runs, Rig.latestRun(task)).?.shared_copy);

        const refused = try rig.refusedElsewhere(arena, &metacodes, &id);
        try std.testing.expectEqualStrings("share_copy_unsaved", refused.reason);
        try std.testing.expect(refused.waited_ms < 5_000);
        // Nor is it given up for the archive, which would lose the turn.
        try std.testing.expect(!try rig.archive(task_id));
        try std.testing.expect(rig.task(task_id).runtime.liveConst() != null and !rig.task(task_id).durable.archived);
        try std.testing.expectEqual(wire.STATUS_LOGICAL_SESSION_CONFLICT, try metacodes.open(&id, .transcript, false));
    }
    // Once it can be saved, asking again is enough.
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 04");
    try rig.provider.expectLastTurns("Turn 01,Turn 02,Turn 03,Turn 04");
    try metacodes.close();
    try metacodes.finish();
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });
    try rig.expectFillers(arena, &id);
    for (rig.task(task_id).durable.runs) |entry| if (entry) |run| try std.testing.expectEqual(.saved, run.shared_copy);
}

test "who asks for a conversation that is confirmed and not recorded yet is told so at once" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.goOnElsewhere(&id, "Turn 02");
    _ = try rig.watch(task_id, news);
    rig.host.refusing.busy_for = rig.task(task_id);
    defer rig.host.refusing.busy_for = null;
    const before = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("send-waiting", task_id, .{ .text = "Turn 03" })).outcome);
    for (0..3_000) |_| {
        try rig.pass();
        if (adopting(rig.task(task_id))) break;
    } else return error.NotConfirmed;

    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    const refused = try rig.refusedElsewhere(arena, &metacodes, &id);
    try std.testing.expectEqualStrings("host_queue", refused.reason);
    try std.testing.expect(refused.waited_ms < 5_000);
    try std.testing.expect(adopting(rig.task(task_id)));

    // The message goes out once it is recorded, and then the conversation is
    // free to go.
    rig.host.refusing.busy_for = null;
    try std.testing.expect(try rig.settled(task_id, "send-waiting", before));
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 04");
    try metacodes.close();
    try metacodes.finish();
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });
}

test "who asks for a conversation with a message waiting in it is told so at once" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    const other = try rig.create();
    try rig.host.control.watchShared(task_id, &.{});
    try rig.say(task_id, "Turn 01");
    try rig.say(other, "Turn 50");
    // The one worker is at work for another Task, so this one's message waits
    // and AgentCore knows nothing of it.
    try rig.provider.hold();
    var released = false;
    defer if (!released) rig.provider.release() catch {};
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("send-other", other, .{ .text = "Turn 51" })).outcome);
    for (0..3_000) |_| {
        try rig.pass();
        const report = try rig.provider.tell("turns");
        defer allocator.free(report);
        if (std.mem.indexOf(u8, report, "Turn 51") != null) break;
    } else return error.ModelNotAsked;
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("send-waiting", task_id, .{ .text = "Turn 02" })).outcome);
    try rig.pass();
    try rig.host.control.watchShared(null, &.{});

    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    const refused = try rig.refusedElsewhere(arena, &metacodes, &id);
    try std.testing.expectEqualStrings("host_queue", refused.reason);
    try std.testing.expect(refused.waited_ms < 5_000);
    try std.testing.expect(rig.task(task_id).sharing == .writer);

    // The message was not lost for it, and then the conversation is free to go.
    try rig.provider.release();
    released = true;
    for (0..3_000) |_| {
        try rig.pass();
        const run = state.findRun(rig.task(task_id).durable.runs, Rig.latestRun(rig.task(task_id))).?;
        if (run.input == .text and std.mem.eql(u8, run.input.text.value, "Turn 02") and run.coverage == .covered) break;
    } else return error.TurnNotSettled;
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 03");
    try rig.provider.expectTurns("Turn 01,Turn 02,Turn 03");
    try metacodes.close();
    try metacodes.finish();
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
}

/// Work that keeps the app's one worker until it is let go, as the turn of
/// another Task does.
const Busy = struct {
    goes: std.Io.Event = .unset,

    /// Behind all that waits for the worker by now.
    fn begin(self: *Busy, rig: *Rig) !void {
        self.goes = .unset;
        try rig.host.control.executor.enqueue(.{ .identity = self, .context = self, .execute_fn = execute, .cancel_fn = cancel });
    }

    fn execute(context: *anyopaque) void {
        const self: *Busy = @ptrCast(@alignCast(context));
        self.goes.waitUncancelable(io);
    }

    fn cancel(_: *anyopaque) void {}
};

/// Where a turn is when the user has it stopped for a message that waits.
const Stopped = enum {
    unanswered,
    half_answered,
    /// A step of it waits for a person to allow it.
    step_asks,
    /// It has begun, and waits for the one worker: AgentCore has heard nothing
    /// of it.
    not_begun,

    /// Sends `Turn 02`, and brings it there. The Run it has.
    fn begin(self: Stopped, rig: *Rig, task_id: u64) !u64 {
        const control = &rig.host.control;
        const before = Rig.latestRun(rig.task(task_id));
        switch (self) {
            .unanswered => try rig.provider.hold(),
            .half_answered => try rig.provider.half(),
            .step_asks => {
                const path = try std.fs.path.join(allocator, &.{ rig.root, "stopped.txt" });
                defer allocator.free(path);
                try rig.provider.write(path);
            },
            .not_begun => try rig.busy.begin(rig),
        }
        try std.testing.expectEqual(.accepted, (try control.sendInput("under-way", task_id, .{ .text = "Turn 02" })).outcome);
        const sent = std.Io.Timestamp.now(io, .awake);
        while (rig.task(task_id).runtime.active_operation != .run) try rig.passSince(sent, task_id, "the turn to begin");
        const run_id = Rig.latestRun(rig.task(task_id));
        try std.testing.expect(run_id != before);
        switch (self) {
            .unanswered => try rig.provider.untilAsked("Turn 02"),
            .half_answered => while (rig.runOf(task_id, run_id).output_segment.list.items.len == 0) try rig.passSince(sent, task_id, "the first words of an answer"),
            .step_asks => while (rig.task(task_id).runtime.pending_ui_request_id == 0) try rig.passSince(sent, task_id, "the step to ask for approval"),
            .not_begun => try std.testing.expectEqual(.queued, rig.runOf(task_id, run_id).agent_handoff.load(.acquire)),
        }
        return run_id;
    }

    /// Nothing keeps the next turn waiting any more.
    fn over(rig: *Rig) !void {
        rig.busy.goes.set(io);
        try rig.provider.release();
    }

    /// What the shared copy has of it, as `Rig.expectCopy` says it.
    fn left(self: Stopped) []const []const u8 {
        return switch (self) {
            .unanswered => &.{">Turn 02"},
            .half_answered => &.{ ">Turn 02", "<Partly answered" },
            // The step is there, and that it did not run.
            .step_asks => &.{ ">Turn 02", "<", ">" },
            .not_begun => &.{},
        };
    }
};

test "a message sent in place of the turn under way is the next one, and all of the conversation stays here and MetaWork's own" {
    try goesOnBehindStopped(.message, std.enums.values(Stopped), false);
}

test "what is said after a turn was stopped goes on behind it, and all of the conversation stays here and MetaWork's own" {
    try goesOnBehindStopped(.user, std.enums.values(Stopped), false);
}

test "a turn is stopped in the middle of its answer, and the conversation goes on behind it, where AgentCore runs in a process of its own" {
    try goesOnBehindStopped(.message, &.{.half_answered}, true);
}

fn goesOnBehindStopped(by: enum { message, user }, each: []const Stopped, across_link: bool) !void {
    for (each) |stopped| {
        errdefer std.debug.print("{t}\n", .{stopped});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.initWith(across_link);
        defer rig.deinit();
        const task_id = try rig.createIn(if (stopped == .step_asks) .manual else .full_access);
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        const second = try stopped.begin(&rig, task_id);
        const opened = stuck.opened.load(.acquire);
        const yields = stuck.yields.load(.acquire);
        const Message = struct { id: []const u8, text: []const u8 };
        const now: Message = .{ .id = "now", .text = "Turn 03" };
        const later: Message = .{ .id = "later", .text = "Turn 04" };
        const waiting: []const Message = switch (by) {
            .message => &.{ later, now },
            .user => &.{.{ .id = "stopped", .text = "Turn 09" }},
        };
        for (waiting) |message| try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput(message.id, task_id, .{ .text = message.text })).outcome);
        switch (by) {
            .message => try rig.stopFor(task_id, second, now.id),
            .user => {
                try rig.stopFor(task_id, second, null);
                // What waited was stopped with it, and what comes now was not.
                try std.testing.expectEqual(.cancelled, (try messageOf(&rig, task_id, "stopped")).state);
                for ([_]Message{ now, later }) |message| try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput(message.id, task_id, .{ .text = message.text })).outcome);
            },
        }
        try Stopped.over(&rig);
        const fourth = try rig.untilTurn(task_id, "Turn 04");
        const third = rig.runSaying(task_id, "Turn 03") orelse return error.MessageLost;
        try std.testing.expect(second < third and third < fourth);
        // It was never let go of, so nobody could have had it in between.
        try std.testing.expectEqual(opened, stuck.opened.load(.acquire));
        try std.testing.expectEqual(yields, stuck.yields.load(.acquire));
        if (stopped == .step_asks) try std.testing.expectError(error.FileNotFound, rig.dir.access(io, "stopped.txt", .{}));

        const left = stopped.left();
        var copy: std.ArrayList([]const u8) = .empty;
        try copy.appendSlice(arena, &.{ ">Turn 01", "<Answered." });
        try copy.appendSlice(arena, left);
        try std.testing.expectEqual(copy.items.len + 1, rig.runOf(task_id, third).conversation_position.?);
        try copy.appendSlice(arena, &.{ ">Turn 03", "<Answered.", ">Turn 04", "<Answered." });
        try rig.expectCopy(task_id, copy.items);
        try rig.expectAllOwn(task_id);
        const there: shared_session.RunCopy = if (stopped == .not_begun) .unknown else .saved;
        try std.testing.expectEqual(there, rig.runOf(task_id, second).shared_copy);
        // What was read of the answer stays on screen, as it does in the copy.
        try std.testing.expectEqualStrings(if (stopped == .half_answered) "Partly answered" else "", rig.runOf(task_id, second).assistant.list.items);
        const said = if (stopped == .not_begun) "Turn 01,Turn 03,Turn 04" else "Turn 01,Turn 02,Turn 03,Turn 04";
        try rig.provider.expectTurns(said);

        // Started again, it goes on behind all that.
        try rig.restart();
        try std.testing.expectEqual(.cancelled, state.productTerminalFacts(rig.runOf(task_id, second)).?.outcome);
        try rig.say(task_id, "Turn 05");
        const fifth = Rig.latestRun(rig.task(task_id));
        try copy.appendSlice(arena, &.{ ">Turn 05", "<Answered." });
        try rig.expectCopy(task_id, copy.items);
        try rig.expectAllOwn(task_id);

        // Another application has the same of it. What that adds is its own, and
        // nothing that was there before is taken for it.
        const total = copy.items.len;
        try rig.goOnElsewhere(&id, "Turn 06");
        try rig.provider.expectTurns(try std.mem.concat(arena, u8, &.{ said, ",Turn 05,Turn 06" }));
        _ = try rig.watch(task_id, news);
        try rig.say(task_id, "Turn 07");
        try copy.appendSlice(arena, &.{ ">Turn 06", "<Answered.", ">Turn 07", "<Answered." });
        try rig.expectCopy(task_id, copy.items);
        try std.testing.expectEqual(copy.items.len, rig.binding(task_id).?.own.?.count);
        try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{.{ .after_run_id = fifth, .first_message = total, .last_message = total + 1, .kind = .metacodes }}), rig.task(task_id).durable.foreign_segments.items);
        try std.testing.expectEqual(there, rig.runOf(task_id, second).shared_copy);
        for ([_]u64{ third, fourth, fifth }) |run_id| try std.testing.expectEqual(.saved, rig.runOf(task_id, run_id).shared_copy);
    }
}

test "a turn stopped for a message is MetaWork's own, and so is that message, where a crash kept both from being counted" {
    for ([_]Stopped{ .unanswered, .half_answered }) |stopped| {
        errdefer std.debug.print("{t}\n", .{stopped});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.last_goes.set(io);
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        stuck.hold_last.store(.unread, .release);
        const second = try stopped.begin(&rig, task_id);
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("now", task_id, .{ .text = "Turn 03" })).outcome);
        try rig.stopFor(task_id, second, "now");
        try Stopped.over(&rig);
        const third = try rig.untilTurn(task_id, "Turn 03");
        // Both turns are saved, and neither is counted.
        try std.testing.expect(stuck.last_waiting.load(.acquire));
        try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);
        const total = (try rig.readCopy(arena, task_id, 0)).total;
        try std.testing.expectEqual(4 + stopped.left().len, total);

        // As a crash leaves it: quitting reads what is left, and counts it.
        try rig.keepStore();
        rig.close();
        const written = rig.writeElsewhere(&id, "Turn 04");
        try rig.crashedThen();
        try written;
        _ = try rig.watch(task_id, news);
        try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);
        try rig.say(task_id, "Turn 05");
        try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{.{ .after_run_id = third, .first_message = total, .last_message = total + 1, .kind = .metacodes }}), rig.task(task_id).durable.foreign_segments.items);
        for ([_]u64{ second, third }) |run_id| try std.testing.expectEqual(.saved, rig.runOf(task_id, run_id).shared_copy);
        try std.testing.expectEqual(total + 4, rig.binding(task_id).?.own.?.count);
        try rig.provider.expectTurns("Turn 01,Turn 02,Turn 03,Turn 04,Turn 05");
    }
}

test "a Task leaves a large copy with a turn AgentCore never had, forgets no other, and what was not sent can be sent again" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.large_copy_bytes = 8 * 1024;
    try rig.restart();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    const control = &rig.host.control;
    try rig.say(task_id, "Turn 01");
    const second = try Stopped.not_begun.begin(&rig, task_id);
    // It was stopped as well, while it waited behind that turn.
    try std.testing.expectEqual(.accepted, (try control.sendInput("waited", task_id, .{ .text = "Turn 05" })).outcome);
    try rig.stopFor(task_id, second, null);
    try Stopped.over(&rig);
    try rig.say(task_id, "Turn 03" ++ " and a good deal more" ** 500);
    try rig.untilAlone(task_id);
    try std.testing.expectEqual(.not_handed, rig.runOf(task_id, second).core_handoff.load(.acquire));
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03" });

    // Both are still there, and said not to have been sent. The one that waited
    // is sent again as it was, for as long as this start lasts, as in any Task.
    try std.testing.expect(try viewHas(&rig, task_id, "\"text\":\"Turn 02\"") and try viewHas(&rig, task_id, "\"text\":\"Turn 05\""));
    try std.testing.expectEqual(.cancelled, state.productTerminalFacts(rig.runOf(task_id, second)).?.outcome);
    try std.testing.expectEqual(.cancelled, (try messageOf(&rig, task_id, "waited")).state);
    try rig.say(task_id, "Turn 04");
    try rig.expectLastTurns("Turn 01,Turn 03,Turn 04");
    const before = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.accepted, (try control.retryTaskInput(task_id, "waited", "again")).outcome);
    try std.testing.expect(try rig.settled(task_id, "again", before));
    try rig.expectLastTurns("Turn 01,Turn 03,Turn 04,Turn 05");
    // The turn is sent again by an edit, where it was and in place of what came
    // after, also behind a start.
    try rig.restart();
    try std.testing.expect(try viewHas(&rig, task_id, "\"text\":\"Turn 02\""));
    _ = try rig.edit(task_id, second, "Turn 02");
    try rig.expectLastTurns("Turn 01,Turn 02");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03" });
}

test "a message that reads as the stopped one did is told from it, where a crash kept both from being counted" {
    for ([_]Stopped{ .not_begun, .unanswered }) |stopped| {
        errdefer std.debug.print("{t}\n", .{stopped});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.last_goes.set(io);
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        const second = try stopped.begin(&rig, task_id);
        stuck.hold_last.store(.unread, .release);
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("now", task_id, .{ .text = "Turn 02" })).outcome);
        try rig.stopFor(task_id, second, "now");
        try Stopped.over(&rig);
        try std.testing.expect(try rig.settled(task_id, "now", second));
        const third = Rig.latestRun(rig.task(task_id));
        try std.testing.expect(stuck.last_waiting.load(.acquire));
        try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);
        var copy: std.ArrayList([]const u8) = .empty;
        try copy.appendSlice(arena, &.{ ">Turn 01", "<Answered." });
        try copy.appendSlice(arena, stopped.left());
        // The first message of a turn AgentCore never had is where the next is.
        try std.testing.expectEqual(3, rig.runOf(task_id, second).conversation_position.?);
        try std.testing.expectEqual(copy.items.len + 1, rig.runOf(task_id, third).conversation_position.?);
        try copy.appendSlice(arena, &.{ ">Turn 02", "<Answered." });
        try rig.expectCopy(task_id, copy.items);
        const total = copy.items.len;

        try rig.keepStore();
        rig.close();
        const written = rig.writeElsewhere(&id, "Turn 04");
        try rig.crashedThen();
        try written;
        _ = try rig.watch(task_id, news);
        try rig.say(task_id, "Turn 05");
        try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{.{ .after_run_id = third, .first_message = total, .last_message = total + 1, .kind = .metacodes }}), rig.task(task_id).durable.foreign_segments.items);
        // What is there is the one that was sent.
        try std.testing.expectEqual(.saved, rig.runOf(task_id, third).shared_copy);
        try std.testing.expectEqual(stopped != .not_begun, rig.runOf(task_id, second).shared_copy == .saved);
        try copy.appendSlice(arena, &.{ ">Turn 04", "<Answered.", ">Turn 05", "<Answered." });
        try rig.expectCopy(task_id, copy.items);
        try std.testing.expectEqual(copy.items.len, rig.binding(task_id).?.own.?.count);
    }
}

test "a turn stopped before AgentCore had it makes nothing of MetaWork's somebody else's, and what others replaced is still seen" {
    const Case = struct { theirs: enum { goes_on, replaces }, same_words: bool };
    for ([_]Case{
        .{ .theirs = .goes_on, .same_words = false },
        .{ .theirs = .replaces, .same_words = false },
        // The next message reads as the stopped one did.
        .{ .theirs = .goes_on, .same_words = true },
        .{ .theirs = .replaces, .same_words = true },
    }) |case| {
        const theirs = case.theirs;
        errdefer std.debug.print("{t}, the same words: {}\n", .{ theirs, case.same_words });
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.last_goes.set(io);
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        const second = try Stopped.not_begun.begin(&rig, task_id);
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("now", task_id, .{ .text = if (case.same_words) "Turn 02" else "Turn 03" })).outcome);
        try rig.stopFor(task_id, second, "now");
        try Stopped.over(&rig);
        try std.testing.expect(try rig.settled(task_id, "now", second));
        const third = Rig.latestRun(rig.task(task_id));
        try std.testing.expectEqual(rig.runOf(task_id, second).conversation_position, rig.runOf(task_id, third).conversation_position);
        try rig.say(task_id, "Turn 04");
        // The last message of an edit is not read before the app crashes, so of
        // what was confirmed nobody knows what it ends with.
        stuck.hold_last.store(.unread, .release);
        const edited = try rig.edit(task_id, Rig.latestRun(rig.task(task_id)), "Turn 14");
        try std.testing.expect(stuck.last_waiting.load(.acquire));
        try std.testing.expectEqual(4, rig.binding(task_id).?.own.?.count);
        try std.testing.expect(rig.binding(task_id).?.own.?.tail_digest == null);
        try rig.keepStore();
        rig.close();
        {
            const workspace = try std.fs.path.join(allocator, &.{ rig.root, "workspace" });
            defer allocator.free(workspace);
            var metacodes: shared_peer.Peer = try .start(options.peer_path, rig.root, workspace, rig.provider.endpoint);
            defer metacodes.deinit();
            try rig.openElsewhere(&metacodes, &id);
            // In the place of the message after the stopped one, and of all behind.
            if (theirs == .replaces) try metacodes.rewind(3);
            try metacodes.run(1, "Turn 05");
            try metacodes.close();
            try metacodes.finish();
        }
        try rig.crashedThen();
        _ = try rig.watch(task_id, news);
        try rig.say(task_id, "Turn 06");
        const Segment = shared_session.Segment;
        const segments: []const Segment = rig.task(task_id).durable.foreign_segments.items;
        switch (theirs) {
            .goes_on => {
                try std.testing.expectEqualDeep(@as([]const Segment, &.{.{ .after_run_id = edited, .first_message = 6, .last_message = 7, .kind = .metacodes }}), segments);
                for ([_]u64{ third, edited }) |run_id| try std.testing.expectEqual(.saved, rig.runOf(task_id, run_id).shared_copy);
                try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", if (case.same_words) ">Turn 02" else ">Turn 03", "<Answered.", ">Turn 14", "<Answered.", ">Turn 05", "<Answered.", ">Turn 06", "<Answered." });
            },
            .replaces => {
                // Where theirs begins cannot be told, so none of it is said to be
                // MetaWork's, and nothing there can be edited away.
                try std.testing.expectEqualDeep(@as([]const Segment, &.{.{ .after_run_id = edited, .first_message = 0, .last_message = 3, .kind = .metacodes }}), segments);
                for ([_]u64{ third, edited }) |run_id| try std.testing.expectEqual(.rewound, rig.runOf(task_id, run_id).shared_copy);
                const first = rig.runSaying(task_id, "Turn 01") orelse return error.TurnGone;
                try std.testing.expect(policy.editablePosition(rig.task(task_id), rig.runOf(task_id, first)) == .unavailable);
                try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 05", "<Answered.", ">Turn 06", "<Answered." });
            },
        }
        try std.testing.expect(rig.runOf(task_id, second).shared_copy != .saved);
    }
}

test "who asks for a conversation between a stopped turn and the message it was stopped for is told so at once, and has it after that" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    defer stuck.export_goes.set(io);
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.host.control.watchShared(task_id, &.{});
    try rig.say(task_id, "Turn 01");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    const second = try Stopped.unanswered.begin(&rig, task_id);
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("now", task_id, .{ .text = "Turn 03" })).outcome);
    // While the turn runs AgentCore answers that itself.
    const asked = std.Io.Timestamp.now(io, .awake);
    while (true) : (try rig.passSince(asked, task_id, "MetaCodes to hear that a turn runs")) {
        const reply = try metacodes.askFor(arena, &id);
        try std.testing.expect(reply.status != wire.STATUS_OK);
        if (reply.status == wire.STATUS_BUSY and std.mem.indexOf(u8, reply.answer, "\"run\"") != null) break;
    }
    // Now it is over for AgentCore, which passes the request on, and the
    // message cannot begin yet.
    stuck.hold_export = true;
    try rig.stopFor(task_id, second, "now");
    try Stopped.over(&rig);
    const stopped = std.Io.Timestamp.now(io, .awake);
    while (!stuck.export_waiting.load(.acquire) or rig.task(task_id).runtime.active_operation != .none) try rig.passSince(stopped, task_id, "the turn to end before its checkpoint");
    try std.testing.expectEqual(.waiting, (try messageOf(&rig, task_id, "now")).state);
    const refused = try rig.refusedElsewhere(arena, &metacodes, &id);
    try std.testing.expectEqualStrings("host_queue", refused.reason);
    try std.testing.expect(refused.waited_ms < 5_000);
    try std.testing.expectEqual(second, Rig.latestRun(rig.task(task_id)));

    stuck.hold_export = false;
    stuck.export_goes.set(io);
    const third = try rig.untilTurn(task_id, "Turn 03");
    try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 02", ">Turn 03", "<Answered." });
    try rig.expectAllOwn(task_id);
    // Nothing waits any more, and whoever asks again has it.
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 04");
    try rig.provider.expectTurns("Turn 01,Turn 02,Turn 03,Turn 04");
    try metacodes.close();
    try metacodes.finish();
    _ = try rig.watch(task_id, news);
    try rig.say(task_id, "Turn 05");
    try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{.{ .after_run_id = third, .first_message = 5, .last_message = 6, .kind = .metacodes }}), rig.task(task_id).durable.foreign_segments.items);
    try std.testing.expectEqual(9, rig.binding(task_id).?.own.?.count);
}

test "a message a turn was stopped for comes back whole where the conversation is not to be had again, and is sent once" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    const control = &rig.host.control;
    try rig.say(task_id, "Turn 01");
    const endpoint = try std.mem.replaceOwned(u8, allocator, rig.provider.endpoint, "/v1/", "/other/v1/");
    defer allocator.free(endpoint);
    try configureProvider(control, endpoint);
    const second = try Stopped.unanswered.begin(&rig, task_id);
    // A model of another source has the Session made anew for the next turn.
    // Only for that it is let go of, and another application is quicker.
    try rig.chooseLastSource(task_id);
    for ([_][]const u8{ "later", "now" }, [_][]const u8{ "Turn 05", "Turn 03" }) |operation_id, text|
        try std.testing.expectEqual(.accepted, (try control.sendInput(operation_id, task_id, .{ .text = text })).outcome);
    const yields = stuck.yields.load(.acquire);
    stuck.refuse_opening = error.LogicalSessionConflict;
    try rig.stopFor(task_id, second, "now");
    try Stopped.over(&rig);
    try std.testing.expect(!try rig.settled(task_id, "now", second));
    try std.testing.expect(stuck.yields.load(.acquire) > yields);
    // Neither goes by itself behind what is written now.
    try rig.writeElsewhere(&id, "Turn 04");
    _ = try rig.watch(task_id, news);
    for ([_][]const u8{ "now", "later" }, [_][]const u8{ "Turn 03", "Turn 05" }) |operation_id, text| {
        const record = try messageOf(&rig, task_id, operation_id);
        try std.testing.expectEqual(.failed, record.state);
        try std.testing.expectEqual(.shared_conversation_unavailable, record.reason.?);
        try std.testing.expectEqualStrings(text, record.input.text.value);
        try std.testing.expect(record.retry_payload != null);
    }
    try std.testing.expectEqual(second, Rig.latestRun(rig.task(task_id)));
    try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 02", ">Turn 04", "<Answered." });

    // The user sends one of them after all, having seen that.
    try std.testing.expectEqual(.accepted, (try control.retryTaskInput(task_id, "now", "again")).outcome);
    const third = try rig.untilTurn(task_id, "Turn 03");
    try std.testing.expect(third != second);
    try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 02", ">Turn 04", "<Answered.", ">Turn 03", "<Answered." });
    try std.testing.expectEqual(.failed, (try messageOf(&rig, task_id, "later")).state);
    try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{.{ .after_run_id = second, .first_message = 3, .last_message = 4, .kind = .metacodes }}), rig.task(task_id).durable.foreign_segments.items);
}

test "a message a turn was stopped for is not sent once MetaWork quits or crashes, and is still there after the next start" {
    for ([_]enum { quits, crashes }{ .quits, .crashes }) |then| {
        errdefer std.debug.print("{t}\n", .{then});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.export_goes.set(io);
        const task_id = try rig.create();
        try rig.say(task_id, "Turn 01");
        const second = try Stopped.unanswered.begin(&rig, task_id);
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("now", task_id, .{ .text = "Turn 03" })).outcome);
        stuck.hold_export = true;
        try rig.stopFor(task_id, second, "now");
        try Stopped.over(&rig);
        const stopped = std.Io.Timestamp.now(io, .awake);
        while (!stuck.export_waiting.load(.acquire) or rig.task(task_id).runtime.active_operation != .none or rig.runOf(task_id, second).shared_copy != .saved)
            try rig.passSince(stopped, task_id, "the turn to end before its checkpoint");
        // The history is written meanwhile: not by the worker that is held.
        if (then == .crashes) try rig.keepStore();
        try std.testing.expectEqual(.waiting, (try messageOf(&rig, task_id, "now")).state);
        try std.testing.expectEqual(second, Rig.latestRun(rig.task(task_id)));
        stuck.export_goes.set(io);
        switch (then) {
            .quits => try rig.restart(),
            .crashes => {
                try rig.crashedThen();
                try std.testing.expectEqual(.interrupted, (try messageOf(&rig, task_id, "now")).state);
                try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);
            },
        }
        for (0..20) |_| try rig.pass();
        try std.testing.expectEqual(second, Rig.latestRun(rig.task(task_id)));
        try std.testing.expectEqual(.cancelled, state.productTerminalFacts(rig.runOf(task_id, second)).?.outcome);
        const record = try messageOf(&rig, task_id, "now");
        try std.testing.expect(record.state != .waiting);
        try std.testing.expectEqualStrings("Turn 03", record.input.text.value);
        try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 02" });
        if (then == .quits) try rig.expectAllOwn(task_id);
        // Written again it is there once.
        _ = try rig.watch(task_id, Rig.canSend);
        try rig.say(task_id, "Turn 03");
        try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 02", ">Turn 03", "<Answered." });
        try rig.expectAllOwn(task_id);
    }
}

test "a conversation taken over after a rewind, and gone on with elsewhere again, keeps every Task's history" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.host.control.watchShared(task_id, &.{});
    try rig.say(task_id, "Turn 01");
    try rig.say(task_id, "Turn 02");
    const other = try rig.create();
    {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        try rig.takeElsewhere(&metacodes, &id);
        try metacodes.rewind(3);
        try std.testing.expectEqual(null, try metacodes.poll(arena.allocator(), 0));
        _ = try rig.watch(task_id, Rig.canTakeOver);
        // Taken over, and nothing said.
        try rig.takeBack(&metacodes, task_id);
        try std.testing.expectEqual(1, rig.task(task_id).durable.foreign_segments.items.len);
        try rig.takeElsewhere(&metacodes, &id);
        try metacodes.run(1, "Turn 03");
        try metacodes.close();
        try metacodes.finish();
    }
    _ = try rig.watch(task_id, struct {
        fn free(shown: *const Shown) bool {
            return shown.state == .free and shown.controls.send;
        }
    }.free);
    try rig.say(task_id, "Turn 04");
    try rig.provider.expectTurns("Turn 01,Turn 03,Turn 04");
    try rig.say(other, "Turn 50");
    try std.testing.expectEqual(.ready, rig.host.control.history_writer.health);

    const here = Rig.latestRun(rig.task(task_id));
    const there = Rig.latestRun(rig.task(other));
    try rig.restart();
    try std.testing.expectEqual(here, Rig.latestRun(rig.task(task_id)));
    try std.testing.expectEqual(there, Rig.latestRun(rig.task(other)));
    try std.testing.expectEqual(2, rig.task(task_id).durable.foreign_segments.items.len);
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03", "Turn 04" });
}

test "what MetaCodes writes after an edited message is not taken for a turn that message replaced" {
    var rig: Rig = undefined;
    try rig.initWith(true);
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    const first = Rig.latestRun(rig.task(task_id));
    try rig.say(task_id, "Turn 02");
    const second = Rig.latestRun(rig.task(task_id));
    const edited = try rig.edit(task_id, first, "Turn 11");
    // Word for word what was said there before, and in the same place.
    try rig.goOnElsewhere(&id, "Turn 02");
    _ = try rig.watch(task_id, news);
    try rig.say(task_id, "Turn 12");
    try rig.expectLastTurns("Turn 11,Turn 02,Turn 12");
    const segments = rig.task(task_id).durable.foreign_segments.items;
    try std.testing.expectEqual(1, segments.len);
    try std.testing.expectEqual(shared_session.Segment{ .after_run_id = edited, .first_message = 2, .last_message = 3, .kind = .metacodes }, segments[0]);
    try std.testing.expectEqual(.saved, rig.runOf(task_id, edited).shared_copy);
    for ([_]u64{ first, second }) |replaced| try std.testing.expectEqual(.rewound, rig.runOf(task_id, replaced).shared_copy);
    try rig.expectConversation(&id, &.{ "Turn 11", "Turn 02", "Turn 12" });
}

test "a message sent again word for word stays on screen when the conversation comes back, also without a checkpoint" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |long| {
        errdefer std.debug.print("without a checkpoint: {}\n", .{long});
        var rig: Rig = undefined;
        try rig.initWith(true);
        defer rig.deinit();
        const task_id = if (long) (try rig.createLong(arena))[0] else try rig.create();
        const id = rig.binding(task_id).?.session_id;
        if (!long) {
            try rig.say(task_id, "Turn 01");
            try rig.say(task_id, "Turn 02");
        }
        const before = rig.task(task_id).durable.foreign_segments.items.len;
        const replaced = Rig.latestRun(rig.task(task_id));
        const again = try rig.edit(task_id, replaced, "Turn 02");
        try rig.goOnElsewhere(&id, "Turn 03");
        _ = try rig.watch(task_id, news);
        try rig.say(task_id, "Turn 04");
        if (long)
            try rig.provider.expectAllSinceFirst("Turn 02,Turn 03,Turn 04")
        else
            try rig.expectLastTurns("Turn 01,Turn 02,Turn 03,Turn 04");
        try std.testing.expectEqual(.saved, rig.runOf(task_id, again).shared_copy);
        try std.testing.expectEqual(.rewound, rig.runOf(task_id, replaced).shared_copy);
        const segments = rig.task(task_id).durable.foreign_segments.items;
        try std.testing.expectEqual(before + 1, segments.len);
        try std.testing.expectEqual(again, segments[before].after_run_id.?);
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });
    }
}

test "an edited message no checkpoint has leaves the history shown once, and later ones can be edited" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.initWith(true);
    defer rig.deinit();
    const task_id, const id = try rig.createLong(arena);
    const second = Rig.latestRun(rig.task(task_id));
    // Opened again, what was said last is confirmed, and then replaced.
    try rig.restart();
    _ = try rig.watch(task_id, Rig.canSend);
    try rig.say(task_id, "Turn 03");
    const kept = rig.task(task_id).durable.foreign_segments.items.len;
    const edited = try rig.edit(task_id, second, "Turn 12");
    try std.testing.expectEqual(.export_size_limit, rig.task(task_id).durable.checkpoint_attempt);
    try rig.restart();
    _ = try rig.watch(task_id, Rig.canSend);
    try rig.say(task_id, "Turn 04");
    // All of it is MetaWork's own, and was known as that.
    try std.testing.expectEqual(kept, rig.task(task_id).durable.foreign_segments.items.len);
    try std.testing.expectEqual(.saved, rig.runOf(task_id, edited).shared_copy);
    try rig.goOnElsewhere(&id, "Turn 05");
    _ = try rig.watch(task_id, news);
    try rig.say(task_id, "Turn 06");
    try std.testing.expectEqual(kept + 1, rig.task(task_id).durable.foreign_segments.items.len);
    _ = try rig.edit(task_id, Rig.latestRun(rig.task(task_id)), "Turn 16");
    try rig.provider.expectAllSinceFirst("Turn 12,Turn 04,Turn 05,Turn 16");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 12", "Turn 04", "Turn 05", "Turn 16" });
}

/// An edit that fails before its turn begins loses nothing of the conversation,
/// or says what is gone. Each way has a test of its own, so that one that fails
/// hides no other, and says what came of it on a line.
fn editInVain(shared: bool, at: Fault.At) !void {
    defer stuck.fault = null;
    errdefer |err| std.debug.print("edit in vain, {s}, {t}: {t}\n", .{ if (shared) "shared" else "alone", at, err });
    var rig: Rig = undefined;
    try rig.initWith(at == .process);
    defer rig.deinit();
    rig.new_tasks_share = shared;
    const task_id = try rig.create();
    try std.testing.expectEqual(shared, rig.binding(task_id) != null);
    for ([_][]const u8{ "Turn 01", "Turn 02", "Turn 03" }) |text| try rig.say(task_id, text);
    const last = Rig.latestRun(rig.task(task_id));
    const second = last - 1;
    if (at == .crash) try rig.keepStore();
    var fault: Fault = .{ .at = at, .rig = &rig, .task_id = task_id };
    stuck.fault = &fault;
    try std.testing.expectEqual(.accepted, (try rig.host.control.editTaskInput("edit-in-vain", task_id, second, .{ .text = "Turn 12" })).outcome);
    fault.end();
    const began = std.Io.Timestamp.now(io, .awake);
    while (true) : (try rig.pass()) {
        fault.end();
        if (stuck.fault == null) {
            const task = rig.task(task_id);
            const run_id = Rig.latestRun(task);
            const given_back = for (task.input_submissions.items) |*submission| {
                if (submission.state != .failed or !std.mem.eql(u8, submission.submission.operationId(), "edit-in-vain")) continue;
                // Nobody knows then whether anything was taken back.
                if (at == .answer) try std.testing.expectEqual(.rewind_failed, submission.reason.?);
                break true;
            } else false;
            const run = state.findRun(task.durable.runs, run_id).?;
            if (at == .crash) break;
            if (given_back or (run_id != last and state.productTerminalFacts(run) != null and run.event_stream_finalized)) break;
        }
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.EditNotSettled;
    }
    try std.testing.expect(!fault.failed);
    if (at == .crash) {
        rig.close();
        if (shared) try rig.copyStore("kept-shared", "shared");
        try rig.crashedThen();
    }
    // What was said stays on screen. Kept in MetaWork alone, or with
    // nothing done yet, the conversation still has it. Else it is said of
    // each that the model does not.
    const whole = !shared or at == .prepare;
    if (at == .prepare and shared) {
        const id = rig.binding(task_id).?.session_id;
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
    }
    // With the answer lost MetaWork does not know that AgentCore went back, and
    // a message sent while the old Session is still being closed is given back
    // (`oneWhileClosing`). This one is written with what is there on screen.
    // Whatever came after the rewind closes that Session, which until then says
    // that a message may be sent.
    if (shared) _ = try rig.watch(task_id, if (at == .prepare) maySend else Rig.canSend);
    try rig.say(task_id, "Turn 09");
    try rig.expectLastTurns(if (whole) "Turn 01,Turn 02,Turn 03,Turn 09" else "Turn 01,Turn 09");
    if (shared) {
        const id = rig.binding(task_id).?.session_id;
        try rig.expectConversation(&id, if (whole) &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 09" } else &.{ "Turn 01", "Turn 09" });
    }
    for ([_]bool{ false, true }) |restarted| {
        errdefer std.debug.print("restarted: {}\n", .{restarted});
        if (restarted) try rig.restart();
        const task = rig.task(task_id);
        for ([_]u64{ second, last }) |run_id| {
            const run = rig.runOf(task_id, run_id);
            errdefer std.debug.print("run {d}: replaced by {?d}, copy {t}, coverage {t}\n", .{ run_id, run.superseded_by_run_id, run.shared_copy, run.coverage });
            try std.testing.expect(policy.runProjected(task, run));
            try std.testing.expectEqual(!whole, policy.turnForgotten(task, run) or policy.turnOutsideShared(task, run) != null);
        }
        // Nothing MetaWork wrote is shown over again as somebody else's,
        // and what came before the edited turn can still be edited.
        try std.testing.expectEqual(0, task.durable.foreign_segments.items.len);
        try std.testing.expect(policy.editablePosition(task, rig.runOf(task_id, second - 1)) == .position);
    }
    std.debug.print("edit in vain, {s}, {t}: passed\n", .{ if (shared) "shared" else "alone", at });
}

test "an edit that is not prepared loses nothing unsaid, in a shared conversation" {
    try editInVain(true, .prepare);
}

test "an edit that gets no answer to its rewind loses nothing unsaid, in a shared conversation" {
    try editInVain(true, .answer);
}

test "an edit that the history refuses loses nothing unsaid, in a shared conversation" {
    try editInVain(true, .history);
}

test "an edit that the history has not taken when the machine stops loses nothing unsaid, in a shared conversation" {
    try editInVain(true, .crash);
}

test "an edit that nobody can take loses nothing unsaid, in a shared conversation" {
    try editInVain(true, .queue);
}

test "an edit that loses the execution process loses nothing unsaid, in a shared conversation" {
    try editInVain(true, .process);
}

test "an edit that is not prepared loses nothing unsaid, in MetaWork alone" {
    try editInVain(false, .prepare);
}

test "an edit that gets no answer to its rewind loses nothing unsaid, in MetaWork alone" {
    try editInVain(false, .answer);
}

test "an edit that the history refuses loses nothing unsaid, in MetaWork alone" {
    try editInVain(false, .history);
}

test "an edit that the history has not taken when the machine stops loses nothing unsaid, in MetaWork alone" {
    try editInVain(false, .crash);
}

test "an edit that nobody can take loses nothing unsaid, in MetaWork alone" {
    try editInVain(false, .queue);
}

test "an edit that loses the execution process loses nothing unsaid, in MetaWork alone" {
    try editInVain(false, .process);
}

/// The Task's Session is being closed, which does not end before `close_goes`.
/// Three turns were said. With `failed_edit` an edit of the second one was given
/// back and closed it, else the fourth was stopped and the Session let go of.
fn closing(rig: *Rig, shared: bool, failed_edit: bool) !u64 {
    rig.new_tasks_share = shared;
    const task_id = try rig.create();
    try std.testing.expectEqual(shared, rig.binding(task_id) != null);
    for ([_][]const u8{ "Turn 01", "Turn 02", "Turn 03" }) |text| try rig.say(task_id, text);
    if (shared) try rig.untilTitled(task_id);
    try beginClosing(rig, task_id, shared, failed_edit);
    return task_id;
}

fn beginClosing(rig: *Rig, task_id: u64, shared: bool, failed_edit: bool) !void {
    const control = &rig.host.control;
    const last = Rig.latestRun(rig.task(task_id));
    if (failed_edit) {
        var fault: Fault = .{ .at = .answer, .rig = rig, .task_id = task_id };
        stuck.fault = &fault;
        defer stuck.fault = null;
        rig.slow = true;
        try std.testing.expectEqual(.accepted, (try control.editTaskInput("edit-in-vain", task_id, last - 1, .{ .text = "Turn 12" })).outcome);
        try std.testing.expect(!try rig.settled(task_id, "edit-in-vain", last));
    } else {
        try rig.provider.hold();
        try std.testing.expectEqual(.accepted, (try control.sendInput("cut-short", task_id, .{ .text = "Turn 04" })).outcome);
        for (0..3_000) |_| {
            try rig.pass();
            const report = try rig.provider.tell("turns");
            defer allocator.free(report);
            if (std.mem.indexOf(u8, report, "Turn 04") != null) break;
        } else return error.ModelNotAsked;
        try control.cancel(task_id, last + 1);
        try rig.provider.release();
        for (0..3_000) |_| {
            try rig.pass();
            const run = rig.runOf(task_id, last + 1);
            if (state.productTerminalFacts(run) != null and run.event_stream_finalized and rig.task(task_id).runtime.active_operation == .none and !rig.task(task_id).runtime.worker_leases.hasLive()) break;
        } else return error.TurnNotSettled;
        rig.slow = true;
        if (shared)
            task_api.holding.requestLetGo(rig.task(task_id), .capacity, .{ .context = &rig.host.wakes, .notify_fn = f.ControlWakes.changed })
        else
            try std.testing.expect(try control_api.TestSupport.retryTaskSessionClose(control, task_id));
    }
    for (0..3_000) |_| {
        const runtime = &rig.task(task_id).runtime;
        if (runtime.hasClosingSession() and runtime.close_thread != null and !runtime.close_requested) return;
        try rig.pass();
    }
    rig.tellWhere(task_id, "closing");
    return error.NotClosing;
}

fn messageOf(rig: *Rig, task_id: u64, operation_id: []const u8) !*@typeInfo(@FieldType(state.Task, "input_submissions").Slice).pointer.child {
    for (rig.task(task_id).input_submissions.items) |*record| if (std.mem.eql(u8, record.submission.operationId(), operation_id)) return record;
    return error.MessageGone;
}

/// What the user does while the Session is still being closed waits for that,
/// and then takes place.
fn whileClosing(shared: bool) !void {
    var failed: ?anyerror = null;
    for (std.enums.values(Meanwhile)) |what| oneWhileClosing(shared, what) catch |err| {
        failed = err;
    };
    if (failed) |err| return err;
}

const Meanwhile = enum { send, edit, resend, go_on };

fn ask(control: *control_api.Runtime, task_id: u64, what: Meanwhile, last: u64, given_back: []const u8, operation_id: []const u8) !void {
    const result = switch (what) {
        .send => try control.sendInput(operation_id, task_id, .{ .text = "Turn 09" }),
        .edit => try control.editTaskInput(operation_id, task_id, last - 2, .{ .text = "Turn 09" }),
        .resend => try control.retryTaskInput(task_id, given_back, operation_id),
        .go_on => try control.recoverTaskRun(task_id, last, operation_id, .{ .@"continue" = "Turn 09" }),
    };
    if (result.outcome != .accepted) std.debug.print("refused: {?t}\n", .{result.reason});
    try std.testing.expectEqual(.accepted, result.outcome);
}

fn oneWhileClosing(shared: bool, what: Meanwhile) !void {
    errdefer |err| std.debug.print("while closing, {s}, {t}: {t}\n", .{ if (shared) "shared" else "alone", what, err });
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try closing(&rig, shared, what != .go_on);
    const control = &rig.host.control;
    const before = Rig.latestRun(rig.task(task_id));
    try ask(control, task_id, what, before, "edit-in-vain", "meanwhile");
    for (0..30) |_| {
        try rig.pass();
        const record = try messageOf(&rig, task_id, "meanwhile");
        if (record.state != .waiting) std.debug.print("given back: {?t}\n", .{record.reason});
        try std.testing.expectEqual(.waiting, record.state);
    }
    try std.testing.expect(rig.task(task_id).runtime.hasClosingSession());
    if (shared) {
        const controls = rig.task(task_id).shared_shown.?.controls;
        try std.testing.expect(!controls.send and !controls.change);
    }
    rig.slow = false;
    rig.close_goes.set(io);
    // The failed edit left the shared conversation other than the user saw it:
    // what was written then comes back, and is asked for again.
    const unseen = shared and what != .go_on;
    try std.testing.expectEqual(!unseen, try rig.settled(task_id, "meanwhile", before));
    if (unseen) {
        try std.testing.expect(!rig.task(task_id).runtime.hasClosingSession());
        try std.testing.expectEqual(.conversation_moved_on, (try messageOf(&rig, task_id, "meanwhile")).reason.?);
        // The message opened the conversation, and it stays open here.
        _ = try rig.watch(task_id, struct {
            fn known(shown: *const Shown) bool {
                return shown.controls.send;
            }
        }.known);
        try ask(control, task_id, what, before, "meanwhile", "again");
        try std.testing.expect(try rig.settled(task_id, "again", before));
    }
    switch (what) {
        .send => try rig.provider.expectTurns(if (shared) "Turn 01,Turn 09" else "Turn 01,Turn 02,Turn 03,Turn 09"),
        .edit => try rig.provider.expectTurns("Turn 09"),
        .resend => try rig.provider.expectTurns(if (shared) "Turn 01,Turn 12" else "Turn 01,Turn 02,Turn 03,Turn 12"),
        .go_on => {
            const report = try rig.provider.tell("turns");
            defer allocator.free(report);
            errdefer std.debug.print("the model got {s}\n", .{report});
            for ([_][]const u8{ "Turn 01,Turn 02,Turn 03", "Turn 09" }) |text| try std.testing.expect(std.mem.indexOf(u8, report, text) != null);
        },
    }
    std.debug.print("while closing, {s}, {t}: passed\n", .{ if (shared) "shared" else "alone", what });
}

/// Until the conversation a message has opened is sorted into what is MetaWork's
/// and what is not. A message that comes back does so before that. It stays
/// open here.
fn untilSorted(rig: *Rig, task_id: u64) !void {
    _ = try rig.watch(task_id, struct {
        fn known(shown: *const Shown) bool {
            return shown.controls.send;
        }
    }.known);
    try std.testing.expect(rig.task(task_id).sharing == .writer);
}

/// Nothing MetaWork wrote is somebody else's, and its first turn can be edited.
fn expectOwn(rig: *Rig, task_id: u64) !void {
    const task = rig.task(task_id);
    errdefer for (task.durable.foreign_segments.items) |segment| std.debug.print("said to be somebody else's: {any}\n", .{segment});
    try std.testing.expectEqual(0, task.durable.foreign_segments.items.len);
    const first = for (task.durable.runs) |*slot| {
        if (slot.*) |*run| if (run.generation == 1) break run;
    } else return error.NoFirstRun;
    try std.testing.expect(task_api.testing.policy_module.editablePosition(task, first) == .position);
}

test "an edit in vain is known for MetaWork's own while a title is being written" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const control = &rig.host.control;
    stuck.hold_title = true;
    defer stuck.title_goes.set(io);
    const task_id = try rig.create();
    for ([_][]const u8{ "Turn 01", "Turn 02", "Turn 03" }) |text| try rig.say(task_id, text);
    const began = std.Io.Timestamp.now(io, .awake);
    while (!stuck.title_waiting.load(.acquire)) try rig.passSince(began, task_id, "the title to be written");
    // AgentCore has taken the second turn back, and MetaWork does not know. The
    // Session is still being closed.
    try beginClosing(&rig, task_id, true, true);
    const before = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.accepted, (try control.sendInput("meanwhile", task_id, .{ .text = "Turn 09" })).outcome);
    rig.slow = false;
    rig.close_goes.set(io);
    // The message is about to open the conversation, and the look after the
    // closing fell into the title.
    const closed = std.Io.Timestamp.now(io, .awake);
    while (true) : (try rig.passSince(closed, task_id, "the look to fall into the title")) {
        const entry = control.shared_watch.entries.getPtr(task_id) orelse continue;
        if (rig.task(task_id).sharing_open_at_ms != null and entry.missed and !entry.looking) break;
    }
    stuck.title_goes.set(io);
    try std.testing.expect(!try rig.settled(task_id, "meanwhile", before));
    const back = try messageOf(&rig, task_id, "meanwhile");
    try std.testing.expectEqual(.conversation_moved_on, back.reason.?);
    try std.testing.expectEqualStrings("Turn 09", back.input.text.value);
    try untilSorted(&rig, task_id);
    try expectOwn(&rig, task_id);
    try rig.restart();
    _ = try rig.watch(task_id, Rig.canSend);
    try expectOwn(&rig, task_id);
    const last = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.accepted, (try control.editTaskInput("again", task_id, last - 2, .{ .text = "Turn 09" })).outcome);
    try std.testing.expect(try rig.settled(task_id, "again", last));
    try rig.provider.expectTurns("Turn 09");
}

test "an edit in vain is known for MetaWork's own by a message that opens the conversation unseen" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    for ([_][]const u8{ "Turn 01", "Turn 02", "Turn 03" }) |text| try rig.say(task_id, text);
    const last = Rig.latestRun(rig.task(task_id));
    // The machine stops once AgentCore has taken the second turn back, before
    // the history knows.
    try rig.keepStore();
    var fault: Fault = .{ .at = .crash, .rig = &rig, .task_id = task_id };
    stuck.fault = &fault;
    defer stuck.fault = null;
    try std.testing.expectEqual(.accepted, (try rig.host.control.editTaskInput("edit-in-vain", task_id, last - 1, .{ .text = "Turn 12" })).outcome);
    const began = std.Io.Timestamp.now(io, .awake);
    while (stuck.fault != null) try rig.passSince(began, task_id, "the edit to go wrong");
    try std.testing.expect(!fault.failed);
    rig.close();
    try rig.copyStore("kept-shared", "shared");
    try rig.crashedThen();
    // Nobody has the Task on screen, as when a schedule sends for it.
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("unseen", task_id, .{ .text = "Turn 09" })).outcome);
    try std.testing.expect(!try rig.settled(task_id, "unseen", last));
    try untilSorted(&rig, task_id);
    try expectOwn(&rig, task_id);
}

test "what somebody else wrote after the last look is not said to be MetaWork's" {
    for ([_]bool{ false, true }) |rewinds| {
        errdefer std.debug.print("they went back first: {}\n", .{rewinds});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        for ([_][]const u8{ "Turn 01", "Turn 02" }) |text| try rig.say(task_id, text);
        try rig.restart();
        _ = try rig.watch(task_id, Rig.canSend);
        const before = Rig.latestRun(rig.task(task_id));
        // The title keeps the message from opening it, and AgentCore has not
        // begun with that: the way is free for others.
        stuck.hold_title = true;
        defer stuck.title_goes.set(io);
        try rig.host.control.renameTask(task_id, "A name of my own");
        const named = std.Io.Timestamp.now(io, .awake);
        while (!stuck.title_waiting.load(.acquire)) try rig.passSince(named, task_id, "the title to be written");
        justLooked(&rig, task_id);
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("mine", task_id, .{ .text = "Turn 09" })).outcome);
        const sent = std.Io.Timestamp.now(io, .awake);
        while (rig.task(task_id).sharing_open_at_ms == null) try rig.passSince(sent, task_id, "the message to open the conversation");
        {
            var metacodes = try rig.startElsewhere();
            defer metacodes.deinit();
            try rig.openElsewhere(&metacodes, &id);
            if (rewinds) try metacodes.rewind(1);
            try metacodes.run(1, "Turn 03");
            try metacodes.close();
            try metacodes.finish();
        }
        stuck.title_goes.set(io);
        try std.testing.expect(!try rig.settled(task_id, "mine", before));
        try std.testing.expectEqual(.conversation_moved_on, (try messageOf(&rig, task_id, "mine")).reason.?);
        try untilSorted(&rig, task_id);
        const segments = rig.task(task_id).durable.foreign_segments.items;
        errdefer for (segments) |segment| std.debug.print("said to be somebody else's: {any}\n", .{segment});
        try std.testing.expect(segments.len > 0);
        try std.testing.expectEqual(.metacodes, segments[segments.len - 1].kind);
    }
}

/// Two turns of MetaWork's, the last of which the other application took back
/// and put `theirs` in its place while MetaWork was closed. The model answers
/// every turn alike, so the message MetaWork confirmed last still reads the same.
fn lastTurnReplaced(rig: *Rig, theirs: []const []const u8) !u64 {
    return turnsReplaced(rig, &.{ "Turn 01", "Turn 02" }, theirs);
}

/// The same of the second of `ours` and all that follow it.
fn turnsReplaced(rig: *Rig, ours: []const []const u8, theirs: []const []const u8) !u64 {
    try rig.init();
    errdefer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    for (ours) |text| try rig.say(task_id, text);
    rig.close();
    {
        const workspace = try std.fs.path.join(allocator, &.{ rig.root, "workspace" });
        defer allocator.free(workspace);
        var metacodes: shared_peer.Peer = try .start(options.peer_path, rig.root, workspace, rig.provider.endpoint);
        defer metacodes.deinit();
        try rig.openElsewhere(&metacodes, &id);
        try metacodes.rewind(3);
        for (theirs, 1..) |text, run_id| try metacodes.run(run_id, text);
        try metacodes.close();
        try metacodes.finish();
    }
    try rig.open();
    return task_id;
}

const replacements = [_][]const []const u8{ &.{"Turn 03"}, &.{ "Turn 03", "Turn 04" } };

test "a turn put in place of MetaWork's last one is seen, also when the answer reads the same" {
    for (replacements) |theirs| {
        errdefer std.debug.print("{d} turns of theirs\n", .{theirs.len});
        var rig: Rig = undefined;
        const task_id = try lastTurnReplaced(&rig, theirs);
        defer rig.deinit();
        const shown = try rig.watch(task_id, struct {
            fn read(shown: *const Shown) bool {
                return shown.controls.send and !shown.loading;
            }
        }.read);
        const content = shown.content orelse return error.NothingShown;
        try rig.expectText(task_id, content.version, theirs, &.{"Turn 02"});
        try rig.say(task_id, "Turn 09");
        const segments = rig.task(task_id).durable.foreign_segments.items;
        try std.testing.expect(segments.len > 0);
        try std.testing.expectEqual(.metacodes, segments[segments.len - 1].kind);
    }
}

/// As many turns as MetaWork's, the same last one, and another before it.
const between = struct {
    const ours = [_][]const u8{ "Turn 01", "Turn 02", "Turn 03" };
    const theirs = [_][]const u8{ "Turn 09", "Turn 03" };
};

test "a turn put in place of one before MetaWork's last is seen, also when all that follows reads the same" {
    for ([_]bool{ true, false }) |looked| {
        errdefer std.debug.print("looked first: {}\n", .{looked});
        var rig: Rig = undefined;
        const task_id = try turnsReplaced(&rig, &between.ours, &between.theirs);
        defer rig.deinit();
        const id = rig.binding(task_id).?.session_id;
        try std.testing.expectEqual(6, rig.binding(task_id).?.own.?.count);
        if (looked) {
            const content = (try rig.watch(task_id, contentShown)).content.?;
            try std.testing.expect(content.rewritten);
            try rig.expectText(task_id, content.version, &.{"Turn 09"}, &.{"Turn 02"});
        } else {
            // Nobody has seen it: the message comes back, and nothing is changed.
            const before = Rig.latestRun(rig.task(task_id));
            try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("too-soon", task_id, .{ .text = "Turn 10" })).outcome);
            try std.testing.expect(!try rig.settled(task_id, "too-soon", before));
            try std.testing.expectEqual(.conversation_moved_on, (try messageOf(&rig, task_id, "too-soon")).reason.?);
        }
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 09", "Turn 03" });
    }
}

test "MetaWork's turn that was replaced before its last one is said to be out of the conversation, and the others are not" {
    var rig: Rig = undefined;
    const task_id = try turnsReplaced(&rig, &between.ours, &between.theirs);
    defer rig.deinit();
    const id = rig.binding(task_id).?.session_id;
    const third = Rig.latestRun(rig.task(task_id));
    _ = try rig.watch(task_id, contentShown);
    try rig.say(task_id, "Turn 10");
    for ([_]u64{ third - 2, third - 1, third, third + 1 }, [_]shared_session.RunCopy{ .saved, .rewound, .saved, .saved }) |run_id, copy| {
        errdefer std.debug.print("run {d}\n", .{run_id});
        try std.testing.expectEqual(copy, rig.runOf(task_id, run_id).shared_copy);
    }
    try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{.{ .after_run_id = third, .first_message = 0, .last_message = 5, .kind = .metacodes }}), @as([]const shared_session.Segment, rig.task(task_id).durable.foreign_segments.items));
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 09", "Turn 03", "Turn 10" });
}

test "turns a crash kept from being counted are not shown as somebody else's, and no message comes back for them" {
    for ([_]bool{ true, false }) |looked| {
        errdefer std.debug.print("looked first: {}\n", .{looked});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        defer stuck.last_goes.set(io);
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        stuck.hold_last.store(.unread, .release);
        for ([_][]const u8{ "Turn 02", "Turn 03" }) |text| try rig.say(task_id, text);
        try std.testing.expect(stuck.last_waiting.load(.acquire));
        // Quitting would read what is left, and count it.
        try rig.keepStore();
        try rig.crashedThen();
        try std.testing.expectEqual(2, rig.binding(task_id).?.own.?.count);
        const before = Rig.latestRun(rig.task(task_id));
        for ([_]u64{ before - 1, before }) |run_id| try std.testing.expectEqual(.saved, rig.runOf(task_id, run_id).shared_copy);
        if (looked) {
            const content = (try rig.watch(task_id, contentShown)).content.?;
            try std.testing.expectEqual(6, content.total);
            try std.testing.expectEqual(6, content.begins);
            try std.testing.expect(!content.rewritten);
        }
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("unseen", task_id, .{ .text = "Turn 04" })).outcome);
        try std.testing.expect(try rig.settled(task_id, "unseen", before));
        try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
        try std.testing.expectEqual(8, rig.binding(task_id).?.own.?.count);
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });
    }
}

test "an edit of a turn that was replaced elsewhere does not take out what was put there" {
    for (replacements) |theirs| {
        errdefer std.debug.print("{d} turns of theirs\n", .{theirs.len});
        var rig: Rig = undefined;
        const task_id = try lastTurnReplaced(&rig, theirs);
        defer rig.deinit();
        _ = try rig.watch(task_id, Rig.canSend);
        const last = Rig.latestRun(rig.task(task_id));
        // Refused, or given back: either way nothing of theirs is gone.
        const edited = try rig.host.control.editTaskInput("edit", task_id, last, .{ .text = "Turn 12" });
        const taken = edited.outcome == .accepted and try rig.settled(task_id, "edit", last);
        errdefer std.debug.print("the edit: {t}, its turn ran: {}\n", .{ edited.outcome, taken });
        const id = rig.binding(task_id).?.session_id;
        const all = try std.mem.concat(allocator, []const u8, &.{ &.{"Turn 01"}, theirs });
        defer allocator.free(all);
        try rig.expectConversation(&id, all);
    }
}

test "nothing of MetaWork's is taken for replaced where another application only goes on" {
    const How = enum { spaces, credential, marked, compacted_here, compacted_elsewhere, named };
    for (std.enums.values(How)) |how| {
        errdefer std.debug.print("{t}\n", .{how});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        switch (how) {
            .spaces => for ([_][]const u8{ "Turn 01", "  # Turn 02\r\n\n\t with  \u{3000}spaces \n\n" }) |text| try rig.say(task_id, text),
            .credential => for ([_][]const u8{ "Turn 01", "Turn 02 with " ++ provider_key ++ " in it" }) |text| try rig.say(task_id, text),
            // AgentCore takes a text that begins so for one of its own.
            .marked => for ([_][]const u8{ "Turn 01", "[progress update] Turn 02" }) |text| try rig.say(task_id, text),
            .named => try rig.say(task_id, "Turn 01"),
            .compacted_here, .compacted_elsewhere => try rig.sayEnough(task_id),
        }
        if (how == .compacted_here) try rig.compact(task_id);
        rig.close();
        {
            var metacodes: shared_peer.Peer = try .start(options.peer_path, rig.root, try std.fs.path.join(arena, &.{ rig.root, "workspace" }), rig.provider.endpoint);
            defer metacodes.deinit();
            if (how == .named) try metacodes.rename(&id, "Their name");
            try rig.openElsewhere(&metacodes, &id);
            if (how == .compacted_elsewhere) {
                // AgentCore compacts only what has grown long.
                allocator.free(try rig.provider.tell("usage 120000"));
                try metacodes.run(1, "Turn 19");
                allocator.free(try rig.provider.tell("usage 1"));
                try metacodes.compact();
            }
            try metacodes.run(2, "Turn 20");
            try metacodes.close();
            try metacodes.finish();
        }
        try rig.open();
        if (how == .compacted_elsewhere) try std.testing.expect((try compactedAt(&rig, arena, task_id)) > 0);
        const own = rig.binding(task_id).?.own.?.count;
        const content = (try rig.watch(task_id, contentShown)).content.?;
        const screen = rig.expectText(task_id, content.version, &.{"Turn 20"}, &.{"Turn 01"});
        errdefer std.debug.print("the screen has only what is theirs: {any}\n", .{screen});
        try rig.say(task_id, "Turn 21");
        const segments = rig.task(task_id).durable.foreign_segments.items;
        errdefer for (segments) |segment| std.debug.print("said to be somebody else's: {any}\n", .{segment});
        try std.testing.expectEqual(1, segments.len);
        try std.testing.expectEqual(own, segments[0].first_message);
        for (rig.task(task_id).durable.runs) |*slot| if (slot.*) |*run| try std.testing.expectEqual(.saved, run.shared_copy);
        try screen;
    }
}

fn contentShown(shown: *const Shown) bool {
    return shown.controls.send and !shown.loading and shown.content != null;
}

test "a conversation that could not be read to its end is not said to be another one" {
    defer stuck.turns_answer = null;
    for (std.enums.values(@FieldType(@typeInfo(@FieldType(Stuck, "turns_answer")).optional.child, "how"))) |how| {
        errdefer std.debug.print("MetaWork's last turn: {t}\n", .{how});
        stuck.turns_answer = null;
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        for ([_][]const u8{ "Turn 01", "Turn 02" }) |text| try rig.say(task_id, text);
        const own = rig.binding(task_id).?.own.?.count;
        try rig.goOnElsewhere(&id, "Turn 03");
        _ = try rig.watch(task_id, contentShown);
        const last = Rig.latestRun(rig.task(task_id));
        stuck.turns_answer = .{ .from = own - 2, .how = how };
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("too-early", task_id, .{ .text = "Turn 04" })).outcome);
        const ran = try rig.settled(task_id, "too-early", last);
        const durable = &rig.task(task_id).durable;
        errdefer std.debug.print("the turn ran: {}, said to be somebody else's: {any}\n", .{ ran, durable.foreign_segments.items });
        // Given back, with nothing in the history about it.
        try std.testing.expect(!ran);
        try std.testing.expectEqual(0, durable.foreign_segments.items.len);
        for (durable.runs) |*slot| if (slot.*) |*run| try std.testing.expectEqual(.saved, run.shared_copy);
        stuck.turns_answer = null;
        _ = try rig.watch(task_id, contentShown);
        try rig.say(task_id, "Turn 05");
        const segments = rig.task(task_id).durable.foreign_segments.items;
        try std.testing.expectEqual(1, segments.len);
        try std.testing.expectEqual(own, segments[0].first_message);
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 05" });
    }
}

/// Where the shared copy was compacted.
fn compactedAt(rig: *Rig, arena: std.mem.Allocator, task_id: u64) !u64 {
    return (try lookedAt(rig, arena, task_id)).compact_boundary;
}

test "a conversation is opened whether or not anybody can say who wrote it last" {
    for ([_]@FieldType(Stuck, "look_answer"){ .failure, .none, .without_writer }) |answer| {
        errdefer std.debug.print("the look: {t}\n", .{answer});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try rig.restart();
        _ = try rig.watch(task_id, Rig.canSend);
        stuck.look_answer = answer;
        try rig.say(task_id, "Turn 02");
        try std.testing.expectEqual(1, stuck.opened.load(.acquire));
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
        try expectOwn(&rig, task_id);
    }
}

test "what is asked for while the Session is still being closed takes place after that, in a shared conversation" {
    try whileClosing(true);
}

test "what is asked for while the Session is still being closed takes place after that, in MetaWork alone" {
    try whileClosing(false);
}

/// A Session whose closing does not end keeps a message for half a minute, and
/// not for ever.
fn neverClosed(shared: bool) !void {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.close();
    rig.close_goes = .unset;
    rig.ahead_ms = 0;
    try rig.open();
    const task_id = try closing(&rig, shared, true);
    const control = &rig.host.control;
    const before = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.accepted, (try control.sendInput("meanwhile", task_id, .{ .text = "Turn 09" })).outcome);
    for (0..10) |_| try rig.pass();
    try std.testing.expectEqual(.waiting, (try messageOf(&rig, task_id, "meanwhile")).state);
    if (shared) try std.testing.expect(!rig.task(task_id).shared_shown.?.controls.send);
    // Nothing else may wake the app then.
    const left = (rig.wake_at orelse return error.NobodyWakesIt) -| Rig.nowUnixMs(&rig).?;
    try std.testing.expect(left > 0 and left <= 30_000);
    rig.ahead_ms = left + 1;
    // It rings once.
    rig.wake_at = null;
    control.onUnattendedWaitTimer();
    const back = try messageOf(&rig, task_id, "meanwhile");
    try std.testing.expectEqual(.failed, back.state);
    try std.testing.expectEqual(.session_releasing, back.reason.?);
    try std.testing.expectEqual(before, Rig.latestRun(rig.task(task_id)));
    // It is kept, and goes once the Session is closed after all.
    const refused = try control.retryTaskInput(task_id, "meanwhile", "again");
    try std.testing.expectEqual(.rejected, refused.outcome);
    try std.testing.expectEqual(.session_releasing, refused.reason.?);
    // The input is not held back for ever either.
    if (shared) {
        try rig.pass();
        try std.testing.expect(rig.task(task_id).runtime.hasClosingSession());
        try std.testing.expect(rig.task(task_id).shared_shown.?.controls.send);
    }
    rig.slow = false;
    rig.close_goes.set(io);
    for (0..3_000) |_| {
        try rig.pass();
        if (!rig.task(task_id).runtime.hasClosingSession()) break;
    } else return error.NotClosed;
    try std.testing.expectEqual(null, rig.wake_at);
    if (shared) _ = try rig.watch(task_id, Rig.canSend);
    try std.testing.expectEqual(.accepted, (try control.retryTaskInput(task_id, "meanwhile", "again")).outcome);
    try std.testing.expect(try rig.settled(task_id, "again", before));
    try rig.provider.expectTurns(if (shared) "Turn 01,Turn 09" else "Turn 01,Turn 02,Turn 03,Turn 09");
}

test "a message is given back when the Session is not closed in time, in a shared conversation" {
    try neverClosed(true);
}

test "a message is given back when the Session is not closed in time, in MetaWork alone" {
    try neverClosed(false);
}

test "a message is given back also when its time runs out in the middle of a pass" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.close();
    rig.close_goes = .unset;
    rig.ahead_ms = std.time.ms_per_hour;
    try rig.open();
    const task_id = try closing(&rig, false, true);
    const control = &rig.host.control;
    var later: u32 = 0;
    // The time runs out at each look a pass takes at it, one after the other.
    for (0..32) |looks| {
        errdefer std.debug.print("after {d} looks at the time\n", .{looks});
        // Set back, the time a close may take begins anew.
        rig.ahead_ms = std.time.ms_per_hour - (looks + 1) * std.time.ms_per_min;
        for (0..10) |_| try rig.pass();
        var name: [32]u8 = undefined;
        const operation_id = try std.fmt.bufPrint(&name, "meanwhile-{d}", .{looks});
        try std.testing.expectEqual(.accepted, (try control.sendInput(operation_id, task_id, .{ .text = "Turn 09" })).outcome);
        for (0..10) |_| try rig.pass();
        try std.testing.expectEqual(.waiting, (try messageOf(&rig, task_id, operation_id)).state);
        const wakes = rig.host.wakes.count.load(.seq_cst);
        rig.leap = .{ .looks = @intCast(looks), .ms = 30_000 };
        control.syncLifecycle();
        if (rig.leap != null) {
            // The pass was over before.
            rig.leap = null;
            break;
        }
        if ((try messageOf(&rig, task_id, operation_id)).state == .waiting) {
            later += 1;
            // Somebody has to have another pass made.
            if (rig.host.wakes.count.load(.seq_cst) == wakes and rig.wake_at == null) return error.NobodyWakesIt;
            control.syncLifecycle();
        }
        const back = try messageOf(&rig, task_id, operation_id);
        try std.testing.expectEqual(.failed, back.state);
        try std.testing.expectEqual(.session_releasing, back.reason.?);
    } else return error.PassWithoutEnd;
    try std.testing.expect(later != 0);
}

test "an edit cut short takes what it was to replace out of the conversation, and says so" {
    for ([_]bool{ false, true }) |answered| {
        errdefer std.debug.print("answered, and not recorded: {}\n", .{answered});
        var rig: Rig = undefined;
        try rig.initWith(true);
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try rig.say(task_id, "Turn 02");
        const second = Rig.latestRun(rig.task(task_id));
        try rig.provider.hold();
        try std.testing.expectEqual(.accepted, (try rig.host.control.editTaskInput("edit-cut-short", task_id, second, .{ .text = "Turn 12" })).outcome);
        for (0..3_000) |_| {
            try rig.pass();
            const report = try rig.provider.tell("turns");
            defer allocator.free(report);
            if (std.mem.indexOf(u8, report, "Turn 12") != null) break;
        } else return error.ModelNotAsked;
        // AgentCore has written the rewind by now, and what is asked instead,
        // and the history knows.
        try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 12" });
        try rig.keepStore();
        if (!answered) try rig.copyStore("shared", "kept-shared");
        try rig.provider.release();
        for (0..3_000) |_| {
            try rig.pass();
            if (rig.runOf(task_id, Rig.latestRun(rig.task(task_id))).shared_copy == .saved) break;
        } else return error.TurnNotSettled;
        // As if the machine had stopped at that point.
        if (answered) try rig.copyStore("shared", "kept-shared");
        rig.close();
        try rig.copyStore("kept-shared", "shared");
        try rig.crashedThen();
        _ = try rig.watch(task_id, struct {
            fn known(shown: *const Shown) bool {
                return shown.state == .free and shown.controls.send;
            }
        }.known);
        try rig.say(task_id, "Turn 03");
        try rig.expectLastTurns("Turn 01,Turn 12,Turn 03");
        const kept = rig.runOf(task_id, second);
        try std.testing.expectEqual(.rewound, kept.shared_copy);
        try std.testing.expect(policy.runProjected(rig.task(task_id), kept) and policy.turnForgotten(rig.task(task_id), kept));
        // The history is not shown over again as somebody else's.
        const segments = rig.task(task_id).durable.foreign_segments.items;
        // A known defect: the edited turn is, also where it has no answer the
        // history lacks. Once MetaWork knows a turn it was cut short in for its
        // own, `segments.len` is `@intFromBool(answered)`.
        try std.testing.expectEqual(1, segments.len);
        if (answered) try std.testing.expectEqual(.interrupted_run, segments[0].kind);
        if (answered)
            try rig.expectConversation(&id, &.{ "Turn 01", "Turn 12", "Turn 03" })
        else
            try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 12", ">Turn 03", "<Answered." });
    }
}

test "an edit neither whose rewind nor whose turn could be written gives back what it was to replace, once somebody went on from that" {
    // Only here one file can be kept from being replaced in a directory that
    // takes others.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.initWith(true);
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.say(task_id, "Turn 02");
    const second = Rig.latestRun(rig.task(task_id));
    const edited = edited: {
        try rig.setTranscriptWritable(arena, &id, false);
        defer rig.setTranscriptWritable(arena, &id, true) catch {};
        const edited = try rig.edit(task_id, second, "Turn 12");
        try std.testing.expectEqual(.unsaved, rig.runOf(task_id, edited).shared_copy);
        rig.close();
        break :edited edited;
    };
    const written = rig.writeElsewhere(&id, "Turn 03");
    try rig.open();
    try written;
    _ = try rig.watch(task_id, news);
    try rig.say(task_id, "Turn 04");
    try rig.expectLastTurns("Turn 01,Turn 02,Turn 03,Turn 04");
    try std.testing.expectEqual(.left_out, rig.runOf(task_id, edited).shared_copy);
    try std.testing.expectEqual(.saved, rig.runOf(task_id, second).shared_copy);
    try std.testing.expect(!task_api.testing.policy_module.runSuperseded(rig.task(task_id), rig.runOf(task_id, second)));
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });
}

test "a first turn that could not be saved in the shared directory is not forgotten" {
    // Only here a directory can be made read-only for its owner.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.provider.hold();
    // AgentCore saves a turn before it asks the model, and then as it goes on.
    // None of this one is there when the directory becomes read-only.
    stuck.hold_after_making = .{ .rig = &rig, .id = &id };
    const sent = try rig.host.control.sendInput("send-first", task_id, .{ .text = "Turn 01" });
    try std.testing.expectEqual(.accepted, sent.outcome);
    // The session is made, and its lock is there, before the model is asked.
    for (0..3_000) |_| {
        try rig.pass();
        const report = try rig.provider.tell("turns");
        defer allocator.free(report);
        if (std.mem.indexOf(u8, report, "Turn 01") != null) break;
    } else return error.ModelNotAsked;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const directory = try rig.sessionDirectory(arena.allocator(), &id);
    try rig.letCopyGo(&id);
    {
        try rig.setWritable(directory, false);
        defer rig.setWritable(directory, true) catch {};
        try rig.expectSaved(&.{});
        try rig.provider.release();
        for (0..3_000) |_| {
            try rig.pass();
            const task = rig.task(task_id);
            const run = state.findRun(task.durable.runs, Rig.latestRun(task)) orelse continue;
            if (state.productTerminalFacts(run) != null and run.coverage != .pending and task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
        } else return error.TurnNotSettled;
        const task = rig.task(task_id);
        try std.testing.expectEqual(.unsaved, state.findRun(task.durable.runs, Rig.latestRun(task)).?.shared_copy);
        try std.testing.expect(!rig.binding(task_id).?.published and task.durable.checkpoint != null);
        // It tries once more to save as it ends.
        rig.close();
    }
    try rig.open();
    try rig.expectSaved(&.{});
    // The check at the start finds no session, and lets the Task be: its
    // checkpoint makes it.
    const unmade = try rig.host.control.unmadeSharedSessions(allocator);
    defer allocator.free(unmade);
    try std.testing.expectEqual(0, unmade.len);
    rig.host.control.settleUnmadeSharedSession(&.{ .task_id = task_id, .session_id = id, .root = rig.shared }, .absent);
    try std.testing.expect(rig.binding(task_id) != null and !rig.task(task_id).sharing_ended);
    try rig.say(task_id, "Turn 02");
    try rig.provider.expectTurns("Turn 01,Turn 02");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
    for (rig.task(task_id).durable.runs) |entry| if (entry) |run| try std.testing.expectEqual(.saved, run.shared_copy);
}

test "a shared Task goes on with a model of another source, open or let go" {
    for ([_]bool{ false, true }) |let_go| {
        errdefer std.debug.print("let go before: {}\n", .{let_go});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.host.control.watchShared(task_id, &.{});
        try rig.say(task_id, "Turn 01");
        if (let_go) try rig.restart();
        const other = try std.mem.replaceOwned(u8, allocator, rig.provider.endpoint, "/v1/", "/other/v1/");
        defer allocator.free(other);
        try configureProvider(&rig.host.control, other);
        const before = rig.task(task_id).durable.execution_generation;
        try rig.chooseLastSource(task_id);
        try rig.say(task_id, "Turn 02");
        try std.testing.expect(rig.task(task_id).durable.execution_generation != before);
        try rig.provider.expectTurns("Turn 01,Turn 02");
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
        try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
    }
}

test "a shared conversation is kept until its first Skills are there, and let go of while they are read again" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const skill = "home/.agents/skills/probe/SKILL.md";
    try rig.dir.createDirPath(io, std.fs.path.dirname(skill).?);
    try rig.dir.writeFile(io, .{ .sub_path = skill, .data = "---\nname: probe\ndescription: The first\n---\nOne.\n" });
    rig.skills = true;
    try rig.restart();
    const control = &rig.host.control;
    const task_id = try control.createTaskForWorkspace(.automatic, null, try control_api.TestSupport.fixtureModelSelection(control), null, null, .{ .interactive = .full_access });
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    const task = rig.task(task_id);
    for (0..3_000) |_| {
        const there = task.runtime.pinnedCatalogConst() != null;
        if (task.initial_catalog_preparation == .loading and !there)
            try std.testing.expectEqual(.host_busy, task_api.holding.activityOf(task));
        if (there and task_api.holding.activityOf(task) == null) break;
        try rig.pass();
    } else return error.StillBusy;
    const first = try allocator.dupe(u8, task.runtime.pinnedCatalogConst().?.revision);
    defer allocator.free(first);

    // The Workspace's Skills are read again. The Session keeps the whole copy
    // it has: another is put in its place in one step, and only for a Run.
    try rig.dir.writeFile(io, .{ .sub_path = skill, .data = "---\nname: probe\ndescription: The second\n---\nTwo.\n" });
    try control.refreshWorkspaceCatalog(task.durable.workspace_id, task.durable.workspace_epoch);
    try std.testing.expectEqualStrings(first, task.runtime.pinnedCatalogConst().?.revision);
    task_api.holding.requestLetGo(task, .capacity, .{ .context = &rig.host.wakes, .notify_fn = f.ControlWakes.changed });
    for (0..3_000) |_| {
        if (task.runtime.attachment == .detached) break;
        try rig.pass();
    } else return error.NotLetGo;

    try rig.say(task_id, "Turn 02");
    try rig.provider.expectTurns("Turn 01,Turn 02");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
    for (0..3_000) |_| {
        if (task.runtime.pinnedCatalogConst()) |now| if (!std.mem.eql(u8, first, now.revision)) break;
        try rig.pass();
    } else return error.OldSkills;
}

test "a Skill the user ran is told from its text in the shared copy as AgentCore writes both" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.dir.createDirPath(io, "home/.agents/skills/probe");
    try rig.dir.writeFile(io, .{ .sub_path = "home/.agents/skills/probe/SKILL.md", .data = "---\nname: probe\ndescription: Say one thing\n---\nSay it once.\n" });
    rig.skills = true;
    try rig.restart();
    const control = &rig.host.control;
    const task_id = try control.createTaskForWorkspace(.automatic, null, try control_api.TestSupport.fixtureModelSelection(control), null, null, .{ .interactive = .full_access });
    try rig.say(task_id, "Turn 01");
    const task = rig.task(task_id);
    const began = std.Io.Timestamp.now(io, .awake);
    while (task.runtime.pinnedCatalogConst() == null) try rig.passSince(began, task_id, "the Skills to be there");
    // What is sent is checked against the Workspace's Skills. They are let go of
    // once no Task waits for them, unless the input reads them, as on screen.
    const workspace_id = task.durable.workspace_id;
    _ = try control.selectSkillScope(.composer, .{ .project = .{ .workspace_id = workspace_id, .workspace_epoch = try control.workspaceEpoch(workspace_id) } });
    const reading = std.Io.Timestamp.now(io, .awake);
    while (switch ((try control.workspaceCatalog(workspace_id)).availability) {
        .ready, .degraded => false,
        else => true,
    }) try rig.passSince(reading, task_id, "the Skills to be read");
    const catalog = try control.workspaceCatalog(workspace_id);
    const skill = for (catalog.skills) |*one| {
        if (std.mem.eql(u8, one.invocation_name, "probe")) break one;
    } else return error.NoSkill;
    const before = Rig.latestRun(task);
    try std.testing.expectEqual(.accepted, (try control.sendInput("run-skill", task_id, .{ .skill = .{
        .skill_id = skill.skill_id,
        .catalog_revision = catalog.revision,
        .selection_revision = catalog.selection_revision.?,
        .argument_values = &.{ "once", "and again" },
    } })).outcome);
    try std.testing.expect(try rig.settled(task_id, "run-skill", before));

    const page = try rig.readCopy(arena, task_id, 2);
    // The record, the text of the Skill, and the answer.
    try std.testing.expectEqual(5, page.total);
    try std.testing.expectEqual(.invoked, page.messages[0].skill);
    try std.testing.expectEqualStrings("/probe once \"and again\"", page.messages[0].parts[0].text);
    try std.testing.expectEqual(.body, page.messages[1].skill);
    try std.testing.expect(std.mem.indexOf(u8, page.messages[1].parts[0].text, "Say it once.") != null);
    // Each is told apart as before, by what AgentCore saved.
    for (page.messages) |message| try std.testing.expect(message.starts_turn and message.input != null);
}

/// A Task nobody has, whose new title is being written into the shared copy, and
/// a message for it. The message's operation is "two".
fn messageDuringTitle(rig: *Rig) !u64 {
    try rig.init();
    errdefer rig.deinit();
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    try rig.untilTitled(task_id);
    try rig.restart();
    stuck.hold_title = true;
    errdefer stuck.title_goes.set(io);
    try rig.host.control.renameTask(task_id, "A name of my own");
    for (0..3_000) |_| {
        if (stuck.title_waiting.load(.acquire)) break;
        try rig.pass();
    } else return error.TitleNotWritten;
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("two", task_id, .{ .text = "Turn 02" })).outcome);
    return task_id;
}

test "a message for a conversation whose title MetaWork is writing waits for that, and is sent once" {
    var rig: Rig = undefined;
    const task_id = try messageDuringTitle(&rig);
    defer rig.deinit();
    defer stuck.title_goes.set(io);
    const before = Rig.latestRun(rig.task(task_id));
    // Well within the five seconds a message waits for a title, also where a
    // pass takes long.
    const sent = std.Io.Timestamp.now(io, .awake);
    while (sent.durationTo(.now(io, .awake)).toMilliseconds() < 1_000) {
        try rig.pass();
        const waiting = rig.task(task_id).input_submissions.items;
        try std.testing.expectEqual(1, waiting.len);
        try std.testing.expectEqual(.waiting, waiting[0].state);
        try std.testing.expectEqual(0, stuck.opens.load(.acquire));
    }
    stuck.title_goes.set(io);
    try std.testing.expect(try rig.settled(task_id, "two", before));
    try std.testing.expectEqual(1, stuck.opens.load(.acquire));
    try std.testing.expectEqual(before + 1, Rig.latestRun(rig.task(task_id)));
    try std.testing.expectEqual(0, rig.task(task_id).input_submissions.items.len);
    try rig.provider.expectTurns("Turn 01,Turn 02");
    try rig.expectConversation(&rig.binding(task_id).?.session_id, &.{ "Turn 01", "Turn 02" });
    try std.testing.expectEqualStrings("A name of my own", rig.binding(task_id).?.synced.?.title);
}

test "a message does not wait for a title that never gets written, and can be sent again once it is" {
    var rig: Rig = undefined;
    const task_id = try messageDuringTitle(&rig);
    defer rig.deinit();
    defer stuck.title_goes.set(io);
    const before = Rig.latestRun(rig.task(task_id));
    try std.testing.expect(!try rig.settled(task_id, "two", before));
    try std.testing.expect(stuck.title_waiting.load(.acquire));
    const returned = &rig.task(task_id).input_submissions.items[0];
    try std.testing.expectEqual(.shared_conversation_unavailable, returned.reason.?);
    try std.testing.expectEqualStrings("Turn 02", returned.input.text.value);
    try std.testing.expectEqual(before, Rig.latestRun(rig.task(task_id)));

    stuck.title_goes.set(io);
    _ = try rig.watch(task_id, Rig.canSend);
    try rig.say(task_id, "Turn 03");
    try rig.provider.expectTurns("Turn 01,Turn 03");
}

test "a message sent again before MetaWork has looked who has the conversation comes back whole, and goes once it has" {
    var rig: Rig = undefined;
    const task_id = try messageDuringTitle(&rig);
    defer rig.deinit();
    defer stuck.title_goes.set(io);
    defer stuck.look_goes.set(io);
    const control = &rig.host.control;
    const before = Rig.latestRun(rig.task(task_id));
    // The look after the refusal is held, and none that the opening waits for.
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).sharing_open_at_ms == null) try rig.passSince(began, task_id, "the message to open the conversation");
    stuck.hold_look.store(true, .release);
    try std.testing.expect(!try rig.settled(task_id, "two", before));
    const refused = std.Io.Timestamp.now(io, .awake);
    while (!stuck.look_waiting.load(.acquire)) try rig.passSince(refused, task_id, "a look to read the shared copy");
    stuck.title_goes.set(io);
    const opens = stuck.opens.load(.acquire);

    try std.testing.expectEqual(.accepted, (try control.retryTaskInput(task_id, "two", "again")).outcome);
    try std.testing.expect(!try rig.settled(task_id, "again", before));
    try std.testing.expectEqual(opens, stuck.opens.load(.acquire));
    try std.testing.expectEqual(before, Rig.latestRun(rig.task(task_id)));
    const returned = for (rig.task(task_id).input_submissions.items) |*record| {
        if (std.mem.eql(u8, record.submission.operationId(), "again")) break record;
    } else return error.MessageLost;
    try std.testing.expectEqual(.shared_conversation_unavailable, returned.reason.?);
    try std.testing.expectEqualStrings("Turn 02", returned.input.text.value);

    stuck.look_goes.set(io);
    _ = try rig.watch(task_id, Rig.canSend);
    try std.testing.expectEqual(.accepted, (try control.retryTaskInput(task_id, "again", "once-more")).outcome);
    try std.testing.expect(try rig.settled(task_id, "once-more", before));
    try rig.provider.expectTurns("Turn 01,Turn 02");
    try rig.expectConversation(&rig.binding(task_id).?.session_id, &.{ "Turn 01", "Turn 02" });
}

const LookedAt = @FieldType(std.meta.Elem(@typeInfo(@typeInfo(Stuck.Return(Stuck.RuntimePort, "look_at_shared")).error_union.payload).optional.child), "present");

/// What AgentCore itself says now of the shared copy.
fn lookedAt(rig: *Rig, arena: std.mem.Allocator, task_id: u64) !LookedAt {
    const looked = (try stuck.port.lookAtShared(arena, .{
        .workspace = rig.task(task_id).durable.workspace_root,
        .session_ids = &.{&rig.binding(task_id).?.session_id},
    })) orelse return error.NoAnswer;
    return looked[0].present;
}

/// AgentCore's own write of a new title, stopped in the middle. It has the
/// session's lock by then, and waits for whoever writes to the transcript: here
/// for a file of ours. It would wait for up to ten seconds.
const TitleWrite = struct {
    rig: *Rig,
    path: []const u8,
    /// The file is ours. Once it is gone AgentCore makes one by that name.
    held: bool = true,

    fn begin(rig: *Rig, arena: std.mem.Allocator, task_id: u64, title: []const u8) !TitleWrite {
        const id = rig.binding(task_id).?.session_id;
        var self: TitleWrite = .{ .rig = rig, .path = try std.fs.path.join(arena, &.{ try rig.sessionDirectory(arena, &id), "transcript.jsonl.lock" }) };
        const now = std.Io.Timestamp.now(io, .real).toMilliseconds();
        try rig.dir.writeFile(io, .{ .sub_path = self.path, .data = try std.fmt.allocPrint(arena, "{d} {d}", .{ processId(), now }) });
        errdefer self.giveUp();
        try rig.host.control.renameTask(task_id, title);
        const began = std.Io.Timestamp.now(io, .awake);
        while ((try lookedAt(rig, arena, task_id)).holder == null) {
            try rig.pass();
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 5_000) return error.TitleNotBegun;
        }
        return self;
    }

    /// Lets AgentCore go on. Not found: it waited no longer, and the title was
    /// not being written for as long as the test takes it for.
    fn finish(self: *TitleWrite) !void {
        self.held = false;
        self.rig.dir.deleteFile(io, self.path) catch |err| {
            std.debug.print("the file AgentCore waits for cannot be taken away: {t}\n", .{err});
            return error.TitleNotLetGo;
        };
    }

    /// For a test that ends before.
    fn giveUp(self: *TitleWrite) void {
        if (self.held) self.finish() catch {};
    }
};

/// A Task nobody has, on screen, and AgentCore in the middle of writing its new
/// title. A look then finds MetaWork itself.
fn lookIntoTitle(rig: *Rig, arena: std.mem.Allocator) !struct { u64, TitleWrite } {
    try rig.init();
    errdefer rig.deinit();
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    try rig.untilTitled(task_id);
    try rig.restart();
    _ = try rig.watch(task_id, Rig.canSend);
    var title: TitleWrite = try .begin(rig, arena, task_id, "A name of my own");
    errdefer title.giveUp();
    const holder = (try lookedAt(rig, arena, task_id)).holder.?;
    try std.testing.expectEqual(processId(), holder.pid.?);
    return .{ task_id, title };
}

/// Whether AgentCore is still being asked to change the shared copy.
fn changesCopy(rig: *Rig, task_id: u64) bool {
    return rig.task(task_id).shared_progress.asking != null;
}

/// What passes no time in a test had been looked at just now.
fn justLooked(rig: *Rig, task_id: u64) void {
    rig.task(task_id).sharing.viewer.observed_at_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

test "a look that falls into MetaWork's own title write keeps no message back" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var rig: Rig = undefined;
    const task_id, var title = try lookIntoTitle(&rig, arena_state.allocator());
    defer rig.deinit();
    defer title.giveUp();
    const before = Rig.latestRun(rig.task(task_id));

    try std.testing.expectEqual(.free, (try rig.look(task_id)).state);
    try std.testing.expect(changesCopy(&rig, task_id));
    justLooked(&rig, task_id);
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("two", task_id, .{ .text = "Turn 02" })).outcome);
    for (0..5) |_| try rig.pass();
    try std.testing.expectEqual(1, rig.task(task_id).input_submissions.items.len);
    try std.testing.expectEqual(.waiting, rig.task(task_id).input_submissions.items[0].state);
    try std.testing.expectEqual(0, stuck.opens.load(.acquire));

    try title.finish();
    try std.testing.expect(try rig.settled(task_id, "two", before));
    try std.testing.expectEqual(1, stuck.opens.load(.acquire));
    try rig.provider.expectTurns("Turn 01,Turn 02");
    try rig.expectConversation(&rig.binding(task_id).?.session_id, &.{ "Turn 01", "Turn 02" });
    try std.testing.expectEqualStrings("A name of my own", rig.binding(task_id).?.synced.?.title);
}

test "a row does not say that another application has what MetaWork gives a title, and says so of the next" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const control = &rig.host.control;
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    const other_id = try rig.create();
    try rig.say(other_id, "Turn 01");
    try rig.untilTitled(task_id);
    try rig.untilTitled(other_id);
    try rig.restart();
    try rig.lookAtRows(&.{ task_id, other_id });
    try std.testing.expectEqual(.free, rig.task(task_id).shared_shown.?.state);
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.openElsewhere(&metacodes, &rig.binding(other_id).?.session_id);
    var title: TitleWrite = try .begin(&rig, arena, task_id, "A name of my own");
    defer title.giveUp();

    try rig.lookAtRows(&.{ task_id, other_id });
    try std.testing.expect(changesCopy(&rig, task_id));
    try std.testing.expectEqual(.free, rig.task(task_id).shared_shown.?.state);
    try std.testing.expect(rig.task(other_id).shared_shown.?.pid != null);
    // It is looked at again when that is over, without waiting for the timer.
    const last = control.shared_watch.entries.getPtr(task_id).?.looked_at.?;
    try title.finish();
    const began = std.Io.Timestamp.now(io, .awake);
    while (changesCopy(&rig, task_id) or control.shared_watch.entries.getPtr(task_id).?.looking or control.shared_watch.entries.getPtr(task_id).?.looked_at.? == last) {
        try rig.passWithoutTimers();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NotLookedAgain;
    }
    try std.testing.expectEqual(.free, rig.task(task_id).shared_shown.?.state);
    try metacodes.close();
    try metacodes.finish();
}

test "while a title takes too long a message comes back and nobody is named, and sending is possible once it is over" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var rig: Rig = undefined;
    const task_id, var title = try lookIntoTitle(&rig, arena_state.allocator());
    defer rig.deinit();
    defer title.giveUp();
    const before = Rig.latestRun(rig.task(task_id));
    const control = &rig.host.control;
    justLooked(&rig, task_id);
    try std.testing.expectEqual(.accepted, (try control.sendInput("two", task_id, .{ .text = "Turn 02" })).outcome);
    const sent = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).sharing_open_at_ms == null) try rig.passSince(sent, task_id, "the message to open the conversation");
    // Its time is over, and as much has passed since the last look.
    rig.task(task_id).sharing_open_at_ms.? -= 60_000;
    rig.task(task_id).sharing.viewer.observed_at_ms.? -= 60_000;
    try std.testing.expect(!try rig.settled(task_id, "two", before));
    try std.testing.expectEqual(1, stuck.opens.load(.acquire));
    for (0..2) |_| {
        _ = try rig.look(task_id);
        try rig.pass();
        const shown = rig.task(task_id).shared_shown.?;
        try std.testing.expect(shown.checking and !shown.controls.send);
        try std.testing.expectEqual(.unavailable, shown.state);
    }
    // One sent all the same comes back at once.
    try std.testing.expectEqual(.accepted, (try control.sendInput("three", task_id, .{ .text = "Turn 03" })).outcome);
    try std.testing.expect(!try rig.settled(task_id, "three", before));
    try std.testing.expect(changesCopy(&rig, task_id));
    try std.testing.expectEqual(1, stuck.opens.load(.acquire));

    try title.finish();
    const shown = try rig.watch(task_id, Rig.canSend);
    // It was MetaWork itself: nobody is said to have had it, or to have let go.
    try std.testing.expect(!shown.checking and shown.notice == .none);
    try rig.say(task_id, "Turn 04");
    try rig.provider.expectTurns("Turn 01,Turn 04");
    try rig.expectConversation(&rig.binding(task_id).?.session_id, &.{ "Turn 01", "Turn 04" });
}

/// How often at most a title is asked for again since `began`: every ten
/// seconds. None on a machine that is not very slow.
fn askedAgain(began: std.Io.Timestamp) u64 {
    return @intCast(@divFloor(began.durationTo(.now(io, .awake)).toMilliseconds(), 10_000));
}

test "a title that found the conversation busy is written while it stays open, and not asked for all the time" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const progress = &rig.task(task_id).shared_progress;
    // AgentCore is asked behind the first turn and finds the second. By the time
    // that is taken in, the Task is idle again.
    stuck.hold_title = true;
    defer stuck.title_goes.set(io);
    stuck.title_answer = .busy;
    stuck.title_answer_once = true;
    try rig.say(task_id, "Turn 01");
    const began = std.Io.Timestamp.now(io, .awake);
    while (!stuck.title_waiting.load(.acquire)) try rig.passSince(began, task_id, "the title to be written");
    try rig.say(task_id, "Turn 02");
    try std.testing.expect(changesCopy(&rig, task_id));
    stuck.title_goes.set(io);
    try rig.untilTitled(task_id);
    try std.testing.expect(rig.task(task_id).sharing == .writer);

    // Busy without a turn between: once, however often the app looks, and again
    // after the next turn.
    stuck.title_answer = .busy;
    stuck.title_answer_once = false;
    const asked = progress.asked;
    const renamed = std.Io.Timestamp.now(io, .awake);
    try rig.host.control.renameTask(task_id, "A name of my own");
    for (0..50) |_| try rig.pass();
    try std.testing.expect(progress.asked > asked);
    try std.testing.expect(progress.asked <= asked + 1 + askedAgain(renamed));
    const turned = std.Io.Timestamp.now(io, .awake);
    try rig.say(task_id, "Turn 03");
    for (0..50) |_| try rig.pass();
    const again = progress.asked;
    try std.testing.expect(again > asked + 1);
    for (0..50) |_| try rig.pass();
    try std.testing.expect(progress.asked <= again + askedAgain(turned));
    stuck.title_answer = null;
    try rig.say(task_id, "Turn 04");
    try rig.untilTitled(task_id);
    try std.testing.expectEqualStrings("A name of my own", rig.binding(task_id).?.synced.?.title);
    try std.testing.expect(rig.task(task_id).sharing == .writer);
}

test "a title that found the conversation busy for a moment is written with no turn after it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    try rig.untilTitled(task_id);
    const since_ms = rig.task(task_id).sharing.writer.idle.since_ms;
    const asked = rig.task(task_id).shared_progress.asked;
    stuck.title_answer = .busy;
    stuck.title_answer_once = true;
    try rig.host.control.renameTask(task_id, "A name of my own");
    try rig.untilTitled(task_id);
    try std.testing.expectEqualStrings("A name of my own", rig.binding(task_id).?.synced.?.title);
    try std.testing.expectEqual(asked + 2, rig.task(task_id).shared_progress.asked);
    // The conversation was open all the time, and idle for as long.
    try std.testing.expectEqual(since_ms, rig.task(task_id).sharing.writer.idle.since_ms);
}

test "a title that could not be written keeps no message back, and is written later" {
    for ([_]@FieldType(Stuck, "title_answer"){ .failed, .busy, .unknown }) |answer| {
        errdefer std.debug.print("{t}\n", .{answer.?});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        try rig.say(task_id, "Turn 01");
        try rig.untilTitled(task_id);
        try rig.restart();
        _ = try rig.watch(task_id, Rig.canSend);
        // AgentCore is not even asked, so the shared copy keeps what it has.
        stuck.title_answer = answer;
        stuck.hold_title = true;
        defer stuck.title_goes.set(io);
        try rig.host.control.renameTask(task_id, "A name of my own");
        const began = std.Io.Timestamp.now(io, .awake);
        while (!stuck.title_waiting.load(.acquire)) try rig.passSince(began, task_id, "the title to be written");
        _ = try rig.look(task_id);
        stuck.title_goes.set(io);
        while (changesCopy(&rig, task_id)) try rig.passSince(began, task_id, "the title to be given up");
        const shown = try rig.watch(task_id, Rig.canSend);
        try std.testing.expect(!shown.checking);
        if (rig.binding(task_id).?.synced) |synced| try std.testing.expect(!std.mem.eql(u8, "A name of my own", synced.title));
        if ((try lookedAt(&rig, arena, task_id)).title) |title| try std.testing.expect(!std.mem.eql(u8, "A name of my own", title));

        // Once the conversation is open it is written after all.
        stuck.title_answer = null;
        try rig.say(task_id, "Turn 02");
        const open = std.Io.Timestamp.now(io, .awake);
        while (true) : (try rig.passSince(open, task_id, "the title to be written after all")) {
            if (rig.binding(task_id).?.synced) |synced| if (std.mem.eql(u8, "A name of my own", synced.title)) break;
        }
        try std.testing.expectEqualStrings("A name of my own", (try lookedAt(&rig, arena, task_id)).title.?);
        try std.testing.expectEqualStrings("A name of my own", rig.task(task_id).durable.title);
        try rig.expectConversation(&rig.binding(task_id).?.session_id, &.{ "Turn 01", "Turn 02" });
    }
}

test "a title whose execution process is gone keeps no later look or message back" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var rig: Rig = undefined;
    try rig.initWith(true);
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    try rig.untilTitled(task_id);
    try rig.restart();
    _ = try rig.watch(task_id, Rig.canSend);
    var title: TitleWrite = try .begin(&rig, arena_state.allocator(), task_id, "A name of my own");
    defer title.giveUp();
    _ = try rig.look(task_id);
    execution_client.TestSupport.killCurrent(&rig.host.core.there);
    try title.finish();
    const shown = try rig.watch(task_id, Rig.canSend);
    try std.testing.expect(!shown.checking);
    try rig.say(task_id, "Turn 02");
    try std.testing.expect(!changesCopy(&rig, task_id));
    try rig.expectConversation(&rig.binding(task_id).?.session_id, &.{ "Turn 01", "Turn 02" });
}

test "what others did while MetaWork was to write its title is seen at once, and nothing is sent past them" {
    // Seen by a look alone, refused by AgentCore, gone again after a turn, and
    // gone with the conversation.
    for ([_]enum { seen, refused, went_on, deleted }{ .seen, .refused, .went_on, .deleted }) |what| {
        errdefer std.debug.print("{t}\n", .{what});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try rig.untilTitled(task_id);
        try rig.restart();
        _ = try rig.watch(task_id, Rig.canSend);
        const before = Rig.latestRun(rig.task(task_id));
        // AgentCore has not begun with the title, so the way is free for others.
        stuck.hold_title = true;
        defer stuck.title_goes.set(io);
        try rig.host.control.renameTask(task_id, "A name of my own");
        const named = std.Io.Timestamp.now(io, .awake);
        while (!stuck.title_waiting.load(.acquire)) try rig.passSince(named, task_id, "the title to be written");
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        switch (what) {
            .seen, .refused => {
                try rig.openElsewhere(&metacodes, &id);
                // With the first poll it tells that it can hand over.
                try std.testing.expectEqual(null, try metacodes.poll(arena_state.allocator(), 0));
            },
            .went_on => {
                try rig.openElsewhere(&metacodes, &id);
                try metacodes.run(1, "Turn 02");
                try metacodes.close();
            },
            .deleted => try metacodes.delete(&id, (try rig.readCopy(arena_state.allocator(), task_id, 0)).content_id),
        }
        // Nothing tells them from MetaWork itself yet.
        try std.testing.expectEqual(.free, (try rig.look(task_id)).state);
        if (what == .refused or what == .went_on) {
            justLooked(&rig, task_id);
            try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("mine", task_id, .{ .text = "Turn 09" })).outcome);
            const sent = std.Io.Timestamp.now(io, .awake);
            while (rig.task(task_id).sharing_open_at_ms == null) try rig.passSince(sent, task_id, "the message to open the conversation");
        }
        stuck.title_goes.set(io);
        if (what == .refused or what == .went_on) {
            try std.testing.expect(!try rig.settled(task_id, "mine", before));
            const back = &rig.task(task_id).input_submissions.items[0];
            try std.testing.expectEqualStrings("Turn 09", back.input.text.value);
            if (what == .refused) {
                try std.testing.expectEqual(.shared_conversation_unavailable, back.reason.?);
                try std.testing.expectEqual(1, stuck.opens.load(.acquire));
                try std.testing.expectEqual(0, stuck.opened.load(.acquire));
                try std.testing.expectEqual(@as(?anyerror, error.LogicalSessionConflict), stuck.not_opened);
                try rig.trouble.expectRecovery(.info, "in_use", .environment);
            } else {
                // First from MetaWork's checkpoint, which lacks their turn and
                // is refused for that, and then from the shared copy.
                try std.testing.expectEqual(.conversation_moved_on, back.reason.?);
                try std.testing.expectEqual(2, stuck.opens.load(.acquire));
                try std.testing.expectEqual(1, stuck.opened.load(.acquire));
                try std.testing.expectEqual(@as(?anyerror, error.CheckpointSuperseded), stuck.not_opened);
                try rig.trouble.expectRecovery(.info, "superseded", .environment);
            }
        }
        if (what != .went_on) {
            // No timer fires: what is seen comes from the look right after.
            const began = std.Io.Timestamp.now(io, .awake);
            while (rig.task(task_id).shared_shown.?.state != @as(machine.Code, if (what == .deleted) .deleted else .held_idle)) {
                try rig.passWithoutTimers();
                if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) {
                    std.debug.print("the view stayed at {any}\n", .{rig.task(task_id).shared_shown});
                    return error.NotSeen;
                }
            }
            const shown = rig.task(task_id).shared_shown.?;
            try std.testing.expect(!shown.checking and !shown.controls.send);
            if (what == .deleted) {
                try metacodes.finish();
                try rig.provider.expectTurns("Turn 01");
                continue;
            }
            try std.testing.expectEqual(.metacodes, shown.product);
            try std.testing.expect(shown.pid.? != processId());
            // They go on undisturbed.
            try metacodes.run(1, "Turn 02");
            try metacodes.close();
        }
        try metacodes.finish();
        try rig.provider.expectTurns("Turn 01,Turn 02");
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
        // A message that came back for what they wrote has opened the
        // conversation, and it stays open here.
        _ = try rig.watch(task_id, if (what == .went_on) maySend else news);
        try rig.say(task_id, "Turn 03");
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
    }
}

test "a look from before MetaWork's own title does not bring the old one back, and one after it follows another's" {
    for ([_]bool{ false, true }) |others| {
        errdefer std.debug.print("somebody else gave one after that: {}\n", .{others});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        try rig.say(task_id, "Turn 01");
        try rig.restart();
        _ = try rig.watch(task_id, Rig.canSend);
        try rig.nameAndWait(task_id, "The first name");
        try rig.holdLook(task_id);
        defer stuck.look_goes.set(io);
        try rig.nameAndWait(task_id, "A name of my own");
        if (others) try rig.changeElsewhere(task_id, .{ .rename = .{ .title = "Their name", .yields_to = .nobody } });
        const expected = if (others) "Their name" else "A name of my own";
        // The old one never shows, not even until the next look.
        try rig.letLookGo(task_id, struct {
            fn check(current: *const state.Task) !void {
                if (std.mem.eql(u8, "The first name", current.durable.title)) return error.OldTitleIsBack;
            }
        }.check);
        try std.testing.expectEqualStrings(expected, rig.task(task_id).durable.title);
        try std.testing.expectEqualStrings(expected, rig.binding(task_id).?.synced.?.title);
    }
}

/// What was done to a Task before the shared copy had its title, and to the
/// shared copy once the app was closed.
const Untitled = struct {
    first: []const u8 = "Turn 01",
    own: ?[]const u8 = null,
    /// The model MetaWork asks for a title answers.
    reviewer: ?*Reviewer = null,
    theirs: ?[]const u8 = "Their name",
    /// The other application goes on by a turn and has its model give one.
    titled: bool = false,
    archived: bool = false,

    /// The app is closed after it.
    fn make(self: Untitled, rig: *Rig, arena: std.mem.Allocator) !u64 {
        try rig.init();
        errdefer rig.deinit();
        if (self.reviewer) |reviewer| {
            rig.reviewer = reviewer;
            try rig.restart();
        }
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        stuck.title_answer = .failed;
        try rig.say(task_id, self.first);
        if (self.reviewer != null) {
            const began = std.Io.Timestamp.now(io, .awake);
            while (!std.mem.eql(u8, Reviewer.title, rig.task(task_id).durable.title)) try rig.passSince(began, task_id, "the model to give a title");
        }
        if (self.own) |title| try rig.host.control.renameTask(task_id, title);
        for (0..20) |_| try rig.pass();
        try std.testing.expectEqual(null, rig.binding(task_id).?.synced);
        rig.close();
        var metacodes = try elsewhere(rig, arena);
        defer metacodes.deinit();
        if (self.titled) {
            try std.testing.expectEqual(wire.STATUS_OK, try metacodes.openAndTitle(&id));
            try metacodes.run(1, "Turn 02");
            try std.testing.expectEqualStrings("auto", (try metacodes.untilNamed(arena, &id)).source);
            try metacodes.close();
        }
        if (self.theirs) |title| try metacodes.rename(&id, title);
        if (self.archived) try metacodes.archive(&id);
        try metacodes.finish();
        return task_id;
    }

    /// The other application, also while MetaWork is closed.
    fn elsewhere(rig: *Rig, arena: std.mem.Allocator) !shared_peer.Peer {
        return .start(options.peer_path, rig.root, try std.fs.path.join(arena, &.{ rig.root, "workspace" }), rig.provider.endpoint);
    }
};

/// Both sides agree on `title`, and show it.
fn expectTitled(rig: *Rig, arena: std.mem.Allocator, task_id: u64, title: []const u8) !void {
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.binding(task_id).?.synced == null) try rig.passSince(began, task_id, "both sides to agree on a title");
    try std.testing.expectEqualStrings(title, rig.binding(task_id).?.synced.?.title);
    try std.testing.expectEqualStrings(title, rig.task(task_id).durable.title);
    try std.testing.expectEqualStrings(title, (try lookedAt(rig, arena, task_id)).title.?);
}

test "a title given elsewhere goes before the one a first message made, and after the user's own" {
    const Case = struct { Untitled, []const u8 };
    for ([_]Case{
        .{ .{}, "Their name" },
        .{ .{ .own = "A name of my own" }, "A name of my own" },
        .{ .{ .theirs = null }, "Turn 01" },
        // No title can be made of it, and nobody gives an empty one.
        .{ .{ .first = "```\nTurn 01\n```" }, "Their name" },
    }) |case| {
        const untitled, const expected = case;
        errdefer std.debug.print("first {s}, own {?s}, theirs {?s}\n", .{ untitled.first, untitled.own, untitled.theirs });
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        var rig: Rig = undefined;
        const task_id = try untitled.make(&rig, arena_state.allocator());
        defer rig.deinit();
        try rig.open();
        _ = try rig.watch(task_id, Rig.canSend);
        try expectTitled(&rig, arena_state.allocator(), task_id, expected);
    }
}

test "before both sides agree on a title the one that stays goes by who gave each" {
    const own = "A name of my own";
    for ([_]enum { user, model, nobody }{ .user, .model, .nobody }) |mine| for ([_]enum { user, model, nobody }{ .user, .model, .nobody }) |theirs| {
        errdefer std.debug.print("here: {t}, elsewhere: {t}\n", .{ mine, theirs });
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var reviewer: Reviewer = .{};
        defer reviewer.deinit();
        const untitled: Untitled = .{
            .own = if (mine == .user) own else null,
            .reviewer = if (mine == .model) &reviewer else null,
            .theirs = if (theirs == .user) "Their name" else null,
            .titled = theirs == .model,
        };
        var rig: Rig = undefined;
        const task_id = try untitled.make(&rig, arena);
        defer rig.deinit();
        try rig.open();
        _ = try rig.watch(task_id, free);
        const began = std.Io.Timestamp.now(io, .awake);
        while (rig.binding(task_id).?.synced == null) try rig.passSince(began, task_id, "both sides to agree on a title");
        const there = try lookedAt(&rig, arena, task_id);
        const expected: []const u8 = switch (mine) {
            .user => own,
            .model => if (theirs == .user) "Their name" else Reviewer.title,
            .nobody => switch (theirs) {
                .user => "Their name",
                .nobody => "Turn 01",
                // Whatever their model said: it is theirs still, and not the
                // one MetaWork made up.
                .model => given: {
                    try std.testing.expect(!there.title_by_user);
                    break :given there.title.?;
                },
            },
        };
        if (theirs == .model and mine == .nobody) try std.testing.expect(!std.mem.eql(u8, "Turn 01", expected));
        try expectTitled(&rig, arena, task_id, expected);
        try std.testing.expectEqual(mine == .user, rig.task(task_id).durable.title_by_user.?);
    };
}

test "once both sides agreed on a title MetaWork's stays where both gave another" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.nameAndWait(task_id, "The first name");
    stuck.title_answer = .failed;
    try rig.host.control.renameTask(task_id, "A name of my own");
    try rig.untilNothingAsked();
    rig.close();
    var metacodes = try Untitled.elsewhere(&rig, arena);
    defer metacodes.deinit();
    try metacodes.rename(&id, "Their name");
    try metacodes.finish();
    try rig.open();
    _ = try rig.watch(task_id, Rig.canSend);
    try rig.untilTitled(task_id);
    try expectTitled(&rig, arena, task_id, "A name of my own");
}

test "a name given elsewhere is not written over by a title nobody gave, while MetaWork does not look or has had no answer" {
    // The conversation was let go of before the title was written; or the
    // answer to writing it is lost, and it is written again.
    for ([_]enum { let_go, no_answer }{ .let_go, .no_answer }) |how| {
        errdefer std.debug.print("{t}\n", .{how});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        switch (how) {
            .let_go => {
                stuck.title_answer = .failed;
                try rig.say(task_id, "Turn 01");
                try rig.untilNothingAsked();
                try rig.host.control.watchShared(task_id, &.{});
                var metacodes = try rig.startElsewhere();
                defer metacodes.deinit();
                try rig.takeElsewhere(&metacodes, &id);
                const began = std.Io.Timestamp.now(io, .awake);
                while (rig.task(task_id).sharing != .viewer or rig.task(task_id).sharing.viewer.remote != .held)
                    try rig.passSince(began, task_id, "MetaWork to see the other holder");
                try rig.host.control.watchShared(null, &.{});
                try std.testing.expect(rig.task(task_id).sharing == .closed);
                try metacodes.close();
                try metacodes.rename(&id, "Their name");
                try metacodes.finish();
                try std.testing.expectEqual(null, rig.binding(task_id).?.synced);
                // Nothing keeps the title from being written now.
                stuck.title_answer = null;
                rig.task(task_id).shared_progress.rename_tried = null;
            },
            .no_answer => {
                try nameElsewhereMeanwhile(&rig, task_id);
                stuck.title_answer_once = true;
                stuck.title_answer = .unknown;
                stuck.title_goes.set(io);
                try rig.untilNothingAsked();
                // Asked again now, should it not have been already.
                rig.task(task_id).shared_progress.rename_tried = null;
            },
        }
        try expectTitled(&rig, arena, task_id, "Their name");
        try std.testing.expectEqual(false, rig.task(task_id).durable.title_by_user.?);
    }
}

const WatchTimerProbe = struct {
    armed: bool = false,
    arms: usize = 0,
    cancels: usize = 0,

    fn arm(context: ?*anyopaque, delay_ms: u64) bool {
        const self: *WatchTimerProbe = @ptrCast(@alignCast(context.?));
        std.debug.assert(delay_ms == 1_000);
        self.armed = true;
        self.arms += 1;
        return true;
    }

    fn cancel(context: ?*anyopaque) void {
        const self: *WatchTimerProbe = @ptrCast(@alignCast(context.?));
        self.armed = false;
        self.cancels += 1;
    }
};

test "a queued message or edit returns whole before an offscreen handover closes and stops its watch timer" {
    for ([_]bool{ false, true }) |edits| {
        errdefer std.debug.print("edited input: {}\n", .{edits});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        var timer: WatchTimerProbe = .{};
        rig.host.control.shared_watch.configuration.timer = .{ .context = &timer, .enabled = true, .arm_after = WatchTimerProbe.arm, .cancel = WatchTimerProbe.cancel };
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try rig.untilNothingAsked();
        rig.slow = true;
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        defer rig.close_goes.set(io);
        defer stuck.look_before_goes.set(io);
        var began = std.Io.Timestamp.now(io, .awake);
        while (true) {
            const asked = try metacodes.askFor(arena, &id);
            if (asked.status == wire.STATUS_OK and std.mem.indexOf(u8, asked.answer, "\"requested\"") != null) break;
            try rig.passSince(began, task_id, "MetaCodes to request the shared copy");
        }
        while (rig.task(task_id).sharing != .writer or rig.task(task_id).sharing.writer != .yielding)
            try rig.passSince(began, task_id, "the handover to begin");
        const sent = if (edits)
            try rig.host.control.editTaskInput("waiting-offscreen", task_id, Rig.latestRun(rig.task(task_id)), .{ .text = "Turn 02 unchanged" })
        else
            try rig.host.control.sendInput("waiting-offscreen", task_id, .{ .text = "Turn 02 unchanged" });
        try std.testing.expectEqual(.accepted, sent.outcome);
        try std.testing.expectEqual(.waiting, (try messageOf(&rig, task_id, "waiting-offscreen")).state);
        stuck.hold_look_before.store(true, .release);
        rig.slow = false;
        rig.close_goes.set(io);
        began = .now(io, .awake);
        while (!std.mem.eql(u8, (try metacodes.look(arena, &id)).occupancy.?.state, "free"))
            try rig.passSince(began, task_id, "the shared copy to be free");
        try rig.openElsewhere(&metacodes, &id);
        began = .now(io, .awake);
        while (!stuck.look_before_waiting.load(.acquire))
            try rig.passSince(began, task_id, "the released conversation to be observed");
        stuck.look_before_goes.set(io);
        began = .now(io, .awake);
        while ((try messageOf(&rig, task_id, "waiting-offscreen")).state == .waiting)
            try rig.passSince(began, task_id, "the queued message to return");
        const returned = try messageOf(&rig, task_id, "waiting-offscreen");
        try std.testing.expectEqual(.failed, returned.state);
        try std.testing.expectEqual(.shared_conversation_unavailable, returned.reason.?);
        try std.testing.expectEqualStrings("Turn 02 unchanged", returned.input.text.value);
        try std.testing.expect(returned.retry_payload != null);
        began = .now(io, .awake);
        while (rig.task(task_id).sharing != .closed)
            try rig.passSince(began, task_id, "the held observation to close the viewer");
        try std.testing.expect(rig.task(task_id).sharing == .closed);
        try std.testing.expect(!timer.armed and !rig.host.control.shared_watch.armed);
        try metacodes.close();
        try metacodes.finish();
    }
}

test "an offscreen handover observed as handing over closes without a false untaken notice" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    errdefer std.debug.print("last look: {any}\n", .{stuck.lastLook()});
    var timer: WatchTimerProbe = .{};
    rig.host.control.shared_watch.configuration.timer = .{ .context = &timer, .enabled = true, .arm_after = WatchTimerProbe.arm, .cancel = WatchTimerProbe.cancel };
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.untilNothingAsked();
    const previous = std.Io.Timestamp.now(io, .awake);
    while (if (rig.host.control.shared_watch.entries.getPtr(task_id)) |entry|
        entry.looking or entry.settling_look or entry.look_again
    else
        false) try rig.passSince(previous, task_id, "the earlier observation to finish");
    rig.slow = true;
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    defer rig.close_goes.set(io);
    defer stuck.look_before_goes.set(io);
    var began = std.Io.Timestamp.now(io, .awake);
    while (true) {
        const asked = try metacodes.askFor(arena, &id);
        if (asked.status == wire.STATUS_OK and std.mem.indexOf(u8, asked.answer, "\"requested\"") != null) break;
        try rig.passSince(began, task_id, "MetaCodes to request the shared copy");
    }
    began = .now(io, .awake);
    while (rig.task(task_id).sharing != .writer or rig.task(task_id).sharing.writer != .yielding)
        try rig.passSince(began, task_id, "the handover to begin");
    stuck.hold_look_before.store(true, .release);
    rig.slow = false;
    rig.close_goes.set(io);
    began = .now(io, .awake);
    while (!std.mem.eql(u8, (try metacodes.look(arena, &id)).occupancy.?.state, "free"))
        try rig.passSince(began, task_id, "the shared copy to be free");
    began = .now(io, .awake);
    while (!stuck.look_before_waiting.load(.acquire))
        try rig.passSince(began, task_id, "the handing-over observation to begin");
    try std.testing.expect(rig.task(task_id).sharing == .viewer);
    try std.testing.expect(rig.task(task_id).sharing.viewer.expecting == .taken_over);
    stuck.look_before_goes.set(io);
    began = .now(io, .awake);
    while (rig.task(task_id).sharing != .closed)
        try rig.passSince(began, task_id, "the handing-over observation to close the viewer");
    const seen = stuck.lastLook();
    try std.testing.expect(seen == .present);
    try std.testing.expect(!seen.present.has_holder);
    try std.testing.expect(seen.present.has_request and !seen.present.request_mine);
    try std.testing.expect(!timer.armed and !rig.host.control.shared_watch.armed);
    try rig.host.control.watchShared(task_id, &.{});
    try std.testing.expect(rig.task(task_id).sharing == .viewer);
    try std.testing.expectEqual(machine.Notice.none, rig.task(task_id).sharing.viewer.notice);
    try rig.host.control.watchShared(null, &.{});
    try std.testing.expect(rig.task(task_id).sharing == .closed);
    try std.testing.expect(!timer.armed and !rig.host.control.shared_watch.armed);
    // MetaCodes asked and never opened it: there is no Session to close.
    try metacodes.finish();
}

test "an offscreen opening failure closes after its waiting message is returned" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try std.testing.expect(rig.host.control.actOnShared(task_id, .retry));
    var began = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).sharing != .closed) try rig.passSince(began, task_id, "the offscreen handover to settle");
    try metacodes.close();
    try metacodes.finish();
    try std.testing.expect(rig.task(task_id).sharing == .closed);
    stuck.what = .open;
    defer stuck.what = .nothing;
    defer stuck.ended.set(io);
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("failed-opening", task_id, .{ .text = "Turn 02" })).outcome);
    began = .now(io, .awake);
    while (!stuck.waiting.load(.acquire)) try rig.passSince(began, task_id, "the offscreen opening to wait");
    try std.testing.expect(rig.task(task_id).sharing == .viewer and rig.task(task_id).sharing.viewer.opening != null);
    stuck.ended.set(io);
    began = .now(io, .awake);
    while ((try messageOf(&rig, task_id, "failed-opening")).state == .waiting)
        try rig.passSince(began, task_id, "the offscreen opening to fail");
    try std.testing.expectEqual(.shared_conversation_unavailable, (try messageOf(&rig, task_id, "failed-opening")).reason.?);
    try std.testing.expect(rig.task(task_id).sharing == .viewer);
    try std.testing.expectEqual(machine.Notice.load_failed, rig.task(task_id).sharing.viewer.notice);
}

test "an offscreen takeover refusal closes after the answer is delivered" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    try std.testing.expectEqual(null, try metacodes.poll(arena_state.allocator(), 0));
    _ = try rig.watch(task_id, mayTakeOver);
    stuck.refuse_handoff = true;
    stuck.hold_answer = true;
    defer stuck.answer_goes.set(io);
    try std.testing.expect(rig.host.control.actOnShared(task_id, .take_over));
    var began = std.Io.Timestamp.now(io, .awake);
    while (!stuck.answer_waiting.load(.acquire)) try rig.passSince(began, task_id, "the takeover answer to wait");
    try rig.host.control.watchShared(null, &.{});
    try std.testing.expect(rig.task(task_id).sharing == .viewer);
    stuck.answer_goes.set(io);
    began = .now(io, .awake);
    while (rig.task(task_id).sharing != .closed) try rig.passSince(began, task_id, "the takeover refusal to settle");
    try metacodes.close();
    try metacodes.finish();
}

test "a completed shared read after closing is discarded and a new view reads again" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 02");
    stuck.hold_shared_read.store(true, .release);
    defer stuck.shared_read_goes.set(io);
    try rig.host.control.watchShared(task_id, &.{});
    const began = std.Io.Timestamp.now(io, .awake);
    while (!stuck.shared_read_waiting.load(.acquire)) {
        try rig.passWithoutTimers();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.ReadNeverStarted;
    }
    const entry = rig.host.control.shared_watch.entries.getPtr(task_id).?;
    try std.testing.expect(entry.reading);
    try rig.host.control.watchShared(null, &.{});
    try std.testing.expect(rig.task(task_id).sharing == .closed);
    try std.testing.expect(entry.content == null);
    const first_reads = stuck.shared_reads.load(.acquire);
    stuck.hold_shared_read.store(false, .release);
    stuck.shared_read_goes.set(io);
    while (entry.reading) {
        try rig.passWithoutTimers();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.ReadNeverReturned;
    }
    try std.testing.expect(entry.content == null);
    try rig.host.control.watchShared(task_id, &.{});
    while (stuck.shared_reads.load(.acquire) == first_reads)
        try rig.passSince(began, task_id, "the new view to read again");
    try metacodes.close();
    try metacodes.finish();
}

test "an offscreen message reads again after an old view read returns" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.host.control.watchShared(task_id, &.{});
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    try std.testing.expectEqual(null, try metacodes.poll(arena_state.allocator(), 0));
    _ = try rig.watch(task_id, mayTakeOver);
    // Force a harmless old-view read without adding unseen peer messages,
    // which would correctly return the offscreen input to its draft.
    rig.task(task_id).sharing.viewer.shown_hint = null;
    stuck.hold_shared_read.store(true, .release);
    defer stuck.shared_read_goes.set(io);
    try std.testing.expect(rig.host.control.actOnShared(task_id, .retry));
    var began = std.Io.Timestamp.now(io, .awake);
    while (!stuck.shared_read_waiting.load(.acquire)) {
        try rig.passWithoutTimers();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.ReadNeverStarted;
    }
    const entry = rig.host.control.shared_watch.entries.getPtr(task_id).?;
    try std.testing.expect(entry.reading);
    try rig.host.control.watchShared(null, &.{});
    try std.testing.expect(rig.task(task_id).sharing == .closed);
    try std.testing.expect(entry.reading_generation != entry.opening_generation);
    try metacodes.close();
    try metacodes.finish();
    const before = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("offscreen-read", task_id, .{ .text = "Turn 02" })).outcome);
    began = .now(io, .awake);
    while (!entry.read_wanted) {
        try rig.passWithoutTimers();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.OpeningDidNotAskToRead;
    }
    try std.testing.expect(entry.reading);
    try std.testing.expect(rig.host.control.shared_watch.screen == null);
    const first_reads = stuck.shared_reads.load(.acquire);
    stuck.hold_shared_read.store(false, .release);
    stuck.shared_read_goes.set(io);
    began = .now(io, .awake);
    while (stuck.shared_reads.load(.acquire) == first_reads) {
        try rig.passWithoutTimers();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NewReadNeverStarted;
    }
    try std.testing.expect(!entry.read_wanted);
    try std.testing.expect(try rig.settled(task_id, "offscreen-read", before));
}

test "a read from before closing cannot fill a reopened view or delay its new read" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 02");
    stuck.hold_shared_read.store(true, .release);
    defer stuck.shared_read_goes.set(io);
    defer stuck.look_goes.set(io);
    try rig.host.control.watchShared(task_id, &.{});
    var began = std.Io.Timestamp.now(io, .awake);
    while (!stuck.shared_read_waiting.load(.acquire)) {
        try rig.passWithoutTimers();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.ReadNeverStarted;
    }
    const entry = rig.host.control.shared_watch.entries.getPtr(task_id).?;
    try rig.host.control.watchShared(null, &.{});
    try std.testing.expect(rig.task(task_id).sharing == .closed);
    try std.testing.expectEqual(@as(i64, 0), entry.read_not_before);
    try metacodes.run(2, "Turn 03");
    stuck.look_waiting.store(false, .release);
    stuck.hold_look.store(true, .release);
    try rig.host.control.watchShared(task_id, &.{});
    // The reopened view needs a fresh read while the old one still owns the slot.
    entry.read_wanted = true;
    const previous_reads = stuck.shared_reads.load(.acquire);
    stuck.hold_shared_read.store(false, .release);
    stuck.shared_read_goes.set(io);
    began = .now(io, .awake);
    while (!stuck.look_waiting.load(.acquire) or (entry.reading and entry.read_wanted)) {
        try rig.passWithoutTimers();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.StaleReadNeverReturned;
    }
    try std.testing.expect(!entry.read_wanted);
    try std.testing.expect(entry.reading);
    try std.testing.expect(entry.content == null);
    try std.testing.expectEqual(@as(i64, 0), entry.read_not_before);
    stuck.hold_look.store(false, .release);
    stuck.look_goes.set(io);
    began = .now(io, .awake);
    while (stuck.shared_reads.load(.acquire) == previous_reads or entry.content == null) {
        try rig.passWithoutTimers();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NewReadNeverReturned;
    }
    try rig.expectText(task_id, entry.content.?.version, &.{"Turn 03"}, &.{});
    try metacodes.close();
    try metacodes.finish();
}

test "a shared Task left before release closes even when its one look comes back late" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var timer: WatchTimerProbe = .{};
    rig.host.control.shared_watch.configuration.timer = .{ .context = &timer, .enabled = true, .arm_after = WatchTimerProbe.arm, .cancel = WatchTimerProbe.cancel };
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    stuck.title_answer = .failed;
    try rig.say(task_id, "Turn 01");
    try rig.untilNothingAsked();
    try rig.host.control.watchShared(task_id, &.{});
    try rig.host.control.watchShared(null, &.{});
    try std.testing.expect(rig.task(task_id).sharing == .writer);
    rig.slow = true;
    defer stuck.what = .nothing;
    defer stuck.ended.set(io);
    defer rig.close_goes.set(io);
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    var began = std.Io.Timestamp.now(io, .awake);
    while (true) {
        const asked = try metacodes.askFor(arena, &id);
        if (asked.status == wire.STATUS_OK and std.mem.indexOf(u8, asked.answer, "\"requested\"") != null) break;
        try rig.passSince(began, task_id, "MetaCodes to request the shared copy");
    }
    began = .now(io, .awake);
    while (rig.task(task_id).sharing != .writer or rig.task(task_id).sharing.writer != .yielding)
        try rig.passSince(began, task_id, "the handover to begin");
    stuck.what = .look;
    rig.slow = false;
    rig.close_goes.set(io);
    began = .now(io, .awake);
    while (!stuck.waiting.load(.acquire)) try rig.passSince(began, task_id, "the release look to wait");
    try std.testing.expect(rig.task(task_id).sharing == .viewer);
    const entry = rig.host.control.shared_watch.entries.getPtr(task_id).?;
    try std.testing.expect(entry.looking and !entry.look_again);
    try rig.passWithoutTimers();
    try std.testing.expect(rig.task(task_id).sharing == .viewer);
    try std.testing.expect(entry.looking and !entry.look_again);
    try rig.openElsewhere(&metacodes, &id);
    stuck.ended.set(io);
    began = .now(io, .awake);
    while (rig.task(task_id).sharing != .closed) try rig.passSince(began, task_id, "the answered look to close the viewer");
    try std.testing.expect(!entry.looking);
    try std.testing.expect(!rig.host.control.shared_watch.armed);
    // Model a callback already queued when the final Task stopped needing it.
    rig.host.control.shared_watch.armed = true;
    timer.armed = true;
    try rig.host.control.watchShared(null, &.{});
    try std.testing.expect(timer.cancels > 0);
    try std.testing.expect(!rig.host.control.shared_watch.armed);
    try std.testing.expect(!timer.armed);
    const arm_count = timer.arms;
    rig.host.control.onSharedWatchTimer();
    try std.testing.expectEqual(arm_count, timer.arms);
    try std.testing.expect(rig.task(task_id).sharing == .closed);
    try metacodes.close();
    try metacodes.rename(&id, "Their name");
    try metacodes.finish();
    stuck.what = .nothing;
    _ = try rig.watch(task_id, Rig.canSend);
    stuck.title_answer = null;
    rig.task(task_id).shared_progress.rename_tried = null;
    try expectTitled(&rig, arena, task_id, "Their name");
    try std.testing.expect(rig.task(task_id).sharing == .viewer);
    try std.testing.expect(timer.armed);
}

test "an offscreen title attempt while MetaCodes holds the Session changes no shared file" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    stuck.title_answer = .failed;
    try rig.say(task_id, "Turn 01");
    try rig.untilNothingAsked();
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try std.testing.expect(rig.host.control.actOnShared(task_id, .retry));
    const handover_began = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).sharing != .closed) try rig.passSince(handover_began, task_id, "the offscreen handover to settle");
    try std.testing.expect(rig.task(task_id).sharing == .closed);
    const before = try rig.sharedFiles(arena);
    const directory = try rig.sessionDirectory(arena, &id);
    const transcript = try std.fs.path.join(arena, &.{ directory, "transcript.jsonl" });
    const metadata = try std.fs.path.join(arena, &.{ directory, "meta.json" });
    const transcript_before = try rig.dir.readFileAlloc(io, transcript, arena, .limited(16 * 1024 * 1024));
    const metadata_before = try rig.dir.readFileAlloc(io, metadata, arena, .limited(1024 * 1024));
    stuck.title_answer = null;
    const own_title = "A name of my own";
    const binding = rig.binding(task_id).?;
    const direct = stuck.port.vtable.change_saved(stuck.port.context, .{
        .place = .{ .cwd = rig.task(task_id).durable.workspace_root, .id = binding.session_id },
        .root = binding.root,
    }, .{ .rename = .{ .title = own_title, .yields_to = .nobody } });
    try std.testing.expect(direct == .in_use);
    try rig.host.control.renameTask(task_id, own_title);
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).shared_progress.asking != null or
        (if (rig.task(task_id).shared_progress.rename_tried) |tried| tried.title != std.hash.Wyhash.hash(0, own_title) else true))
        try rig.passSince(began, task_id, "the refused title attempt");
    try std.testing.expectEqual(null, rig.binding(task_id).?.synced);
    try std.testing.expectEqualSlices(u8, transcript_before, try rig.dir.readFileAlloc(io, transcript, arena, .limited(16 * 1024 * 1024)));
    try std.testing.expectEqualSlices(u8, metadata_before, try rig.dir.readFileAlloc(io, metadata, arena, .limited(1024 * 1024)));
    try expectSameFiles(before, try rig.sharedFiles(arena));
    try metacodes.close();
    try metacodes.finish();
}

/// The first turn is said, and AgentCore is asked to write the title that made.
/// Before it does, until `title_goes`, the shared copy gets another name.
fn nameElsewhereMeanwhile(rig: *Rig, task_id: u64) !void {
    stuck.hold_title = true;
    errdefer stuck.title_goes.set(io);
    try rig.say(task_id, "Turn 01");
    const said = std.Io.Timestamp.now(io, .awake);
    while (!stuck.title_waiting.load(.acquire)) try rig.passSince(said, task_id, "the title to be written");
    try rig.changeElsewhere(task_id, .{ .rename = .{ .title = "Their name", .yields_to = .nobody } });
}

test "a name the user gives while another title is being written stays, whatever that finds there" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try nameElsewhereMeanwhile(&rig, task_id);
    defer stuck.title_goes.set(io);
    try rig.host.control.renameTask(task_id, "A name of my own");
    try std.testing.expect(changesCopy(&rig, task_id));
    stuck.title_goes.set(io);
    try rig.untilTitled(task_id);
    try expectTitled(&rig, arena_state.allocator(), task_id, "A name of my own");
    try std.testing.expectEqual(true, rig.task(task_id).durable.title_by_user.?);
}

test "a title an older history does not say who gave is written over another, and one the first message made is not" {
    for ([_]bool{ true, false }) |named| {
        errdefer std.debug.print("somebody gave it: {}\n", .{named});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        stuck.title_answer = .failed;
        try rig.say(task_id, "Turn 01");
        if (named) try rig.host.control.renameTask(task_id, "An old name");
        try rig.untilNothingAsked();
        try std.testing.expectEqual(null, rig.binding(task_id).?.synced);
        try rig.changeElsewhere(task_id, .{ .rename = .{ .title = "Their name", .yields_to = .nobody } });
        // As a history from before migration 0042 is read.
        rig.task(task_id).durable.title_by_user = null;
        rig.task(task_id).shared_progress.rename_tried = null;
        stuck.title_answer = null;
        try expectTitled(&rig, arena_state.allocator(), task_id, if (named) "An old name" else "Their name");
    }
}

/// A turn the model does not answer is under way, and the user gives the Task a
/// name meanwhile. Nothing is written into the shared copy before it ends.
fn nameWhileRunning(rig: *Rig, task_id: u64, comptime turn: []const u8, name: []const u8) !void {
    try rig.provider.hold();
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("running", task_id, .{ .text = turn })).outcome);
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).runtime.active_operation != .run) try rig.passSince(began, task_id, "the turn to begin");
    try rig.provider.untilAsked(turn);
    try rig.host.control.renameTask(task_id, name);
    for (0..5) |_| try rig.pass();
    try std.testing.expectEqual(null, rig.task(task_id).shared_progress.asking);
}

test "a name given while a turn runs is in the shared copy once the app has quit, and writing it keeps nobody from quitting" {
    defer stuck.what = .nothing;
    for ([_]bool{ false, true }) |hangs| {
        errdefer std.debug.print("the disk does not answer: {}\n", .{hangs});
        stuck.what = .nothing;
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try rig.nameAndWait(task_id, "The first name");
        try nameWhileRunning(&rig, task_id, "Turn 02", "A name of my own");
        if (hangs) stuck.what = .title;
        const quitting = std.Io.Timestamp.now(io, .awake);
        rig.close();
        try std.testing.expect(quitting.durationTo(.now(io, .awake)).toMilliseconds() < 15_000);
        try std.testing.expectEqual(hangs, stuck.waiting.load(.acquire));
        stuck.what = .nothing;
        try rig.provider.release();

        var metacodes = try Untitled.elsewhere(&rig, arena);
        defer metacodes.deinit();
        try std.testing.expectEqualStrings(if (hangs) "The first name" else "A name of my own", (try metacodes.look(arena, &id)).title.?);
        try metacodes.finish();
        // What was not written then is after the next start.
        try rig.open();
        _ = try rig.watch(task_id, free);
        try rig.untilTitled(task_id);
        try expectTitled(&rig, arena, task_id, "A name of my own");
    }
}

test "a title that waited for a reading that is over by the time MetaWork quits is written then" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    defer stuck.last_goes.set(io);
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.nameAndWait(task_id, "The first name");
    stuck.hold_last.store(.unread, .release);
    try rig.say(task_id, "Turn 02");
    try std.testing.expect(stuck.last_waiting.load(.acquire));
    try rig.host.control.renameTask(task_id, "A name of my own");
    for (0..5) |_| try rig.pass();
    try std.testing.expectEqualStrings("The first name", rig.binding(task_id).?.synced.?.title);
    // It comes back, and the app quits before it has looked.
    stuck.last_goes.set(io);
    const began = std.Io.Timestamp.now(io, .awake);
    while (!rig.host.control.shared_tails.jobs.items[0].done.load(.acquire)) {
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NotRead;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(rig.task(task_id).shared_tail_reading);
    rig.close();

    var metacodes = try Untitled.elsewhere(&rig, arena);
    defer metacodes.deinit();
    try std.testing.expectEqualStrings("A name of my own", (try metacodes.look(arena, &id)).title.?);
    try metacodes.finish();
    try rig.open();
    try std.testing.expectEqual(4, rig.binding(task_id).?.own.?.count);
}

test "a title that takes all the time quitting has is the last thing asked, and is written after the next start" {
    defer stuck.what = .nothing;
    stuck.what = .nothing;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    for ([_][]const u8{ "Turn 01", "Turn 02" }) |text| try rig.say(task_id, text);
    try rig.nameAndWait(task_id, "The first name");
    const last = Rig.latestRun(rig.task(task_id));
    // A name the shared copy does not have yet, and nothing else to do.
    stuck.title_answer = .failed;
    try rig.host.control.renameTask(task_id, "A name of my own");
    for (0..5) |_| try rig.pass();
    try rig.untilNothingAsked();
    try std.testing.expectEqualStrings("The first name", rig.binding(task_id).?.synced.?.title);

    // Longer than quitting goes on letting go, as in the application.
    rig.host.control.shared_holder.end_execution.patience_ms = 5_000;
    stuck.what = .title;
    try std.testing.expectEqual(0, stuck.yields.load(.acquire));
    const quitting = std.Io.Timestamp.now(io, .awake);
    rig.close();
    const took_ms = quitting.durationTo(.now(io, .awake)).toMilliseconds();
    try std.testing.expect(stuck.waiting.load(.acquire) and stuck.ended.isSet());
    try std.testing.expect(took_ms >= 3_000 and took_ms < 15_000);
    // The time is up: the Session is not asked to let go any more.
    try std.testing.expectEqual(0, stuck.yields.load(.acquire));
    stuck.what = .nothing;

    try rig.open();
    try std.testing.expectEqual(.saved, rig.runOf(task_id, last).shared_copy);
    _ = try rig.watch(task_id, free);
    try rig.untilTitled(task_id);
    try expectTitled(&rig, arena_state.allocator(), task_id, "A name of my own");
    try rig.say(task_id, "Turn 03");
    try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
}

test "a name given while the first turn runs is kept, also where it is not written on quitting and the model gives another elsewhere" {
    for ([_]bool{ true, false }) |written| {
        errdefer std.debug.print("written on quitting: {}\n", .{written});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try nameWhileRunning(&rig, task_id, "Turn 01", "A name of my own");
        if (!written) stuck.title_answer = .failed;
        rig.close();
        try rig.provider.release();

        var metacodes = try Untitled.elsewhere(&rig, arena);
        defer metacodes.deinit();
        try std.testing.expectEqual(wire.STATUS_OK, try metacodes.openAndTitle(&id));
        try metacodes.run(1, "Turn 02");
        const named = try metacodes.untilNamed(arena, &id);
        if (!written) try std.testing.expectEqualStrings("auto", named.source);
        try metacodes.close();
        try metacodes.finish();

        try rig.open();
        _ = try rig.watch(task_id, free);
        try rig.untilTitled(task_id);
        try expectTitled(&rig, arena, task_id, "A name of my own");
    }
}

test "a title and an archive mark given elsewhere before both sides agreed on either are both kept" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    const task_id = try (Untitled{ .archived = true }).make(&rig, arena);
    defer rig.deinit();
    try rig.open();
    _ = try rig.watch(task_id, struct {
        fn free(shown: *const Shown) bool {
            return shown.state == .free and !shown.checking;
        }
    }.free);
    try expectTitled(&rig, arena, task_id, "Their name");
    for (0..20) |_| try rig.pass();
    try std.testing.expect((try lookedAt(&rig, arena, task_id)).archived);
    try std.testing.expect(rig.task(task_id).durable.archived);
}

test "a message does not wait until a look has told of a title given elsewhere, and does not undo it" {
    // Nobody ever looked at the Task: the message opens the conversation. Or
    // the other application has it: the message comes back, and goes later.
    for ([_]bool{ false, true }) |held| {
        errdefer std.debug.print("held elsewhere: {}\n", .{held});
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        const task_id = try (Untitled{}).make(&rig, arena);
        defer rig.deinit();
        try rig.open();
        const id = rig.binding(task_id).?.session_id;
        for (0..20) |_| try rig.pass();
        // Nothing is asked of the shared copy that a message would wait for.
        try std.testing.expectEqual(0, rig.task(task_id).shared_progress.asked);
        if (held) {
            var metacodes = try rig.startElsewhere();
            defer metacodes.deinit();
            try rig.openElsewhere(&metacodes, &id);
            try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
            _ = try rig.sayInVain(task_id, "Turn 09");
            try metacodes.close();
            try metacodes.finish();
            _ = try rig.watch(task_id, Rig.canSend);
        }
        const opens = stuck.opens.load(.acquire);
        try rig.say(task_id, "Turn 02");
        try std.testing.expectEqual(opens + 1, stuck.opens.load(.acquire));
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
        for (0..20) |_| try rig.pass();
        try std.testing.expectEqualStrings("Their name", (try lookedAt(&rig, arena, task_id)).title.?);
        // Taken over as soon as a look tells of it.
        if (!held) {
            try rig.restart();
            _ = try rig.watch(task_id, Rig.canSend);
        }
        try expectTitled(&rig, arena, task_id, "Their name");
    }
}

test "a look from before MetaWork's own archive mark does not bring the old one back" {
    for ([_]bool{ true, false }) |archives| {
        errdefer std.debug.print("archived: {}\n", .{archives});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        try rig.say(task_id, "Turn 01");
        try rig.restart();
        _ = try rig.watch(task_id, Rig.canSend);
        try rig.nameAndWait(task_id, "A name of my own");
        if (!archives) try std.testing.expect(try rig.archive(task_id));
        try rig.holdLook(task_id);
        defer stuck.look_goes.set(io);
        try rig.host.control.setTaskArchived(task_id, archives);
        const began = std.Io.Timestamp.now(io, .awake);
        while (rig.task(task_id).durable.archived != archives) {
            try rig.pass();
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.ArchiveNotSettled;
        }
        try rig.letLookGo(task_id, if (archives) struct {
            fn check(current: *const state.Task) !void {
                if (!current.durable.archived) return error.OldMarkIsBack;
            }
        }.check else struct {
            fn check(current: *const state.Task) !void {
                if (current.durable.archived) return error.OldMarkIsBack;
            }
        }.check);
        try std.testing.expectEqual(archives, rig.binding(task_id).?.synced.?.archived);
    }
}

/// One turn is shared and named, and then the Workspace is gone while the app is
/// closed. On screen a look has come back since, and could not tell anything.
fn withoutWorkspace(rig: *Rig, on_screen: bool) !u64 {
    try rig.init();
    errdefer rig.deinit();
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    try rig.untilTitled(task_id);
    rig.close();
    try rig.dir.rename("workspace", rig.dir, "away", io);
    try rig.open();
    if (on_screen) {
        try rig.host.control.watchShared(task_id, &.{});
        try untilLooked(rig, task_id);
        try std.testing.expect(rig.task(task_id).sharing.viewer.remote == .unobserved);
    } else try std.testing.expect(rig.task(task_id).sharing == .closed);
    return task_id;
}

test "a Task whose Workspace is gone is archived, and the shared copy once that is back" {
    const Case = struct { on_screen: bool = false, then: enum { started, started_again, looked_at, gone_on, in_use } };
    for ([_]Case{
        .{ .then = .started },
        .{ .on_screen = true, .then = .started },
        // It is still gone at the first start after that.
        .{ .then = .started_again },
        // It is back while the app runs, and the user opens the Task.
        .{ .then = .looked_at },
        // Before the app starts MetaCodes goes on in the conversation, or opens it.
        .{ .then = .gone_on },
        .{ .then = .in_use },
    }) |case| {
        errdefer std.debug.print("on screen: {}, then {t}\n", .{ case.on_screen, case.then });
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        stuck.needs_folder = true;
        defer stuck.needs_folder = false;
        const task_id = try withoutWorkspace(&rig, case.on_screen);
        defer rig.deinit();
        const id = rig.binding(task_id).?.session_id;
        try std.testing.expect(try rig.archive(task_id));
        try std.testing.expectEqual(null, rig.task(task_id).shared_progress.refused);
        // What both sides agreed on stays what it was.
        try std.testing.expect(!rig.binding(task_id).?.synced.?.archived);
        if (case.then == .started_again) {
            try rig.restart();
            // Asked once, and nothing is said of it.
            const began = std.Io.Timestamp.now(io, .awake);
            while (rig.task(task_id).shared_progress.archive_unasked or rig.task(task_id).shared_progress.asking != null)
                try rig.passSince(began, task_id, "AgentCore to be asked for the archive mark");
            try std.testing.expectEqual(null, rig.task(task_id).shared_progress.refused);
            try std.testing.expect(!rig.binding(task_id).?.synced.?.archived);
        }
        if (case.then != .looked_at) rig.close();
        try rig.dir.rename("away", rig.dir, "workspace", io);
        if (case.then == .gone_on) try rig.writeElsewhere(&id, "Turn 02");
        var metacodes = if (case.then == .in_use) try rig.startElsewhere() else null;
        defer if (metacodes) |*peer| peer.deinit();
        if (metacodes) |*peer| try rig.openElsewhere(peer, &id);
        if (case.then == .looked_at) try rig.host.control.watchShared(task_id, &.{}) else try rig.open();
        try std.testing.expect(rig.task(task_id).durable.archived);
        if (metacodes) |*peer| {
            const asked = std.Io.Timestamp.now(io, .awake);
            while (rig.task(task_id).shared_progress.archive_unasked or rig.task(task_id).shared_progress.asking != null)
                try rig.passSince(asked, task_id, "AgentCore to be asked for the archive mark");
            // It stays as it is for whoever has it, and nothing is said.
            try std.testing.expect(!rig.binding(task_id).?.synced.?.archived);
            try std.testing.expectEqual(null, rig.task(task_id).shared_progress.refused);
            try std.testing.expect(!(try lookedAt(&rig, arena, task_id)).archived);
            try peer.run(1, "Turn 02");
            try peer.close();
            try peer.finish();
            try rig.restart();
        }
        const began = std.Io.Timestamp.now(io, .awake);
        while (!rig.binding(task_id).?.synced.?.archived) try rig.passSince(began, task_id, "the shared copy to be archived");
        try std.testing.expect(rig.task(task_id).durable.archived);
        try std.testing.expect((try lookedAt(&rig, arena, task_id)).archived);
        // Nothing that was said is gone, whoever said it.
        try rig.expectConversation(&id, if (case.then == .gone_on or case.then == .in_use) &.{ "Turn 01", "Turn 02" } else &.{"Turn 01"});
        // The history has it: nothing is asked at the next start.
        try rig.restart();
        try std.testing.expect(rig.task(task_id).durable.archived and rig.binding(task_id).?.synced.?.archived);
    }
}

test "a Task whose Workspace is gone is deleted once an empty folder of that name is there" {
    for ([_]bool{ false, true }) |on_screen| {
        errdefer std.debug.print("on screen: {}\n", .{on_screen});
        var rig: Rig = undefined;
        stuck.needs_folder = true;
        defer stuck.needs_folder = false;
        const task_id = try withoutWorkspace(&rig, on_screen);
        defer rig.deinit();
        const id = rig.binding(task_id).?.session_id;
        const control = &rig.host.control;
        // Nothing is deleted, and it is said why.
        try control.deleteTask(task_id);
        const refused = std.Io.Timestamp.now(io, .awake);
        while (rig.task(task_id).deletion != .idle) try rig.passSince(refused, task_id, "the deletion to be refused");
        try std.testing.expectEqual(.workspace_missing, rig.task(task_id).shared_progress.refused.?.why);
        try std.testing.expect(!rig.binding(task_id).?.deleting);
        try rig.expectSaved(&.{&id});
        // As the user is told to do it, with the app open. Nothing of what was
        // in the folder is needed.
        try rig.dir.createDir(io, "workspace", .default_dir);
        try control.deleteTask(task_id);
        const began = std.Io.Timestamp.now(io, .awake);
        while (control.testTask(task_id) != null) {
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.TaskStillThere;
            try rig.pass();
        }
        // The shared copy went with it, and neither comes back.
        try rig.expectSaved(&.{});
        try rig.restart();
        try std.testing.expect(control.testTask(task_id) == null);
        try rig.expectSaved(&.{});
    }
}

test "what AgentCore declines as a matter of course is no error in the log, and an opening that fails is one" {
    const Case = struct { err: Stuck.OpenError, declined: ?[]const u8 = null, sent: bool = false };
    for ([_]Case{
        .{ .err = error.LogicalSessionConflict, .declined = "in_use" },
        .{ .err = error.SessionHandoffInProgress, .declined = "handing_over" },
        // It is opened from the shared copy then.
        .{ .err = error.CheckpointSuperseded, .declined = "superseded", .sent = true },
        // To the product it is as one in use, but nobody knows that it is.
        .{ .err = error.SavedSessionAnswerUnknown },
        .{ .err = error.RestoreFailed },
    }) |case| {
        errdefer std.debug.print("{t}\n", .{case.err});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        try rig.say(task_id, "Turn 01");
        try rig.restart();
        _ = try rig.watch(task_id, Rig.canSend);
        const before = Rig.latestRun(rig.task(task_id));
        stuck.refuse_opening = case.err;
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("two", task_id, .{ .text = "Turn 02" })).outcome);
        try std.testing.expectEqual(case.sent, try rig.settled(task_id, "two", before));
        if (case.declined != null) try rig.trouble.expectRecovery(.info, case.declined, .environment) else try rig.trouble.expectRecovery(.@"error", null, .internal);
    }
}

test "the approval mode of a shared Task changes while nobody has the conversation" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.restart();
    try rig.changeMode(task_id, .manual);
    try rig.restart();
    try rig.changeMode(task_id, .full_access);
    try rig.say(task_id, "Turn 02");
    try rig.provider.expectTurns("Turn 01,Turn 02");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });

    // Somebody went on in it: it is opened from the shared copy, which names
    // no Run of MetaWork.
    try rig.goOnElsewhere(&id, "Turn 03");
    try rig.changeMode(task_id, .manual);
    try rig.changeMode(task_id, .full_access);
    const kept = rig.task(task_id);
    try std.testing.expect(task_api.testing.policy_module.checkpointMatchesCurrentHistory(kept, kept.durable.checkpoint.?));
    try std.testing.expectEqual(1, kept.durable.foreign_segments.items.len);
    // The checkpoint it left is one to go on from.
    try rig.restart();
    try rig.say(task_id, "Turn 04");
    try rig.provider.expectTurns("Turn 01,Turn 02,Turn 03,Turn 04");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03", "Turn 04" });

    // Somebody else has it: the change is refused, and the mode stays.
    rig.close();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try std.testing.expectEqual(wire.STATUS_OK, try metacodes.open(&id, .transcript, false));
    try std.testing.expectEqual(null, try metacodes.poll(arena.allocator(), 0));
    try rig.open();
    _ = try rig.watch(task_id, Rig.canTakeOver);
    const task = rig.task(task_id);
    _ = try rig.host.control.setApprovalMode(task_id, .manual, task.durable.binding_epoch, task.durable.approval_revision);
    const began = std.Io.Timestamp.now(io, .awake);
    while (task.approval_change != null) {
        try rig.pass();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.ChangeNotSettled;
    }
    try std.testing.expectEqual(.failed, task.approval_result.?.outcome);
    try std.testing.expectEqual(.full_access, state.ApprovalMode.fromFacts(task.durable.permission_profile, task.durable.permission_review_delegated));
    try metacodes.close();
    try metacodes.finish();
}

test "a Task that was compacted keeps checkpoints of what it says after somebody else went on" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.sayEnough(task_id);
    // Let go in the meantime, it is opened first.
    try rig.host.control.watchShared(task_id, &.{});
    try rig.passIdleTime(task_id);
    _ = try rig.watch(task_id, free);
    try std.testing.expectError(error.RestoreBusy, rig.host.control.compactTaskAtBinding(task_id, rig.task(task_id).durable.binding_epoch));
    _ = try rig.watch(task_id, idle);
    _ = try rig.host.control.compactTaskAtBinding(task_id, rig.task(task_id).durable.binding_epoch);
    try rig.untilCompacted(task_id);
    try rig.goOnElsewhere(&id, "Turn 09");
    _ = try rig.watch(task_id, news);
    for ([_][]const u8{ "Turn 10", "Turn 11" }) |text| {
        try rig.say(task_id, text);
        const task = rig.task(task_id);
        try std.testing.expectEqual(.covered, state.findRun(task.durable.runs, Rig.latestRun(task)).?.coverage);
        try std.testing.expectEqual(Rig.latestRun(task), task.durable.checkpoint.?.session.last_run_id);
        try std.testing.expect(task_api.testing.policy_module.checkpointMatchesCurrentHistory(task, task.durable.checkpoint.?));
        try rig.restart();
    }
    // It can be handed over again.
    try rig.say(task_id, "Turn 12");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.close();
    try metacodes.finish();
}

test "quitting while a conversation is being opened loses nothing, at whatever point" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.goOnElsewhere(&id, "Turn 02");
    // The passes of the main loop before it quits: each stops at another point.
    for (0..24) |passes| {
        errdefer std.debug.print("after {d} passes\n", .{passes});
        try rig.restart();
        try rig.host.control.watchShared(task_id, &.{});
        for (0..passes) |_| {
            try rig.pass();
            // An approval change opens it, and sends nothing.
            const task = rig.task(task_id);
            const other: control_api.ApprovalMode = if (task.durable.permission_profile == .full_access) .manual else .full_access;
            if (task.approval_change == null and task.sharing == .viewer) if (task.shared_shown) |shown| if (shown.controls.send) {
                _ = rig.host.control.setApprovalMode(task_id, other, task.durable.binding_epoch, task.durable.approval_revision) catch {};
            };
        }
    }
    try rig.restart();
    _ = try rig.watch(task_id, struct {
        fn free(shown: *const Shown) bool {
            return shown.state == .free and shown.controls.send;
        }
    }.free);
    try rig.say(task_id, "Turn 03");
    try rig.provider.expectTurns("Turn 01,Turn 02,Turn 03");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
}

test "MetaCodes and MetaWork keep each other out of a conversation, and whoever is refused changes nothing" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.host.control.watchShared(task_id, &.{});
    try rig.say(task_id, "Turn 01");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try std.testing.expectEqual(23, try metacodes.open(&id, .transcript, false));

    // Nobody asks: it is let go for having been idle long enough.
    try rig.passIdleTime(task_id);
    try std.testing.expectEqualStrings("free", (try metacodes.look(arena, &id)).occupancy.?.state);
    try std.testing.expectEqual(wire.STATUS_OK, try metacodes.open(&id, .transcript, false));
    try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
    const held = try rig.watch(task_id, heldIdle);
    try std.testing.expectEqual(.metacodes, held.product);

    const before = try rig.sharedFiles(arena);
    const shown = try rig.sayInVain(task_id, "Turn 02");
    try std.testing.expectEqual(.held_idle, shown.state);
    try expectSameFiles(before, try rig.sharedFiles(arena));
    try rig.expectConversation(&id, &.{"Turn 01"});
    try metacodes.close();
    try metacodes.finish();
}

test "what MetaCodes writes while it has a conversation is shown as it comes, and only read" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    rig.close();
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try std.testing.expectEqual(wire.STATUS_OK, try metacodes.open(&id, .transcript, false));
    try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
    try rig.open();
    const run = Rig.latestRun(rig.task(task_id));
    _ = try rig.watch(task_id, heldIdle);
    for ([_][]const u8{ "Turn 02", "Turn 03" }, 1..) |text, turn| {
        // Read again and again while it is written.
        try metacodes.beginRun(turn, text);
        for (0..20) |_| try rig.pass();
        try metacodes.endRun();
        const before = try rig.sharedFiles(arena);
        const seen = if (turn == 1) try rig.watch(task_id, struct {
            fn first(shown: *const Shown) bool {
                return if (shown.content) |content| content.total == 4 else false;
            }
        }.first) else try rig.watch(task_id, struct {
            fn second(shown: *const Shown) bool {
                return if (shown.content) |content| content.total == 6 else false;
            }
        }.second);
        try rig.expectText(task_id, seen.content.?.version, &.{text}, &.{"Turn 01"});
        try expectSameFiles(before, try rig.sharedFiles(arena));
    }
    try std.testing.expectError(error.TaskBusy, rig.host.control.renameTask(task_id, "A title"));
    // It never had the conversation, and calls nothing of it a Run of its own.
    try std.testing.expect(rig.task(task_id).runtime.attachment == .detached);
    try std.testing.expectEqual(run, Rig.latestRun(rig.task(task_id)));
    try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
    try metacodes.close();
    try metacodes.finish();
}

test "of two that begin at the same moment one goes on, and the other is told" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.host.control.watchShared(task_id, &.{});
    try rig.say(task_id, "Turn 01");
    var turns: std.ArrayList([]const u8) = .empty;
    defer {
        for (turns.items) |text| allocator.free(text);
        turns.deinit(allocator);
    }
    try turns.append(allocator, try allocator.dupe(u8, "Turn 01"));
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    for (0..8) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        if (rig.task(task_id).sharing == .writer) try rig.passIdleTime(task_id);
        _ = try rig.watch(task_id, free);
        const text = try std.fmt.allocPrint(allocator, "Turn {d:0>2}", .{round + 2});
        var kept = false;
        defer if (!kept) allocator.free(text);
        const before = Rig.latestRun(rig.task(task_id));
        // The one after the other by a little more each round.
        try metacodes.beginOpen(&id);
        try io.sleep(.fromMicroseconds(@intCast(400 * round)), .awake);
        const operation = try std.fmt.allocPrint(allocator, "race-{d}", .{round});
        defer allocator.free(operation);
        try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput(operation, task_id, .{ .text = text })).outcome);
        const here = try rig.settled(task_id, operation, before);
        const there = try metacodes.endOpen();
        try std.testing.expect(here != (there == wire.STATUS_OK));
        if (there == wire.STATUS_OK) try metacodes.close();
        if (here) {
            try turns.append(allocator, text);
            kept = true;
        }
        try rig.expectConversation(&id, turns.items);
    }
    try metacodes.finish();
}

test "a request nobody answers is taken back after its time, and nobody lets go for it later" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try std.testing.expectEqual(null, try metacodes.poll(arena, 0));

    // Every way a request ends without the conversation.
    for ([_]enum { no_answer, cancelled, declined, busy }{ .no_answer, .cancelled, .declined, .busy }) |ending| {
        errdefer std.debug.print("{t}\n", .{ending});
        _ = try rig.watch(task_id, mayTakeOver);
        try std.testing.expect(rig.host.control.actOnShared(task_id, .take_over));
        _ = try rig.watch(task_id, struct {
            fn requesting(shown: *const Shown) bool {
                return shown.state == .requesting;
            }
        }.requesting);
        try std.testing.expect((try metacodes.look(arena, &id)).handoff_request != null);
        switch (ending) {
            .no_answer => {
                rig.task(task_id).sharing.viewer.takeover.requesting.deadline_ms -= machine.takeover_wait_ms;
                const shown = try rig.watch(task_id, turnedDown);
                try std.testing.expectEqual(.no_response, shown.refusal.?);
            },
            .cancelled => {
                try std.testing.expect(rig.host.control.actOnShared(task_id, .cancel));
                _ = try rig.watch(task_id, heldIdle);
            },
            .declined => {
                try metacodes.decline((try metacodes.poll(arena, 0)).?);
                const shown = try rig.watch(task_id, turnedDown);
                try std.testing.expectEqual(.host_busy, shown.refusal.?);
            },
            .busy => {
                try rig.provider.hold();
                try metacodes.beginRun(1, "Turn 02");
                try rig.provider.untilAsked("Turn 02");
                const shown = try rig.watch(task_id, turnedDown);
                try std.testing.expectEqual(.run, shown.refusal.?);
                try rig.provider.release();
                try metacodes.endRun();
            },
        }
        for (0..1_000) |_| {
            try rig.pass();
            if ((try metacodes.look(arena, &id)).handoff_request == null) break;
        } else return error.StillAsked;
        try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
        try std.testing.expect(rig.task(task_id).runtime.attachment == .detached);
        // What was refused is put away before it is asked for again.
        _ = rig.host.control.actOnShared(task_id, .cancel);
    }
    // Quitting is one more.
    _ = try rig.watch(task_id, mayTakeOver);
    try std.testing.expect(rig.host.control.actOnShared(task_id, .take_over));
    _ = try rig.watch(task_id, struct {
        fn requesting(shown: *const Shown) bool {
            return shown.state == .requesting;
        }
    }.requesting);
    rig.close();
    try std.testing.expectEqual(null, (try metacodes.look(arena, &id)).handoff_request);
    try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
    try rig.open();
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
    try metacodes.close();
    try metacodes.finish();
}

test "pressing twice to go on here asks the holder once, before the request is written and after" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const control = &rig.host.control;
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 02");
    try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
    _ = try rig.watch(task_id, Rig.canTakeOver);

    stuck.hold_request = true;
    defer stuck.request_goes.set(io);
    for (0..2) |_| {
        try std.testing.expect(control.actOnShared(task_id, .take_over));
        try std.testing.expectEqual(.asking, std.meta.activeTag(rig.task(task_id).sharing.viewer.takeover));
    }
    const began = std.Io.Timestamp.now(io, .awake);
    while (stuck.requests.load(.acquire) == 0) {
        try rig.pass();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NeverAsked;
    }
    stuck.request_goes.set(io);
    _ = try rig.watch(task_id, struct {
        fn requesting(shown: *const Shown) bool {
            return shown.state == .requesting;
        }
    }.requesting);
    const first = rig.task(task_id).sharing.viewer.takeover.requesting.id;
    for (0..2) |_| {
        try std.testing.expect(control.actOnShared(task_id, .take_over));
        for (0..5) |_| try rig.pass();
        try std.testing.expectEqual(first, rig.task(task_id).sharing.viewer.takeover.requesting.id);
    }

    // The holder has that one request, and with it the conversation comes here.
    const request_id = (try metacodes.poll(arena, 0)) orelse return error.NeverAsked;
    try metacodes.yield(arena, request_id);
    _ = try rig.watch(task_id, idle);
    try std.testing.expectEqual(1, stuck.requests.load(.acquire));
    try rig.say(task_id, "Turn 03");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
    try metacodes.finish();
}

test "one press goes on here when the holder has just gone, and takes nothing from whoever came next" {
    for ([_]bool{ false, true }) |another| {
        errdefer std.debug.print("somebody came next: {}\n", .{another});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const control = &rig.host.control;
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        try rig.takeElsewhere(&metacodes, &id);
        try metacodes.run(1, "Turn 02");
        try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
        _ = try rig.watch(task_id, Rig.canTakeOver);

        // They go while the press is on its way. The thread that asks is the
        // one that looks, so MetaWork still takes them for the holder.
        stuck.hold_request = true;
        defer stuck.request_goes.set(io);
        stuck.hold_answer = another;
        defer stuck.answer_goes.set(io);
        const opens = stuck.opens.load(.acquire);
        const opened = stuck.opened.load(.acquire);
        try std.testing.expect(control.actOnShared(task_id, .take_over));
        const pressed = std.Io.Timestamp.now(io, .awake);
        while (stuck.requests.load(.acquire) == 0) try rig.passSince(pressed, task_id, "the holder to be asked");
        try metacodes.close();
        stuck.request_goes.set(io);
        if (another) {
            while (!stuck.answer_waiting.load(.acquire)) try rig.passSince(pressed, task_id, "AgentCore to say that nobody has it");
            try rig.openElsewhere(&metacodes, &id);
            try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
            stuck.answer_goes.set(io);
            while (stuck.opens.load(.acquire) == opens) try rig.passSince(pressed, task_id, "AgentCore to be asked to open it");
            const shown = try rig.watch(task_id, struct {
                fn seen(shown: *const Shown) bool {
                    return shown.state == .held_idle and !shown.checking;
                }
            }.seen);
            try std.testing.expectEqual(.metacodes, shown.product);
            try std.testing.expect(shown.pid.? != processId());
            try std.testing.expectEqual(opened, stuck.opened.load(.acquire));
            try std.testing.expectEqual(@as(?anyerror, error.LogicalSessionConflict), stuck.not_opened);
            // They go on undisturbed.
            try metacodes.run(1, "Turn 03");
            try metacodes.close();
            _ = try rig.watch(task_id, news);
        } else {
            _ = try rig.watch(task_id, idle);
            try std.testing.expectEqual(1, stuck.requests.load(.acquire));
            try std.testing.expectEqual(opened + 1, stuck.opened.load(.acquire));
            try rig.say(task_id, "Turn 03");
        }
        try metacodes.finish();
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
    }
}

test "a conversation whose holder ends after it was asked for is taken over at once" {
    for ([_]bool{ false, true }) |died| {
        errdefer std.debug.print("it died: {}\n", .{died});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        try rig.takeElsewhere(&metacodes, &id);
        try metacodes.run(1, "Turn 02");
        try std.testing.expectEqual(null, try metacodes.poll(arena_state.allocator(), 0));
        _ = try rig.watch(task_id, Rig.canTakeOver);
        try std.testing.expect(rig.host.control.actOnShared(task_id, .take_over));
        _ = try rig.watch(task_id, struct {
            fn requesting(shown: *const Shown) bool {
                return shown.state == .requesting;
            }
        }.requesting);
        if (died) try metacodes.die() else {
            try metacodes.close();
            try metacodes.finish();
        }
        _ = try rig.watch(task_id, idle);
        try rig.say(task_id, "Turn 03");
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
    }
}

/// No look is under way, so none tells what happens from here on.
fn untilLooked(rig: *Rig, task_id: u64) !void {
    const began = std.Io.Timestamp.now(io, .awake);
    while (rig.host.control.shared_watch.entries.getPtr(task_id).?.looking) try rig.passSince(began, task_id, "the look under way");
}

/// The last look at the Task on screen is this old, and the next one behind
/// another application is not due.
fn lookedAgo(rig: *Rig, task_id: u64, ms: i64) void {
    const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    rig.task(task_id).sharing.viewer.observed_at_ms = now - ms;
    rig.host.control.shared_watch.entries.getPtr(task_id).?.looked_at = now;
}

test "behind another application what was seen stands for fifteen seconds, and in front it is looked at again at once" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    try rig.untilTitled(task_id);
    try rig.restart();
    _ = try rig.watch(task_id, Rig.canSend);
    try untilLooked(&rig, task_id);
    const control = &rig.host.control;
    control.setInFront(false);
    for ([_]struct { ms: i64, checking: bool }{
        .{ .ms = 10_000, .checking = false },
        .{ .ms = 15_001, .checking = true },
        .{ .ms = 10_000, .checking = false },
    }) |case| {
        errdefer std.debug.print("looked at {d} ms ago\n", .{case.ms});
        lookedAgo(&rig, task_id, case.ms);
        try rig.pass();
        const shown = rig.task(task_id).shared_shown.?;
        try std.testing.expectEqual(.free, shown.state);
        try std.testing.expectEqual(case.checking, shown.checking);
        try std.testing.expect(!shown.controls.send);
    }
    try std.testing.expect(!control.shared_watch.entries.getPtr(task_id).?.looking);
    // No timer has to fire for either.
    control.setInFront(true);
    try std.testing.expect(rig.task(task_id).shared_shown.?.checking);
    try std.testing.expect(control.shared_watch.entries.getPtr(task_id).?.looking);
    try std.testing.expect(!(try rig.watch(task_id, Rig.canSend)).checking);
}

test "a conversation taken since the last look is not sent to, edited, renamed, archived or deleted" {
    for ([_]struct { what: enum { send, edit, rename, archive, delete }, looked_ago_ms: i64 }{
        // The look is fresh: AgentCore is asked, and does not open it.
        .{ .what = .send, .looked_ago_ms = 0 },
        .{ .what = .edit, .looked_ago_ms = 0 },
        // It still stands on screen, and is too old to act on.
        .{ .what = .send, .looked_ago_ms = 10_000 },
        .{ .what = .edit, .looked_ago_ms = 10_000 },
        // These never go by a look: AgentCore judges with the lock.
        .{ .what = .rename, .looked_ago_ms = 10_000 },
        .{ .what = .archive, .looked_ago_ms = 10_000 },
        .{ .what = .delete, .looked_ago_ms = 10_000 },
    }) |case| {
        errdefer std.debug.print("{t}, looked at {d} ms ago\n", .{ case.what, case.looked_ago_ms });
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try rig.untilTitled(task_id);
        try rig.restart();
        _ = try rig.watch(task_id, Rig.canSend);
        try untilLooked(&rig, task_id);
        const control = &rig.host.control;
        const last = Rig.latestRun(rig.task(task_id));
        const agreed = try arena.dupe(u8, rig.binding(task_id).?.synced.?.title);
        control.setInFront(false);
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        try rig.openElsewhere(&metacodes, &id);
        try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
        lookedAgo(&rig, task_id, case.looked_ago_ms);
        try rig.pass();
        const shown = rig.task(task_id).shared_shown.?;
        try std.testing.expectEqual(.free, shown.state);
        try std.testing.expect(!shown.checking);
        try std.testing.expectEqual(case.looked_ago_ms == 0, shown.controls.send);

        const began = std.Io.Timestamp.now(io, .awake);
        switch (case.what) {
            .send, .edit => {
                const given = if (case.what == .send)
                    try control.sendInput("mine", task_id, .{ .text = "Turn 09" })
                else
                    try control.editTaskInput("mine", task_id, last, .{ .text = "Turn 09" });
                try std.testing.expectEqual(.accepted, given.outcome);
                try std.testing.expect(!try rig.settled(task_id, "mine", last));
                const back = try messageOf(&rig, task_id, "mine");
                try std.testing.expectEqual(.shared_conversation_unavailable, back.reason.?);
                try std.testing.expectEqualStrings("Turn 09", back.input.text.value);
                try std.testing.expectEqual(null, rig.runOf(task_id, last).superseded_by_run_id);
                try std.testing.expectEqual(@as(u32, @intFromBool(case.looked_ago_ms == 0)), stuck.opens.load(.acquire));
                try std.testing.expectEqual(0, stuck.opened.load(.acquire));
                if (case.looked_ago_ms == 0) try std.testing.expectEqual(@as(?anyerror, error.LogicalSessionConflict), stuck.not_opened);
            },
            .rename => {
                try control.renameTask(task_id, "A name of my own");
                try rig.untilNothingAsked();
                try std.testing.expectEqualStrings(agreed, rig.binding(task_id).?.synced.?.title);
            },
            .archive => {
                try std.testing.expect(!try rig.archive(task_id));
                try std.testing.expect(!rig.task(task_id).durable.archived);
                const refused = rig.task(task_id).shared_progress.refused.?;
                try std.testing.expect(refused.change == .archive and refused.why == .in_use);
            },
            .delete => {
                try control.deleteTask(task_id);
                while (rig.task(task_id).deletion != .idle) try rig.passSince(began, task_id, "the deletion to be refused");
                try std.testing.expect(!rig.binding(task_id).?.deleting);
                const refused = rig.task(task_id).shared_progress.refused.?;
                try std.testing.expect(refused.change == .delete and refused.why == .in_use);
            },
        }
        try std.testing.expectEqual(last, Rig.latestRun(rig.task(task_id)));
        try rig.expectConversation(&id, &.{"Turn 01"});
        const there = try lookedAt(&rig, arena, task_id);
        try std.testing.expect(there.holder != null and !there.archived);
        if (there.title) |title| try std.testing.expectEqualStrings(agreed, title);

        control.setInFront(true);
        try std.testing.expectEqual(.metacodes, (try rig.watch(task_id, heldIdle)).product);
        try metacodes.close();
        try metacodes.finish();
    }
}

test "a holder is not asked to let go for what was seen ten seconds ago" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const control = &rig.host.control;
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 02");
    try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
    _ = try rig.watch(task_id, Rig.canTakeOver);
    try untilLooked(&rig, task_id);

    control.setInFront(false);
    lookedAgo(&rig, task_id, 10_000);
    try rig.pass();
    const shown = rig.task(task_id).shared_shown.?;
    try std.testing.expectEqual(.held_idle, shown.state);
    try std.testing.expect(!shown.checking);
    try std.testing.expectEqual(false, shown.controls.take_over.?);
    try std.testing.expect(control.actOnShared(task_id, .take_over));
    for (0..5) |_| try rig.pass();
    try std.testing.expectEqual(0, stuck.requests.load(.acquire));
    try std.testing.expect(rig.task(task_id).sharing.viewer.takeover == .none);

    // In front whoever has it is looked for first, and can be asked then.
    control.setInFront(true);
    _ = try rig.watch(task_id, Rig.canTakeOver);
    try rig.takeBack(&metacodes, task_id);
    try std.testing.expectEqual(1, stuck.requests.load(.acquire));
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
    try metacodes.finish();
}

test "wake-ups that would end are asked about before anything is asked of their holder" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try std.testing.expectEqual(null, try metacodes.poll(arena, 1));
    for ([_]bool{ false, true }) |confirmed| {
        _ = try rig.watch(task_id, mayTakeOver);
        try std.testing.expect(rig.host.control.actOnShared(task_id, .take_over));
        const asked = try rig.watch(task_id, struct {
            fn confirming(shown: *const Shown) bool {
                return shown.takeover == .confirming;
            }
        }.confirming);
        try std.testing.expectEqual(1, asked.wakeups);
        for (0..5) |_| try rig.pass();
        try std.testing.expectEqual(null, try metacodes.poll(arena, 1));
        try std.testing.expect(rig.host.control.actOnShared(task_id, if (confirmed) .confirm else .cancel));
        if (!confirmed) {
            for (0..5) |_| try rig.pass();
            try std.testing.expectEqual(null, try metacodes.poll(arena, 1));
        }
    }
    const request_id = for (0..1_000) |_| {
        try rig.pass();
        if (try metacodes.poll(arena, 1)) |request_id| break request_id;
    } else return error.NeverAsked;
    try metacodes.yield(arena, request_id);
    _ = try rig.watch(task_id, idle);
    try metacodes.finish();
}

test "conversations are looked at and read while a turn of MetaWork's own runs" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const running = try rig.create();
    const running_id = rig.binding(running).?.session_id;
    const other = try rig.create();
    const other_id = rig.binding(other).?.session_id;
    try rig.say(running, "Turn 01");
    try rig.say(other, "Turn 11");
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &other_id);
    try metacodes.run(1, "Turn 12");
    try std.testing.expectEqual(null, try metacodes.poll(arena, 0));

    try rig.provider.hold();
    const before = Rig.latestRun(rig.task(running));
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("held-turn", running, .{ .text = "Turn 02" })).outcome);
    for (0..1_000) |_| {
        try rig.pass();
        if (Rig.latestRun(rig.task(running)) != before) break;
    } else return error.TurnNotStarted;
    try rig.provider.untilAsked("Turn 02");
    const seen = try rig.watch(other, Rig.canTakeOver);
    try rig.expectText(other, seen.content.?.version, &.{"Turn 12"}, &.{});
    const own = (try metacodes.look(arena, &running_id)).occupancy.?;
    try std.testing.expectEqualStrings("held", own.state);
    try std.testing.expectEqualStrings("metawork", own.product.?);
    _ = try rig.watch(running, struct {
        fn busy(shown: *const Shown) bool {
            return shown.state == .busy;
        }
    }.busy);
    try rig.provider.release();
    try std.testing.expect(try rig.settled(running, "held-turn", before));
    try rig.expectConversation(&running_id, &.{ "Turn 01", "Turn 02" });
    try metacodes.close();
    try metacodes.finish();
}

test "a turn that could not be saved keeps the conversation here, and is saved once it can be" {
    // Only here a directory can be made read-only for its owner.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |quits| {
        errdefer std.debug.print("quits: {}\n", .{quits});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.host.control.watchShared(task_id, &.{});
        try rig.say(task_id, "Turn 01");
        const directory = try rig.sessionDirectory(arena, &id);
        try rig.setWritable(directory, false);
        var writable = false;
        defer if (!writable) rig.setWritable(directory, true) catch {};
        try rig.say(task_id, "Turn 02");
        try std.testing.expectEqual(.unsaved, state.findRun(rig.task(task_id).durable.runs, Rig.latestRun(rig.task(task_id))).?.shared_copy);
        if (quits) {
            try rig.restart();
            const kept = rig.task(task_id);
            try std.testing.expectEqual(.unsaved, state.findRun(kept.durable.runs, Rig.latestRun(kept)).?.shared_copy);
        } else {
            // A model that needs another Session: this one cannot be given up.
            const other = try std.mem.replaceOwned(u8, allocator, rig.provider.endpoint, "/v1/", "/other/v1/");
            defer allocator.free(other);
            try configureProvider(&rig.host.control, other);
            try rig.chooseLastSource(task_id);
            const before = Rig.latestRun(rig.task(task_id));
            try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("in-vain", task_id, .{ .text = "Turn 09" })).outcome);
            try std.testing.expect(!try rig.settled(task_id, "in-vain", before));
            try std.testing.expect(rig.task(task_id).sharing == .writer);
            for (rig.task(task_id).input_submissions.items) |*record| if (record.state == .failed)
                try std.testing.expectEqual(.shared_conversation_unavailable, record.reason.?);
        }
        try rig.setWritable(directory, true);
        writable = true;
        try rig.say(task_id, "Turn 03");
        try rig.provider.expectTurns("Turn 01,Turn 02,Turn 03");
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
        for (rig.task(task_id).durable.runs) |entry| if (entry) |run| try std.testing.expectEqual(.saved, run.shared_copy);
    }
}

test "a line written only in part is not shown before it is whole" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.untilTitled(task_id);
    try rig.goOnElsewhere(&id, "Turn 02");
    const transcript = try std.fs.path.join(arena, &.{ try rig.sessionDirectory(arena, &id), "transcript.jsonl" });
    const question = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"Turn 03\"}]}";
    const answer = "\n{\"role\":\"assistant\",\"delivered\":false,\"blocks\":[{\"type\":\"text\",\"text\":\"Answered.\"}]}\n";
    try rig.append(transcript, question[0..30]);
    const before = try rig.sharedFiles(arena);
    const seen = try rig.watch(task_id, struct {
        fn whole(shown: *const Shown) bool {
            return if (shown.content) |content| content.total == 4 and shown.controls.send else false;
        }
    }.whole);
    try rig.expectText(task_id, seen.content.?.version, &.{"Turn 02"}, &.{"Turn 03"});
    try std.testing.expect(!seen.load_failed);
    try expectSameFiles(before, try rig.sharedFiles(arena));
    try rig.append(transcript, question[30..] ++ answer);
    const more = try rig.watch(task_id, struct {
        fn whole(shown: *const Shown) bool {
            return if (shown.content) |content| content.total == 6 and shown.controls.send else false;
        }
    }.whole);
    try rig.expectText(task_id, more.content.?.version, &.{ "Turn 02", "Turn 03" }, &.{});
}

test "what was shown stays when what follows cannot be read, and so does who has it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    rig.close();
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try std.testing.expectEqual(wire.STATUS_OK, try metacodes.open(&id, .transcript, false));
    try metacodes.run(1, "Turn 02");
    try std.testing.expectEqual(null, try metacodes.poll(arena, 0));
    try rig.open();
    _ = try rig.watch(task_id, Rig.canTakeOver);
    try rig.append(try std.fs.path.join(arena, &.{ try rig.sessionDirectory(arena, &id), "transcript.jsonl" }), "not a message\n{\"role\":\"assistant\",\"delivered\":false,\"blocks\":[{\"type\":\"text\",\"text\":\"Answered.\"}]}\n");
    const seen = try rig.watch(task_id, struct {
        fn failed(shown: *const Shown) bool {
            return shown.load_failed;
        }
    }.failed);
    try std.testing.expectEqual(.held_idle, seen.state);
    try std.testing.expectEqual(.metacodes, seen.product);
    try rig.expectText(task_id, seen.content.?.version, &.{"Turn 02"}, &.{});
    try metacodes.die();
}

test "a key MetaWork knows is not shown in what was written elsewhere" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.goOnElsewhere(&id, "Turn 02 with " ++ provider_key ++ " in it");
    const seen = try rig.watch(task_id, struct {
        fn whole(shown: *const Shown) bool {
            return if (shown.content) |content| content.total == 4 else false;
        }
    }.whole);
    try rig.expectText(task_id, seen.content.?.version, &.{ "Turn 02 with ", " in it" }, &.{provider_key});
}

test "a conversation taken over and left without a turn still has what MetaCodes wrote, however MetaWork ended" {
    for ([_]enum { quit, crashed, crashed_before_it_was_recorded }{ .quit, .crashed, .crashed_before_it_was_recorded }) |ending| {
        errdefer std.debug.print("{t}\n", .{ending});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.host.control.watchShared(task_id, &.{});
        try rig.say(task_id, "Turn 01");
        const mine = Rig.latestRun(rig.task(task_id));
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var metacodes = try rig.startElsewhere();
        defer metacodes.deinit();
        try rig.takeElsewhere(&metacodes, &id);
        try metacodes.run(1, "Turn 02");
        try std.testing.expectEqual(null, try metacodes.poll(arena.allocator(), 0));
        _ = try rig.watch(task_id, Rig.canTakeOver);
        if (ending == .crashed_before_it_was_recorded) try rig.keepStore();
        try rig.takeBack(&metacodes, task_id);
        try metacodes.finish();
        // Nothing was exported on opening: the checkpoint there is lacks a turn.
        try std.testing.expectEqual(mine, rig.task(task_id).durable.checkpoint.?.session.last_run_id);
        try std.testing.expectEqual(2, rig.task(task_id).durable.checkpoint.?.session.message_count.?);
        if (ending == .crashed) try rig.keepStore();
        if (ending == .quit) try rig.restart() else try rig.crashedThen();

        const recorded = ending != .crashed_before_it_was_recorded;
        try std.testing.expectEqual(@as(usize, @intFromBool(recorded)), rig.task(task_id).durable.foreign_segments.items.len);
        _ = try rig.watch(task_id, free);
        try rig.say(task_id, "Turn 03");
        try rig.provider.expectTurns("Turn 01,Turn 02,Turn 03");
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
        try std.testing.expectEqual(1, rig.task(task_id).durable.foreign_segments.items.len);
        try std.testing.expectEqual(6, rig.binding(task_id).?.own.?.count);
    }
}

test "a message written before what is new was seen comes back, whole, and is sent once it was" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    const mine = Rig.latestRun(rig.task(task_id));
    try rig.goOnElsewhere(&id, "Turn 02");
    const sent = std.Io.Timestamp.now(io, .awake);
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("too-soon", task_id, .{ .text = "Turn 09" })).outcome);
    try std.testing.expect(!try rig.settled(task_id, "too-soon", mine));
    const back_after = sent.durationTo(.now(io, .awake)).toMilliseconds();
    errdefer {
        const given_back = rig.task(task_id);
        std.debug.print("given back after {d} ms; last restore {?t}; the conversation {any}; the view {any}\n", .{ back_after, given_back.runtime.last_restore_failure, given_back.sharing, given_back.shared_shown });
        rig.trouble.print();
        rig.printSessionFiles(&id);
    }
    const back = for (rig.task(task_id).input_submissions.items) |*record| {
        if (std.mem.eql(u8, record.submission.operationId(), "too-soon")) break record;
    } else return error.MessageGone;
    try std.testing.expectEqual(.conversation_moved_on, back.reason.?);
    try std.testing.expectEqualStrings("Turn 09", back.input.text.value);
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
    try rig.say(task_id, "Turn 03");
    try rig.provider.expectTurns("Turn 01,Turn 02,Turn 03");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
}

test "a call that does not come back keeps nobody from quitting, and its answer is not taken" {
    defer stuck.what = .nothing;
    for ([_]@FieldType(Stuck, "what"){ .open, .look, .poll, .confirm, .turns, .yield }) |what| {
        errdefer std.debug.print("{t}\n", .{what});
        stuck.what = .nothing;
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        const opens = what == .open or what == .confirm or what == .turns;
        if (opens) {
            try rig.goOnElsewhere(&id, "Turn 02");
            _ = try rig.watch(task_id, news);
        } else try rig.host.control.watchShared(task_id, &.{});
        if (what == .look) {
            try rig.restart();
            try rig.host.control.watchShared(task_id, &.{});
        }
        stuck.what = what;
        if (opens) try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("never-sent", task_id, .{ .text = "Turn 09" })).outcome);
        // Quitting itself is what lets go.
        if (what != .yield) {
            const began = std.Io.Timestamp.now(io, .awake);
            while (!stuck.waiting.load(.acquire)) {
                try rig.pass();
                if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NotAsked;
            }
        }
        const quitting = std.Io.Timestamp.now(io, .awake);
        rig.close();
        try std.testing.expect(stuck.waiting.load(.acquire) and stuck.ended.isSet());
        try std.testing.expect(quitting.durationTo(.now(io, .awake)).toMilliseconds() < 15_000);

        stuck.what = .nothing;
        try rig.open();
        // It was not taken over, and says so by being read again.
        try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
        _ = try rig.watch(task_id, if (opens) news else free);
        try rig.say(task_id, "Turn 03");
        if (opens) try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" }) else try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03" });
    }
}

test "whoever asks for a conversation while MetaWork waits for its answer about it is told so, and has it next" {
    defer stuck.what = .nothing;
    stuck.what = .nothing;
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.goOnElsewhere(&id, "Turn 02");
    _ = try rig.watch(task_id, news);
    stuck.what = .confirm;
    const mine = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("never-sent", task_id, .{ .text = "Turn 09" })).outcome);
    while (!stuck.waiting.load(.acquire)) try rig.pass();
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    for (0..1_000) |_| {
        const holder = (try metacodes.look(arena, &id)).occupancy.?;
        try std.testing.expectEqualStrings("syncing", holder.phase.?);
        if (std.mem.eql(u8, holder.handoff.?, "supported")) break;
        try rig.pass();
    } else return error.NotAnnounced;
    for ([_]bool{ false, true }) |overdue| {
        errdefer std.debug.print("overdue: {}\n", .{overdue});
        // Its time is over, and the Session cannot be closed under the call.
        if (overdue) {
            rig.task(task_id).sharing.writer.syncing.deadline_ms = 0;
            for (0..5) |_| try rig.pass();
            try std.testing.expectEqual(.leaving, rig.task(task_id).sharing.writer.syncing.stage);
            try std.testing.expect(rig.task(task_id).runtime.close_thread == null);
        }
        const asked = try metacodes.askFor(arena, &id);
        try std.testing.expectEqual(wire.STATUS_BUSY, asked.status);
        try std.testing.expect(std.mem.indexOf(u8, asked.answer, "\"syncing\"") != null);
    }
    // The call comes back, and the lock goes with it.
    stuck.ended.set(io);
    try std.testing.expect(!try rig.settled(task_id, "never-sent", mine));
    const began = std.Io.Timestamp.now(io, .awake);
    while (!std.mem.eql(u8, (try metacodes.look(arena, &id)).occupancy.?.state, "free")) {
        try rig.pass();
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 10_000) return error.StillHeld;
    }
    stuck.what = .nothing;
    try std.testing.expectEqual(wire.STATUS_OK, try metacodes.open(&id, .transcript, false));
    try metacodes.run(1, "Turn 03");
    try metacodes.close();
    try metacodes.finish();
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 03" });
}

test "whoever asks for a conversation while a step waits for approval is told so, and has it once an added message let the turn go on" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.createIn(.manual);
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    const first = Rig.latestRun(rig.task(task_id));
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.provider.write(try std.fs.path.join(arena, &.{ rig.root, "dropped.txt" }));
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("under-way", task_id, .{ .text = "Turn 02" })).outcome);
    const sent = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).runtime.pending_ui_request_id == 0) try rig.passSince(sent, task_id, "the step to ask for approval");
    // AgentCore answers that itself, once MetaWork has said that it can be asked,
    // and nothing is asked of MetaWork.
    const asked = std.Io.Timestamp.now(io, .awake);
    while (true) : (try rig.passSince(asked, task_id, "MetaCodes to hear what is waited for")) {
        const reply = try metacodes.askFor(arena, &id);
        try std.testing.expect(reply.status != wire.STATUS_OK);
        if (reply.status == wire.STATUS_BUSY and std.mem.indexOf(u8, reply.answer, "\"awaiting_user\"") != null) break;
    }
    try std.testing.expect(rig.task(task_id).runtime.pending_ui_request_id != 0);

    // Nobody answers. The step is dropped, and the turn ends.
    try rig.insert(task_id, "added", "Turn 03");
    try std.testing.expect(try rig.settled(task_id, "under-way", first));
    const second = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.adopted, rig.runOf(task_id, second).additional_inputs[0].?.state);
    try std.testing.expectError(error.FileNotFound, rig.dir.access(io, "dropped.txt", .{}));
    const total = (try rig.readCopy(arena, task_id, 0)).total;
    try std.testing.expectEqual(total, rig.binding(task_id).?.own.?.count);

    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 04");
    try metacodes.close();
    try metacodes.finish();
    _ = try rig.watch(task_id, news);
    try rig.say(task_id, "Turn 05");
    const segments: []const shared_session.Segment = rig.task(task_id).durable.foreign_segments.items;
    try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{.{ .after_run_id = second, .first_message = total, .last_message = total + 1, .kind = .metacodes }}), segments);
    try std.testing.expectEqual(.saved, rig.runOf(task_id, second).shared_copy);
    try std.testing.expectEqual(total + 4, rig.binding(task_id).?.own.?.count);
}

/// The same whether or not anything new was written there.
fn mayTakeOver(shown: *const Shown) bool {
    return shown.state == .held_idle and shown.controls.take_over == true;
}

test "a Task that was shared goes on in MetaWork alone from a checkpoint of what others wrote" {
    // What the checkpoint says of the last Run or compaction is nothing, and
    // it is all that is left of the conversation.
    for ([_]struct { compacted: bool, ran: bool }{
        .{ .compacted = false, .ran = true },
        .{ .compacted = false, .ran = false },
        .{ .compacted = true, .ran = true },
        .{ .compacted = true, .ran = false },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        if (case.compacted) {
            try rig.sayEnough(task_id);
            try rig.compact(task_id);
        } else try rig.say(task_id, "Turn 08");
        try rig.goOnElsewhere(&id, "Turn 09");
        _ = try rig.watch(task_id, news);
        if (case.ran) try rig.say(task_id, "Turn 10") else try rig.changeMode(task_id, if (rig.task(task_id).durable.permission_profile == .full_access) .manual else .full_access);
        const told = rig.task(task_id).durable.checkpoint.?.session.told;
        try std.testing.expectEqual(!case.ran, told != null and told.?.last_run_id == 0);
        try std.testing.expectEqual(case.compacted or !case.ran, told != null and told.?.last_compact_id == 0);

        const content_id = try allocator.dupe(u8, rig.binding(task_id).?.own.?.content_id);
        defer allocator.free(content_id);
        rig.close();
        const deleted = rig.deleteElsewhere(&id, content_id);
        try rig.open();
        try deleted;
        _ = try rig.watch(task_id, struct {
            fn gone(shown: *const Shown) bool {
                return shown.state == .deleted;
            }
        }.gone);
        try rig.host.control.keepTaskUnshared(task_id);
        try std.testing.expectEqual(null, rig.binding(task_id));
        const before = if (case.ran) "Turn 08,Turn 09,Turn 10" else "Turn 08,Turn 09";
        for ([_][]const u8{ "Turn 11", "Turn 12" }, [_][]const u8{ ",Turn 11", ",Turn 11,Turn 12" }) |text, after| {
            try rig.restart();
            try rig.say(task_id, text);
            const expected = try std.mem.concat(allocator, u8, &.{ if (case.compacted) before[8..] else before, after });
            defer allocator.free(expected);
            try rig.expectLastTurns(expected);
            const run = state.findRun(rig.task(task_id).durable.runs, Rig.latestRun(rig.task(task_id))).?;
            try std.testing.expectEqual(.covered, run.coverage);
        }
        try rig.expectSaved(&.{});
    }
}

test "the reviewer is told that a conversation holds messages it cannot see, also after a restart and once its Task shares nothing any more" {
    var reviewer: Reviewer = .{};
    defer reviewer.deinit();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.reviewer = &reviewer;
    try rig.restart();
    const workspace = try std.fs.path.join(allocator, &.{ rig.root, "workspace" });
    defer allocator.free(workspace);
    const task_id = try rig.host.control.createTask(.{
        .workspace_root = workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .auto_review,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.host.control));
    const id = rig.binding(task_id).?.session_id;
    // Shared, and all of it MetaWork's own.
    try rig.sayAndWrite(task_id, "Turn 01", "first.txt");
    try reviewer.expectOne(false, "Turn 01", &.{});

    // Their message, and what they were answered.
    const theirs = [_][]const u8{ "Turn 02", "Answered." };
    try rig.goOnElsewhere(&id, "Turn 02");
    _ = try rig.watch(task_id, news);
    try rig.sayAndWrite(task_id, "Turn 03", "second.txt");
    try reviewer.expectOne(true, "Turn 03", &theirs);
    // It is in the history by now, and nothing new was written.
    try rig.restart();
    _ = try rig.watch(task_id, Rig.canSend);
    try rig.sayAndWrite(task_id, "Turn 04", "third.txt");
    try reviewer.expectOne(true, "Turn 04", &theirs);

    const content_id = try allocator.dupe(u8, rig.binding(task_id).?.own.?.content_id);
    defer allocator.free(content_id);
    rig.close();
    const deleted = rig.deleteElsewhere(&id, content_id);
    try rig.open();
    try deleted;
    _ = try rig.watch(task_id, struct {
        fn gone(shown: *const Shown) bool {
            return shown.state == .deleted;
        }
    }.gone);
    try rig.host.control.keepTaskUnshared(task_id);
    try std.testing.expectEqual(null, rig.binding(task_id));
    try rig.restart();
    try rig.sayAndWrite(task_id, "Turn 05", "fourth.txt");
    try reviewer.expectOne(true, "Turn 05", &theirs);
}

test "the reviewer is told of messages it cannot see also once an added message dropped a step" {
    var reviewer: Reviewer = .{};
    defer reviewer.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.reviewer = &reviewer;
    try rig.restart();
    const task_id = try rig.createIn(.auto_review);
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    const theirs = [_][]const u8{ "Turn 02", "Answered." };
    try rig.goOnElsewhere(&id, "Turn 02");
    _ = try rig.watch(task_id, news);

    // The model plans a step, and the message comes before that is asked about.
    // Having read the message it plans another one.
    const before = Rig.latestRun(rig.task(task_id));
    try rig.provider.write(try std.fs.path.join(arena, &.{ rig.root, "dropped.txt" }));
    try rig.provider.hold();
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("under-way", task_id, .{ .text = "Turn 03" })).outcome);
    const sent = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).runtime.active_operation != .run) try rig.passSince(sent, task_id, "the turn to begin");
    try rig.provider.untilAsked("Turn 03");
    try rig.provider.write(try std.fs.path.join(arena, &.{ rig.root, "asked-again.txt" }));
    try rig.insert(task_id, "added", "Turn 04");
    try rig.provider.release();
    try std.testing.expect(try rig.settled(task_id, "under-way", before));
    try std.testing.expectError(error.FileNotFound, rig.dir.access(io, "dropped.txt", .{}));
    try rig.dir.access(io, "asked-again.txt", .{});
    // Only the second one was sent to review.
    try reviewer.expectOne(true, "Turn 03\n\n[Additional user instruction]\nTurn 04", &theirs);
    // And so in the next turn.
    try rig.sayAndWrite(task_id, "Turn 05", "next.txt");
    try reviewer.expectOne(true, "Turn 05", &theirs);
}

test "a shared Task goes on from its checkpoints when AgentCore runs in a process of its own" {
    var rig: Rig = undefined;
    try rig.initWith(true);
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.sayEnough(task_id);
    try rig.compact(task_id);
    // What MetaCodes wrote is taken over, and gone on with.
    try rig.goOnElsewhere(&id, "Turn 09");
    _ = try rig.watch(task_id, news);
    try rig.say(task_id, "Turn 10");
    try rig.expectLastTurns("Turn 09,Turn 10");
    try std.testing.expectEqual(0, rig.task(task_id).durable.checkpoint.?.session.told.?.last_compact_id);
    // Let go, opened again, and once more after a start: each time from the
    // checkpoint, which says itself what it lacks.
    for ([_][]const u8{ "Turn 11", "Turn 12", "Turn 13" }, [_]bool{ false, true, false }, [_][]const u8{ "Turn 09,Turn 10,Turn 11", "Turn 11,Turn 12", "Turn 12,Turn 13" }) |text, restarts, expected| {
        errdefer std.debug.print("{s}\n", .{text});
        if (restarts) try rig.restart() else try rig.passIdleTime(task_id);
        _ = try rig.watch(task_id, free);
        rig.task(task_id).runtime.last_restore_report = null;
        try rig.say(task_id, text);
        try std.testing.expect(rig.task(task_id).runtime.last_restore_report != null);
        try rig.expectLastTurns(expected);
        const kept = rig.task(task_id);
        try std.testing.expectEqual(Rig.latestRun(kept), kept.durable.checkpoint.?.session.last_run_id);
    }
    // Compacted here again, the checkpoint names it.
    try rig.host.control.watchShared(task_id, &.{});
    allocator.free(try rig.provider.tell("usage 120000"));
    try rig.say(task_id, "Turn 14");
    allocator.free(try rig.provider.tell("usage 1"));
    try rig.compact(task_id);
    try std.testing.expectEqual(null, rig.task(task_id).durable.checkpoint.?.session.told);
    // And it is handed over like any other.
    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try rig.takeElsewhere(&metacodes, &id);
    try metacodes.run(1, "Turn 15");
    try metacodes.close();
    try metacodes.finish();
}

fn heldIdle(shown: *const Shown) bool {
    return shown.state == .held_idle and shown.takeover == .none;
}

/// Something was written elsewhere, and all of it is on screen.
fn processId() u64 {
    return if (builtin.os.tag == .windows) std.os.windows.GetCurrentProcessId() else @intCast(std.c.getpid());
}

fn news(shown: *const Shown) bool {
    return shown.state == .free and shown.content != null and shown.controls.send;
}

fn maySend(shown: *const Shown) bool {
    return shown.controls.send;
}

fn free(shown: *const Shown) bool {
    return shown.state == .free and shown.controls.send;
}

fn idle(shown: *const Shown) bool {
    return shown.state == .idle;
}

fn turnedDown(shown: *const Shown) bool {
    return shown.takeover == .refused;
}

const SharedFile = struct { path: []const u8, digest: [32]u8 };

fn expectSameFiles(before: []const SharedFile, after: []const SharedFile) !void {
    try std.testing.expectEqual(before.len, after.len);
    for (before, after) |old, new| {
        errdefer std.debug.print("{s}\n", .{new.path});
        try std.testing.expectEqualStrings(old.path, new.path);
        try std.testing.expectEqualSlices(u8, &old.digest, &new.digest);
    }
}

test "a turn an edit took back stays out of the shared conversation when nothing came of the edit" {
    // The message is written once what is there now is on screen, or right after
    // a restart: then it comes back first, as nobody has seen that yet.
    for ([_]bool{ true, false }) |looked| {
        errdefer std.debug.print("looked first: {}\n", .{looked});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try rig.say(task_id, "Turn 02");
        const lost = Rig.latestRun(rig.task(task_id));
        const kept = rig.task(task_id).durable.checkpoint.?.session;
        // What an edit does before its message, and what is left when AgentCore
        // takes nothing of that message in: no checkpoint, and a Session that
        // MetaWork gives up.
        {
            var access = try rig.task(task_id).runtime.acquireAccess();
            defer access.deinit();
            try std.testing.expectEqual(.written, (try access.rewindToUserMessage(3)).rewound);
        }
        rig.task(task_id).runtime.attached().?.health = .session_poisoned;
        const began = std.Io.Timestamp.now(io, .awake);
        while (rig.task(task_id).runtime.attachment != .detached or rig.task(task_id).sharing == .writer) : (try rig.pass())
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.SessionKept;
        if (looked) _ = try rig.watch(task_id, struct {
            fn news(shown: *const Shown) bool {
                return if (shown.content) |content| content.rewritten and shown.controls.send else false;
            }
        }.news) else {
            try rig.restart();
            try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("too-soon", task_id, .{ .text = "Turn 09" })).outcome);
            try std.testing.expect(!try rig.settled(task_id, "too-soon", lost));
            const back = for (rig.task(task_id).input_submissions.items) |*record| {
                if (std.mem.eql(u8, record.submission.operationId(), "too-soon")) break record;
            } else return error.MessageGone;
            try std.testing.expectEqual(.conversation_moved_on, back.reason.?);
            try rig.expectConversation(&id, &.{"Turn 01"});
        }
        try rig.say(task_id, "Turn 03");
        // The checkpoint from before does not bring it back, and the history
        // and the shared copy say the same.
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03" });
        try rig.provider.expectTurns("Turn 01,Turn 03");
        try std.testing.expect(rig.task(task_id).durable.checkpoint.?.session.last_run_id > kept.last_run_id);
        try std.testing.expectEqual(.rewound, state.findRun(rig.task(task_id).durable.runs, lost).?.shared_copy);
        try std.testing.expectEqual(4, rig.binding(task_id).?.own.?.count);
        // It goes on from there after a restart.
        try rig.restart();
        try rig.say(task_id, "Turn 04");
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03", "Turn 04" });
    }
}

/// What each message of a transcript says and whose it is. Whether one has been
/// sent to the model is left out: AgentCore writes that as it knows it, so what
/// it wrote before a later turn reads otherwise once the file is written anew.
fn messagesOf(arena: std.mem.Allocator, transcript: []const u8) ![]const []const u8 {
    var messages: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, transcript, '\n');
    while (lines.next()) |line| {
        const message = (try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{})).object;
        try messages.append(arena, try std.json.Stringify.valueAlloc(arena, .{ .role = message.get("role").?, .blocks = message.get("blocks").? }, .{}));
    }
    return messages.items;
}

/// `left` is the first `count` messages of `whole`, all of them, and no more.
fn expectFirstMessages(arena: std.mem.Allocator, whole: []const u8, left: []const u8, count: usize) !void {
    errdefer std.debug.print("of\n{s}there is\n{s}", .{ whole, left });
    const before = try messagesOf(arena, whole);
    const after = try messagesOf(arena, left);
    try std.testing.expect(before.len > count);
    try std.testing.expectEqual(count, after.len);
    for (before[0..count], after) |expected, found| try std.testing.expectEqualStrings(expected, found);
}

test "a rewind that could not be saved says so, and the whole conversation stays on the disk until it is" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ true, false }) |writable| {
        errdefer std.debug.print("writable: {}\n", .{writable});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try rig.say(task_id, "Turn 02");
        const path = try std.fs.path.join(arena, &.{ try rig.sessionDirectory(arena, &id), "transcript.jsonl" });
        const whole = try rig.dir.readFileAlloc(io, path, arena, .limited(1024 * 1024));
        if (!writable) try rig.setTranscriptWritable(arena, &id, false);
        const outcome = outcome: {
            defer if (!writable) rig.setTranscriptWritable(arena, &id, true) catch {};
            var access = try rig.task(task_id).runtime.acquireAccess();
            defer access.deinit();
            break :outcome try access.rewindToUserMessage(3);
        };
        const left = try rig.dir.readFileAlloc(io, path, arena, .limited(1024 * 1024));
        if (writable) {
            try std.testing.expectEqual(.written, outcome.rewound);
            try expectFirstMessages(arena, whole, left, 2);
        } else {
            try std.testing.expectEqual(.unwritten, outcome.rewound);
            try std.testing.expectEqualStrings(whole, left);
            // Closing the Session saves the shorter one after all.
            rig.close();
            const closed = rig.dir.readFileAlloc(io, path, arena, .limited(1024 * 1024));
            try rig.open();
            try expectFirstMessages(arena, whole, try closed, 2);
        }
        try std.testing.expect(std.mem.indexOf(u8, whole, "Turn 02") != null);
        try std.testing.expect(std.mem.indexOf(u8, left, "Turn 01") != null);
    }
}

test "a turn MetaCodes went back past is said to be out of the conversation, and only that one" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.say(task_id, "Turn 02");
    const lost = Rig.latestRun(rig.task(task_id));
    rig.close();
    const rewound = rewound: {
        var metacodes = rig.startElsewhere() catch |err| break :rewound err;
        defer metacodes.deinit();
        std.testing.expectEqual(wire.STATUS_OK, metacodes.open(&id, .transcript, false) catch |err| break :rewound err) catch |err| break :rewound err;
        metacodes.rewind(3) catch |err| break :rewound err;
        metacodes.close() catch |err| break :rewound err;
        break :rewound metacodes.finish();
    };
    try rig.open();
    try rewound;
    // The conversation as it is now is on screen before anything is sent.
    const seen = try rig.watch(task_id, struct {
        fn news(shown: *const Shown) bool {
            return if (shown.content) |content| content.rewritten and shown.controls.send else false;
        }
    }.news);
    try rig.expectText(task_id, seen.content.?.version, &.{"Turn 01"}, &.{"Turn 02"});
    try rig.say(task_id, "Turn 03");
    try rig.provider.expectTurns("Turn 01,Turn 03");
    const storage = try allocator.alloc(u8, 1024 * 1024);
    defer allocator.free(storage);
    const view = try rig.host.control.writeViewFixture(storage, .{ .task_id = task_id, .run_limit = 4 });
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, view, .{});
    defer parsed.deinit();
    const runs = parsed.value.object.get("taskPage").?.object.get("task").?.object.get("runs").?.array.items;
    try std.testing.expectEqual(3, runs.len);
    for (runs) |run| {
        const told = run.object.get("leftConversation");
        if (try std.fmt.parseInt(u64, run.object.get("id").?.string, 10) == lost)
            try std.testing.expectEqualStrings("rewound", (told orelse return error.NothingSaid).string)
        else
            try std.testing.expect(told == null);
    }
}

test "a Task with a history never goes on as if its conversation were empty" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.say(task_id, "Turn 02");
    const last_run = Rig.latestRun(rig.task(task_id));
    const gone = struct {
        /// Looking again is all that is offered.
        fn lost(shown: *const Shown) bool {
            return shown.state == .unavailable and shown.root != null;
        }
        fn deleted(shown: *const Shown) bool {
            return shown.state == .deleted;
        }
    };

    // The folder is out of reach for a while. What AgentCore may have made in
    // its place holds no conversation.
    rig.close();
    const moved = rig.dir.rename("shared", rig.dir, "away", io);
    try rig.open();
    try moved;
    _ = try rig.sayInVain(task_id, "Turn 03");
    const lost = try rig.watch(task_id, gone.lost);
    try std.testing.expect(!lost.controls.send);
    try std.testing.expectEqual(4, rig.binding(task_id).?.own.?.count);
    try std.testing.expectEqual(last_run, Rig.latestRun(rig.task(task_id)));
    try rig.expectSaved(&.{});

    // It is back, and so is the whole conversation.
    rig.close();
    const returned = returned: {
        rig.dir.deleteTree(io, "shared") catch |err| break :returned err;
        break :returned rig.dir.rename("away", rig.dir, "shared", io);
    };
    try rig.open();
    try returned;
    try rig.say(task_id, "Turn 04");
    try rig.provider.expectTurns("Turn 01,Turn 02,Turn 04");
    try std.testing.expectEqual(6, rig.binding(task_id).?.own.?.count);

    // Somebody deleted it. It is not made again.
    const content_id = try allocator.dupe(u8, rig.binding(task_id).?.own.?.content_id);
    defer allocator.free(content_id);
    rig.close();
    const deleted = rig.deleteElsewhere(&id, content_id);
    try rig.open();
    try deleted;
    _ = try rig.sayInVain(task_id, "Turn 05");
    _ = try rig.watch(task_id, gone.deleted);
    try std.testing.expectEqual(6, rig.binding(task_id).?.own.?.count);
    try rig.expectSaved(&.{});
}

test "what somebody deleted does not come back with a checkpoint that knows of no saved conversation" {
    for ([_]bool{ true, false }) |published| {
        errdefer std.debug.print("known to have been saved: {}\n", .{published});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        // A checkpoint of a Session that saved nothing names no version.
        rig.new_tasks_share = false;
        const task_id = try rig.create();
        try rig.say(task_id, "Turn 01");
        const name = rig.task(task_id).durable.checkpoint.?.session.logical_session_id;
        try std.testing.expectEqual(24, name.len);
        const id: [24]u8 = name[0..24].*;
        rig.close();
        const deleted = rig.makeAndDeleteElsewhere(&id);
        try rig.open();
        try deleted;
        try rig.expectSaved(&.{});

        const task = rig.task(task_id);
        task.durable.shared = .{ .shared = try .init(allocator, id, .metawork, rig.shared) };
        task.durable.shared.shared.published = published;
        const refused = try rig.sayInVain(task_id, "Turn 03");
        try std.testing.expectEqual(.deleted, refused.state);
        try rig.expectSaved(&.{});
        try std.testing.expect(rig.binding(task_id) != null);
    }
}

test "a message for a conversation that cannot be opened is given back with a reason, never left waiting" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    const unsaid = try rig.create();

    // AgentCore was given no shared directory. A conversation that is there
    // stays as it is, and a Task that has none yet goes on without sharing.
    rig.core_shares = false;
    try rig.restart();
    const refused = try rig.sayInVain(task_id, "Turn 02");
    try std.testing.expectEqual(task_api.sharing.machine.Notice.copy_unwritable, refused.notice);
    try rig.say(unsaid, "Turn 03");
    try std.testing.expectEqual(.none, std.meta.activeTag(rig.task(unsaid).durable.shared));

    // AgentCore refuses: the conversation is not where it was.
    rig.core_shares = true;
    const id = rig.binding(task_id).?.session_id;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const paths = try rig.saved(arena.allocator());
    const path = for (paths) |path| {
        if (std.mem.eql(u8, std.fs.path.basename(path), &id)) break try std.fs.path.join(arena.allocator(), &.{ "shared", "projects", path });
    } else return error.SessionNotSaved;
    rig.close();
    const moved = rig.dir.rename(path, rig.dir, "elsewhere", io);
    try rig.open();
    try moved;
    _ = try rig.sayInVain(task_id, "Turn 04");
    try std.testing.expect(rig.binding(task_id) != null);
}

test "a shared directory nobody has made yet keeps no message back, and one that is gone does" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // As on a new machine: AgentCore makes it with the first session.
    try rig.dir.deleteDir(io, "shared");
    const task_id = try rig.create();
    const unsaid = try rig.create();
    for ([_]bool{ false, true }) |restarted| {
        if (restarted) try rig.restart();
        for ([_]u64{ task_id, unsaid }) |id| {
            const shown = try rig.look(id);
            try std.testing.expectEqual(null, shown.root);
            try std.testing.expect(shown.controls.send);
        }
        // Looking makes nothing.
        try std.testing.expectError(error.FileNotFound, rig.dir.access(io, "shared", .{}));
    }
    try rig.say(task_id, "Turn 01");
    try rig.expectSaved(&.{&rig.binding(task_id).?.session_id});
    try std.testing.expect(rig.binding(task_id).?.published);

    // What was saved there once is not forgotten when the directory goes.
    rig.close();
    const moved = rig.dir.rename("shared", rig.dir, "elsewhere", io);
    try rig.open();
    try moved;
    const gone = try rig.look(task_id);
    try std.testing.expectEqual(task_api.sharing.facts.RootProblem.unavailable, gone.root.?);
    try std.testing.expect(!gone.controls.send);
    try std.testing.expect(rig.binding(task_id) != null);
}

test "a message sent before anything was looked at makes the shared directory only where none was" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // On a new machine the first message makes it, and waits for nobody.
    try rig.dir.deleteDir(io, "shared");
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    try rig.expectSaved(&.{&rig.binding(task_id).?.session_id});
    const unsaid = try rig.create();

    // The place it was on is not there, and nobody has noticed yet.
    rig.close();
    try rig.dir.rename("shared", rig.dir, "elsewhere", io);
    try rig.open();
    // The Task that has nothing there goes on without it.
    try rig.say(unsaid, "Turn 11");
    try std.testing.expectEqual(null, rig.binding(unsaid));
    try rig.expectNotShared("directory_missing");
    // The one that has something there does not, and is told so.
    const before = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("too-soon", task_id, .{ .text = "Turn 12" })).outcome);
    try std.testing.expect(!try rig.settled(task_id, "too-soon", before));
    for (rig.task(task_id).input_submissions.items) |*record| if (std.mem.eql(u8, record.submission.operationId(), "too-soon")) {
        try std.testing.expectEqual(.shared_conversation_unavailable, record.reason.?);
        try std.testing.expectEqualStrings("Turn 12", record.input.text.value);
    };
    try std.testing.expectError(error.FileNotFound, rig.dir.access(io, "shared", .{}));
    try std.testing.expect(rig.binding(task_id) != null);

    // Back again, everything is where it was.
    rig.close();
    try rig.dir.rename("elsewhere", rig.dir, "shared", io);
    try rig.open();
    try rig.say(task_id, "Turn 13");
    try rig.expectSaved(&.{&rig.binding(task_id).?.session_id});
}

test "without the shared directory that was used a new Task works, unshared, until it is back" {
    for ([_]bool{ false, true }) |across_link| {
        errdefer std.debug.print("across the link: {}\n", .{across_link});
        var rig: Rig = undefined;
        try rig.initWith(across_link);
        defer rig.deinit();
        const task_id = try rig.create();
        try rig.say(task_id, "Turn 01");
        try rig.expectNotShared(null);
        // The drive it was on is not connected.
        rig.close();
        try rig.dir.rename("shared", rig.dir, "elsewhere", io);
        try rig.open();
        const created = try rig.create();
        // It can be sent to, and Settings already says what comes of it.
        try std.testing.expect((try rig.look(created)).controls.send);
        try rig.expectNotShared("directory_missing");
        try rig.say(created, "Turn 11");
        try rig.say(created, "Turn 12");
        try rig.expectLastTurns("Turn 11,Turn 12");
        try std.testing.expectEqual(null, rig.binding(created));
        try std.testing.expectError(error.FileNotFound, rig.dir.access(io, "shared", .{}));
        // What was shared stays, and waits.
        try std.testing.expectEqual(task_api.sharing.facts.RootProblem.unavailable, (try rig.look(task_id)).root.?);

        // Connected again, with nothing restarted, the next Task is shared.
        try rig.dir.rename("elsewhere", rig.dir, "shared", io);
        const next = try rig.create();
        try rig.say(next, "Turn 21");
        try rig.expectNotShared(null);
        try rig.expectSaved(&.{ &rig.binding(task_id).?.session_id, &rig.binding(next).?.session_id });
        try std.testing.expectEqual(null, rig.binding(created));
        try rig.say(created, "Turn 13");
        _ = try rig.watch(task_id, free);
        try rig.say(task_id, "Turn 02");
    }
}

test "the first message makes the shared directory also where a link leads to it" {
    var rig: Rig = undefined;
    try rig.initWith(true);
    defer rig.deinit();
    // As with a `.metask` that is a link, and nothing in it yet.
    rig.close();
    try rig.dir.deleteDir(io, "shared");
    rig.dir.symLink(io, rig.root, "linked", .{ .is_directory = true }) catch |err| return if (builtin.os.tag == .windows) error.SkipZigTest else err;
    const given = try std.fs.path.join(allocator, &.{ rig.root, "linked", "shared" });
    defer allocator.free(given);
    const pattern = try std.mem.concat(allocator, u8, &.{ given, "/**" });
    defer allocator.free(pattern);
    std.mem.replaceScalar(u8, pattern, '\\', '/');
    rig.linked = .{ .given = given, .closed = .{ pattern, rig.shared_patterns[0] } };
    try rig.open();
    const task_id = try rig.create();
    try std.testing.expect((try rig.look(task_id)).controls.send);
    try rig.say(task_id, "Turn 01");
    try std.testing.expect(rig.binding(task_id).?.published);
    try rig.expectSaved(&.{&rig.binding(task_id).?.session_id});
    try rig.expectNotShared(null);
    try rig.restart();
    try rig.say(task_id, "Turn 02");
    try rig.expectLastTurns("Turn 01,Turn 02");
}

/// The shared directory moved to another place, with a link left where it was.
const Moved = struct {
    to: []const u8,
    pattern: []const u8,

    /// The app is closed, and is not opened again. Null where no link can be
    /// made.
    fn move(rig: *Rig) !?Moved {
        rig.close();
        try rig.dir.createDirPath(io, "drive");
        const to = try std.fs.path.join(allocator, &.{ rig.root, "drive", "shared" });
        errdefer allocator.free(to);
        const pattern = try std.mem.concat(allocator, u8, &.{ to, "/**" });
        errdefer allocator.free(pattern);
        std.mem.replaceScalar(u8, pattern, '\\', '/');
        try rig.dir.rename("shared", rig.dir, "drive/shared", io);
        rig.dir.symLink(io, to, "shared", .{ .is_directory = true }) catch |err| {
            if (builtin.os.tag != .windows) return err;
            allocator.free(pattern);
            allocator.free(to);
            return null;
        };
        rig.window_root = to;
        rig.linked = .{ .given = rig.shared, .closed = .{ rig.shared_patterns[0], pattern } };
        return .{ .to = to, .pattern = pattern };
    }

    fn deinit(self: Moved) void {
        allocator.free(self.pattern);
        allocator.free(self.to);
    }
};

test "a shared directory moved elsewhere, with a link left in its place, is the same one" {
    var rig: Rig = undefined;
    try rig.initWith(true);
    defer rig.deinit();
    const task_id = try rig.create();
    const first = try rig.create();
    const unsaid = try rig.create();
    try rig.say(task_id, "Turn 01");
    try rig.say(first, "Turn 21");
    const moved = try Moved.move(&rig) orelse return error.SkipZigTest;
    defer moved.deinit();
    try rig.open();
    // At once: no look has said yet that it is the same one.
    try rig.say(task_id, "Turn 02");
    try rig.expectLastTurns("Turn 01,Turn 02");
    // After a look, and what could only be read is there too.
    const shown = try rig.look(first);
    try std.testing.expectEqual(null, shown.root);
    try std.testing.expect(rig.host.control.shared_watch.entries.getPtr(first).?.place.?.elsewhere == false);
    try rig.say(first, "Turn 22");
    try rig.expectLastTurns("Turn 21,Turn 22");
    // One that was never begun is made in the new place, and so is a new Task.
    try rig.say(unsaid, "Turn 11");
    const next = try rig.create();
    try std.testing.expectEqualStrings(moved.to, rig.binding(next).?.root);
    try rig.say(next, "Turn 31");
    try rig.expectSaved(&.{ &rig.binding(task_id).?.session_id, &rig.binding(first).?.session_id, &rig.binding(unsaid).?.session_id, &rig.binding(next).?.session_id });
    try rig.restart();
    try rig.say(task_id, "Turn 03");
    try rig.expectLastTurns("Turn 02,Turn 03");
}

test "a shared directory that was used before it was moved is not made anew where it was moved to" {
    var rig: Rig = undefined;
    try rig.initWith(true);
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    const moved = try Moved.move(&rig) orelse return error.SkipZigTest;
    defer moved.deinit();
    try rig.open();
    const looked = try rig.create();
    const at_once = try rig.create();
    // Only a Task from before the move has anything in it, by its old name.
    try rig.dir.rename("drive/shared", rig.dir, "drive/away", io);
    try std.testing.expect((try rig.look(looked)).controls.send);
    try rig.expectNotShared("directory_missing");
    for ([_]u64{ looked, at_once }) |id| {
        try rig.say(id, "Turn 11");
        try std.testing.expectEqual(null, rig.binding(id));
    }
    try std.testing.expectError(error.FileNotFound, rig.dir.access(io, "drive/shared", .{}));
    try std.testing.expectEqual(task_api.sharing.facts.RootProblem.unavailable, (try rig.look(task_id)).root.?);
    // Back again, the old Task finds it by the link.
    try rig.dir.rename("drive/away", rig.dir, "drive/shared", io);
    _ = try rig.watch(task_id, free);
    try rig.say(task_id, "Turn 02");
    try rig.expectLastTurns("Turn 01,Turn 02");
}

test "a Task saved in another shared directory than the one in use stays read-only, and says why" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.untilTitled(task_id);
    rig.close();
    // Its own is still where it was, and so is a second one.
    try rig.dir.createDirPath(io, "another");
    const another = try std.fs.path.join(allocator, &.{ rig.root, "another" });
    defer allocator.free(another);
    rig.window_root = another;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const before = try rig.sharedFiles(arena.allocator());
    try rig.open();
    // At once, and after a look.
    for ([_][]const u8{ "Turn 02", "Turn 03" }) |text| {
        const shown = try rig.sayInVain(task_id, text);
        try std.testing.expectEqual(task_api.sharing.facts.RootProblem.moved, shown.root.?);
        try std.testing.expect(!shown.controls.send);
        _ = try rig.look(task_id);
    }
    try std.testing.expect(rig.binding(task_id) != null);
    try expectSameFiles(before, try rig.sharedFiles(arena.allocator()));
    // Set back, it goes on.
    rig.close();
    rig.window_root = null;
    try rig.open();
    try rig.say(task_id, "Turn 04");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 04" });
}

test "a message that needs a look at the directory first is given back when none comes, and quitting does not wait" {
    defer stuck.what = .nothing;
    for ([_]bool{ false, true }) |quits| {
        errdefer std.debug.print("quits: {}\n", .{quits});
        stuck.what = .nothing;
        var rig: Rig = undefined;
        try rig.initWith(true);
        defer rig.deinit();
        const task_id = try rig.create();
        try rig.say(task_id, "Turn 01");
        const moved = try Moved.move(&rig) orelse return error.SkipZigTest;
        defer moved.deinit();
        if (!quits) rig.place_wait_ms = 300;
        // As on a disk that does not answer.
        stuck.what = .look;
        try rig.open();
        if (!quits) {
            const shown = try rig.sayInVain(task_id, "Turn 02");
            try std.testing.expectEqual(task_api.sharing.facts.RootProblem.unavailable, shown.root.?);
        } else {
            try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("never-sent", task_id, .{ .text = "Turn 02" })).outcome);
            const began = std.Io.Timestamp.now(io, .awake);
            while (!stuck.waiting.load(.acquire)) {
                try rig.pass();
                if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.NotAsked;
            }
            try std.testing.expect(rig.host.control.shared_watch.entries.getPtr(task_id).?.waiting != null);
        }
        const quitting = std.Io.Timestamp.now(io, .awake);
        rig.close();
        try std.testing.expect(quitting.durationTo(.now(io, .awake)).toMilliseconds() < 15_000);
        stuck.what = .nothing;
        rig.place_wait_ms = 10_000;
        try rig.open();
        try rig.say(task_id, "Turn 03");
        try rig.expectLastTurns("Turn 01,Turn 03");
    }
}

test "a shared directory that was used and is gone is not taken for one nobody has made" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const unsaid = try rig.create();
    try rig.say(task_id, "Turn 01");
    // The place it was on is not there: what is made now would lie elsewhere.
    rig.close();
    try rig.dir.rename("shared", rig.dir, "elsewhere", io);
    try rig.open();
    // A Task that never ran may be sent to, and does without it.
    const other = try rig.look(unsaid);
    try std.testing.expectEqual(null, other.root);
    try std.testing.expect(other.controls.send);
    try rig.say(unsaid, "Turn 11");
    try std.testing.expectEqual(null, rig.binding(unsaid));
    try std.testing.expectError(error.FileNotFound, rig.dir.access(io, "shared", .{}));
}

test "a Task that ran and was never saved does not go on as if it had not, once the shared directory is gone" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const unsaid = try rig.create();
    try rig.say(task_id, "Turn 01");
    rig.close();
    try rig.dir.rename("shared", rig.dir, "elsewhere", io);
    try rig.open();
    // As a failed save leaves the record. No Task says now that the directory
    // was there, but this one has a history, which an empty conversation would
    // lack.
    rig.binding(task_id).?.published = false;
    const cut_short = try rig.look(task_id);
    try std.testing.expectEqual(task_api.sharing.facts.RootProblem.unavailable, cut_short.root.?);
    try std.testing.expect(!cut_short.controls.send);
    // The one that never ran has nothing to lose by a new one.
    try std.testing.expect((try rig.look(unsaid)).controls.send);
    try std.testing.expectError(error.FileNotFound, rig.dir.access(io, "shared", .{}));
}

test "a first message that failed before its session was made can be sent again on a new machine" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.dir.deleteDir(io, "shared");
    const task_id = try rig.create();
    // AgentCore opens nothing without the Workspace.
    try rig.dir.rename("workspace", rig.dir, "away", io);
    const operation_id = "send-in-vain";
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput(operation_id, task_id, .{ .text = "Turn 00" })).outcome);
    const began = std.Io.Timestamp.now(io, .awake);
    waiting: while (true) : (try rig.nextPass()) {
        try rig.host.control.drainAgentEvents();
        rig.host.control.syncLifecycle();
        for (rig.task(task_id).input_submissions.items) |*submission|
            if (submission.state == .failed and std.mem.eql(u8, submission.submission.operationId(), operation_id)) break :waiting;
        if (began.durationTo(.now(io, .awake)).toMilliseconds() > 30_000) return error.MessageStillWaiting;
    }
    // A message that never reached a session is no Run, and made no directory.
    try std.testing.expectEqual(0, Rig.latestRun(rig.task(task_id)));
    try std.testing.expectError(error.FileNotFound, rig.dir.access(io, "shared", .{}));
    try rig.dir.rename("away", rig.dir, "workspace", io);
    for ([_]bool{ false, true }) |restarted| {
        if (restarted) try rig.restart();
        const shown = try rig.look(task_id);
        try std.testing.expectEqual(null, shown.root);
        try std.testing.expect(shown.controls.send);
    }
    try rig.say(task_id, "Turn 01");
    try rig.expectSaved(&.{&rig.binding(task_id).?.session_id});
}

test "a message is not left waiting while the window does not know the shared directory" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.window_knows = false;
    // AgentCore knows it, and it decides what can be opened.
    const task_id = try rig.create();
    try rig.say(task_id, "Turn 01");
    try rig.restart();
    try rig.say(task_id, "Turn 02");
}

test "a conversation nobody has begun is not begun in another shared directory than it was meant for" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    rig.close();
    rig.window_root = rig.root;
    try rig.open();
    // At once: no look has said anything yet.
    _ = try rig.sayInVain(task_id, "Turn 01");
    try rig.expectSaved(&.{});
    rig.close();
    rig.window_root = null;
    try rig.open();
    try rig.say(task_id, "Turn 02");
    try rig.expectSaved(&.{&rig.binding(task_id).?.session_id});
}

test "a message AgentCore finds too long is no turn in a shared conversation: it comes back, and the conversation goes on" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.chooseNarrowModel(task_id);
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    const route = rig.task(task_id).runtime.routeId();
    const refused = try rig.sayTooLong(task_id, "far-too-long", "Turn 02 " ++ too_long);
    try rig.expectRefusedShown(task_id, refused, "{\"kind\":\"message_too_long\",\"returned\":true,\"replacedTurnGone\":false,\"goBackTo\":null}");

    // The input has the text now, and the record stays.
    try std.testing.expectEqual(.deleted, rig.host.control.deleteTaskInput(task_id, "far-too-long"));
    try std.testing.expectEqual(.not_stopped, rig.host.control.deleteTaskInput(task_id, "far-too-long"));
    try rig.expectRefusedShown(task_id, refused, "{\"kind\":\"message_too_long\",\"returned\":false,\"replacedTurnGone\":false,\"goBackTo\":null}");
    try rig.expectConversation(&id, &.{"Turn 01"});

    // The Session is the same one, and takes the next message.
    try rig.say(task_id, "Turn 03");
    try std.testing.expectEqual(route, rig.task(task_id).runtime.routeId());
    try rig.expectRefusedShown(task_id, Rig.latestRun(rig.task(task_id)), null);
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03" });
    // After a restart it is no more than it was.
    try rig.restart();
    try rig.expectNotTakenIn(task_id, refused);
    try rig.expectRefusedShown(task_id, refused, "{\"kind\":\"message_too_long\",\"returned\":false,\"replacedTurnGone\":false,\"goBackTo\":null}");
}

test "an edit that is too long comes back in a shared conversation, and says that the turn it was to replace is gone" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.chooseNarrowModel(task_id);
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    const first = Rig.latestRun(rig.task(task_id));
    try rig.say(task_id, "Turn 02");
    const second = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.accepted, (try rig.host.control.editTaskInput("edit-too-long", task_id, second, .{ .text = "Turn 03 " ++ too_long })).outcome);
    const refused = try rig.failedRun(task_id, second);
    try rig.expectNotTakenIn(task_id, refused);
    // Others see the rewind too, so it is not undone.
    try rig.expectRefusedShown(task_id, refused, "{\"kind\":\"message_too_long\",\"returned\":true,\"replacedTurnGone\":true,\"goBackTo\":null}");
    try rig.expectConversation(&id, &.{"Turn 01"});

    // Once the Task went on without that turn it stays gone, also when it
    // shares nothing any more. No text comes back from then on.
    _ = try rig.watch(task_id, Rig.canSend);
    try rig.say(task_id, "Turn 04");
    const content_id = try allocator.dupe(u8, rig.binding(task_id).?.own.?.content_id);
    defer allocator.free(content_id);
    rig.close();
    const deleted = rig.deleteElsewhere(&id, content_id);
    try rig.open();
    try deleted;
    _ = try rig.watch(task_id, struct {
        fn gone(shown: *const Shown) bool {
            return shown.state == .deleted;
        }
    }.gone);
    try rig.host.control.keepTaskUnshared(task_id);
    try std.testing.expectEqual(null, rig.binding(task_id));
    try rig.expectRefusedShown(task_id, refused, "{\"kind\":\"message_too_long\",\"returned\":false,\"replacedTurnGone\":true,\"goBackTo\":null}");
    try rig.say(task_id, "Turn 05");
    try rig.expectLastTurns("Turn 01,Turn 04,Turn 05");

    // An edit made from here on is seen by nobody else. The turn it was to
    // replace comes back, whatever an earlier edit took out behind it.
    const last = Rig.latestRun(rig.task(task_id));
    try std.testing.expectEqual(.accepted, (try rig.host.control.editTaskInput("edit-alone", task_id, first, .{ .text = "Turn 06 " ++ too_long })).outcome);
    try rig.expectRefusedShown(task_id, try rig.failedRun(task_id, last), "{\"kind\":\"message_too_long\",\"returned\":false,\"replacedTurnGone\":false,\"goBackTo\":null}");
}

test "behind a message that was too long for its model, the way out of a shared conversation is the first one no answer followed" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    // Two turns that ended before the model said anything. The first fits the
    // model it was sent to, and not the one the Task goes on with.
    allocator.free(try rig.provider.tell("fail"));
    const unanswered = try rig.sayAndFail(task_id, "no-answer", "Turn 02 " ++ too_long);
    try std.testing.expect(policy.turnTakenIn(rig.runOf(task_id, unanswered)));
    _ = try rig.sayAndFail(task_id, "and-another", "Turn 03");
    allocator.free(try rig.provider.tell("answer"));
    try rig.chooseNarrowModel(task_id);
    const refused = [_]u64{ try rig.sayTooLong(task_id, "short", "Turn 04"), try rig.sayTooLong(task_id, "shorter", "Turn 05") };
    var expected: [128]u8 = undefined;
    for (refused) |run_id|
        try rig.expectRefusedShown(task_id, run_id, try std.fmt.bufPrint(&expected, "{{\"kind\":\"earlier_message_too_long\",\"returned\":true,\"replacedTurnGone\":false,\"goBackTo\":\"{d}\"}}", .{unanswered}));
    try std.testing.expect(policy.editablePosition(rig.task(task_id), rig.runOf(task_id, unanswered)) == .position);

    // Whether a turn whose answer broke off left some of it in the Conversation
    // is not known here: then nothing is named.
    const last = rig.runOf(task_id, refused[1]);
    try std.testing.expectEqual(@as(?u64, unanswered), policy.unansweredMessage(rig.task(task_id), last));
    const half = rig.runOf(task_id, unanswered).terminal_payload.model_error.?;
    const whole = half.detail;
    half.detail.category = .stream_interrupted;
    half.detail.http_status = null;
    // Changed behind the application's back, which keeps a view until then.
    rig.host.control.bumpRevision();
    try std.testing.expectEqual(null, policy.unansweredMessage(rig.task(task_id), last));
    try rig.expectRefusedShown(task_id, refused[1], "{\"kind\":\"earlier_message_too_long\",\"returned\":true,\"replacedTurnGone\":false,\"goBackTo\":null}");
    half.detail = whole;
    rig.host.control.bumpRevision();

    // The input has the text now, and the record stays.
    try std.testing.expectEqual(.deleted, rig.host.control.deleteTaskInput(task_id, "shorter"));
    try std.testing.expectEqual(.not_stopped, rig.host.control.deleteTaskInput(task_id, "shorter"));
    try rig.expectRefusedShown(task_id, refused[1], try std.fmt.bufPrint(&expected, "{{\"kind\":\"earlier_message_too_long\",\"returned\":false,\"replacedTurnGone\":false,\"goBackTo\":\"{d}\"}}", .{unanswered}));

    // Taken back before that one, the conversation goes on.
    _ = try rig.edit(task_id, unanswered, "Turn 06");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 06" });
    try rig.say(task_id, "Turn 07");
    try rig.provider.expectTurns("Turn 01,Turn 06,Turn 07");
}

test "a message the Run in flight has no room for comes back in a shared conversation when it is too long by itself" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.chooseNarrowModel(task_id);
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.provider.hold();
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("under-way", task_id, .{ .text = "Turn 02" })).outcome);
    const sent = std.Io.Timestamp.now(io, .awake);
    while (rig.task(task_id).runtime.active_operation != .run) try rig.passSince(sent, task_id, "the turn to begin");
    try rig.provider.untilAsked("Turn 02");
    const first = rig.task(task_id).runtime.active_operation.run;
    try std.testing.expectEqual(.accepted, (try rig.host.control.sendInput("one-more", task_id, .{ .text = "Turn 03 " ++ too_long })).outcome);
    try std.testing.expect(rig.host.control.insertTaskInput(task_id, "one-more") == .accepted);
    const asked = std.Io.Timestamp.now(io, .awake);
    while ((try messageOf(&rig, task_id, "one-more")).insert_notice == null) try rig.passSince(asked, task_id, "the Run in flight to say that it has no room");
    // It keeps its place, says why, and the Run goes on.
    const waiting = try messageOf(&rig, task_id, "one-more");
    try std.testing.expectEqual(.waiting, waiting.state);
    try std.testing.expectEqual(.resource_limit, waiting.insert_notice.?);
    try std.testing.expect(rig.task(task_id).runtime.active_operation == .run);
    try rig.provider.release();
    const next = try rig.failedRun(task_id, first);
    try std.testing.expectEqual(.completed, state.productTerminalFacts(rig.runOf(task_id, first)).?.outcome);
    try rig.expectNotTakenIn(task_id, next);
    try std.testing.expect(rig.runOf(task_id, next).unsent_input != null);
    try rig.expectRefusedShown(task_id, next, "{\"kind\":\"message_too_long\",\"returned\":true,\"replacedTurnGone\":false,\"goBackTo\":null}");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
}

test "what others write behind a message that was too long is theirs, and MetaWork's own turns stay its own" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.chooseNarrowModel(task_id);
    const id = rig.binding(task_id).?.session_id;
    var own: [2]u64 = undefined;
    for (&own, [_][]const u8{ "Turn 01", "Turn 02" }) |*run_id, text| {
        try rig.say(task_id, text);
        run_id.* = Rig.latestRun(rig.task(task_id));
    }
    const refused = try rig.sayTooLong(task_id, "far-too-long", "Turn 03 " ++ too_long);
    try rig.say(task_id, "Turn 04");
    const replaced = Rig.latestRun(rig.task(task_id));
    const edited = try rig.edit(task_id, replaced, "Turn 05");
    try rig.goOnElsewhere(&id, "Turn 06");
    _ = try rig.watch(task_id, news);
    try rig.say(task_id, "Turn 07");
    const last = Rig.latestRun(rig.task(task_id));
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02", "Turn 05", "Turn 06", "Turn 07" });
    try rig.provider.expectTurns("Turn 01,Turn 02,Turn 05,Turn 06,Turn 07");
    try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{
        .{ .after_run_id = edited, .first_message = 6, .last_message = 7, .kind = .metacodes },
    }), rig.task(task_id).durable.foreign_segments.items);
    for ([_]u64{ own[0], own[1], edited, last }) |run_id| try std.testing.expectEqual(.saved, rig.runOf(task_id, run_id).shared_copy);
    try std.testing.expectEqual(.rewound, rig.runOf(task_id, replaced).shared_copy);
    try rig.expectNotTakenIn(task_id, refused);
}

test "a message that was too long takes nothing of what others wrote with it, once its Task shares nothing any more" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    try rig.chooseNarrowModel(task_id);
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    const refused = try rig.sayTooLong(task_id, "far-too-long", "Turn 02 " ++ too_long);
    // Their first message has the place this one was to have.
    for ([_][]const u8{ "Turn 03", "Turn 04" }) |text| try rig.goOnElsewhere(&id, text);
    _ = try rig.watch(task_id, news);
    try rig.say(task_id, "Turn 05");
    const segments = rig.task(task_id).durable.foreign_segments.items;
    try std.testing.expect(segments.len > 0);
    try std.testing.expectEqual(2, segments[0].first_message);
    try std.testing.expectEqual(5, segments[segments.len - 1].last_message);
    try std.testing.expectEqual(3, rig.runOf(task_id, refused).conversation_position.?);

    const content_id = try allocator.dupe(u8, rig.binding(task_id).?.own.?.content_id);
    defer allocator.free(content_id);
    rig.close();
    const deleted = rig.deleteElsewhere(&id, content_id);
    try rig.open();
    try deleted;
    _ = try rig.watch(task_id, struct {
        fn gone(shown: *const Shown) bool {
            return shown.state == .deleted;
        }
    }.gone);
    try rig.host.control.keepTaskUnshared(task_id);
    try std.testing.expectEqual(null, rig.binding(task_id));

    // It still says why it was not sent, and its text stays where it is.
    try rig.expectRefusedShown(task_id, refused, "{\"kind\":\"message_too_long\",\"returned\":false,\"replacedTurnGone\":false,\"goBackTo\":null}");
    // Here it would be edited where it is, and that is no longer its own place.
    for ([_][]const u8{ "edit-refused", "edit-after-restart" }) |operation_id| {
        try std.testing.expectEqual(null, policy.returnedInput(rig.task(task_id), rig.runOf(task_id, refused)));
        try std.testing.expectEqual(policy.EditablePosition{ .unavailable = .continued_elsewhere }, policy.editablePosition(rig.task(task_id), rig.runOf(task_id, refused)));
        try std.testing.expectEqual(.rejected, (try rig.host.control.editTaskInput(operation_id, task_id, refused, .{ .text = "Turn 09" })).outcome);
        try rig.restart();
    }
    try rig.say(task_id, "Turn 06");
    try rig.expectLastTurns("Turn 01,Turn 03,Turn 04,Turn 05,Turn 06");
}

test "an edit of a message that was cut short takes out nothing others wrote since, and its text comes back" {
    for ([_]bool{ false, true }) |with_file| {
        errdefer std.debug.print("with a file: {}\n", .{with_file});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        if (with_file) {
            rig.takes_files = true;
            try rig.restart();
        }
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        const first = Rig.latestRun(rig.task(task_id));
        const cut = try rig.cutShort(task_id, "Turn 02", with_file);
        // What was asked is there, unless it has a picture (`cutShort`).
        if (with_file)
            try rig.expectConversation(&id, &.{"Turn 01"})
        else
            try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 02" });
        // Their first message follows it, or has the place it was to have.
        try rig.goOnElsewhere(&id, "Turn 03");
        const seen = try rig.watch(task_id, news);
        // A known defect: what MetaWork asked itself is shown among it. Once it
        // knows that for its own, "Turn 02" is absent here in both cases.
        if (with_file)
            try rig.expectText(task_id, seen.content.?.version, &.{"Turn 03"}, &.{ "Turn 01", "Turn 02" })
        else
            try rig.expectText(task_id, seen.content.?.version, &.{ "Turn 02", "Turn 03" }, &.{"Turn 01"});

        // It is on screen and not sorted yet, so the edit is still offered. It
        // opens the conversation, and there it turns out.
        try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
        try std.testing.expectEqual(policy.EditablePosition{ .position = 3 }, policy.editablePosition(rig.task(task_id), rig.runOf(task_id, cut)));
        try std.testing.expectEqual(.accepted, (try rig.host.control.editTaskInput("edit-cut-short", task_id, cut, .{ .text = "Turn 12" })).outcome);
        try std.testing.expect(!try rig.settled(task_id, "edit-cut-short", cut));
        const back = try messageOf(&rig, task_id, "edit-cut-short");
        try std.testing.expectEqual(.edit_continued_elsewhere, back.reason.?);
        try std.testing.expectEqualStrings("Turn 12", back.input.text.value);
        try std.testing.expect(back.retry_payload != null);
        try std.testing.expect(rig.task(task_id).shared_edit_returned and !rig.task(task_id).shared_message_returned);
        // Nothing was begun for it, and nothing was taken back.
        try std.testing.expectEqual(cut, Rig.latestRun(rig.task(task_id)));
        try std.testing.expectEqual(null, rig.runOf(task_id, cut).superseded_by_run_id);
        if (with_file)
            try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03" })
        else
            try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 02", ">Turn 03", "<Answered." });
        // The input has the text, and the record goes.
        try std.testing.expectEqual(.deleted, rig.host.control.deleteTaskInput(task_id, "edit-cut-short"));

        for ([_][]const u8{ "again", "after-restart" }) |operation_id| {
            errdefer std.debug.print("{s}\n", .{operation_id});
            // The same defect: the first of the two parts is MetaWork's own, and
            // will not be there. The other is what they wrote.
            try std.testing.expectEqualDeep(@as([]const shared_session.Segment, if (with_file) &.{
                .{ .after_run_id = first, .first_message = 2, .last_message = 3, .kind = .metacodes },
            } else &.{
                .{ .after_run_id = cut, .first_message = 2, .last_message = 2, .kind = .interrupted_run },
                .{ .after_run_id = cut, .first_message = 3, .last_message = 4, .kind = .metacodes },
            }), rig.task(task_id).durable.foreign_segments.items);
            try std.testing.expectEqual(policy.EditablePosition{ .unavailable = .continued_elsewhere }, policy.editablePosition(rig.task(task_id), rig.runOf(task_id, cut)));
            const refused = try rig.host.control.editTaskInput(operation_id, task_id, cut, .{ .text = "Turn 12" });
            try std.testing.expectEqual(.rejected, refused.outcome);
            try std.testing.expectEqual(.edit_continued_elsewhere, refused.reason.?);
            try rig.restart();
        }
        const again = try rig.watch(task_id, struct {
            fn known(shown: *const Shown) bool {
                return shown.controls.send and shown.adopted.state == .ready and shown.adopted.version != null;
            }
        }.known);
        try rig.expectText(task_id, again.adopted.version.?, &.{ "Turn 03", "Answered." }, &.{"Turn 01"});
        try rig.say(task_id, "Turn 04");
        try rig.expectLastTurns(if (with_file) "Turn 01,Turn 03,Turn 04" else "Turn 01,Turn 02,Turn 03,Turn 04");
        if (with_file)
            try rig.expectConversation(&id, &.{ "Turn 01", "Turn 03", "Turn 04" })
        else
            try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 02", ">Turn 03", "<Answered.", ">Turn 04", "<Answered." });
    }
}

test "an edit takes out nothing others wrote where the shared copy still names MetaWork as its last writer" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    const cut = try rig.cutShort(task_id, "Turn 02", false);
    // Their conversation is saved, and what is saved beside it, with the name
    // of who wrote it, is not: as where that file could not be replaced.
    const path = try std.fs.path.join(arena, &.{ try rig.sessionDirectory(arena, &id), "meta.json" });
    const beside = try rig.dir.readFileAlloc(io, path, arena, .limited(1024 * 1024));
    rig.close();
    const written = rig.writeElsewhere(&id, "Turn 03");
    const left = rig.dir.writeFile(io, .{ .sub_path = path, .data = beside });
    try rig.open();
    try written;
    try left;
    _ = try rig.watch(task_id, Rig.canSend);
    // Given back while the conversation is read, or once it is sorted; then
    // not taken at all.
    for ([_][]const u8{ "edit-cut-short", "again" }) |operation_id| {
        errdefer std.debug.print("{s}\n", .{operation_id});
        const edited = try rig.host.control.editTaskInput(operation_id, task_id, cut, .{ .text = "Turn 12" });
        if (edited.outcome == .accepted) try std.testing.expect(!try rig.settled(task_id, operation_id, cut));
        try untilSorted(&rig, task_id);
        try std.testing.expectEqual(cut, Rig.latestRun(rig.task(task_id)));
        try rig.expectCopy(task_id, &.{ ">Turn 01", "<Answered.", ">Turn 02", ">Turn 03", "<Answered." });
    }
    // It is taken for MetaWork's own, and kept all the same. A known defect: so
    // is what MetaWork asked itself. Once it knows that for its own, the first of
    // the two parts is not there.
    try std.testing.expectEqualDeep(@as([]const shared_session.Segment, &.{
        .{ .after_run_id = cut, .first_message = 2, .last_message = 2, .kind = .interrupted_run },
        .{ .after_run_id = cut, .first_message = 3, .last_message = 4, .kind = .interrupted_run },
    }), rig.task(task_id).durable.foreign_segments.items);
    try std.testing.expectEqual(policy.EditablePosition{ .unavailable = .continued_elsewhere }, policy.editablePosition(rig.task(task_id), rig.runOf(task_id, cut)));
}

/// Edits the message of `run_id`, which others wrote behind: nothing comes of
/// it, however often it is asked for, and `text` is still there.
fn editRefused(rig: *Rig, task_id: u64, run_id: u64, id: *const [24]u8, expected: []const []const u8) !void {
    for ([_][]const u8{ "edit-behind-others", "again" }) |operation_id| {
        errdefer std.debug.print("{s}\n", .{operation_id});
        const before = Rig.latestRun(rig.task(task_id));
        const edited = try rig.host.control.editTaskInput(operation_id, task_id, run_id, .{ .text = "Turn 12" });
        if (edited.outcome == .accepted) try std.testing.expect(!try rig.settled(task_id, operation_id, before));
        try untilSorted(rig, task_id);
        try std.testing.expectEqual(before, Rig.latestRun(rig.task(task_id)));
        try std.testing.expectEqual(null, rig.runOf(task_id, run_id).superseded_by_run_id);
        try rig.expectConversation(id, expected);
    }
}

test "an edit takes out no turn of others that begins with what AgentCore says itself, behind one no checkpoint has" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // The conversation is too long for a checkpoint.
    const task_id, const id = try rig.createLong(arena);
    const second = Rig.latestRun(rig.task(task_id));
    try rig.goOnElsewhere(&id, "[progress update] Turn 03");
    _ = try rig.watch(task_id, news);
    try editRefused(&rig, task_id, second, &id, &.{ "Turn 01", "Turn 02", "Turn 03" });
    // It is told from MetaWork's own, and shown.
    const segments = rig.task(task_id).durable.foreign_segments.items;
    try std.testing.expectEqualDeep(shared_session.Segment{
        .after_run_id = second,
        .first_message = 2 * long_turns + 4,
        .last_message = 2 * long_turns + 5,
        .kind = .metacodes,
    }, segments[segments.len - 1]);
}

/// What a command in the background said, and the answer to that. Nobody typed
/// anything.
const said_by_itself =
    \\{"role":"user","delivered":true,"origin":"host","blocks":[{"type":"text","text":"<task-notification>It ended.</task-notification>"}]}
    \\{"role":"assistant","delivered":true,"blocks":[{"type":"text","text":"Noted."}]}
    \\
;

/// As MetaCodes would have saved what it says by itself, with its name beside
/// it. The app is closed.
fn sayByItself(rig: *Rig, arena: std.mem.Allocator, id: *const [24]u8) !void {
    const directory = try rig.sessionDirectory(arena, id);
    try rig.append(try std.fs.path.join(arena, &.{ directory, "transcript.jsonl" }), said_by_itself);
    const beside = try std.fs.path.join(arena, &.{ directory, "meta.json" });
    const meta = try rig.dir.readFileAlloc(io, beside, arena, .limited(1024 * 1024));
    const mine = "\"writer_product\":\"metawork\"";
    try std.testing.expectEqual(1, std.mem.count(u8, meta, mine));
    try rig.dir.writeFile(io, .{ .sub_path = beside, .data = try std.mem.replaceOwned(u8, arena, meta, mine, "\"writer_product\":\"metacodes\"") });
}

test "an edit takes out nothing others were answered without asking, behind a turn whose end was not read before a crash" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    defer stuck.export_goes.set(io);
    const task_id, const id = try rig.createLong(arena);
    const third = try rig.sayUnread(task_id, "Turn 03");
    // The history has its result, and nothing of how much is there since.
    try std.testing.expectEqual(2 * long_turns + 4, rig.binding(task_id).?.own.?.count);
    try rig.keepStore();
    stuck.export_goes.set(io);
    rig.close();
    const added = sayByItself(&rig, arena, &id);
    try rig.crashedThen();
    try added;
    try std.testing.expectEqual(2 * long_turns + 4, rig.binding(task_id).?.own.?.count);
    try std.testing.expectEqual(.saved, rig.runOf(task_id, third).shared_copy);
    _ = try rig.watch(task_id, news);
    try editRefused(&rig, task_id, third, &id, &.{ "Turn 01", "Turn 02", "Turn 03" });
    // MetaWork's own answer is shown once more among it: where that turn ends is
    // not known.
    const segments = rig.task(task_id).durable.foreign_segments.items;
    try std.testing.expectEqualDeep(shared_session.Segment{
        .after_run_id = third,
        .first_message = 2 * long_turns + 5,
        .last_message = 2 * long_turns + 7,
        .kind = .metacodes,
    }, segments[segments.len - 1]);
    // From here on all of it is known again, and what is said is edited as ever.
    _ = rig.host.control.deleteTaskInput(task_id, "edit-behind-others");
    try rig.say(task_id, "Turn 04");
    try std.testing.expectEqual(2 * long_turns + 10, rig.binding(task_id).?.own.?.count);
    try std.testing.expectEqual(policy.EditablePosition{ .position = 2 * long_turns + 9 }, policy.editablePosition(rig.task(task_id), rig.runOf(task_id, Rig.latestRun(rig.task(task_id)))));
}

test "an edit takes out nothing others were answered without asking, behind a turn no checkpoint has" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id, const id = try rig.createLong(arena);
    const second = Rig.latestRun(rig.task(task_id));
    const path = try std.fs.path.join(arena, &.{ try rig.sessionDirectory(arena, &id), "transcript.jsonl" });
    rig.close();
    const added = sayByItself(&rig, arena, &id);
    try rig.open();
    try added;
    _ = try rig.watch(task_id, news);
    try editRefused(&rig, task_id, second, &id, &.{ "Turn 01", "Turn 02" });
    // MetaWork's own answer is not among it: where that turn ends was confirmed.
    const segments = rig.task(task_id).durable.foreign_segments.items;
    try std.testing.expectEqualDeep(shared_session.Segment{
        .after_run_id = second,
        .first_message = 2 * long_turns + 4,
        .last_message = 2 * long_turns + 5,
        .kind = .metacodes,
    }, segments[segments.len - 1]);
    const text = try rig.dir.readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, text, "It ended.") != null and std.mem.indexOf(u8, text, "Noted.") != null);
}

test "an edit takes out nothing that cannot be known for MetaWork's own at the end of the conversation" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.say(task_id, "Turn 02");
    const second = Rig.latestRun(rig.task(task_id));
    // Nothing beside it says who wrote it.
    const path = try std.fs.path.join(arena, &.{ try rig.sessionDirectory(arena, &id), "transcript.jsonl" });
    rig.close();
    const added = rig.append(path, said_by_itself);
    try rig.open();
    try added;
    _ = try rig.watch(task_id, news);
    try editRefused(&rig, task_id, second, &id, &.{ "Turn 01", "Turn 02" });
    const text = try rig.dir.readFileAlloc(io, path, arena, .limited(1024 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, text, "It ended.") != null and std.mem.indexOf(u8, text, "Noted.") != null);
}

test "a message that was cut short can be edited where nobody went on" {
    // Since AgentCore 0.24.0-fork.2 saves a turn while it goes on, MetaWork takes
    // its own half of one for what others wrote, and gives the edit back. To run
    // again, as it is, once MetaWork knows a turn it was cut short in for its own.
    if (true) return error.SkipZigTest;
    for ([_]bool{ false, true }) |with_file| {
        errdefer std.debug.print("with a file: {}\n", .{with_file});
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        if (with_file) {
            rig.takes_files = true;
            try rig.restart();
        }
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        const cut = try rig.cutShort(task_id, "Turn 02", with_file);
        _ = try rig.watch(task_id, Rig.canSend);
        _ = try rig.edit(task_id, cut, "Turn 12");
        try rig.expectConversation(&id, &.{ "Turn 01", "Turn 12" });
        try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
    }
}

test "a Task's conversation is kept where the application says, whatever METASK_HOME names for the execution process" {
    // The program that sets it there is of these systems.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Somewhere else, and the directory the shared one is in.
    for ([_]?[]const u8{ "elsewhere", null }) |place| {
        errdefer std.debug.print("METASK_HOME is {s}\n", .{place orelse "the directory above"});
        var rig: Rig = undefined;
        try rig.initWith(true);
        defer rig.deinit();
        const named = if (place) |name| try std.fmt.allocPrint(arena, "METASK_HOME={s}/{s}", .{ rig.root, name }) else try std.fmt.allocPrint(arena, "METASK_HOME={s}", .{rig.root});
        const home = try std.fmt.allocPrint(arena, "HOME={s}", .{rig.home});
        rig.close();
        rig.started_by = .{ "/usr/bin/env", named, home, options.execution_path, "--with-runtime", "--canonical-core", "--large-messages" };
        try rig.open();
        const task_id = try rig.create();
        const id = rig.binding(task_id).?.session_id;
        try rig.say(task_id, "Turn 01");
        try rig.expectSaved(&.{&id});
        try rig.expectConversation(&id, &.{"Turn 01"});
        for ([_][]const u8{ "elsewhere", "sessions", "home/.metask" }) |unmade|
            try std.testing.expectError(error.FileNotFound, rig.dir.statFile(io, unmade, .{}));
    }
}

test "AgentCore says which directory MetaCodes keeps its sessions in" {
    var directories = try f.lifecycle.describeSessionDirectories(allocator);
    defer directories.deinit();
    // What it is configured to use, unless that one cannot be written.
    switch (directories.in_use) {
        .configured => |path| try std.testing.expectEqualStrings(directories.metacodes.found.path, path),
        .fell_back => {},
        .unknown => return error.NotTold,
    }
}

test "an unconfirmed first turn is not shown twice after archiving while its folder is away" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.waitsToRead();
    rig.readsNoneByItself();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;

    try rig.say(task_id, "Turn 01");
    try std.testing.expectEqual(.saved, rig.runOf(task_id, Rig.latestRun(rig.task(task_id))).shared_copy);
    try std.testing.expect(rig.binding(task_id).?.own == null);
    try std.testing.expect(rig.task(task_id).shared_tail != null);

    // Move the workspace away before the tail read completes, then archive and
    // restore while it is missing.
    // AgentCore finds the conversation without its folder too, so the reading
    // itself fails.
    stuck.last_says = .failed;
    defer stuck.last_says = .as_it_is;
    try rig.dir.rename("workspace", rig.dir, "away", io);
    try std.testing.expect(try rig.archive(task_id));
    try std.testing.expect(rig.binding(task_id).?.own == null);
    try rig.host.control.setTaskArchived(task_id, false);
    try rig.dir.rename("away", rig.dir, "workspace", io);
    stuck.last_says = .as_it_is;

    const shown = try rig.watch(task_id, Rig.canSend);
    try std.testing.expect(shown.content != null);
    try std.testing.expectEqual(2, shown.content.?.total);
    try std.testing.expectEqual(2, shown.content.?.begins);
    try std.testing.expectEqual(0, shown.loaded);
    try std.testing.expect(rig.binding(task_id).?.own != null);
    try std.testing.expect(rig.task(task_id).shared_unconfirmed == null);

    rig.readsAsUsual();
    try rig.say(task_id, "Turn 02");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
    try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
}

test "another application continuing after an unconfirmed first turn is shown without repeating the first turn" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.waitsToRead();
    rig.readsNoneByItself();

    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    const first_run = Rig.latestRun(rig.task(task_id));
    try rig.say(task_id, "ORIGINAL");
    const run_id = Rig.latestRun(rig.task(task_id));
    try std.testing.expect(run_id != first_run);
    try std.testing.expect(rig.binding(task_id).?.own == null);

    // AgentCore finds the conversation without its folder too, so the reading
    // itself fails.
    stuck.last_says = .failed;
    defer stuck.last_says = .as_it_is;
    try rig.dir.rename("workspace", rig.dir, "away", io);
    try std.testing.expect(try rig.archive(task_id));
    try std.testing.expect(rig.binding(task_id).?.own == null);
    try rig.host.control.setTaskArchived(task_id, false);
    try rig.dir.rename("away", rig.dir, "workspace", io);
    stuck.last_says = .as_it_is;

    var metacodes = try rig.startElsewhere();
    defer metacodes.deinit();
    try std.testing.expectEqual(wire.STATUS_OK, try metacodes.open(&id, .transcript, false));
    try metacodes.beginRun(1, "ELSEWHERE");
    try metacodes.endRun();
    try metacodes.close();
    try metacodes.finish();

    const shown = try rig.watch(task_id, Rig.canSend);
    try std.testing.expect(shown.content != null);
    try std.testing.expectEqual(4, shown.content.?.total);
    try std.testing.expectEqual(2, shown.content.?.begins);
    try std.testing.expectEqual(run_id, shown.content.?.after_run);
    try rig.expectText(task_id, shown.content.?.version, &.{"ELSEWHERE"}, &.{"ORIGINAL"});
}

test "after restarting MetaWork an unconfirmed first turn shows the answer once without hiding it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.waitsToRead();
    rig.readsNoneByItself();

    const task_id = try rig.create();
    const run_id = Rig.latestRun(rig.task(task_id));
    try rig.say(task_id, "ORIGINAL");
    const saved_run = Rig.latestRun(rig.task(task_id));
    try std.testing.expect(saved_run != run_id);
    try std.testing.expect(rig.binding(task_id).?.own == null);

    // AgentCore finds the conversation without its folder too, so the reading
    // itself fails.
    stuck.last_says = .failed;
    defer stuck.last_says = .as_it_is;
    try rig.dir.rename("workspace", rig.dir, "away", io);
    try std.testing.expect(try rig.archive(task_id));
    try std.testing.expect(rig.binding(task_id).?.own == null);
    try rig.host.control.setTaskArchived(task_id, false);
    try rig.dir.rename("away", rig.dir, "workspace", io);

    // Restart clears in-memory `shared_unconfirmed`, so the last writer is no
    // longer bound to the version read.
    try rig.restart();
    stuck.last_says = .as_it_is;
    try std.testing.expect(rig.task(task_id).shared_unconfirmed == null);
    try std.testing.expect(rig.binding(task_id).?.own == null);

    const shown = try rig.watch(task_id, Rig.canSend);
    try std.testing.expect(shown.content != null);
    try std.testing.expectEqual(2, shown.content.?.total);
    try std.testing.expectEqual(1, shown.content.?.begins);
    try std.testing.expectEqual(saved_run, shown.content.?.after_run);
}

test "a confirmed first turn is not duplicated after archiving while its folder is away" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.untilRead(task_id);
    try std.testing.expect(rig.binding(task_id).?.own != null);
    try rig.untilTitled(task_id);

    try rig.dir.rename("workspace", rig.dir, "away", io);
    try std.testing.expect(try rig.archive(task_id));
    try rig.host.control.setTaskArchived(task_id, false);
    try rig.dir.rename("away", rig.dir, "workspace", io);

    const shown = try rig.watch(task_id, Rig.canSend);
    try std.testing.expect(shown.content == null or shown.content.?.begins == shown.content.?.total);
    try std.testing.expectEqual(0, shown.loaded);

    try rig.say(task_id, "Turn 02");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
    try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
}

test "moving the folder away and back without archiving does not duplicate the turn" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    try rig.say(task_id, "Turn 01");
    try rig.untilRead(task_id);

    try rig.dir.rename("workspace", rig.dir, "away", io);
    try rig.dir.rename("away", rig.dir, "workspace", io);

    const shown = try rig.watch(task_id, struct {
        fn held(value: *const Shown) bool {
            return value.state == .idle and value.controls.send;
        }
    }.held);
    try std.testing.expect(shown.content == null or shown.content.?.begins == shown.content.?.total);
    try std.testing.expectEqual(0, shown.loaded);

    try rig.say(task_id, "Turn 02");
    try rig.expectConversation(&id, &.{ "Turn 01", "Turn 02" });
    try std.testing.expectEqual(0, rig.task(task_id).durable.foreign_segments.items.len);
}

test "an unconfirmed turn replaced with the same question before viewing is not hidden" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.waitsToRead();
    rig.readsNoneByItself();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const task_id = try rig.create();
    const id = rig.binding(task_id).?.session_id;
    const before = Rig.latestRun(rig.task(task_id));
    try rig.say(task_id, "ORIGINAL");
    const run_id = Rig.latestRun(rig.task(task_id));
    try std.testing.expect(run_id != before);
    try std.testing.expect(rig.binding(task_id).?.own == null);

    // AgentCore finds the conversation without its folder too, so the reading
    // itself fails.
    stuck.last_says = .failed;
    defer stuck.last_says = .as_it_is;
    try rig.dir.rename("workspace", rig.dir, "away", io);
    try std.testing.expect(try rig.archive(task_id));
    try rig.host.control.setTaskArchived(task_id, false);
    try rig.dir.rename("away", rig.dir, "workspace", io);
    stuck.last_says = .as_it_is;

    // Replace the assistant reply with a different answer while keeping the exact
    // same question so the file's content_id changes (otherwise the peer writes
    // the exact same bytes and answer as MetaWork).
    const transcript_path = try std.fs.path.join(arena, &.{ try rig.sessionDirectory(arena, &id), "transcript.jsonl" });
    const original_text = try rig.dir.readFileAlloc(io, transcript_path, arena, .limited(1024 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, original_text, "Answered.") != null);
    const rewritten = try std.mem.replaceOwned(u8, arena, original_text, "Answered.", "Replied.");
    try rig.dir.writeFile(io, .{ .sub_path = transcript_path, .data = rewritten });

    const shown = try rig.watch(task_id, Rig.canSend);
    try std.testing.expect(shown.content != null);
    try std.testing.expectEqual(2, shown.content.?.total);
    try std.testing.expectEqual(1, shown.content.?.begins);
    try std.testing.expectEqual(run_id, shown.content.?.after_run);
    try rig.expectText(task_id, shown.content.?.version, &.{"Replied."}, &.{"ORIGINAL"});
}
