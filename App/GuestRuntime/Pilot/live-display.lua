-- Stream the actual Plasma X11 root in its native MIT-SHM XRGB format.
local ffi = require("ffi")

ffi.cdef[[
typedef struct Connection Connection;
typedef struct Setup Setup;
typedef struct {
    uint32_t root, colormap, white, black, input_masks;
    uint16_t width, height, mm_width, mm_height, min_maps, max_maps;
    uint32_t visual;
    uint8_t backing_stores, save_unders, depth, depths;
} Screen;
typedef struct { Screen *data; int remaining, index; } ScreenIterator;
typedef struct { unsigned int sequence; } Cookie;
Connection *xcb_connect(const char *, int *);
int xcb_connection_has_error(Connection *);
void xcb_disconnect(Connection *);
const Setup *xcb_get_setup(Connection *);
ScreenIterator xcb_setup_roots_iterator(const Setup *);
uint32_t xcb_generate_id(Connection *);
void free(void *);

typedef struct { long seconds, nanoseconds; } ClockTime;
int clock_gettime(int, ClockTime *);
int clock_nanosleep(int, int, const ClockTime *, ClockTime *);
struct stream_address {
    uint16_t family, reserved;
    uint32_t port, cid;
    uint8_t flags, padding[3];
};
struct stream_frame {
    uint32_t magic, sequence, width, height, length, format;
    uint64_t render_ns;
};
struct stream_ack { uint32_t magic, sequence; };
int socket(int, int, int);
int connect(int, const void *, unsigned int);
int close(int);
long send(int, const void *, size_t, int);
long recv(int, void *, size_t, int);
int memcmp(const void *, const void *, size_t);
int steaming_frames_equal(const uint8_t *, const uint8_t *, size_t);
size_t steaming_pack_xrgb8888_bgr888(const uint8_t *, size_t, uint8_t *, size_t);
]]

local system = ffi.C
local directory = (arg[2] or arg[0]):match("^(.*)/[^/]+$") or "."
local equal_library
local opened, candidate = pcall(function()
    local library = ffi.load(directory .. "/libsteaming-frame-equal.so")
    assert(library.steaming_frames_equal ~= nil, "missing frame comparison")
    return library
end)
if opened then equal_library = candidate end

local function equal_pixels(left, right, length)
    if equal_library then
        return equal_library.steaming_frames_equal(left, right, length) ~= 0
    end
    return system.memcmp(left, right, length) == 0
end
local width = tonumber(os.getenv("STEAMINGAPPLE_DISPLAY_WIDTH") or "1280")
local height = tonumber(os.getenv("STEAMINGAPPLE_DISPLAY_HEIGHT") or "800")
local length = width and height and width * height * 4
local af_vsock, stream, host_cid, port = 40, 1, 2, 7119
local msg_nosignal, interrupted = 0x4000, 4
local magic, compact_magic, damage_magic = 0x31474153, 0x32474153, 0x33474153 -- SAG1, SAG2, SAG3.
local packed_magic, packed_format = 0x34474153, 2 -- SAG4, BGR888.
local ack_magic, packed_request = 0x31414153, 0x34414153 -- SAA1 and SAA4.
local shared_rejection = 0x35414e53 -- SNA5: resend this shared frame as raw XRGB.
local packed_rows = 64
local capture_limit_ns = 5500000000 -- Upper bound for timing metadata in the host frame reader.
local peer_closed = {[32] = true, [104] = true, [107] = true, [108] = true}

local function transfer(fd, operation, buffer, size, flags)
    local bytes = ffi.cast("uint8_t *", buffer)
    local offset = 0
    while offset < size do
        local amount = tonumber(operation(fd, bytes + offset, size - offset, flags))
        if amount > 0 then
            offset = offset + amount
        elseif amount == 0 then
            assert(offset == 0 or flags == msg_nosignal, "incomplete display acknowledgment")
            return false
        else
            local errno = ffi.errno()
            if peer_closed[errno] then return false end
            assert(errno == interrupted, "display socket transfer")
        end
    end
    return true
end

