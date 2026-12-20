// SPDX-License-Identifier: MIT
//! POSIX/Darwin compatibility layer providing the `std.os.linux` syscall surface on macOS.
//!
//! On Linux, `src/` imports `std.os.linux` directly (zero diff). On macOS (`aarch64-macos`),
//! `src/` imports this module under the same `linux` alias so the real `determinismo` explorer,
//! `serve`, `store` (DuckDB), `holders`, `cpus`, `runs`, `replays`, `checks`, and `core` compile
//! and run natively without shims or bridges.
const std = @import("std");
const c = std.c;

pub const fd_t = c.fd_t;
pub const pid_t = c.pid_t;
pub const uid_t = c.uid_t;
pub const mode_t = c.mode_t;
pub const off_t = c.off_t;
pub const socklen_t = c.socklen_t;
pub const timespec = c.timespec;
pub const timeval = c.timeval;
pub const pollfd = c.pollfd;
pub const sockaddr = c.sockaddr;
pub const msghdr = c.msghdr;
pub const msghdr_const = c.msghdr_const;
pub const iovec = c.iovec;
pub const iovec_const = c.iovec_const;
pub const sigset_t = c.sigset_t;
pub const Sigaction = c.Sigaction;
pub const E = c.E;
pub const O = c.O;
pub const SOCK = c.SOCK;
pub const AF = c.AF;
pub const SOL = c.SOL;
pub const SO = c.SO;
pub const SIG = c.SIG;
pub const SA = c.SA;
pub const POLL = c.POLL;
pub const PROT = packed struct(u32) {
    READ: bool = false,
    WRITE: bool = false,
    EXEC: bool = false,
    _pad: u29 = 0,
};
pub const MAP = c.MAP;
pub const MAP_TYPE = @FieldType(c.MAP, "TYPE");
pub const MADV = struct {
    pub const NORMAL: u32 = c.MADV.NORMAL;
    pub const RANDOM: u32 = c.MADV.RANDOM;
    pub const SEQUENTIAL: u32 = c.MADV.SEQUENTIAL;
    pub const WILLNEED: u32 = c.MADV.WILLNEED;
    pub const DONTNEED: u32 = c.MADV.DONTNEED;
    pub const FREE: u32 = c.MADV.FREE;
    pub const HUGEPAGE: u32 = 0xffff0001;
    pub const REMOVE: u32 = 0xffff0002;
    pub const DONTFORK: u32 = 0xffff0003;
};
pub const AT = struct {
    pub const FDCWD: fd_t = c.AT.FDCWD;
    pub const SYMLINK_NOFOLLOW: u32 = c.AT.SYMLINK_NOFOLLOW;
    pub const REMOVEDIR: u32 = c.AT.REMOVEDIR;
    pub const EMPTY_PATH: u32 = 0x1000;
};
pub const F = c.F;
pub const W = c.W;
pub const SEEK = c.SEEK;
pub const MSG = struct {
    pub const NOSIGNAL: u32 = 0;
    pub const DONTWAIT: u32 = c.MSG.DONTWAIT;
    pub const PEEK: u32 = c.MSG.PEEK;
    pub const CMSG_CLOEXEC: u32 = 0;
};
pub const SHUT = c.SHUT;
pub const CLOCK = c.CLOCK;
pub const ITIMER = enum(i32) {
    REAL = 0,
    VIRTUAL = 1,
    PROF = 2,
};

pub const S = c.S;
pub const F_OK: u32 = 0;
pub const X_OK: u32 = 1;
pub const W_OK: u32 = 2;
pub const R_OK: u32 = 4;

pub const MFD = struct {
    pub const CLOEXEC: u32 = 1;
};

pub const PR = enum(c_int) {
    SET_PDEATHSIG = 1,
    SET_NAME = 15,
    SET_CHILD_SUBREAPER = 36,
    _,
};

pub const itimerspec = extern struct {
    it_interval: timespec,
    it_value: timespec,
};

pub const itimerval = extern struct {
    it_interval: timeval,
    it_value: timeval,
};

pub const cpu_set_t = [16]usize;

pub const dirent64 = extern struct {
    ino: u64,
    off: i64,
    reclen: u16,
    type: u8,
    name: [1]u8,
};

pub const DT = struct {
    pub const UNKNOWN: u8 = 0;
    pub const FIFO: u8 = 1;
    pub const CHR: u8 = 2;
    pub const DIR: u8 = 4;
    pub const BLK: u8 = 6;
    pub const REG: u8 = 8;
    pub const LNK: u8 = 10;
    pub const SOCK: u8 = 12;
};

pub const StatxTimestamp = extern struct {
    sec: i64,
    nsec: u32,
    pad: i32 = 0,
};

