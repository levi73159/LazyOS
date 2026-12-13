const std = @import("std");
const root = @import("root");
const msr = root.arch.msr;
const arch = root.arch;
const heap = root.heap;
const io = arch.io;
const gdt = arch.descriptors.gdt;
const pit = root.pit;
const Process = @import("Process.zig");
const boot = root.boot;
const FS = root.fs.FileSystem;

const PAGE_SIZE = heap.PAGE_SIZE;

const STACK_SIZE = 64 * 1024; // or 4 pages

const log = std.log.scoped(._scheduler);

var paused: bool = false;

pub const TaskState = union(enum) {
    ready, // ready to run
    running, // currently running
    dead: u8, // task is dead (with return value will be deleated)
    zombied: ExitReason, // task is dead but not collected by parent (with exit value)
    waiting: WaitingState, // waiting for task with id
    wait_input, // TODO: make it where it will specify which TTY this is waiting for
    wait_io: struct {
        resource: *anyopaque,
        event: IOEvent,
    },
};

// Events describe what happened: readers wait for .write, writers for .read.
pub const IOEvent = enum { read, write };

pub const WaitType = enum(u8) {
    wake, // waits for task to be called
    exit, // waits for task to exit
};

pub const ExitReason = union(enum) {
    signal: u8, // exited due to signal
    exit: u8, // exited normally with exit code

    pub fn code(self: ExitReason) u8 {
        return switch (self) {
            .signal => |sig| sig,
            .exit => |c| c,
        };
    }
};

pub const WaitingState = struct {
    task_id: u32,
    wait_type: WaitType,
};

pub const Task = struct {
    // saved register state (provied by interrupt handler)
    registers: arch.registers.InterruptFrame,
    stack: []u8, // required to be free
    process: ?*Process = null,

    next: ?*Task,
    parent: ?u32 = null, // parent task id

    id: u32,
    state: TaskState,
    fs_base: u64 = 0,
    simd: arch.irq.SIMD_STATE align(16),
};

// will be stored on the heap
var current: ?*Task = null;
var task_list: ?*Task = null; // linked list
var first: bool = false;
var task_has_died: bool = false;

pub fn init() void {
    const allocator = heap.allocator();

    const task = allocator.create(Task) catch {
        log.err("Failed to allocate task", .{});
        return;
    };

    task.* = .{
        .next = null,
        .id = 1,
        .state = .running,
        .registers = undefined, // set in the first schedule
        .stack = &.{}, // not own by us
        .simd = comptime initialSimdState(),
    };

    task_list = task;
    current = task;

    idle_frame = arch.registers.InterruptFrame{
        .rip = @intFromPtr(&idleLoop),
        .rsp = @intFromPtr(&boot.kernel_stack) + boot.KERNEL_STACK_SIZE - 8,
        .cs = @backingInt(gdt.Segment.kernel_code),
        .ss = @backingInt(gdt.Segment.kernel_data),
        .ds = @backingInt(gdt.Segment.kernel_data),
        .rflags = 0x202, // IF=1 so interrupts still fire
    };

    arch.isr.register(0x81, schedule); // used for needing to rescedule
}

pub fn schedule(frame: *arch.registers.InterruptFrame, simd: arch.irq.SIMD_PTR) void {
    if (task_list == null) return; // no tasks

    paused = false;
    // try to free resources after every 10 ticks ()
    if (task_has_died and pit.ticks() % 10 == 0) {
        removeDeadTasks();
    }

    if (current) |task| {
        checkWaitingTasks(task);
        if (task.state == .dead or task.state == .zombied) {
            if (task.state == .dead) task_has_died = true;
            log.info("Task {d} has exited", .{task.id});
        } else {
            // blocked task — only save registers, don't touch state, otherwise make state ready
            task.registers = frame.*;
            task.simd = simd.*;
            task.fs_base = msr.read(0xC0000100);
            // if not blocked
            if (!(task.state == .wait_input or task.state == .waiting or task.state == .wait_io)) {
                task.state = .ready;
            }
        }
    }

    var next = if (current) |task| (task.next orelse task_list) else task_list;
    while (next.?.state != .ready) {
        next = next.?.next orelse task_list;

        if (next == current or (next == task_list and current == null)) {
            if (current == null or current.?.state != .ready) {
                log.debug("SWITCH->idle: rip={x} cs={x} ss={x} rsp={x} rflags={x}", .{
                    idle_frame.?.rip, idle_frame.?.cs, idle_frame.?.ss, idle_frame.?.rsp, idle_frame.?.rflags,
                });
                frame.* = idle_frame.?;
                simd.* = idle_simd_state;
                current = null; // no current tasks
                arch.paging.getKernelVmem().switchTo();
                return;
            }
            current.?.state = .running;
            return; // continue execution
        }
    }

    current = next;
    current.?.state = .running;
    frame.* = current.?.registers; // copy saved register state
    simd.* = current.?.simd;

    msr.write(0xC0000100, current.?.fs_base);
    if (current.?.process) |process| {
        const kstack_top = @intFromPtr(current.?.stack.ptr) + current.?.stack.len;
        gdt.tss.rsp0 = kstack_top;
        arch.syscall.kernel_rsp = kstack_top;

        process.vmem.switchTo();
    } else {
        arch.paging.getKernelVmem().switchTo();
    }
}

