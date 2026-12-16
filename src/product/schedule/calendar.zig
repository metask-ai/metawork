//! Pure calendar recurrence against one pinned IANA data set on every target.
const tempora = @import("tempora");
const data = @import("schedule_timezones");

pub const Zone = data.Zone;
pub const Frequency = enum { hourly, daily, weekly, monthly, yearly };
const Direction = enum { forward, backward };
pub const max_timestamp: u64 = 253_402_300_799; // End of Gregorian year 9999.

pub const Rule = struct {
    start_at_unix_seconds: u64,
    timezone: Zone,
    frequency: Frequency,
    // Zero preserves the single anchor date of existing persisted rules.
    days: u32 = 0,

    pub fn selectedDays(self: Rule) u32 {
        if (self.days != 0) return self.days;
        return dayBit(self.frequency, localWall(self.timezone, self.start_at_unix_seconds));
    }

    pub fn withDays(self: Rule, days: []const u8) error{InvalidSchedule}!Rule {
        var result = self;
        result.days = try dayMask(self.frequency, days);
        try result.validate();
        return result;
    }

    fn anchorSelected(self: Rule) bool {
        if (self.frequency != .weekly and self.frequency != .monthly) return true;
        var anchor = self;
        anchor.days = 0;
        return self.selectedDays() & anchor.selectedDays() != 0;
    }

    pub fn validate(self: Rule) error{InvalidSchedule}!void {
        if (self.start_at_unix_seconds == 0 or self.start_at_unix_seconds > max_timestamp)
            return error.InvalidSchedule;
        const allowed: u32 = switch (self.frequency) {
            .weekly => 0x7f,
            .monthly => 0x7fffffff,
            else => 0,
        };
        if (self.days & ~allowed != 0) return error.InvalidSchedule;
    }

    pub fn firstAtOrAfter(self: Rule, query: u64) error{InvalidSchedule}!?u64 {
        try self.validate();
        if (query > max_timestamp) return null;
        if (query <= self.start_at_unix_seconds and self.anchorSelected()) return self.start_at_unix_seconds;
        return self.aligned(@max(query, self.start_at_unix_seconds), .forward);
    }

    pub fn lastAtOrBefore(self: Rule, query: u64) error{InvalidSchedule}!?u64 {
        try self.validate();
        if (query < self.start_at_unix_seconds) return null;
        return (try self.aligned(@min(query, max_timestamp), .backward)) orelse
            if (self.anchorSelected()) self.start_at_unix_seconds else null;
    }

    pub fn missedPoints(self: Rule, first_due: u64, latest: u64) ?u64 {
        const period: u64 = switch (self.frequency) {
            .hourly => 3600,
            .daily => 86400,
            .weekly => 7 * 86400,
            .monthly, .yearly => 0,
        };
        const per_period: u64 = if (self.frequency == .weekly) @popCount(self.selectedDays()) else 1;
        var count: u64 = 0;
        var point = first_due;
        while (point < latest) {
            // On a constant-offset stretch whole grid periods can be counted
            // together. Cross the transition itself with the usual fold/gap
            // resolver. The anchor can be the later instant in a fold.
            if (period != 0 and point != self.start_at_unix_seconds and latest - point >= period) {
                const span = offsetSpan(self.timezone, @intCast(point));
                const last: u64 = if (span.end) |end| @min(latest, @as(u64, @intCast(end - 1))) else latest;
                const periods = (last - point) / period;
                if (periods != 0) {
                    point += periods * period;
                    count += periods * per_period;
                    continue;
                }
            }
            point = (self.firstAtOrAfter(point + 1) catch return null) orelse return null;
            count += 1;
        }
        return count;
    }

    fn aligned(self: Rule, query: u64, direction: Direction) error{InvalidSchedule}!?u64 {
        if (query > max_timestamp) return error.InvalidSchedule;
        const start: i64 = @intCast(self.start_at_unix_seconds);
        const current: i64 = @intCast(query);
        const anchor = localWall(self.timezone, self.start_at_unix_seconds);
        const zone = data.entries[@intFromEnum(self.timezone)];
        var minimum: i64 = zone.initial_offset;
        var maximum = minimum;
        for (zone.offsets) |offset| {
            minimum = @min(minimum, offset);
            maximum = @max(maximum, offset);
        }
        // UTC order differs from wall order inside a fold. Start outside
        // every possible offset so a previously elapsed wall point is not
        // missed when the clock has moved back before its local time.
        const local_bound = current + if (direction == .forward) minimum else maximum;
        if (self.frequency == .monthly or self.frequency == .yearly)
            return self.alignedMonths(anchor, current, local_bound, direction);
        const period: i64 = switch (self.frequency) {
            .hourly => 3600,
            .daily => 86400,
            .weekly => 86400,
            .monthly, .yearly => unreachable,
        };
        var wall = anchor + @divFloor(local_bound - anchor, period) * period;
        // Cover both the conservative starting bound and the largest possible
        // wall-time gap, plus the adjacent grid points. This includes full-day
        // date-line changes as well as sub-period DST gaps.
        const attempts: usize = @intCast(@divFloor(2 * (maximum - minimum) + period - 1, period) + if (self.frequency == .weekly) @as(i64, 10) else @as(i64, 3));
        for (0..attempts) |_| {
            if (direction == .forward and wall - maximum > max_timestamp) return null;
            if (direction == .backward and wall < anchor) return null;
            const selected = self.frequency != .weekly or
                self.selectedDays() & dayBit(.weekly, wall) != 0;
            if (selected) {
                if (resolveWall(self.timezone, wall)) |instant| {
                    if (instant >= start and instant <= max_timestamp and
                        ((direction == .forward and instant >= current) or
                            (direction == .backward and instant <= current))) return @intCast(instant);
                }
            }
            wall += if (direction == .forward) period else -period;
        }
        return error.InvalidSchedule;
    }

    fn alignedMonths(self: Rule, anchor: i64, current: i64, local_bound: i64, direction: Direction) ?u64 {
        const anchor_date = wallDate(anchor).ymd();
        const bound_date = wallDate(local_bound).ymd();
        const anchor_month = anchor_date.year.as_number() * 12 + anchor_date.month.as_number() - 1;
        const bound_month = bound_date.year.as_number() * 12 + bound_date.month.as_number() - 1;
        const step: i32 = if (self.frequency == .monthly) 1 else 12;
        var index = anchor_month + @divFloor(bound_month - anchor_month, step) * step;
        while (index <= 10000 * 12 + 11) : (index += if (direction == .forward) step else -step) {
            if (index < anchor_month) {
                if (direction == .backward) return null;
                continue;
            }
            const month = @mod(index, 12) + 1;
            for (0..31) |position| {
                const day: u5 = @intCast(if (direction == .forward) position else 30 - position);
                const mask: u32 = if (self.frequency == .monthly) self.selectedDays() else @as(u32, 1) << @as(u5, @intCast(anchor_date.day.as_number() - 1));
                if (mask & (@as(u32, 1) << day) == 0) continue;
                const date = tempora.Date.from_ymd_numbers(@divFloor(index, 12), month, @as(i32, day) + 1);
                // Missing days are skipped rather than normalized into another month.
                if (date.month().as_number() != month) continue;
                const days: i64 = @intFromEnum(date) - @intFromEnum(tempora.Date.unix_epoch);
                const wall = days * 86400 + @mod(anchor, 86400);
                if (resolveWall(self.timezone, wall)) |instant| {
                    if (instant >= self.start_at_unix_seconds and instant <= max_timestamp and
                        ((direction == .forward and instant >= current) or
                            (direction == .backward and instant <= current))) return @intCast(instant);
                }
            }
        }
        return null;
    }
};