pub const Statx = extern struct {
    mask: u32 = 0,
    blksize: u32 = 0,
    attributes: u64 = 0,
    nlink: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u16 = 0,
    pad0: u16 = 0,
    ino: u64 = 0,
    size: u64 = 0,
    blocks: u64 = 0,
    attributes_mask: u64 = 0,
    atime: StatxTimestamp = .{ .sec = 0, .nsec = 0 },
    btime: StatxTimestamp = .{ .sec = 0, .nsec = 0 },
    ctime: StatxTimestamp = .{ .sec = 0, .nsec = 0 },
    mtime: StatxTimestamp = .{ .sec = 0, .nsec = 0 },
    rdev_major: u32 = 0,
    rdev_minor: u32 = 0,
    dev_major: u32 = 0,
    dev_minor: u32 = 0,
    mnt_id: u64 = 0,
    dio_mem_align: u32 = 0,
    dio_offset_align: u32 = 0,
    spare3: [12]u64 = @splat(0),
};

pub const STATX = packed struct(u32) {
    TYPE: bool = false,
    MODE: bool = false,
    NLINK: bool = false,
    UID: bool = false,
    GID: bool = false,
    ATIME: bool = false,
    MTIME: bool = false,
    CTIME: bool = false,
    INO: bool = false,
    SIZE: bool = false,
    BLOCKS: bool = false,
    BTIME: bool = false,
    MNT_ID: bool = false,
    DIOALIGN: bool = false,
    MNT_ID_UNIQUE: bool = false,
    SUBVOL: bool = false,
    _pad: u16 = 0,

    pub const BASIC_STATS: u32 = 0x07ff;
};

pub const utsname = extern struct {
    sysname: [65]u8 = @splat(0),
    nodename: [65]u8 = @splat(0),
    release: [65]u8 = @splat(0),
    version: [65]u8 = @splat(0),
    machine: [65]u8 = @splat(0),
    domainname: [65]u8 = @splat(0),
};

pub const FUTEX = struct {
    pub const CMD = enum(u32) {
        WAIT = 0,
        WAKE = 1,
    };
    pub const Op = struct {
        cmd: CMD,
        private: bool = false,
    };
};

pub const LOCK = struct {
    pub const SH: u32 = 1;
    pub const EX: u32 = 2;
    pub const NB: u32 = 4;
    pub const UN: u32 = 8;
};