fn checkWaitingTasks(task: *Task) void {
    var current_node = task_list;
    while (current_node) |node| : (current_node = node.next) {
        if (node.state == .waiting) {
            if (node.state.waiting.task_id != task.id) continue;
            switch (node.state.waiting.wait_type) {
                .wake => {
                    if (task.state == .ready or task.state == .running) {
                        node.state = .ready;
                    }
                },
                .exit => {
                    if (task.state == .dead or task.state == .zombied) {
                        log.debug("Waking task {d} because task {d} exited", .{ node.id, task.id });
                        node.state = .ready;
                    }
                },
            }
        }
    }
}

fn removeDeadTasks() void {
    var current_node = task_list;
    if (current_node.?.state != .dead) {
        task_has_died = false;
    }

    // fixed used after free on comit
    while (current_node) |task| {
        current_node = task.next;
        if (current == task) continue; // do not remove current task even if it is dead
        if (task.state == .dead) {
            removeTask(task);
        }
    }
}

fn taskReturn() noreturn {
    asm volatile ("andq $-16, %%rsp");
    io.cli();
    current.?.state = .{ .dead = 0 };
    log.warn("Task {d} exited", .{current.?.id});
    io.sti();
    while (true) {
        asm volatile ("hlt");
    }
}

// add two ways of creating a task (adding task which adds a task and with a specify entry_point, usefull if you want a task that is a function and doesn't wanna spawn task at current position)
// 1. allocate 16KB stack from heap/page allocator and add a return address that will point to taskExit
// 2. set up initial InterruptFrame:
//    - RIP = function entry point
//    - CS  = 0x08
//    - RFLAGS = 0x202
//    - RSP = stack_base + stack_size  ← top of stack (grows down)
//    - SS  = 0x10
//    - all other registers = 0
// 3. place the InterruptFrame at the TOP of the stack
//    (so context pointer points into the task's own stack)
// 4. add task to linked list
// 5. set state = .ready
pub fn addTaskFunc(entry_point: anytype, args: anytype) u32 {
    const entry_info = @typeInfo(@TypeOf(entry_point));
    if (entry_info != .pointer) {
        @compileError("entry_point must be a function");
    }
    const entry_fn = if (entry_info == .@"fn") entry_info.@"fn" else @typeInfo(entry_info.pointer.child).@"fn";
    const args_info = @typeInfo(@TypeOf(args));
    if (args_info != .@"struct" or args_info.@"struct".is_tuple == false) {
        @compileError("args must be a tuple");
    }
    if (args_info.@"struct".field_names.len != entry_fn.param_types.len) {
        @compileError("Not enough arguments for entry_point, specify more arguments");
    }

    const allocator = heap.allocator();
    const stack = allocator.alignedAlloc(u8, .@"16", STACK_SIZE) catch {
        log.err("Failed to allocate stack", .{});
        return 0;
    };

    log.debug("stack: {x} - {x}", .{ @intFromPtr(stack.ptr), @intFromPtr(stack.ptr) + STACK_SIZE });

    const stack_top = @intFromPtr(stack.ptr) + STACK_SIZE;

    // leave 128 bytes of space before taskExit
    // so the function prologue doesn't overwrite it
    const rsp = stack_top - 48 - 8;
    return createTask(@intFromPtr(entry_point), rsp, stack, false, args);
}

