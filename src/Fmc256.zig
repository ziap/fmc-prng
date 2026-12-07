const Fmc256 = @This();

const MUL = 0xfff50ea19bd7a2c5;
const MOD = (MUL << 192) - 1;
const endian = @import("builtin").target.cpu.arch.endian();

state: [4]u64,

/// Split a 256-bit integer into four 64-bit little-endian limbs.
inline fn toParts(n: u256) [4]u64 {
  return .{
    @truncate(n),
    @truncate(n >> 64),
    @truncate(n >> 128),
    @intCast(n >> 192),
  };
}

const Hasher = struct {
  state: [4]u64,

  inline fn write(self: *Hasher, chunk: u64) void {
    const m = @as(u128, self.state[0]) * MUL + self.state[3] + chunk;
    const lo: u64 = @truncate(m);
    self.state[0] = self.state[1] ^ lo;
    self.state[1] = self.state[2] ^ lo;
    self.state[2] = lo;
    self.state[3] = @intCast(m >> 64);
  }

  inline fn writeMul(self: *Hasher, x: *const [2]u64, m0: u64, m1: u64) void {
    const xy = @as(u128, x[0] ^ m0) * @as(u128, x[1] ^ m1);

    const m = (@as(u128, self.state[0]) * MUL + self.state[3]) +% xy;
    const lo: u64 = @truncate(m);
    self.state[0] = self.state[1] ^ lo;
    self.state[1] = self.state[2] ^ lo;
    self.state[2] = lo;
    self.state[3] = @intCast(m >> 64);
  }

  inline fn writeBytes(self: *Hasher, data: []const u8) void {
    const m0 = self.state[0] ^ @as(u64, @intCast(data.len));
    const m1 = self.state[1] ^ @as(u64, @intCast(data.len));

    self.state[0] = m0;
    self.state[1] = m1;

    const step2 = @sizeOf(u64) * 2;
    var idx: usize = 0;

    while (idx + step2 <= data.len) : (idx += step2) {
      var chunk: [2]u64 = undefined;
      const chunk_ptr: *[step2]u8 = @ptrCast(&chunk);
      @memcpy(chunk_ptr, data[idx..idx + step2]);

      if (comptime endian != .little) {
        for (&chunk) |*limb| {
          limb.* = @byteSwap(limb.*);
        }
      }

      self.writeMul(&chunk, m0, m1);
    }

    if (idx < data.len or data.len == 0) {
      var chunk: [2]u64 = @splat(0);

      const step1 = @sizeOf(u64);
      if (idx + step1 <= data.len) {
        const chunk_ptr: *[step1]u8 = @ptrCast(&chunk[0]);
        @memcpy(chunk_ptr, data[idx..idx + step1]);

        if (comptime endian != .little) {
          chunk[0] = @byteSwap(chunk[0]);
        }

        idx += step1;
      }

      duff: switch (data.len - idx) {
        inline 1...(step1 - 1) => |x| {
          const nx = comptime x - 1;
          const shift = comptime (8 * nx);
          chunk[1] |= @as(u64, data[idx + nx]) << shift;
          continue :duff nx;
        },
        inline 0 => {},
        else => unreachable,
      }

      self.writeMul(&chunk, m0, m1);
    }
  }

  inline fn finalize(self: *Hasher, rounds: comptime_int) *const [4]u64 {
    comptime var rc: u64 = MUL;

    inline for (0..rounds) |_| {
      comptime rc *%= MUL;
      self.write(comptime rc);
    }

    return &self.state;
  }
};

fn fromHasher(hasher: *Hasher) Fmc256 {
  const state = hasher.finalize(6);

  const v = @as(u256, state[0])
    | @as(u256, state[1]) << 64
    | @as(u256, state[2]) << 128
    | @as(u256, state[3]) << 192;

  return if (v == MOD) .{
    .state = .{ 1, 0, 0, 0 },
  } else .{
    .state = state.*,
  };
}

/// Constructs an RNG from a 256-bit seed
pub fn fromSeed(seed: *const [4]u64) Fmc256 {
  var hasher: Hasher = .{ .state = seed.* };
  return fromHasher(&hasher);
}

/// Construct an RNG from an arbitrary length entropy sequence
pub fn fromBytes(data: []const u8) Fmc256 {
  var hasher: Hasher = .{ .state = Jump.default.data };
  hasher.writeBytes(data);
  return fromHasher(&hasher);
}

/// Generate the next 64-bit output from the generator and advance state by one
pub inline fn next(self: *Fmc256) u64 {
  const result = self.state[2] ^ self.state[3];
  const m = @as(u128, self.state[0]) * MUL + self.state[3];
  self.state[0] = self.state[1];
  self.state[1] = self.state[2];
  self.state[2] = @truncate(m);
  self.state[3] = @intCast(m >> 64);
  return result;
}

pub fn hash128(data: []const u8, key: [2]u64) [2]u64 {
  var hasher: Hasher = .{
    .state = .{
      Jump.default.data[0] ^ key[0],
      Jump.default.data[1] ^ key[1],
      Jump.default.data[2],
      Jump.default.data[3],
    },
  };

  hasher.writeBytes(data);
  var rng: Fmc256 = .{ .state = hasher.finalize(2).* };
  return .{ rng.next(), rng.next() };
}