// External Darwin libc/system declarations
const sys = struct {
    extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;
    extern "c" fn _NSGetEnviron() *?[*:null]?[*:0]u8;
    extern "c" fn mkstemp(template: [*:0]u8) c_int;
    extern "c" fn __ulock_wait(operation: u32, addr: *const anyopaque, value: u64, timeout_us: u32) c_int;
    extern "c" fn __ulock_wake(operation: u32, addr: *const anyopaque, wake_value: u64) c_int;
    extern "c" fn setpriority(which: c_int, who: u32, prio: c_int) c_int;
    extern "c" fn setitimer(which: c_int, new_value: *const itimerval, old_value: ?*itimerval) c_int;
    extern "c" fn setsid() pid_t;
    extern "c" fn setpgid(pid: pid_t, pgid: pid_t) c_int;
    extern "c" fn getppid() pid_t;
    extern "c" fn getuid() uid_t;
    extern "c" fn getpid() pid_t;
    extern "c" fn pthread_threadid_np(thread: ?*anyopaque, thread_id: *u64) c_int;
    extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
    extern "c" fn flock(fd: c_int, operation: c_int) c_int;
    extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    extern "c" fn rmdir(path: [*:0]const u8) c_int;
    extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
    extern "c" fn readlinkat(dirfd: c_int, path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
    extern "c" fn fchmodat(dirfd: c_int, path: [*:0]const u8, mode: mode_t, flags: c_int) c_int;
    extern "c" fn linkat(olddirfd: c_int, oldpath: [*:0]const u8, newdirfd: c_int, newpath: [*:0]const u8, flags: c_int) c_int;
    extern "c" fn symlinkat(target: [*:0]const u8, newdirfd: c_int, linkpath: [*:0]const u8) c_int;
    extern "c" fn utimensat(dirfd: c_int, path: [*:0]const u8, times: ?*const [2]timespec, flags: c_int) c_int;
    extern "c" fn poll(fds: [*]pollfd, nfds: c.nfds_t, timeout: c_int) c_int;
    extern "c" fn nanosleep(req: *const timespec, rem: ?*timespec) c_int;
    extern "c" fn clock_gettime(clk_id: c.CLOCK, tp: *timespec) c_int;
    extern "c" fn wait4(pid: pid_t, status: ?*c_int, options: c_int, rusage: ?*anyopaque) pid_t;
    extern "c" fn kill(pid: pid_t, sig: c_int) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn socketpair(domain: c_int, sock_type: c_int, protocol: c_int, sv: *[2]c_int) c_int;
    extern "c" fn shutdown(sockfd: c_int, how: c_int) c_int;
    extern "c" fn sendto(sockfd: c_int, buf: *const anyopaque, len: usize, flags: c_int, dest_addr: ?*const sockaddr, addrlen: socklen_t) isize;
    extern "c" fn recvfrom(sockfd: c_int, buf: *anyopaque, len: usize, flags: c_int, src_addr: ?*sockaddr, addrlen: ?*socklen_t) isize;
    extern "c" fn sendmsg(sockfd: c_int, msg: *const msghdr_const, flags: c_int) isize;
    extern "c" fn recvmsg(sockfd: c_int, msg: *msghdr, flags: c_int) isize;
    extern "c" fn getsockname(sockfd: c_int, addr: *sockaddr, addrlen: *socklen_t) c_int;
    extern "c" fn setsockopt(sockfd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: socklen_t) c_int;
    extern "c" fn accept(sockfd: c_int, addr: ?*sockaddr, addrlen: ?*socklen_t) c_int;
    extern "c" fn bind(sockfd: c_int, addr: *const sockaddr, addrlen: socklen_t) c_int;
    extern "c" fn listen(sockfd: c_int, backlog: c_int) c_int;
    extern "c" fn connect(sockfd: c_int, addr: *const sockaddr, addrlen: socklen_t) c_int;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    extern "c" fn sysctlbyname(name: [*:0]const u8, oldp: ?*anyopaque, oldlenp: ?*usize, newp: ?*const anyopaque, newlen: usize) c_int;
    extern "c" fn statfs(path: [*:0]const u8, buf: *DarwinStatfs) c_int;
    extern "c" fn uname(buf: *DarwinUtsname) c_int;
    extern "c" fn fstat(fd: c_int, buf: *c.Stat) c_int;
    extern "c" fn fstatat(dirfd: c_int, path: [*:0]const u8, buf: *c.Stat, flags: c_int) c_int;
    extern "c" fn faccessat(dirfd: c_int, path: [*:0]const u8, mode: c_int, flags: c_int) c_int;
    extern "c" fn mkfifo(path: [*:0]const u8, mode: mode_t) c_int;
};

const DarwinUtsname = extern struct {
    sysname: [256]u8,
    nodename: [256]u8,
    release: [256]u8,
    version: [256]u8,
    machine: [256]u8,
};

const DarwinStatfs = extern struct {
    f_bsize: u32,
    f_iosize: i32,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_owner: u32,
    f_type: u32,
    f_flags: u32,
    f_fssubtype: u32,
    f_fstypename: [16]u8,
    f_mntonname: [1024]u8,
    f_mntfromname: [1024]u8,
    f_flags_ext: u32,
    f_reserved: [7]u32,
};

const LinuxStatfs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

inline fn errRet(e: E) usize {
    const signed: isize = -@as(isize, @intCast(@intFromEnum(e)));
    return @bitCast(signed);
}

inline fn ret(rc: anytype) usize {
    if (rc < 0) {
        const e: isize = -@as(isize, @intCast(c._errno().*));
        return @bitCast(e);
    }
    return @intCast(rc);
}

pub fn errno(rc: usize) E {
    const signed: isize = @bitCast(rc);
    if (signed < 0 and signed >= -4095) return @enumFromInt(@as(u16, @intCast(-signed)));
    return .SUCCESS;
}

fn selfExePath(buf: []u8) ?[]const u8 {
    var sz: u32 = @intCast(buf.len);
    if (sys._NSGetExecutablePath(buf.ptr, &sz) != 0) return null;
    const len = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..len];
}

fn isSelfExe(path: [*:0]const u8) bool {
    return std.mem.eql(u8, std.mem.span(path), "/proc/self/exe");
}

pub fn open(path: [*:0]const u8, flags: O, mode: mode_t) usize {
    if (isSelfExe(path)) {
        var exe_buf: [1024]u8 = undefined;
        if (selfExePath(&exe_buf)) |exe| {
            var z: [1025]u8 = undefined;
            @memcpy(z[0..exe.len], exe);
            z[exe.len] = 0;
            return ret(c.open(@ptrCast(&z), flags, @as(c_uint, mode)));
        }
        return errRet(.NOENT);
    }
    if (std.mem.eql(u8, std.mem.span(path), "/proc/self/environ")) {
        const mfd = memfd_create("proc-self-environ", MFD.CLOEXEC);
        if (errno(mfd) != .SUCCESS) return mfd;
        const fd: fd_t = @intCast(mfd);
        if (sys._NSGetEnviron().*) |envp| {
            var i: usize = 0;
            while (envp[i]) |entry| : (i += 1) {
                const s = std.mem.span(entry);
                _ = c.write(fd, s.ptr, s.len + 1);
            }
        }
        _ = c.lseek(fd, 0, SEEK.SET);
        return @intCast(fd);
    }
    return ret(c.open(path, flags, @as(c_uint, mode)));
}