/// Creates a task with a specific entry point and meta data, and appends it to the task list as ready
/// Args:
/// - *rip*: the start address of the task (what will be executed when the task is scheduled)
/// - *rsp*: the stack pointer of the task (what the stack pointer will be when the task is scheduled)
/// - *code*: the code data of the stack (to be freed when the task is removed)
/// - *stack*: the stack data of the stack (to be freed when the task is removed, stack is always mapped in HHDM while rsp can be mapped in any)
/// - *user*: whether the task is executed in user mode or kernel mode
/// - *args*: the arguments to be passed to the task (starting in rip ending in r9)
pub fn createTask(rip: u64, rsp: u64, stack: []u8, user: bool, args: anytype) u32 {
    const helper = struct {
        pub fn getArg(_args: anytype, comptime index: comptime_int) usize {
            const info = @typeInfo(@TypeOf(_args));
            if (info != .@"struct" or info.@"struct".is_tuple == false) {
                @compileError("_args must be a tuple");
            }
            if (index >= info.@"struct".field_names.len) {
                return 0;
            }
            const field_type = info.@"struct".field_types[index];
            const field_info = @typeInfo(field_type);
            switch (field_info) {
                .int => return _args[index],
                .pointer => return @intFromPtr(_args[index]),
                else => @compileError("Unsupported argument type: " ++ @typeName(field_type)),
            }
            return _args[index];
        }
    };

    log.debug("Adding task with entry_point: {x}", .{rip});

    // assumes stack is already aligned
    const cs: usize = if (user) @backingInt(gdt.Segment.user_code) else @backingInt(gdt.Segment.kernel_code);
    const ds: usize = if (user) @backingInt(gdt.Segment.user_data) else @backingInt(gdt.Segment.kernel_data);
    const frame = arch.registers.InterruptFrame{
        .cs = cs,
        .rflags = 0x202,
        .rsp = rsp,
        .rbp = 0,
        .ss = ds,
        .ds = ds,
        .rip = rip,

        // args
        .rdi = helper.getArg(args, 0),
        .rsi = helper.getArg(args, 1),
        .rdx = helper.getArg(args, 2),
        .rcx = helper.getArg(args, 3),
        .r8 = helper.getArg(args, 4),
        .r9 = helper.getArg(args, 5),

        .error_code = 0,
        .interrupt_number = 0,
        .r10 = 0,
        .r11 = 0,
        .r12 = 0,
        .r13 = 0,
        .r14 = 0,
        .r15 = 0,
        .rax = 0,
        .rbx = 0,
    };

    const allocator = heap.allocator();

    const task = allocator.create(Task) catch {
        log.err("Failed to allocate task", .{});
        return @bitCast(@as(i32, -1));
    };

    task.* = .{
        .state = .ready,
        .id = @bitCast(@as(i32, -1)), // id not set here, will be set in appendTask(task: *Task)
        .stack = stack,
        .registers = frame,
        .next = null,
        .simd = comptime initialSimdState(),
    };

    appendTask(task);
    return task.id;
}

pub fn spawnProcess(process: *Process) !u32 {
    const allocator = heap.allocator();

    const kstack = try allocator.alignedAlloc(u8, .@"16", STACK_SIZE);
    const kstack_top = @intFromPtr(kstack.ptr) + STACK_SIZE;

    const frame = arch.registers.InterruptFrame{
        .rip = process.entry,
        .rsp = process.stack_top,
        .rbp = 0,
        .cs = @backingInt(gdt.Segment.user_code),
        .ds = @backingInt(gdt.Segment.user_data),
        .ss = @backingInt(gdt.Segment.user_data),
        .rflags = 0x202,
    };

    const task = try allocator.create(Task);
    task.* = .{
        .state = .ready,
        .id = @bitCast(@as(i32, -1)), // id not set here, will be set in appendTask(task: *Task)
        .stack = kstack,
        .registers = frame,
        .next = null,
        .process = process,
        .fs_base = process.tcb_base,
        .simd = comptime initialSimdState(),
    };

    root.dev.tty0.fdInit(&process.fd_table);

    log.info("fs_base={x}", .{task.fs_base});
    appendTask(task);

    log.debug("Spawned process task {d} entry={x} ustack={x} kstack={x}", .{ task.id, process.entry, process.stack_top, kstack_top });

    return task.id;
}