local clock_time = ffi.new("ClockTime[1]")
local deadline = ffi.new("ClockTime[1]")
local function clock()
    assert(system.clock_gettime(1, clock_time) == 0, "display clock")
    return tonumber(clock_time[0].seconds) * 1000 + tonumber(clock_time[0].nanoseconds) / 1000000
end

local function wait_until(target)
    deadline[0].seconds = math.floor(target / 1000)
    deadline[0].nanoseconds = math.floor((target % 1000) * 1000000)
    local status
    repeat status = system.clock_nanosleep(1, 1, deadline, nil) until status ~= interrupted
    assert(status == 0, "display wait")
end

local function matching_edge_columns(before, after, columns, from_right)
    if columns == 0 or equal_pixels(before, after, columns * 4) then return columns end
    local same, different = 0, columns
    while different - same > 1 do
        local count = math.floor((same + different) / 2)
        local offset = from_right and (columns - count) * 4 or 0
        if equal_pixels(before + offset, after + offset, count * 4) then
            same = count
        else
            different = count
        end
    end
    return same
end

-- The caller has established that these images differ. Find their exact bounding rectangle.
local function changed_rectangle(before, after, stride, limit)
    local top, bottom = 0, height
    while equal_pixels(before + top * stride, after + top * stride, stride) do
        top = top + 1
    end
    while equal_pixels(before + (bottom - 1) * stride, after + (bottom - 1) * stride, stride) do
        bottom = bottom - 1
    end
    local left, right = width, 0
    for row = top, bottom - 1 do
        local old_row, new_row = before + row * stride, after + row * stride
        left = matching_edge_columns(old_row, new_row, left, false)
        local right_offset = right * 4
        right = width - matching_edge_columns(old_row + right_offset, new_row + right_offset, width - right, true)
        if (right - left) * (bottom - top) * 4 > limit then return nil end
    end
    return left, top, right - left, bottom - top
end

local function copy_rows(target, target_stride, source, source_stride, row_bytes, rows)
    target = ffi.cast("uint8_t *", target)
    source = ffi.cast("const uint8_t *", source)
    for row = 0, rows - 1 do
        ffi.copy(target + row * target_stride, source + row * source_stride, row_bytes)
    end
end

local function prepare_packing()
    local directory = arg[0]:match("^(.*)/[^/]+$") or "."
    local library = ffi.load(arg[2] or directory .. "/libsteaming-packed-bgr.so")
    local encode = library.steaming_pack_xrgb8888_bgr888
    assert(encode ~= nil, "Missing packed encoder")
    local capacity = width * 3 * math.min(height, packed_rows)
    return { library = library, encode = encode, capacity = capacity, buffer = ffi.new("uint8_t[?]", capacity) }
end

local function send_packed(fd, image, packing)
    for row = 0, height - 1, packed_rows do
        local rows = math.min(packed_rows, height - row)
        local pixels = width * rows
        local bytes = tonumber(packing.encode(image + row * width * 4, pixels * 4, packing.buffer, packing.capacity))
        assert(bytes == pixels * 3, "Packed image size does not match data")
        if not transfer(fd, system.send, packing.buffer, bytes, msg_nosignal) then return false end
    end
    return true
end