pub const Jump = struct {
  /// The algorithm's implicit modulus: MUL * 2^192 - 1
  data: [4]u64,

  /// Montogomery style multiply-reduce routine, computes x*y*R^-1, R=2^320
  fn multiply(x: *const [4]u64, y: *const [4]u64) [4]u64 {
    var state: [4]u64 = @splat(0);

    inline for (y) |limb| {
      var ls: [4]u64 = undefined;
      var hs: [4]u64 = undefined;

      inline for (&ls, &hs, x) |*l, *h, s| {
        const m = @as(u128, s) * limb;
        l.* = @truncate(m);
        h.* = @intCast(m >> 64);
      }

      var as: [4]u128 = undefined;
      inline for (&as, &hs, state) |*a, h, s| {
        a.* = @as(u128, s) + h;
      }

      as[0] += ls[1];
      as[1] += ls[2] + (as[0] >> 64);
      as[2] += ls[3] + (as[1] >> 64) + @as(u128, ls[0]) * MUL;
      as[3] += as[2] >> 64;

      const m = @as(u128, MUL) * @as(u64, @truncate(as[0])) + as[3];
      state[0] = @truncate(as[1]);
      state[1] = @truncate(as[2]);
      state[2] = @truncate(m);
      state[3] = @intCast(m >> 64);
    }

    return state;
  }

  /// Compute the jump multiplier multiplied by R that corresponds to advancing
  /// the generator by 'n' steps in O(log n)
  pub fn steps(n: u256) Jump {
    const r = (1 << 320) % MOD;
    const m = MUL << 128;

    if (@inComptime()) {
      // Use explicit mod, so only initialize with R instead of 1
      var a: u256 = r;
      var b: u256 = m;

      var t = n;
      while (t > 0) : (t >>= 1) {
        if (t & 1 != 0) a = @intCast(@as(u512, a) * b % MOD);
        b = @intCast(@as(u512, b) * b % MOD);
      }

      return .{ .data = toParts(a) };
    }

    // Use the multiply-reduction routine, so both the identity and base needs
    // to be multiplied by R
    var a = comptime toParts(r);
    var b = comptime toParts(m * r % MOD);

    var t = n;
    while (t > 0) : (t >>= 1) {
      if (t & 1 != 0) a = multiply(&a, &b);
      b = multiply(&b, &b);
    }

    return .{ .data = a };
  }

  /// The default step size for generating multiple uncorrelated generators
  /// Equals "golden ratio" - 1 when multiplied by the period of the generator
  /// Repeatedly jumping produces a low-discrepancy sequence of generators
  pub const default = default: {
    const a = (MOD - 1) / 2;
    const aa = a * a;

    var x = a / 2;
    var dec = false;

    // Newton's method iterations
    while (true) {
      const nx = (aa + x * x) / (a + x + x);
      if (x == nx or (dec and nx > x)) break;

      dec = nx < x;
      x = nx;
    }

    break :default steps(x);
  };
};

/// Advance the generator by the specified `Jump` multiplier
pub inline fn jump(self: *Fmc256, n: Jump) void {
  self.state = Jump.multiply(&self.state, &n.data);
}

/// Fill a buffer with values randomly generated from the generator
pub fn fill(self: *Fmc256, buffer: []u8) void {
  var idx: usize = 0;
  const step1 = @sizeOf(u64);
  const step3 = 3 * step1;

  while (idx + step3 <= buffer.len) : (idx += step3) {
    var chunk: [3]u64 = undefined;
    var carry = self.state[3];
    inline for (0..3, &chunk, self.state[0..3]) |i, *item, *limb| {
      item.* = self.state[comptime (i + 2) % 3] ^ carry;
      const m = @as(u128, limb.*) * MUL + carry;
      limb.* = @truncate(m);
      carry = @intCast(m >> 64);
    }
    self.state[3] = carry;

    if (comptime endian != .little) {
      for (&chunk) |*item| {
        item.* = @byteSwap(item.*);
      }
    }
    const chunk_ptr: *const [step3]u8 = @ptrCast(&chunk);
    @memcpy(buffer[idx..idx + step3], chunk_ptr);
  }

  duff: switch ((buffer.len - idx) / step1) {
    inline 1...2 => |x| {
      const n = self.next();
      const chunk = if (comptime endian == .little) n else @byteSwap(n);
      const chunk_ptr: *const [step1]u8 = @ptrCast(&chunk);
      @memcpy(buffer[idx..idx + step1], chunk_ptr);
      idx += step1;
      continue :duff comptime x - 1;
    },
    inline 0 => {},
    else => unreachable,
  }

  if (idx < buffer.len) {
    const n = self.next();
    duff: switch (buffer.len - idx) {
      inline 1...(step1 - 1) => |x| {
        const nx = comptime x - 1;
        buffer[idx + nx] = @truncate(n >> comptime (8 * nx));
        continue :duff nx;
      },
      inline 0 => {},
      else => unreachable,
    }
  }
}