pub fn openat(dirfd: fd_t, path: [*:0]const u8, flags: O, mode: mode_t) usize {
    return ret(c.openat(dirfd, path, flags, @as(c_uint, mode)));
}

pub fn close(fd: fd_t) usize {
    return ret(c.close(fd));
}

pub fn read(fd: fd_t, buf: [*]u8, count: usize) usize {
    return ret(c.read(fd, buf, count));
}

pub fn getrandom(buf: [*]u8, count: usize, flags: u32) usize {
    _ = flags;
    c.arc4random_buf(buf, count);
    return count;
}

pub fn write(fd: fd_t, buf: [*]const u8, count: usize) usize {
    return ret(c.write(fd, buf, count));
}

pub fn pread(fd: fd_t, buf: [*]u8, count: usize, offset: i64) usize {
    return ret(c.pread(fd, buf, count, offset));
}

pub fn pwrite(fd: fd_t, buf: [*]const u8, count: usize, offset: i64) usize {
    return ret(c.pwrite(fd, buf, count, offset));
}

pub fn writev(fd: fd_t, iov: [*]const iovec_const, iovcnt: usize) usize {
    return ret(c.writev(fd, iov, @intCast(iovcnt)));
}

pub fn lseek(fd: fd_t, offset: i64, whence: usize) usize {
    return ret(c.lseek(fd, offset, @intCast(whence)));
}

pub fn ftruncate(fd: fd_t, length: i64) usize {
    return ret(c.ftruncate(fd, length));
}

pub fn mmap(addr: ?[*]u8, len: usize, prot: PROT, flags: MAP, fd: fd_t, offset: i64) usize {
    const p = c.mmap(@ptrCast(@alignCast(addr)), len, @bitCast(@as(u32, @bitCast(prot))), flags, fd, offset);
    if (p == c.MAP_FAILED) return errRet(@enumFromInt(@as(u16, @intCast(c._errno().*))));
    return @intFromPtr(p);
}

pub fn munmap(addr: [*]const u8, len: usize) usize {
    return ret(c.munmap(@ptrCast(@constCast(@alignCast(addr))), len));
}

pub fn madvise(addr: [*]u8, len: usize, advice: u32) usize {
    if (advice == MADV.HUGEPAGE or advice == MADV.REMOVE or advice == MADV.DONTFORK) return 0;
    return ret(c.madvise(@ptrCast(@alignCast(addr)), len, @intCast(advice)));
}

pub fn dup(oldfd: fd_t) usize {
    return ret(c.dup(oldfd));
}

pub fn dup2(oldfd: fd_t, newfd: fd_t) usize {
    return ret(sys.dup2(oldfd, newfd));
}

pub fn pipe(fds: *[2]fd_t) usize {
    return ret(c.pipe(fds));
}

pub fn pipe2(fds: *[2]fd_t, flags: O) usize {
    const rc = c.pipe(fds);
    if (rc < 0) return ret(rc);
    if (flags.CLOEXEC) {
        _ = c.fcntl(fds[0], F.SETFD, @as(c_int, 1));
        _ = c.fcntl(fds[1], F.SETFD, @as(c_int, 1));
    }
    if (flags.NONBLOCK) {
        _ = c.fcntl(fds[0], F.SETFL, @as(c_int, @bitCast(O{ .NONBLOCK = true })));
        _ = c.fcntl(fds[1], F.SETFL, @as(c_int, @bitCast(O{ .NONBLOCK = true })));
    }
    return 0;
}

pub fn fcntl(fd: fd_t, cmd: i32, arg: usize) usize {
    return ret(c.fcntl(fd, cmd, arg));
}

pub fn flock(fd: fd_t, op: u32) usize {
    return ret(sys.flock(fd, @intCast(op)));
}

pub fn poll(fds: [*]pollfd, nfds: usize, timeout: i32) usize {
    return ret(sys.poll(fds, @intCast(nfds), timeout));
}

pub fn nanosleep(req: *const timespec, rem: ?*timespec) usize {
    return ret(sys.nanosleep(req, rem));
}

pub fn clock_gettime(clk_id: CLOCK, tp: *timespec) usize {
    return ret(sys.clock_gettime(clk_id, tp));
}

pub fn getpid() pid_t {
    return sys.getpid();
}

pub fn getppid() pid_t {
    return sys.getppid();
}

pub fn getuid() uid_t {
    return sys.getuid();
}

pub fn gettid() pid_t {
    var tid: u64 = 0;
    _ = sys.pthread_threadid_np(null, &tid);
    return @intCast(tid & 0x7fffffff);
}

pub fn fork() usize {
    return ret(c.fork());
}

