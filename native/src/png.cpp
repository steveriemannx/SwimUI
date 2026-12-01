/* png.cpp -- a small, dependency-free PNG writer for the snapshots.
 *
 * The snapshot is a courtesy for the docs and the tests; it must not add a
 * dependency to the binding.  zlib streams allow *stored* (uncompressed)
 * deflate blocks, so a valid PNG needs no compressor at all: the file is the
 * signature, IHDR, one IDAT whose zlib stream is a row of stored blocks around
 * the raw raster, and IEND.  A 390x844 window is ~1.3 MB of raster, which is
 * fine for a test artifact.
 */
#include "internal.h"

#if defined(_WIN32)
#include "dui/Utils/StringConvert.h"
#endif

#include <cstdio>
#include <cstring>
#include <vector>

namespace swimdui
{

namespace
{

uint32_t crc_table[256];
bool crc_ready = false;

void build_crc_table()
{
    for (uint32_t n = 0; n < 256; ++n)
    {
        uint32_t c = n;
        for (int k = 0; k < 8; ++k)
        {
            c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        }
        crc_table[n] = c;
    }
    crc_ready = true;
}

uint32_t crc32_of(const uint8_t *data, size_t length)
{
    if (!crc_ready)
    {
        build_crc_table();
    }
    uint32_t crc = 0xFFFFFFFFu;
    for (size_t i = 0; i < length; ++i)
    {
        crc = crc_table[(crc ^ data[i]) & 0xFFu] ^ (crc >> 8);
    }
    return crc ^ 0xFFFFFFFFu;
}

uint32_t adler32_of(const uint8_t *data, size_t length)
{
    uint32_t a = 1;
    uint32_t b = 0;
    for (size_t i = 0; i < length; ++i)
    {
        a = (a + data[i]) % 65521u;
        b = (b + a) % 65521u;
    }
    return (b << 16) | a;
}

void put_u32(std::vector<uint8_t> &out, uint32_t value)
{
    out.push_back(static_cast<uint8_t>((value >> 24) & 0xFF));
    out.push_back(static_cast<uint8_t>((value >> 16) & 0xFF));
    out.push_back(static_cast<uint8_t>((value >> 8) & 0xFF));
    out.push_back(static_cast<uint8_t>(value & 0xFF));
}

void write_chunk(std::vector<uint8_t> &out, const char *type,
                 const std::vector<uint8_t> &payload)
{
    put_u32(out, static_cast<uint32_t>(payload.size()));
    const size_t start = out.size();
    out.insert(out.end(), type, type + 4);
    out.insert(out.end(), payload.begin(), payload.end());
    const uint32_t crc = crc32_of(out.data() + start, out.size() - start);
    put_u32(out, crc);
}

/* Opens `path` for binary writing.  Paths cross the ABI as UTF-8 (dui's own
 * convention, and what SWIMDUI_IMAGE holds), but MSVC's fopen() interprets the
 * bytes in the ANSI code page: a snapshot path with a non-ASCII character (a
 * user's Desktop, say) would fail to open.  Windows therefore converts to
 * UTF-16 and uses the wide call. */
std::FILE *open_binary(const std::string &path)
{
#if defined(_WIN32)
    const std::wstring wide = ui::StringConvert::UTF8ToWString(path);
    return ::_wfopen(wide.c_str(), L"wb");
#else
    return std::fopen(path.c_str(), "wb");
#endif
}

} // namespace

bool write_png(const std::string &path, const void *pixels, int32_t width,
               int32_t height, int32_t row_bytes, bool bgra)
{
    if ((pixels == nullptr) || (width <= 0) || (height <= 0) ||
        (row_bytes < width * 4))
    {
        return false;
    }
    const uint8_t *source = static_cast<const uint8_t *>(pixels);

    /* The raw raster: one filter byte (0 = None) and RGBA pixels per row. */
    std::vector<uint8_t> raw;
    raw.reserve(static_cast<size_t>(height) * (static_cast<size_t>(width) * 4 + 1));
    for (int32_t y = 0; y < height; ++y)
    {
        raw.push_back(0);
        const uint8_t *row = source + static_cast<size_t>(y) * row_bytes;
        for (int32_t x = 0; x < width; ++x)
        {
            const uint8_t *px = row + static_cast<size_t>(x) * 4;
            uint8_t r = bgra ? px[2] : px[0];
            uint8_t g = px[1];
            uint8_t b = bgra ? px[0] : px[2];
            const uint8_t a = px[3];
            if ((a != 0) && (a != 255))
            {
                /* dui's surfaces are premultiplied; PNG is straight alpha. */
                r = static_cast<uint8_t>((static_cast<uint32_t>(r) * 255u) / a);
                g = static_cast<uint8_t>((static_cast<uint32_t>(g) * 255u) / a);
                b = static_cast<uint8_t>((static_cast<uint32_t>(b) * 255u) / a);
            }
            raw.push_back(r);
            raw.push_back(g);
            raw.push_back(b);
            raw.push_back(a);
        }
    }

    std::vector<uint8_t> out;
    static const uint8_t signature[8] = {137, 80, 78, 71, 13, 10, 26, 10};
    out.insert(out.end(), signature, signature + 8);

    std::vector<uint8_t> ihdr;
    put_u32(ihdr, static_cast<uint32_t>(width));
    put_u32(ihdr, static_cast<uint32_t>(height));
    ihdr.push_back(8); /* bit depth */
    ihdr.push_back(6); /* colour type: RGBA */
    ihdr.push_back(0); /* compression: deflate */
    ihdr.push_back(0); /* filter method */
    ihdr.push_back(0); /* interlace: none */
    write_chunk(out, "IHDR", ihdr);

    /* The zlib stream: header, stored deflate blocks, adler32 of the raster. */
    std::vector<uint8_t> zlib;
    zlib.push_back(0x78);
    zlib.push_back(0x01);
    size_t offset = 0;
    const size_t block_max = 65535;
    while (offset < raw.size())
    {
        const size_t block = (raw.size() - offset < block_max)
                                 ? (raw.size() - offset)
                                 : block_max;
        const bool last = (offset + block >= raw.size());
        zlib.push_back(last ? 1 : 0);
        zlib.push_back(static_cast<uint8_t>(block & 0xFF));
        zlib.push_back(static_cast<uint8_t>((block >> 8) & 0xFF));
        zlib.push_back(static_cast<uint8_t>((~block) & 0xFF));
        zlib.push_back(static_cast<uint8_t>(((~block) >> 8) & 0xFF));
        zlib.insert(zlib.end(), raw.begin() + offset,
                    raw.begin() + offset + block);
        offset += block;
    }
    put_u32(zlib, adler32_of(raw.data(), raw.size()));
    write_chunk(out, "IDAT", zlib);
    write_chunk(out, "IEND", std::vector<uint8_t>());

    std::FILE *file = open_binary(path);
    if (file == nullptr)
    {
        return false;
    }
    const size_t written = std::fwrite(out.data(), 1, out.size(), file);
    const int closed = std::fclose(file);
    return (written == out.size()) && (closed == 0);
}

} // namespace swimdui
