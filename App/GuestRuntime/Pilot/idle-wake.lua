-- A session-local Linux datagram can shorten an idle capture wait.
local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
typedef struct { uint16_t family; char path[108]; } IdleWakeAddress;
typedef struct { int fd; short events; short received; } IdleWakePoll;
typedef struct { long seconds, nanoseconds; } IdleWakeTime;
int socket(int, int, int);
int bind(int, const void *, unsigned int);
int close(int);
int unlink(const char *);
long recv(int, void *, size_t, int);
int ppoll(IdleWakePoll *, unsigned long, const IdleWakeTime *, const void *);
]]

return function(path, graphics)
    if path:sub(1, 1) ~= "/" or #path > 107 or path:find("\0", 1, true) then return nil end
    local system = ffi.C
    local ppoll = system.ppoll -- Check optional symbol availability before binding.
    local address = ffi.new("IdleWakeAddress[1]")
    address[0].family = 1
    ffi.copy(address[0].path, path, #path)
    local fd = system.socket(1, 2 + 0x800 + 0x80000, 0) -- AF_UNIX, datagram, nonblocking, close-on-exec.
    if fd < 0 then return nil end
    if system.bind(fd, address, ffi.offsetof("IdleWakeAddress", "path") + #path + 1) ~= 0 then
        system.close(fd)
        return nil
    end

    local channel = ffi.new("IdleWakePoll[2]", {{fd, 1, 0}, {-1, 1, 0}})
    local duration = ffi.new("IdleWakeTime[1]")
    local lookahead = graphics and graphics.peek and ffi.new("IdleWakePoll[1]", {{graphics.fd, 1, 0}})
    local bytes = ffi.new("uint8_t[2]")
    local events, graphics_events = 0, 0

    local function close_graphics()
        if graphics then
            pcall(graphics.close)
            graphics = nil
        end
    end

    local function draw_pending()
        local ok, dirty = pcall(graphics.take)
        if not ok or dirty == nil then close_graphics() end
        return ok and dirty == true
    end

    local function drain_input()
        local before = events
        for _ = 1, 32 do
            local count = system.recv(fd, bytes, 2, 0)
            if count == 1 and bytes[0] == 1 then events = events + 1 end
            if count < 0 then
                local error = ffi.errno()
                if error == 11 then break end
                if error ~= 4 then return nil end
            end
        end
        return events ~= before
    end

    local function poll_duration(ms)
        duration[0].seconds = math.floor(ms / 1000)
        duration[0].nanoseconds = math.floor((ms % 1000) * 1000000)
    end

    local function input_wake(target, earliest, clock, sleep_until, watch_graphics)
        -- Use one absolute budget measured from receipt. The normal sixty-Hz gate can consume it.
        local deadline = watch_graphics and lookahead and math.min(target, clock() + 2)
        sleep_until(math.min(target, earliest))
        if deadline then
            for _ = 1, 8 do
                if clock() >= deadline then break end
                local ok, dirty = pcall(graphics.peek)
                if not ok or dirty == nil then
                    close_graphics()
                    break
                end
                if dirty then break end
                local remaining = deadline - clock()
                if remaining <= 0 then break end
                poll_duration(remaining)
                lookahead[0].received = 0
                local status = ppoll(lookahead, 1, duration, nil)
                if status < 0 and ffi.errno() == 4 then
                    -- An interrupt consumes the same budget.
                elseif status < 0 or bit.band(lookahead[0].received, 0x38) ~= 0 then
                    close_graphics()
                    break
                elseif status == 0 then
                    break
                end
            end
        end
        return "input"
    end

    return {
        wait = function(target, earliest, clock, sleep_until, listen_graphics)
            while true do
                local watch_graphics = listen_graphics and graphics ~= nil
                if watch_graphics then
                    -- Keep a pending input event ahead of the optional X11 round trip.
                    local input = drain_input()
                    if input == nil then return nil end
                    if input then
                        return input_wake(target, earliest, clock, sleep_until, watch_graphics)
                    end
                    local dirty = draw_pending()
                    if dirty or graphics == nil then
                        sleep_until(math.min(target, earliest))
                        if dirty then graphics_events = graphics_events + 1 end
                        return "graphics"
                    end
                end
                local ms = math.max(0, target - clock())
                poll_duration(ms)
                channel[0].received = 0
                channel[1].fd = watch_graphics and graphics.fd or -1
                channel[1].received = 0
                local status = ppoll(channel, watch_graphics and 2 or 1, duration, nil)
                if status < 0 then
                    if ffi.errno() ~= 4 then return nil end
                    if ms == 0 then return false end
                elseif status == 0 then
                    return false
                else
                    if bit.band(channel[0].received, 0x38) ~= 0 then return nil end
                    if bit.band(channel[0].received, 1) ~= 0 then
                        local input = drain_input()
                        if input == nil then return nil end
                        if input then
                            return input_wake(target, earliest, clock, sleep_until, watch_graphics)
                        end
                    end
                    if watch_graphics and bit.band(channel[1].received, 0x38) ~= 0 then
                        close_graphics()
                        sleep_until(math.min(target, earliest))
                        return "graphics"
                    end
                    if clock() >= target then return false end
                end
            end
        end,
        has_graphics = function() return graphics ~= nil end,
        events = function() return events, graphics_events end,
        close = function()
            close_graphics()
            if fd >= 0 then
                system.close(fd)
                system.unlink(path)
                fd = -1
            end
        end,
    }
end