pub fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) usize {
    if (isSelfExe(path)) {
        var exe_buf: [1024]u8 = undefined;
        if (selfExePath(&exe_buf)) |exe| {
            var z: [1025]u8 = undefined;
            @memcpy(z[0..exe.len], exe);
            z[exe.len] = 0;
            return ret(c.execve(@ptrCast(&z), argv, envp));
        }
        return errRet(.NOENT);
    }
    return ret(c.execve(path, argv, envp));
}

pub fn exit_group(status: i32) noreturn {
    sys._exit(status);
}

pub fn waitpid(pid: pid_t, status: anytype, flags: u32) usize {
    var st: c_int = 0;
    const is_null = @TypeOf(status) == @TypeOf(null);
    const has_ptr = if (is_null) false else if (@typeInfo(@TypeOf(status)) == .optional) status != null else true;
    const r = c.waitpid(pid, if (has_ptr) &st else null, @intCast(flags));
    if (!is_null) {
        if (@typeInfo(@TypeOf(status)) == .optional) {
            if (status) |sp| sp.* = @bitCast(st);
        } else {
            status.* = @bitCast(st);
        }
    }
    return ret(r);
}

pub fn wait4(pid: pid_t, status: anytype, flags: u32, rusage: ?*anyopaque) usize {
    var st: c_int = 0;
    const is_null = @TypeOf(status) == @TypeOf(null);
    const has_ptr = if (is_null) false else if (@typeInfo(@TypeOf(status)) == .optional) status != null else true;
    const r = sys.wait4(pid, if (has_ptr) &st else null, @intCast(flags), rusage);
    if (!is_null) {
        if (@typeInfo(@TypeOf(status)) == .optional) {
            if (status) |sp| sp.* = @bitCast(st);
        } else {
            status.* = @bitCast(st);
        }
    }
    return ret(r);
}

pub fn kill(pid: pid_t, sig: SIG) usize {
    return ret(sys.kill(pid, @intCast(@intFromEnum(sig))));
}

pub fn setsid() usize {
    return ret(sys.setsid());
}

pub fn setpgid(pid: pid_t, pgid: pid_t) usize {
    return ret(sys.setpgid(pid, pgid));
}

pub fn unlink(path: [*:0]const u8) usize {
    return ret(c.unlink(path));
}

pub fn unlinkat(dirfd: fd_t, path: [*:0]const u8, flags: u32) usize {
    return ret(c.unlinkat(dirfd, path, flags));
}

pub fn mkdir(path: [*:0]const u8, mode: mode_t) usize {
    return ret(c.mkdir(path, mode));
}

pub fn mkdirat(dirfd: fd_t, path: [*:0]const u8, mode: mode_t) usize {
    return ret(c.mkdirat(dirfd, path, mode));
}

pub fn rmdir(path: [*:0]const u8) usize {
    return ret(sys.rmdir(path));
}

pub fn rename(old: [*:0]const u8, new: [*:0]const u8) usize {
    return ret(c.rename(old, new));
}

pub fn renameat(olddirfd: fd_t, old: [*:0]const u8, newdirfd: fd_t, new: [*:0]const u8) usize {
    return ret(c.renameat(olddirfd, old, newdirfd, new));
}

pub fn access(path: [*:0]const u8, mode: u32) usize {
    return ret(sys.access(path, @intCast(mode)));
}

pub fn faccessat(dirfd: fd_t, path: [*:0]const u8, mode: u32, flags: u32) usize {
    return ret(sys.faccessat(dirfd, path, @intCast(mode), @intCast(flags)));
}

pub fn mknodat(_: fd_t, path: [*:0]const u8, mode: mode_t, _: u64) usize {
    return ret(sys.mkfifo(path, mode & 0o7777));
}

pub fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) usize {
    if (isSelfExe(path)) {
        var exe_buf: [1024]u8 = undefined;
        if (selfExePath(&exe_buf)) |exe| {
            const n = @min(exe.len, bufsiz);
            @memcpy(buf[0..n], exe[0..n]);
            return n;
        }
        return errRet(.NOENT);
    }
    return ret(sys.readlink(path, buf, bufsiz));
}

pub fn readlinkat(dirfd: fd_t, path: [*:0]const u8, buf: [*]u8, bufsiz: usize) usize {
    return ret(sys.readlinkat(dirfd, path, buf, bufsiz));
}

pub fn fchmodat(dirfd: fd_t, path: [*:0]const u8, mode: mode_t) usize {
    return ret(sys.fchmodat(dirfd, path, mode, 0));
}

pub fn linkat(olddirfd: fd_t, old: [*:0]const u8, newdirfd: fd_t, new: [*:0]const u8, flags: u32) usize {
    return ret(sys.linkat(olddirfd, old, newdirfd, new, @intCast(flags)));
}

pub fn symlinkat(target: [*:0]const u8, newdirfd: fd_t, linkpath: [*:0]const u8) usize {
    return ret(sys.symlinkat(target, newdirfd, linkpath));
}

