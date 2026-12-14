-- Watch the Xvfb screen for changed pixels on a dedicated XCB connection.
local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
typedef struct {
    uint8_t response, padding;
    uint16_t sequence;
    uint32_t length;
    uint8_t present, opcode, first_event, first_error;
    uint8_t reserved[20];
} DamageExtension;
Cookie xcb_query_extension(Connection *, uint16_t, const char *);
DamageExtension *xcb_query_extension_reply(Connection *, Cookie, void *);
void *xcb_request_check(Connection *, Cookie);
int xcb_get_file_descriptor(Connection *);
void *xcb_poll_for_event(Connection *);
Cookie xcb_damage_query_version(Connection *, uint32_t, uint32_t);
void *xcb_damage_query_version_reply(Connection *, Cookie, void *);
Cookie xcb_damage_create_checked(Connection *, uint32_t, uint32_t, uint8_t);
Cookie xcb_damage_subtract_checked(Connection *, uint32_t, uint32_t, uint32_t);
]]

return function(xcb, screen)
    local damage = ffi.load("libxcb-damage.so.0")
    local connection = xcb.xcb_connect(nil, nil)
    if connection == nil then return nil end
    local function close()
        if connection ~= nil then
            xcb.xcb_disconnect(connection)
            connection = nil
        end
    end
    if xcb.xcb_connection_has_error(connection) ~= 0 then close(); return nil end
    local id = xcb.xcb_generate_id(connection)
    local root = screen.root

    local function checked(cookie)
        local failure = xcb.xcb_request_check(connection, cookie)
        if failure ~= nil then
            ffi.C.free(failure)
            return false
        end
        return xcb.xcb_connection_has_error(connection) == 0
    end

    local ok, fd, event_type = pcall(function()
        local extension = xcb.xcb_query_extension_reply(connection, xcb.xcb_query_extension(connection, 6, "DAMAGE"), nil)
        assert(extension ~= nil, "missing X11 DAMAGE response")
        local present, kind = extension.present == 1, tonumber(extension.first_event)
        ffi.C.free(extension)
        assert(present and kind > 0, "X11 DAMAGE extension unavailable")
        local version = damage.xcb_damage_query_version_reply(connection, damage.xcb_damage_query_version(connection, 1, 1), nil)
        assert(version ~= nil, "missing X11 DAMAGE version")
        ffi.C.free(version)
        assert(checked(damage.xcb_damage_create_checked(connection, id, root, 3)), "cannot watch X11 root changes")
        return xcb.xcb_get_file_descriptor(connection), kind
    end)
    if not ok or fd < 0 then close(); return nil end

    local pending = false
    local function peek()
        for _ = 1, 16 do
            local event = xcb.xcb_poll_for_event(connection)
            if event == nil then break end
            local kind = bit.band(ffi.cast("const uint8_t *", event)[0], 0x7f)
            local words = ffi.cast("const uint32_t *", event)
            pending = pending or (kind == event_type and words[1] == root and words[2] == id)
            ffi.C.free(event)
            if kind == 0 then return nil end
        end
        if xcb.xcb_connection_has_error(connection) ~= 0 then return nil end
        return pending
    end

    return {
        fd = fd,
        -- Latch a read event without a synchronous X request during the bounded input wait.
        peek = peek,
        take = function()
            local dirty = peek()
            if dirty == nil then return nil end
            -- Re-arm on the ordinary graphics path before its next image.
            if dirty and not checked(damage.xcb_damage_subtract_checked(connection, id, 0, 0)) then return nil end
            pending = false
            return dirty
        end,
        close = close,
    }
end
