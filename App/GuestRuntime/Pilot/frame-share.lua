local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
struct SharedFrameStatx {
    uint32_t mask, block_size;
    uint64_t attributes;
    uint32_t links, uid, gid;
    uint16_t mode, pad;
    uint64_t inode, size, blocks, attributes_mask;
    uint8_t extra[192];
};
int open(const char *, int);
long syscall(long, ...);
void *mmap(void *, size_t, int, int, int, long);
int munmap(void *, size_t);
void *memcpy(void *, const void *, size_t);
int steaming_shared_frame(void *, uint32_t, const void *, void *(*)(void *, const void *, size_t));
]]

local system = ffi.C
local path = "/run/steaming-frame-share/frame.bin"
local mapped_bytes = 12 * 1024 * 1024
local statx_dax = 0x200000
local bad_mapping = ffi.cast("void *", -1)

return function(directory)
    if ffi.arch ~= "arm64" then return nil end
    local library = ffi.load(directory .. "/libsteaming-shared-frame.so")
    local publish, copy = library.steaming_shared_frame, system.memcpy
    local info = ffi.new("struct SharedFrameStatx[1]")
    assert(ffi.sizeof(info[0]) == 256 and ffi.offsetof("struct SharedFrameStatx", "attributes_mask") == 56)
    local fd = system.open(path, 2 + 0x20000) -- Linux O_RDWR | O_NOFOLLOW.
    if fd < 0 then return nil end
    local inspected = system.syscall(291, ffi.cast("long", fd), ffi.cast("const char *", ""),
                                     ffi.cast("long", 0x1000), ffi.cast("long", 0x7ff), info)
    local address = bad_mapping
    if inspected == 0 and bit.band(tonumber(info[0].mode), 0xf000) == 0x8000 and
       tonumber(info[0].size) == mapped_bytes and
       bit.band(tonumber(info[0].attributes_mask), statx_dax) ~= 0 and
       bit.band(tonumber(info[0].attributes), statx_dax) ~= 0 then
        address = system.mmap(nil, mapped_bytes, 3, 1, fd, 0) -- PROT_READ|WRITE, MAP_SHARED.
    end
    system.close(fd)
    if address == bad_mapping then return nil end
    publish(address, 0, nil, nil)
    return {
        publish = function(sequence, image)
            -- Retain the FFI library for the life of its function pointer.
            return library ~= nil and publish(address, sequence, image, copy) == 1
        end,
        close = function() system.munmap(address, mapped_bytes) end,
    }
end