pub fn utimensat(dirfd: fd_t, path: [*:0]const u8, times: ?*const [2]timespec, flags: u32) usize {
    return ret(sys.utimensat(dirfd, path, times, @intCast(flags)));
}

pub fn getcwd(buf: [*]u8, size: usize) usize {
    if (c.getcwd(buf, size) == null) return errRet(@enumFromInt(@as(u16, @intCast(c._errno().*))));
    return std.mem.indexOfScalar(u8, buf[0..size], 0) orelse size;
}

pub fn socket(domain: u32, sock_type: u32, protocol: u32) usize {
    const cloexec = (sock_type & 0o2000000) != 0;
    const nonblock = (sock_type & 0o4000) != 0;
    const base_type: c_uint = @intCast(sock_type & 0xff);
    const fd = c.socket(@intCast(domain), base_type, @intCast(protocol));
    if (fd < 0) return ret(fd);
    if (cloexec) _ = c.fcntl(fd, F.SETFD, @as(c_int, 1));
    if (nonblock) _ = c.fcntl(fd, F.SETFL, @as(c_int, @bitCast(O{ .NONBLOCK = true })));
    return @intCast(fd);
}

pub fn socketpair(domain: u32, sock_type: u32, protocol: u32, sv: *[2]fd_t) usize {
    const cloexec = (sock_type & 0o2000000) != 0;
    const nonblock = (sock_type & 0o4000) != 0;
    const base_type: c_int = @intCast(sock_type & 0xff);
    const rc = sys.socketpair(@intCast(domain), base_type, @intCast(protocol), sv);
    if (rc < 0) return ret(rc);
    if (cloexec) {
        _ = c.fcntl(sv[0], F.SETFD, @as(c_int, 1));
        _ = c.fcntl(sv[1], F.SETFD, @as(c_int, 1));
    }
    if (nonblock) {
        _ = c.fcntl(sv[0], F.SETFL, @as(c_int, @bitCast(O{ .NONBLOCK = true })));
        _ = c.fcntl(sv[1], F.SETFL, @as(c_int, @bitCast(O{ .NONBLOCK = true })));
    }
    return 0;
}

pub fn bind(sockfd: fd_t, addr: *const sockaddr, addrlen: socklen_t) usize {
    return ret(sys.bind(sockfd, addr, addrlen));
}

pub fn listen(sockfd: fd_t, backlog: u32) usize {
    return ret(sys.listen(sockfd, @intCast(backlog)));
}

pub fn connect(sockfd: fd_t, addr: *const sockaddr, addrlen: socklen_t) usize {
    return ret(sys.connect(sockfd, addr, addrlen));
}

pub fn accept(sockfd: fd_t, addr: ?*sockaddr, addrlen: ?*socklen_t) usize {
    return ret(sys.accept(sockfd, addr, addrlen));
}

pub fn accept4(sockfd: fd_t, addr: ?*sockaddr, addrlen: ?*socklen_t, flags: u32) usize {
    const fd = sys.accept(sockfd, addr, addrlen);
    if (fd < 0) return ret(fd);
    if ((flags & 0o2000000) != 0) _ = c.fcntl(fd, F.SETFD, @as(c_int, 1));
    if ((flags & 0o4000) != 0) _ = c.fcntl(fd, F.SETFL, @as(c_int, @bitCast(O{ .NONBLOCK = true })));
    return @intCast(fd);
}

pub fn shutdown(sockfd: fd_t, how: i32) usize {
    return ret(sys.shutdown(sockfd, how));
}

pub fn setsockopt(sockfd: fd_t, level: i32, optname: u32, optval: [*]const u8, optlen: socklen_t) usize {
    return ret(sys.setsockopt(sockfd, level, @intCast(optname), optval, optlen));
}

pub fn getsockname(sockfd: fd_t, addr: *sockaddr, addrlen: *socklen_t) usize {
    return ret(sys.getsockname(sockfd, addr, addrlen));
}

pub fn sendto(sockfd: fd_t, buf: [*]const u8, len: usize, flags: u32, addr: ?*const sockaddr, addrlen: socklen_t) usize {
    return ret(sys.sendto(sockfd, buf, len, @intCast(flags), addr, addrlen));
}

pub fn recvfrom(sockfd: fd_t, buf: [*]u8, len: usize, flags: u32, addr: ?*sockaddr, addrlen: ?*socklen_t) usize {
    return ret(sys.recvfrom(sockfd, buf, len, @intCast(flags), addr, addrlen));
}

pub fn sendmsg(sockfd: fd_t, msg: *const msghdr_const, flags: u32) usize {
    return ret(sys.sendmsg(sockfd, msg, @intCast(flags)));
}

pub fn recvmsg(sockfd: fd_t, msg: *msghdr, flags: u32) usize {
    return ret(sys.recvmsg(sockfd, msg, @intCast(flags)));
}