pub fn dayMask(frequency: Frequency, days: []const u8) error{InvalidSchedule}!u32 {
    const limit: u8 = switch (frequency) {
        .weekly => 7,
        .monthly => 31,
        else => return error.InvalidSchedule,
    };
    if (days.len == 0 or days.len > limit) return error.InvalidSchedule;
    var mask: u32 = 0;
    var previous: u8 = 0;
    for (days) |day| {
        if (day <= previous or day > limit) return error.InvalidSchedule;
        mask |= @as(u32, 1) << @as(u5, @intCast(day - 1));
        previous = day;
    }
    return mask;
}

fn dayBit(frequency: Frequency, wall: i64) u32 {
    const date = wallDate(wall);
    const day: u5 = @intCast(switch (frequency) {
        .weekly => date.week_day().as_iso() - 1,
        .monthly => date.ymd().day.as_number() - 1,
        else => return 0,
    });
    return @as(u32, 1) << day;
}

fn localWall(zone: Zone, instant: u64) i64 {
    const timestamp: i64 = @intCast(instant);
    return timestamp + offsetAt(zone, timestamp);
}

pub fn localMinute(zone: Zone, instant: u64) u16 {
    return @intCast(@divFloor(@mod(localWall(zone, instant), 86400), 60));
}

pub fn timeOnAnchorDate(zone: Zone, minute: u16, anchor: u64) ?u64 {
    if (minute >= 1440 or anchor > max_timestamp) return null;
    const wall = @divFloor(localWall(zone, anchor), 86400) * 86400 + @as(i64, minute) * 60;
    const instant = resolveWall(zone, wall) orelse return null;
    if (instant <= 0 or instant > max_timestamp) return null;
    return @intCast(instant);
}