// NOTE: Right now we only impl copy/fork for userland processes, not kernel tasks. This may be changed but rn it is not needed.
pub fn copyProcess(parent: *Task, sysframe: *const arch.registers.SyscallFrame, simd: arch.irq.SIMD_PTR) !u32 {
    if (parent.process == null) {
        log.err("Parent must have a process: task id: {d}", .{parent.id});
        return error.InvalidArgument;
    }

    const process = parent.process.?;

    const allocator = heap.allocator();

    const kstack = try allocator.alignedAlloc(u8, .@"16", STACK_SIZE);
    errdefer allocator.free(kstack);

    const child_process = try allocator.create(Process);
    errdefer allocator.destroy(child_process);

    var child_vmm = try process.vmem.copy();
    errdefer child_vmm.deinit();

    var child_anonymous_pages = std.ArrayList(Process.OwnedPage).empty;
    errdefer child_anonymous_pages.deinit(allocator);

    var child_regions = std.ArrayList(Process.MemoryRegion).empty;
    errdefer child_regions.deinit(allocator);
    for (process.owned_pages.items) |page| {
        var child_page = page; // Preserve EOF markers and requested permissions.
        child_page.phys = if (page.phys) |source_phys| blk: {
            if (child_vmm.getPhys(page.virt, true)) |phys| break :blk phys;
            // PROT_NONE file mappings still own data, although the page-table
            // copier skips their non-present leaf entries.
            try child_vmm.copied_frames.ensureUnusedCapacity(allocator, 1);
            const phys = try root.pmem.user().allocPage();
            child_vmm.copied_frames.appendAssumeCapacity(phys);
            const from: [*]const u8 = @ptrFromInt(arch.bootinfo.toVirtualHHDM(source_phys));
            const to: [*]u8 = @ptrFromInt(arch.bootinfo.toVirtualHHDM(phys));
            @memcpy(to[0..root.PAGE_SIZE], from[0..root.PAGE_SIZE]);
            child_vmm.mapPage(page.virt, phys, page.permissions);
            break :blk phys;
        } else null;

        try child_anonymous_pages.append(allocator, child_page);
    }

    for (child_vmm.copied_frames.items) |phys| {
        var anonymous_page = false;
        for (child_anonymous_pages.items) |page| {
            if (page.phys == phys) {
                anonymous_page = true;
                break;
            }
        }
        if (anonymous_page) continue;

        try child_regions.append(allocator, .{
            .phys = phys,
            .page_count = 1,
        });
    }

    // copy metadata
    var child_cwd = try FS.WorkingDirectory.open(allocator, process.cwd.fs, process.cwd.path);
    errdefer child_cwd.close(allocator);

    var regs = sysframe.toFrame();
    regs.rax = 0;

    var frame = arch.registers.InterruptFrame{
        .cs = @backingInt(gdt.Segment.user_code),
        .ss = @backingInt(gdt.Segment.user_data),
        .ds = @backingInt(gdt.Segment.user_data),
    };
    frame.setFrame(&regs);

    // Finish fallible allocations before transferring frames and retaining files.
    const child_task = try allocator.create(Task);
    errdefer allocator.destroy(child_task);

    child_vmm.copied_frames.clearRetainingCapacity();
    child_process.* = .{
        .entry = process.entry,
        .stack_top = process.stack_top,
        .cwd = child_cwd,
        .vmem = child_vmm,
        .owned_pages = child_anonymous_pages,
        .regions = child_regions,
        .tcb_base = process.tcb_base,
        .fd_table = process.fd_table.copy(),
        .pending_signals = 0,
        .sigstack = process.sigstack,
        .signal_actions = process.signal_actions,
        .tls_size = process.tls_size,
        .blocked_signals = process.blocked_signals,
        .mmap_current = process.mmap_current,
        .tls_base = process.tls_base,
        .brk_current = process.brk_current,
        .brk_base = process.brk_base,
    };

    child_task.* = .{
        .stack = kstack,
        .process = child_process,
        .parent = parent.id,
        .registers = frame,
        .simd = simd.*,
        .fs_base = msr.read(msr.MSR_FSBASE),
        .state = .ready,
        // set by appendTask
        .id = 0,
        .next = null,
    };

    const flags = io.disableInterrupts();
    appendTask(child_task);
    io.restoreFlags(flags);

    log.debug("Forked process task {d} entry={x} ustack={x} kstack={x}", .{ child_task.id, child_process.entry, child_process.stack_top, @intFromPtr(kstack.ptr) + STACK_SIZE });
    return child_task.id;
}