local function stream_desktop(capture, fd, wake, shared_frame)
    local suppress_idle = os.getenv("STEAMINGAPPLE_IDLE_FRAME_SUPPRESSION") == "1"
    local compact = suppress_idle and os.getenv("STEAMINGAPPLE_COMPACT_DISPLAY_HEARTBEAT") == "1"
    local damage = compact and os.getenv("STEAMINGAPPLE_DISPLAY_DAMAGE_RECTANGLES") == "1"
    local audio_display_ack = os.getenv("STEAMINGAPPLE_AUDIO_DISPLAY_ACK")
    local stream_magic = damage and damage_magic or (compact and compact_magic or magic)
    local header = ffi.new("struct stream_frame[1]", {{stream_magic, 0, width, height, length, 1, 0}})
    local ack = ffi.new("struct stream_ack[1]")
    local period = 1000 / 60
    local quiet_period = 1000 / 15
    local scheduled = clock()
    local sequence = 1
    local previous = suppress_idle and ffi.new("uint8_t[?]", length)
    local previous_pixels = previous and ffi.cast("uint8_t *", previous)
    -- At 4K wider damage rectangles avoid paying for a full frame on partial motion.
    local rectangle_divisor = width == 3840 and height == 2160 and 2 or 4
    local stride, rectangle_limit = width * 4, math.floor(length / rectangle_divisor)
    local rectangle_header = damage and ffi.new("uint32_t[4]")
    local rectangle_payload, rectangle_capacity = nil, 0
    local warmup, heartbeat_ms = damage and 1 or 120, 200
    local last_sent, max_interval = scheduled, 0
    local captured, skipped = 0, 0
    local reported_compact = false
    local reported_damage = false
    local reported_shared = false
    local shared_disabled = false
    local reported_capture_outlier = false
    local packing, reported_packed = nil, false
    local earliest, quiet_since, active_until = scheduled, nil, 0
    local wait_for_graphics = false
    if previous then print("STEAMPLASMA_IDLE_FRAME_SUPPRESSION=enabled") end
    if equal_library then print("STEAMPLASMA_FRAME_EQUAL=neon") end
    print("STEAMPLASMA_DISPLAY_READY=1")
    io.stdout:flush()
    while sequence <= 0xffffffff do
        if wake and previous and sequence > warmup then
            local woke = wake.wait(scheduled, earliest, clock, wait_until, wait_for_graphics)
            if woke == nil then
                wake.close()
                wake = nil
                print("STEAMPLASMA_IDLE_WAKE=fallback")
                wait_until(earliest)
            elseif woke == "input" then
                active_until = clock() + 500
            end
        else
            wait_until(scheduled)
        end
        local start = clock()
        local image = ffi.cast("const uint8_t *", capture.read())
        local capture_ms = clock() - start
        captured = captured + 1
        local changed = not previous or sequence <= warmup or not equal_pixels(previous, image, length)
        if changed then
            quiet_since = nil
        elseif quiet_since == nil then
            quiet_since = start
        end
        if changed or start - last_sent >= heartbeat_ms then
            local payload_length = compact and not changed and 0 or length
            local rectangle_offset, rectangle_row_bytes, rectangle_rows
            if damage and changed and sequence > warmup then
                local x, y, columns, rows = changed_rectangle(previous_pixels, image, stride, rectangle_limit)
                if x then
                    rectangle_offset, rectangle_row_bytes, rectangle_rows = y * stride + x * 4, columns * 4, rows
                    local pixel_bytes = rectangle_row_bytes * rows
                    if pixel_bytes > rectangle_capacity then
                        rectangle_capacity = math.min(rectangle_limit, math.max(pixel_bytes, 2 * rectangle_capacity))
                        rectangle_payload = ffi.new("uint8_t[?]", rectangle_capacity)
                    end
                    rectangle_header[0], rectangle_header[1] = x, y
                    rectangle_header[2], rectangle_header[3] = columns, rows
                    copy_rows(rectangle_payload, rectangle_row_bytes, image + rectangle_offset, stride, rectangle_row_bytes, rows)
                    payload_length = ffi.sizeof(rectangle_header) + pixel_bytes
                end
            end
            -- The first frame always uses stock SAG3. A later full frame can
            -- publish into the shared slot only after the previous frame ACK.
            local shared_full = shared_frame and not shared_disabled and damage and not packing and sequence > 1 and
                                payload_length == length and shared_frame.publish(sequence, image)
            if shared_full then payload_length = 0 end
            local packed_full = packing ~= nil and payload_length == length
            if packed_full then payload_length = width * height * 3 end
            header[0].magic = packing and packed_magic or stream_magic
            header[0].format = shared_full and 3 or (packed_full and packed_format or 1)
            header[0].sequence = sequence
            header[0].length = payload_length
            local capture_ns = math.floor(capture_ms * 1000000 + 0.5)
            if not reported_capture_outlier and (capture_ns < 0 or capture_ns > capture_limit_ns) then
                print(string.format("STEAMPLASMA_DISPLAY_CAPTURE_OUTLIER seq=%d ms=%.1f", sequence, capture_ms))
                io.stdout:flush()
                reported_capture_outlier = true
            end
            header[0].render_ns = math.max(0, math.min(capture_ns, capture_limit_ns))
            local sent = transfer(fd, system.send, header, ffi.sizeof(header[0]), msg_nosignal)
            if sent and rectangle_offset then
                sent = transfer(fd, system.send, rectangle_header, ffi.sizeof(rectangle_header), msg_nosignal) and
                       transfer(fd, system.send, rectangle_payload, rectangle_row_bytes * rectangle_rows, msg_nosignal)
            elseif sent and packed_full then
                sent = send_packed(fd, image, packing)
            elseif sent and payload_length > 0 then
                sent = transfer(fd, system.send, image, payload_length, msg_nosignal)
            end
            local acknowledged = sent and transfer(fd, system.recv, ack, ffi.sizeof(ack[0]), 0)
            local retry_as_raw = acknowledged and shared_full and ack[0].magic == shared_rejection
            if retry_as_raw then
                assert(ack[0].sequence == sequence, "wrong shared frame rejection")
                -- The capture and previous ACKed reference have not been replaced.
                shared_disabled, shared_full = true, false
                payload_length = length
                header[0].format, header[0].length = 1, length
                acknowledged = transfer(fd, system.send, header, ffi.sizeof(header[0]), msg_nosignal) and
                               transfer(fd, system.send, image, length, msg_nosignal) and
                               transfer(fd, system.recv, ack, ffi.sizeof(ack[0]), 0)
            end
            if not acknowledged then
                if previous then
                    print(string.format("STEAMPLASMA_IDLE_STATS captured=%d sent=%d skipped=%d max_interval_ms=%.1f",
                                        captured, sequence - 1, skipped, max_interval))
                end
                return
            end
            local requested = ack[0].magic == packed_request and sequence == 1 and damage
            assert((ack[0].magic == ack_magic or requested) and ack[0].sequence == sequence,
                   "wrong display acknowledgment")
            if retry_as_raw then
                print(string.format("STEAMPLASMA_SHARED_FRAME=raw_fallback sequence=%d", sequence))
                io.stdout:flush()
            end
            if shared_full and not reported_shared then
                print("STEAMPLASMA_SHARED_FRAME=confirmed")
                io.stdout:flush()
                reported_shared = true
            end
            if requested and width == 3840 and height == 2160 then
                local loaded, encoder = pcall(prepare_packing)
                if loaded then
                    packing = encoder
                    print("STEAMPLASMA_PACKED_DISPLAY=negotiated")
                else
                    print("STEAMPLASMA_PACKED_DISPLAY=fallback")
                end
                io.stdout:flush()
            end
            if packed_full and not reported_packed then
                print(string.format("STEAMPLASMA_PACKED_DISPLAY=confirmed %dx%d", width, height))
                io.stdout:flush()
                reported_packed = true
            end
            if sequence == 1 and audio_display_ack then
                local marker = io.open(audio_display_ack, "w")
                if marker then marker:close() end
            end
            if payload_length == 0 and not shared_full and not reported_compact then
                print(string.format("STEAMPLASMA_COMPACT_DISPLAY=confirmed %dx%d", width, height))
                io.stdout:flush()
                reported_compact = true
            end
            if previous and changed and sequence >= warmup then
                -- MIT-SHM reuses its buffer on every capture, so retain an independent byte copy.
                if rectangle_offset then
                    copy_rows(previous_pixels + rectangle_offset, stride, rectangle_payload, rectangle_row_bytes,
                              rectangle_row_bytes, rectangle_rows)
                    if not reported_damage then
                        print(string.format("STEAMPLASMA_DAMAGE_RECTANGLE=confirmed %dx%d", width, height))
                        io.stdout:flush()
                        reported_damage = true
                    end
                else
                    ffi.copy(previous, image, length)
                end
            end
            if sequence > 1 then max_interval = math.max(max_interval, start - last_sent) end
            last_sent = start
            sequence = sequence + 1
        else
            skipped = skipped + 1
        end
        local now = clock()
        if previous and sequence > warmup then
            -- Continue after a late ACK without waiting for another grid slot or bunching captures.
            earliest = start + period
            local target = earliest
            wait_for_graphics = false
            if wake and quiet_since and start - quiet_since >= 500 and start >= active_until then
                wait_for_graphics = wake.has_graphics()
                -- The timer is a fallback for rendering that bypasses X11 DAMAGE.
                target = math.max(earliest, math.min(start + quiet_period, last_sent + heartbeat_ms))
            end
            scheduled = math.max(target, now)
        else
            scheduled = scheduled + period
            if scheduled < now then
                scheduled = scheduled + (math.floor((now - scheduled) / period) + 1) * period
            end
        end
    end
    error("display sequence exhausted")