pub fn nextLocalTime(zone: Zone, minute: u16, frequency: Frequency, days: u32, now: u64) ?u64 {
    if (minute >= 1440 or now >= max_timestamp) return null;
    const current: i64 = @intCast(now);
    // Include the previous date in case an offset transition moves the clock
    // back across midnight. resolveWall uses the earlier instant in a fold.
    var wall = (@divFloor(localWall(zone, now), 86400) - 1) * 86400 + @as(i64, minute) * 60;
    for (0..367) |_| {
        if (days == 0 or days & dayBit(frequency, wall) != 0) {
            if (resolveWall(zone, wall)) |instant| {
                if (instant > max_timestamp) return null;
                if (instant > current) return @intCast(instant);
            }
        }
        wall += 86400;
    }
    return null;
}

/// A local date, time of day and the zone's UTC offset at one instant.
pub const LocalParts = struct {
    year: u16,
    month: u8,
    day: u8,
    minute: u16,
    offset_seconds: i32,
};

pub fn daysInMonth(year: u16, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if ((year % 4 == 0 and year % 100 != 0) or year % 400 == 0) 29 else 28,
        else => 0,
    };
}

/// The instant a local date and time of day name in `zone`. Null when the
/// date does not exist, lies outside 1970 to 9999, or the clock skips that
/// time there; a time the clock repeats is the earlier instant, as every
/// rule here takes it.
pub fn localInstant(zone: Zone, year: u16, month: u8, day: u8, minute: u16) ?u64 {
    if (year < 1970 or year > 9999 or month == 0 or month > 12 or day == 0 or
        day > daysInMonth(year, month) or minute >= 1440) return null;
    const wall = daysFromCivil(year, month, day) * 86400 + @as(i64, minute) * 60;
    const instant = resolveWall(zone, wall) orelse return null;
    if (instant <= 0 or instant > max_timestamp) return null;
    return @intCast(instant);
}

pub fn localParts(zone: Zone, instant: u64) LocalParts {
    const clamped: i64 = @intCast(@min(instant, max_timestamp));
    const offset = offsetAt(zone, clamped);
    const wall = clamped + offset;
    const date = civilFromDays(@divFloor(wall, 86400));
    return .{
        .year = date.year,
        .month = date.month,
        .day = date.day,
        .minute = @intCast(@divFloor(@mod(wall, 86400), 60)),
        .offset_seconds = @intCast(offset),
    };
}

/// Days since 1970-01-01 of a proleptic Gregorian date.
fn daysFromCivil(year: u16, month: u8, day: u8) i64 {
    const y: i64 = @as(i64, year) - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + @as(i64, day) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn civilFromDays(days: i64) struct { year: u16, month: u8, day: u8 } {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    const year = yoe + era * 400 + @intFromBool(month <= 2);
    return .{ .year = @intCast(year), .month = @intCast(month), .day = @intCast(day) };
}

fn wallDate(wall: i64) tempora.Date {
    return tempora.Date.unix_epoch.plus_days(@intCast(@divFloor(wall, 86400)));
}

pub fn offsetAt(zone: Zone, timestamp: i64) i64 {
    return offsetSpan(zone, timestamp).offset;
}

fn offsetSpan(zone: Zone, timestamp: i64) struct { offset: i64, end: ?i64 } {
    const value = data.entries[@intFromEnum(zone)];
    const transitions = value.transitions;
    if (transitions.len == 0 or timestamp > transitions[transitions.len - 1].at) {
        if (value.footer) |footer| {
            const rule = tempora.Timezone.Posix.parse(footer) catch unreachable;
            const info = rule.info(timestamp, if (transitions.len == 0) null else transitions[transitions.len - 1].at);
            return .{ .offset = info.utc_offset_seconds, .end = info.end_ts };
        }
    }
    var low: usize = 0;
    var high = transitions.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (transitions[middle].at <= timestamp) low = middle + 1 else high = middle;
    }
    return .{
        .offset = if (low == 0) value.initial_offset else transitions[low - 1].offset,
        .end = if (low < transitions.len) transitions[low].at else if (value.footer != null) timestamp + 1 else null,
    };
}

fn resolveWall(zone: Zone, wall: i64) ?i64 {
    const value = data.entries[@intFromEnum(zone)];
    var earliest: ?i64 = null;
    for (value.offsets) |offset| {
        const instant = wall - offset;
        if (offsetAt(zone, instant) == offset and (earliest == null or instant < earliest.?)) earliest = instant;
    }
    return earliest;
}