pub fn sigemptyset() sigset_t {
    return 0;
}

pub fn sigaction(sig: SIG, act: ?*const Sigaction, oldact: ?*Sigaction) usize {
    return ret(c.sigaction(sig, act, oldact));
}

pub fn setitimer(which: i32, new_value: *const itimerspec, old_value: ?*itimerspec) usize {
    const nv: itimerval = .{
        .it_interval = .{ .sec = new_value.it_interval.sec, .usec = @intCast(@divTrunc(new_value.it_interval.nsec, 1000)) },
        .it_value = .{ .sec = new_value.it_value.sec, .usec = @intCast(@divTrunc(new_value.it_value.nsec, 1000)) },
    };
    var ov: itimerval = undefined;
    const rc = sys.setitimer(which, &nv, if (old_value != null) &ov else null);
    if (rc >= 0) {
        if (old_value) |o| {
            o.* = .{
                .it_interval = .{ .sec = ov.it_interval.sec, .nsec = @as(isize, ov.it_interval.usec) * 1000 },
                .it_value = .{ .sec = ov.it_value.sec, .nsec = @as(isize, ov.it_value.usec) * 1000 },
            };
        }
    }
    return ret(rc);
}

pub fn memfd_create(_: [*:0]const u8, flags: u32) usize {
    var tmpl = "/tmp/det-memfd-XXXXXX".*;
    const fd = sys.mkstemp(@ptrCast(&tmpl));
    if (fd < 0) return ret(fd);
    _ = c.unlink(@ptrCast(&tmpl));
    if ((flags & MFD.CLOEXEC) != 0) _ = c.fcntl(fd, F.SETFD, @as(c_int, 1));
    return @intCast(fd);
}

pub fn statx(dirfd: fd_t, path: [*:0]const u8, flags: u32, _: STATX, out: *Statx) usize {
    var st: c.Stat = undefined;
    const rc = if ((flags & 0x1000) != 0 and path[0] == 0) // AT_EMPTY_PATH
        sys.fstat(dirfd, &st)
    else
        sys.fstatat(dirfd, path, &st, if ((flags & 0x100) != 0) AT.SYMLINK_NOFOLLOW else 0);
    if (rc < 0) return ret(rc);
    out.* = .{};
    out.mask = STATX.BASIC_STATS;
    out.blksize = @intCast(st.blksize);
    out.nlink = @intCast(st.nlink);
    out.uid = st.uid;
    out.gid = st.gid;
    out.mode = @intCast(st.mode);
    out.ino = st.ino;
    out.size = @intCast(st.size);
    out.blocks = @intCast(st.blocks);
    out.atime = .{ .sec = st.atimespec.sec, .nsec = @intCast(st.atimespec.nsec) };
    out.mtime = .{ .sec = st.mtimespec.sec, .nsec = @intCast(st.mtimespec.nsec) };
    out.ctime = .{ .sec = st.ctimespec.sec, .nsec = @intCast(st.ctimespec.nsec) };
    return 0;
}

pub fn getdents64(dirfd: fd_t, buf: [*]u8, count: usize) usize {
    // Emulate Linux getdents64 on a directory fd using Darwin fdopendir/readdir.
    // Callers loop until 0 is returned; keep a single-pass cursor via lseek(dirfd, 0, SEEK_CUR).
    const pos = c.lseek(dirfd, 0, SEEK.CUR);
    if (pos > 0) return 0; // Already drained in first call
    const dupfd = c.dup(dirfd);
    if (dupfd < 0) return ret(dupfd);
    const dp = c.fdopendir(dupfd) orelse {
        _ = c.close(dupfd);
        return errRet(.BADF);
    };
    defer _ = c.closedir(dp);

    var off: usize = 0;
    while (c.readdir(dp)) |ent| {
        const name_len: usize = ent.namlen;
        const reclen: usize = std.mem.alignForward(usize, @offsetOf(dirent64, "name") + name_len + 1, 8);
        if (off + reclen > count) break;
        const dst: *align(1) dirent64 = @ptrCast(buf + off);
        dst.ino = ent.ino;
        dst.off = @intCast(off + reclen);
        dst.reclen = @intCast(reclen);
        dst.type = ent.type;
        @memcpy(buf[off + @offsetOf(dirent64, "name") ..][0..name_len], ent.name[0..name_len]);
        buf[off + @offsetOf(dirent64, "name") + name_len] = 0;
        off += reclen;
    }
    if (off > 0) _ = c.lseek(dirfd, 1, SEEK.SET);
    return off;
}