/// To be called only when exiting syscall or interrupt... (called by execve)
pub fn syscallExec(file: *FS.File, args: []const []const u8, envp: []const []const u8) !struct { arch.registers.Frame, arch.isr.SIMD_STATE } {
    const allocator = heap.allocator();

    const process = getCurrentProcess() orelse return error.ProcessNotFound;

    const data = try file.readAlloc(allocator);
    defer allocator.free(data);

    const new_process = try allocator.create(Process);
    errdefer allocator.destroy(new_process);
    // new_process.* = try Process.loadElf(data, allocator, args, envp, .{ .path = process.cwd.path, .fs = process.cwd.fs });
    new_process.* = try Process.loadElf(allocator, data, .{ .args = args, .env = envp, .cwd = .{ .path = process.cwd.path, .fs = process.cwd.fs }, .load_bias = 0 });
    errdefer new_process.deinit(allocator);

    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    const task = getCurrentTask();
    task.process = new_process;

    new_process.fd_table = process.fd_table;
    process.fd_table = .empty(); // clear the old fd_table so it doesn't get freed

    for (new_process.fd_table.table, 0..) |entry, fd| {
        if (entry) |f| {
            if (f.flags.close_on_exec) {
                new_process.fd_table.freeHandle(@intCast(fd));
            }
        }
    }

    new_process.pending_signals = process.pending_signals;
    new_process.blocked_signals = process.blocked_signals;
    for (process.signal_actions, 0..) |action, i| {
        if (action.handler == 1) { // perseve SIG_IGN
            new_process.signal_actions[i] = action;
        }
    }

    new_process.vmem.switchTo();

    task.fs_base = new_process.tcb_base;
    msr.write(msr.MSR_FSBASE, new_process.tcb_base);

    const frame = arch.registers.InterruptFrame{
        .cs = @backingInt(gdt.Segment.user_code),
        .ss = @backingInt(gdt.Segment.user_data),
        .ds = @backingInt(gdt.Segment.user_data),
        .rflags = 0x202, // IF=1 so interrupts still fire
        .rip = new_process.entry,
        .rsp = new_process.stack_top,
        .rbp = 0,
    };

    task.registers = frame;
    task.simd = comptime initialSimdState();

    process.deinit(allocator);
    allocator.destroy(process);

    return .{ frame.toFrame(), task.simd };
}

// replace current task with a new process
pub fn exec(args: []const []const u8, envp: []const []const u8) !noreturn {
    if (args.len == 0 or args[0].len == 0) {
        return error.InvalidArgument;
    }
    if (!FS.isInitialized()) {
        log.err("Cannot exec {s}: no root filesystem is mounted", .{args[0]});
        return error.FileSystemUnavailable;
    }
    const task = getCurrentTask();
    if (task.process != null) {
        log.err("Kernel tasks only!", .{});
        return error.Unsupported;
    }

    const allocator = heap.allocator();

    const process = allocator.create(Process) catch |err| {
        log.err("Failed to allocate process: {s}", .{@errorName(err)});
        return error.OutOfMemory;
    };
    errdefer allocator.destroy(process);

    {
        const file_path = args[0];
        const fs = root.fs.FileSystem.getGlobal();
        var file = fs.open(file_path) catch |err| {
            log.err("Failed to open file: {s}", .{@errorName(err)});
            return error.FileNotFound;
        };
        defer file.close();

        if (!file.handle.flags.executable) {
            log.err("File is not executable: {s}", .{file_path});
            return error.NotExecutable;
        }

        const data = file.readAlloc(allocator) catch |err| {
            log.err("Failed to read file: {s}", .{@errorName(err)});
            return error.FileReadError;
        };
        defer allocator.free(data);

        process.* = try Process.loadElf(allocator, data, .{ .args = args, .env = envp, .cwd = .{ .path = "/", .fs = &fs.inner }, .load_bias = 0 });
    }
    errdefer process.deinit(allocator);

    // guard since we are now changing the task, changing task then switching to another task may cause a race condition where the task is changed but the process is not yet changed, and the new task may be scheduled before the process is changed, causing a unexpected outcome
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    if (task.stack.len == 0) {
        const kernel_stack = allocator.alignedAlloc(u8, .@"16", STACK_SIZE) catch |err| {
            log.err("Failed to allocate kernel stack: {s}", .{@errorName(err)});
            return error.OutOfMemory;
        };

        task.stack = kernel_stack;
    }
    task.process = process;

    task.fs_base = process.tcb_base;
    msr.write(msr.MSR_FSBASE, process.tcb_base);
    const new_frame = arch.registers.Frame{
        .rflags = 0x202, // IF=1 so interrupts still fire
        .rip = process.entry,
        .rsp = process.stack_top,
        .rbp = 0,
    };
    const kstack_top = @intFromPtr(task.stack.ptr) + task.stack.len;
    gdt.tss.rsp0 = kstack_top;
    arch.syscall.kernel_rsp = kstack_top;

    root.dev.tty0.fdInit(&process.fd_table);
    root.dev.tty0.get().foreground_task = task.id;

    const new_simd = comptime initialSimdState();
    task.simd = new_simd;

    log.debug("Switching to process virtual mem", .{});
    process.vmem.switchTo(); // switch to the new process's virtual memory before entering user mode
    // IMPORTANT! make sure everything is freed before switching to new process since we replacing
    log.debug("Entering user mode", .{});
    arch.registers.enterUserMode(&new_frame, &task.simd);
}