end

local function run()
    assert((width == 1280 and height == 800) or (width == 1920 and height == 1200) or
           (width == 2560 and height == 1440) or (width == 3840 and height == 2160), "unexpected display profile")
    assert(ffi.abi("le") and ffi.sizeof("struct stream_address") == 16 and ffi.sizeof("struct stream_frame") == 32 and
           ffi.sizeof("struct stream_ack") == 8, "unexpected display protocol ABI")
    local xcb = ffi.load("libxcb.so.1")
    local connection = xcb.xcb_connect(nil, nil)
    assert(connection ~= nil and xcb.xcb_connection_has_error(connection) == 0, "native Plasma X11 connection")
    local screen = xcb.xcb_setup_roots_iterator(xcb.xcb_get_setup(connection)).data[0]
    assert(screen.width == width and screen.height == height and screen.depth == 24, "unexpected desktop format")
    local capture = dofile(arg[1])(xcb, screen, length)
    local fd = system.socket(af_vsock, stream, 0)
    assert(fd >= 0, "open display socket")
    local address = ffi.new("struct stream_address[1]", {{af_vsock, 0, port, host_cid}})
    local ok = false
    if system.connect(fd, address, ffi.sizeof(address[0])) == 0 then
        local wake
        local path = os.getenv("STEAMINGAPPLE_IDLE_WAKE")
        if path then
            local function open_wake()
                local assets = "/run/steaming-lab/alpine/pilot-idle/"
                local opened, graphics = pcall(function()
                    return dofile(assets .. "graphics-wake.lua")(xcb, screen)
                end)
                if not opened then graphics = nil end
                local ready, wake = pcall(function()
                    return dofile(assets .. "idle-wake.lua")(path, graphics)
                end)
                if not ready or not wake then
                    if graphics then graphics.close() end
                    return nil
                end
                return wake
            end
            local opened, candidate = pcall(open_wake)
            if opened then wake = candidate end
            print("STEAMPLASMA_IDLE_WAKE=" .. (wake and "enabled" or "fallback"))
            if wake and wake.has_graphics() then print("STEAMPLASMA_GRAPHICS_WAKE=enabled") end
        end
        local shared_frame
        if width == 1920 and height == 1200 and os.getenv("STEAMINGAPPLE_DISPLAY_DAMAGE_RECTANGLES") == "1" then
            local tools = arg[0]:match("^(.*)/[^/]+$") or "."
            local capability = io.open(tools .. "/display-sharp-shared", "rb")
            if capability then
                local enabled = capability:read(6) == "SAF5\n"
                capability:close()
                if enabled then
                    local ready, opened = pcall(function()
                        return dofile(tools .. "/frame-share.lua")(tools)
                    end)
                    if ready then shared_frame = opened end
                    print("STEAMPLASMA_SHARED_FRAME=" .. (shared_frame and "active_dax" or "raw_fallback"))
                    io.stdout:flush()
                end
            end
        end
        ok = pcall(stream_desktop, capture, fd, wake, shared_frame)
        if shared_frame then shared_frame.close() end
        if wake then
            print(string.format("STEAMPLASMA_IDLE_WAKE_STATS events=%d graphics_events=%d", wake.events()))
            wake.close()
        end
    end
    system.close(fd)
    capture.close()
    xcb.xcb_disconnect(connection)
    assert(ok, "desktop stream failed")
end

if pcall(run) then
    print("STEAMPLASMA_DISPLAY_CLOSED=host_disconnect")
else
    print("STEAMPLASMA_DISPLAY_FAILED=1")
    os.exit(1)
end