pub fn futex_3arg(uaddr: *const u32, op: FUTEX.Op, val: u32) usize {
    const UL_COMPARE_AND_WAIT: u32 = 1;
    const ULF_WAKE_ALL: u32 = 0x00000100;
    switch (op.cmd) {
        .WAKE => {
            const flags: u32 = UL_COMPARE_AND_WAIT | (if (val > 1) ULF_WAKE_ALL else 0);
            _ = sys.__ulock_wake(flags, uaddr, 0);
            return val;
        },
        .WAIT => {
            const rc = sys.__ulock_wait(UL_COMPARE_AND_WAIT, uaddr, val, 0);
            return if (rc < 0) errRet(.AGAIN) else 0;
        },
    }
}

pub fn futex_4arg(uaddr: *const u32, op: FUTEX.Op, val: u32, timeout: ?*const timespec) usize {
    const UL_COMPARE_AND_WAIT: u32 = 1;
    if (op.cmd != .WAIT) return futex_3arg(uaddr, op, val);
    var us: u32 = 0;
    if (timeout) |ts| {
        const total_us: i64 = @as(i64, ts.sec) * 1_000_000 + @divTrunc(@as(i64, ts.nsec), 1000);
        us = if (total_us <= 0) 1 else @intCast(@min(total_us, std.math.maxInt(u32)));
    }
    const rc = sys.__ulock_wait(UL_COMPARE_AND_WAIT, uaddr, val, us);
    if (rc < 0) return errRet(@enumFromInt(@as(u16, @intCast(c._errno().*))));
    return 0;
}

pub fn prctl(_: usize, _: usize, _: usize, _: usize, _: usize) usize {
    return 0;
}

pub const IPPROTO = struct {
    pub const TCP: i32 = 6;
};

pub const TCP = struct {
    pub const KEEPIDLE: u32 = 0x10; // Darwin TCP_KEEPALIVE
    pub const KEEPINTVL: u32 = 0x101; // Darwin TCP_KEEPINTVL
    pub const KEEPCNT: u32 = 0x102; // Darwin TCP_KEEPCNT
};

pub fn sched_yield() usize {
    return ret(c.sched_yield());
}

pub fn sched_getaffinity(_: pid_t, _: usize, mask: *cpu_set_t) usize {
    mask.* = @splat(0);
    var ncpu: u32 = 4;
    var sz: usize = @sizeOf(u32);
    _ = sys.sysctlbyname("hw.ncpu", &ncpu, &sz, null, 0);
    const n = @min(@as(usize, ncpu), 64);
    for (0..n) |i| mask[0] |= (@as(usize, 1) << @intCast(i));
    return 0;
}

pub fn sched_setaffinity(_: pid_t, _: *const cpu_set_t) error{}!void {}

pub fn pidfd_open(_: pid_t, _: u32) usize {
    return errRet(.NOSYS);
}

pub fn uname(buf: *utsname) usize {
    var du: DarwinUtsname = undefined;
    const rc = sys.uname(&du);
    if (rc < 0) return ret(rc);
    buf.* = .{};
    @memcpy(buf.sysname[0..64], du.sysname[0..64]);
    @memcpy(buf.nodename[0..64], du.nodename[0..64]);
    @memcpy(buf.release[0..64], du.release[0..64]);
    @memcpy(buf.version[0..64], du.version[0..64]);
    @memcpy(buf.machine[0..64], du.machine[0..64]);
    return 0;
}

pub fn ioctl(fd: fd_t, request: u32, arg: usize) usize {
    return ret(sys.ioctl(fd, request, arg));
}

pub const SYS = enum(usize) {
    statfs,
    setpriority,
    sync_file_range,
    _,
};

pub fn syscall2(num: SYS, a1: usize, a2: usize) usize {
    switch (num) {
        .statfs => {
            const path: [*:0]const u8 = @ptrFromInt(a1);
            const out: *LinuxStatfs = @ptrFromInt(a2);
            var ds: DarwinStatfs = undefined;
            const rc = sys.statfs(path, &ds);
            if (rc < 0) return ret(rc);
            out.* = std.mem.zeroes(LinuxStatfs);
            out.f_bsize = ds.f_bsize;
            out.f_frsize = ds.f_bsize;
            out.f_blocks = ds.f_blocks;
            out.f_bfree = ds.f_bfree;
            out.f_bavail = ds.f_bavail;
            out.f_files = ds.f_files;
            out.f_ffree = ds.f_ffree;
            return 0;
        },
        else => return errRet(.NOSYS),
    }
}

pub fn syscall3(num: SYS, a1: usize, a2: usize, a3: usize) usize {
    switch (num) {
        .setpriority => return ret(sys.setpriority(@intCast(a1), @intCast(a2), @intCast(@as(isize, @bitCast(a3))))),
        else => return errRet(.NOSYS),
    }
}

pub fn syscall4(num: SYS, _: usize, _: usize, _: usize, _: usize) usize {
    switch (num) {
        .sync_file_range => return 0,
        else => return errRet(.NOSYS),
    }
}