/// NOTE: also sets id
fn appendTask(task: *Task) void {
    if (task_list) |list| {
        var current_node = list;
        while (current_node.next) |next| {
            current_node = next;
        }

        current_node.next = task;
        task.next = null;

        task.id = current_node.id + 1;
        log.debug("Adding task with id: {d}", .{task.id});
    } else {
        task_list = task;
        task.id = 1;
        task.next = null;
    }
}

fn getPrev(task: *Task) ?*Task {
    if (task == task_list) return null;
    var current_node = task_list;
    while (current_node) |node| {
        if (node.next == task) {
            return node;
        }
        current_node = node.next;
    }
    return null;
}

fn getTask(id: u32) ?*Task {
    var current_node = task_list;
    while (current_node) |node| {
        if (node.id == id) {
            return node;
        }
        current_node = node.next;
    }
    return null;
}

fn removeTask(task: *Task) void {
    const prev = getPrev(task) orelse {
        log.warn("Tried to remove first task", .{});
        return;
    };

    prev.next = task.next;
    const allocator = heap.allocator();
    // const
    // deallocate stack, task, etc..
    if (task.stack.len != 0) {
        allocator.free(task.stack);
    }

    if (task.process) |process| {
        process.deinit(allocator);
        allocator.destroy(process);
    }

    allocator.destroy(task);
}

pub fn killTask(id: u32) void {
    if (getTask(id)) |task| {
        task.state = .{ .dead = 137 }; // SIGKILL TODO: send actual signal to process if it has one
    }
}

pub fn currentTask() u32 {
    return if (current) |task| task.id else 0;
}

pub fn taskExit(reason: ExitReason) noreturn {
    io.cli();
    if (current.?.state != .dead and current.?.state != .zombied) {
        current.?.state = if (current.?.parent != null)
            .{ .zombied = reason }
        else
            .{ .dead = reason.code() };
    }

    asm volatile ("int $0x81" ::: .{ .memory = true });

    @panic("Exited task resumed");
}

pub fn reapChild(parent_id: u32, child_id: u32) error{ NoChild, ChildStillRunning }!ExitReason {
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    const child = getTask(child_id) orelse return error.NoChild;
    if (child.parent != parent_id) return error.NoChild;

    const reason = switch (child.state) {
        .zombied => |r| r,
        .dead => return error.NoChild, // child already reaped...
        else => return error.ChildStillRunning,
    };

    child.state = .{ .dead = reason.code() };
    task_has_died = true;

    return reason;
}

pub fn markExited(task: *Task, reason: ExitReason) void {
    task.state = if (task.parent != null)
        .{ .zombied = reason }
    else
        .{ .dead = reason.code() };
}

pub fn waitForTaskToExit(id: u32) u64 {
    const saved_flags = io.disableInterrupts();
    defer io.restoreFlags(saved_flags);

    const old_foreground = root.dev.tty0.get().foreground_task;
    root.dev.tty0.get().foreground_task = id;
    defer root.dev.tty0.get().foreground_task = old_foreground;

    // Check the exit state and register the waiter with interrupts disabled.
    while (true) {
        if (getTask(id)) |task| {
            switch (task.state) {
                .dead => |exitval| return exitval,
                .zombied => |reason| return reason.code(),
                else => {},
            }
        } else {
            return 0;
        }

        if (current) |task| {
            task.state = .{ .waiting = .{
                .task_id = id,
                .wait_type = .exit,
            } };
        }

        // Sleep atomically, then protect the next state check after waking.
        asm volatile ("sti; hlt; cli" ::: .{ .memory = true });
    }
}

pub fn waitForTaskToWake(id: u32) void {
    if (current) |task| {
        task.state = .{ .waiting = .{
            .wait_type = .wake,
            .task_id = id,
        } };
    }
    while (true) {
        io.sti();
        asm volatile ("hlt");
        if (getTask(id)) |task| {
            if (task.state == .ready or task.state == .running) break;
        }
    }
}

// wait for task to wake
pub fn wakeTask(id: u32) void {
    if (getTask(id)) |task| {
        switch (task.state) {
            .waiting => task.state = .ready,
            .dead, .zombied => {}, // exited tasks cannot be woken
            else => {}, // already ready or running
        }
    }
}

/// Assumes task is running
pub fn getCurrentTask() *Task {
    return current.?;
}

pub fn getCurrentProcess() ?*Process {
    return if (current) |task| task.process else null;
}

pub fn getProcess(id: u32) ?*Process {
    if (getTask(id)) |task| {
        return task.process;
    }
    return null;
}

pub fn wakeInputWaiters() void {
    var current_node = task_list;
    while (current_node) |node| : (current_node = node.next) {
        if (node.state == .wait_input) {
            node.state = .ready;
        }
    }
}

pub fn waitInput() void {
    if (current) |task| {
        task.state = .wait_input;
    }
    asm volatile ("sti; hlt" ::: .{ .memory = true });
}

/// Caller must disable interrupts before checking the resource condition.
/// Returns with interrupts still disabled; recheck the condition after waking.
pub fn waitIO(resource: *anyopaque, event: IOEvent) void {
    getCurrentTask().state = .{ .wait_io = .{
        .resource = resource,
        .event = event,
    } };
    asm volatile ("int $0x81" ::: .{ .memory = true });
}

pub fn wakeIO(resource: *anyopaque, event: IOEvent) void {
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    var node = task_list;
    while (node) |task| : (node = task.next) {
        switch (task.state) {
            .wait_io => |wait| {
                if (wait.resource == resource and wait.event == event)
                    task.state = .ready;
            },
            else => {},
        }
    }
}

// set up once at init
var idle_frame: ?arch.registers.InterruptFrame = null;

fn initialSimdState() [512]u8 {
    var state: [512]u8 = @splat(0);

    // x87 control word = 0x037f.
    state[0] = 0x7f;
    state[1] = 0x03;

    // MXCSR = 0x00001f80.
    state[24] = 0x80;
    state[25] = 0x1f;

    return state;
}

var idle_simd_state: [512]u8 align(16) = initialSimdState();

fn idleLoop() callconv(.c) noreturn {
    while (true) {
        asm volatile ("sti; hlt");
    }
}

pub fn getVmem() *arch.VirtualSpace {
    return if (getCurrentProcess()) |proc| &proc.vmem else arch.paging.getKernelVmem();
}

/// 0 for current task, asserts that a process is running, return false for failed to queue, can be due to task not found or blocked
pub fn queueSignal(id: u32, sig: u8) bool {
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    if (sig == 0 or sig > 64) return false;
    const task = if (id == 0) getCurrentTask() else getTask(id) orelse return false;
    if (task.state == .dead or task.state == .zombied) return false;
    const process = task.process orelse return false;

    if (process.signal_actions[sig - 1].handler == 1)
        return true; // ignored: don't queue or wake

    if (!process.queueSignal(sig)) return false;

    const is_blocked = (@as(u64, 1) << @as(u6, @intCast(sig - 1)) & process.blocked_signals) != 0;
    if (is_blocked) {
        return true;
    }

    // wake process
    switch (task.state) {
        .wait_input, .wait_io => task.state = .ready,
        else => {}, // no other interruptable sleeps/waits
    }

    return true;
}
