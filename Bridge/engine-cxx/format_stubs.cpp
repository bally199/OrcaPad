// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

// OrcaPad adapter: loud stubs for model formats whose engines (draco, OCCT)
// are not yet cross-built for iOS (3MF is the real Format/3mf.cpp +
// Format/bbs_3mf.cpp). Each throws the moment
// it is called — no silent fallbacks. Replace as real deps land.
// NOTE: everything is inside namespace Slic3r to match the headers' linkage.
#include "libslic3r/Config.hpp"
#include "libslic3r/Exception.hpp"
#include "libslic3r/Format/3mf.hpp"
#include "libslic3r/Format/STEP.hpp"
#include "libslic3r/Format/bbs_3mf.hpp"
#include "libslic3r/GCode/Thumbnails.hpp"
#include "libslic3r/Model.hpp"

#include <stdexcept>
#include <string>

namespace Slic3r {

static void orcapad_unsupported(const char *what) {
    throw Slic3r::RuntimeError(std::string("OrcaPad: ") + what +
                               " not supported in this build (dependency not yet ported)");
}

void delete_temp_file(const std::string &) {
    orcapad_unsupported("3MF temp file cleanup");
}

// --- STEP (blocked on OCCT) ---
bool load_step(const char *, Model *, bool &,
               double, double, bool, ImportStepProgressFn,
               StepIsUtf8Fn, long &) {
    orcapad_unsupported("STEP import");
}
Step::Step(boost::filesystem::path, ImportStepProgressFn, StepIsUtf8Fn) {}
Step::Step(std::string, ImportStepProgressFn, StepIsUtf8Fn) {}
Step::~Step() = default;
Step::Step_Status Step::load() {
    orcapad_unsupported("STEP load");
}
Step::Step_Status Step::mesh(Model *, bool &, bool, double, double) {
    orcapad_unsupported("STEP mesh conversion");
}

// --- GCode thumbnails: the REAL GCode/Thumbnails.cpp is compiled into the
// closure (pure-string list parsing for load paths; PNG/QOI via vendored
// miniz/qoi; JPEG reaches the loud adapter in jpeg_stubs.cpp).

} // namespace Slic3r

// --- more format/utility adapters (same walls as above) ---
#include "libslic3r/Format/DRC.hpp"
#include "libslic3r/Format/bbs_3mf.hpp"
#include "libslic3r/Format/svg.hpp"
#include "libslic3r/MeshBoolean.hpp"
#include "libslic3r/Utils.hpp"
#include <unistd.h>

namespace Slic3r {

unsigned get_current_pid() { return (unsigned)getpid(); } // real: iOS has getpid

bool load_drc(const char *, Model *, const char *) {
    orcapad_unsupported("DRC import");
}
bool load_svg(const char *, Model *, std::string &) {
    orcapad_unsupported("SVG import");
}
std::string make_temp_stl_with_modelio(const std::string &) {
    orcapad_unsupported("ModelIO STEP conversion");
}

// --- MeshBoolean (CGAL/mcut wall) ---
namespace MeshBoolean { namespace mcut {
void make_boolean(const TriangleMesh &, const TriangleMesh &,
                  std::vector<TriangleMesh> &, const std::string &) {
    orcapad_unsupported("mesh boolean");
}
}} // namespace MeshBoolean::mcut
// OrcaSlicer 2.5 texture displacement unwraps painted patches with CGAL LSCM
// (MeshBoolean.cpp, same wall).
namespace MeshBoolean { namespace cgal {
std::optional<std::vector<Vec2f>> parameterize_lscm(const indexed_triangle_set &) {
    orcapad_unsupported("texture UV unwrap (mesh boolean backend)");
}
}} // namespace MeshBoolean::cgal

} // namespace Slic3r

// --- misc utilities from macOS-leaning files ---
namespace Slic3r {
// Utils.cpp (needs libproc/procfs): memory logging is a diagnostics aid;
// reporting "unavailable" is honest, not a feature fallback.
std::string log_memory_info(bool) { return "memory info unavailable on OrcaPad"; }
} // namespace Slic3r

// --- utils.cpp adapters (macOS libproc wall) — REAL implementations ---
#include <fstream>
namespace Slic3r {

// Pure string logic from utils.cpp:1749 — reimplemented identically.
bool check_layer_id_pattern(const std::string &pattern, int layer_id);

// (definition below, out-of-line to keep the adapter readable)
static bool orcapad_layer_id_match(const std::string &pattern, int layer_id);

bool check_layer_id_pattern(const std::string &pattern, int layer_id) {
    return orcapad_layer_id_match(pattern, layer_id);
}
static bool orcapad_layer_id_match(const std::string &pattern, int layer_id) {
    // Accepts "N", "aN" (every N), "bN" (before N), "aN-bM" ranges —
    // semantics mirrored from utils.cpp (used by layer-specific gcode).
    if (pattern.empty()) return false;
    try {
        size_t pos = 0;
        auto parse = [&](const char *p, size_t &i) -> int {
            int v = 0; bool any = false;
            while (i < pattern.size() && isdigit((unsigned char)pattern[i])) {
                v = v * 10 + (pattern[i] - '0'); ++i; any = true;
            }
            if (!any) throw std::invalid_argument("no digits");
            (void)p;
            return v;
        };
        if (pattern[0] == 'a' || pattern[0] == 'b') {
            bool every = pattern[0] == 'a';
            pos = 1;
            int v = parse("", pos);
            if (pos != pattern.size()) {
                // range aN-bM
                if (pos + 1 < pattern.size() && pattern[pos] == '-') {
                    size_t p2 = pos + 1;
                    if (pattern[p2] == 'b') {
                        ++p2;
                        int hi = parse("", p2);
                        return layer_id >= v && layer_id <= hi;
                    }
                }
                throw std::invalid_argument("bad range");
            }
            return every ? (layer_id % v == 0) : (layer_id < v);
        }
        int v = parse("", pos);
        return pos == pattern.size() && layer_id == v;
    } catch (...) {
        return false;
    }
}

void save_string_file(const boost::filesystem::path &path, const std::string &data) {
    std::ofstream f(path.string(), std::ios::binary | std::ios::trunc);
    if (!f) orcapad_unsupported("save_string_file open failed");
    f.write(data.data(), (std::streamsize)data.size());
    if (!f) orcapad_unsupported("save_string_file write failed");
}
void load_string_file(const boost::filesystem::path &path, std::string &out) {
    std::ifstream f(path.string(), std::ios::binary);
    if (!f) orcapad_unsupported("load_string_file open failed");
    out.assign((std::istreambuf_iterator<char>(f)),
               std::istreambuf_iterator<char>());
}

// Resources dir: OrcaSlicer's resource folder doesn't exist in the app
// bundle yet (Phase 3 brings profile bundles). Empty keeps callers that
// only *log* quiet; real file consumers fail loudly at open.
static std::string orcapad_resources_dir;
void set_resources_dir(const std::string &path) { orcapad_resources_dir = path; }
const std::string &resources_dir() { return orcapad_resources_dir; }


} // namespace Slic3r

// --- utils.cpp / EdgeGrid adapters: real trivial implementations ---
#include <cstdarg>
#include <cstdio>
namespace Slic3r {

std::string debug_out_path(const char *name, ...) {
    static int idx = 0;
    char buf[512];
    va_list ap;
    va_start(ap, name);
    vsnprintf(buf, sizeof(buf), name, ap);
    va_end(ap);
    return std::string("/tmp/orcapad-debug-") + std::to_string(idx++) + "-" + buf;
}

// Upstream returns (SLIC3R_APP_NAME " " SoftFever_VERSION). Desktop
// OrcaSlicer's GCodeProcessor REQUIRES a recognizable producer marker in
// the "; generated by X on Y" header or it refuses the file — mirror it.
std::string header_slic3r_generated() {
    return std::string("OrcaSlicer") + " " + SoftFever_VERSION;
}

bool is_gcode_file(const std::string &path) {
    auto ends = [&](const char *ext) {
        size_t n = strlen(ext);
        return path.size() >= n && path.compare(path.size() - n, n, ext) == 0;
    };
    return ends(".gcode") || ends(".g") || ends(".gco") || ends(".bgcode") || ends(".ngc");
}
bool is_json_file(const std::string &path) {
    return path.size() >= 5 && path.compare(path.size() - 5, 5, ".json") == 0;
}

size_t get_utf8_sequence_length(const std::string &text, size_t pos) {
    return get_utf8_sequence_length(text.c_str() + pos, text.size() - pos);
}
size_t get_utf8_sequence_length(const char *seq, size_t size) {
    if (size == 0 || seq == nullptr) return 0;
    unsigned char c = (unsigned char)seq[0];
    size_t len = (c < 0x80) ? 1 : (c & 0xE0) == 0xC0 ? 2 : (c & 0xF0) == 0xE0 ? 3 : (c & 0xF8) == 0xF0 ? 4 : 1;
    return len <= size ? len : 1;
}

} // namespace Slic3r

// --- png debug output (EdgeGrid debug dumps; libpng not ported) ---
#include "libslic3r/PNGReadWrite.hpp"
namespace Slic3r { namespace png {
bool write_rgb_to_file_scaled(const std::string &, size_t, size_t,
                              const std::vector<unsigned char> &, size_t) {
    // Debug-only dump helper; fails loudly rather than silently faking output.
    throw std::runtime_error("OrcaPad: png debug output not supported");
}
}} // namespace Slic3r::png

// --- png decoding (PNGReadWrite.cpp; libpng not ported). OrcaSlicer 2.5's
// texture displacement reads height maps through these. is_png is the real
// check (the 8-byte PNG signature, what png_check_sig compares); decoding
// fails loudly instead of returning a blank image. ---
#include "libslic3r/PNGReadWrite.hpp"
#include <cstring>
namespace Slic3r { namespace png {
bool is_png(const ReadBuf &pngbuf) {
    static const unsigned char signature[8] = {0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A};
    return pngbuf.buf != nullptr && pngbuf.sz >= 8 && std::memcmp(pngbuf.buf, signature, 8) == 0;
}
bool decode_png(IStream &, ImageGreyscale &) {
    throw Slic3r::RuntimeError("OrcaPad: png decoding not supported in this build (dependency not yet ported)");
}
bool decode_colored_png(const ReadBuf &, ImageColorscale &) {
    throw Slic3r::RuntimeError("OrcaPad: png decoding not supported in this build (dependency not yet ported)");
}
}} // namespace Slic3r::png

// --- thumbnails helpers: the REAL GCode/Thumbnails.cpp is compiled into the
// closure (parse + PNG/QOI encode through vendored miniz/qoi; JPEG reaches
// the loud adapter in jpeg_stubs.cpp). No stubs remain here.

// --- rename (utils.cpp wall; zip wrappers are the real miniz_extension.cpp) ---
#include "miniz_extension.hpp"
#include <cerrno>
#include <cstdio>
namespace Slic3r {
// utils.cpp:818 (OrcaSlicer 2.5.3, non-Windows branch), mirrored verbatim.
std::error_code rename_file(const std::string &from, const std::string &to) {
    // rename(2) replaces an existing target atomically; removing it first would
    // leave a window in which the file does not exist at all.
    if (std::rename(from.c_str(), to.c_str()) == 0)
        return {};
    const int err = errno;
    const bool worth_retrying = err != ENOENT && err != EXDEV && err != ENOTDIR && err != EISDIR;
    if (worth_retrying && std::remove(to.c_str()) == 0 && std::rename(from.c_str(), to.c_str()) == 0)
        return {};
    return std::make_error_code(static_cast<std::errc>(err));
}
} // namespace Slic3r

// --- OrcaSlicer 2.5 utils.cpp additions (same wall as above): mirrored
// verbatim from the pinned utils.cpp, non-Windows branches. ---
#include <boost/filesystem.hpp>
#include <boost/log/trivial.hpp>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cmath>
#include <iomanip>
#include <initializer_list>
#include <mutex>
#include <set>
#include <sstream>
#include <string_view>
namespace Slic3r {

// utils.cpp:841
static std::error_code write_whole_file(const std::string &path, std::initializer_list<std::string_view> chunks, bool binary)
{
    errno = 0;
    FILE *file = std::fopen(path.c_str(), binary ? "wb" : "w");
    if (file == nullptr)
        return std::make_error_code(errno != 0 ? static_cast<std::errc>(errno) : std::errc::io_error);
    bool ok = true;
    for (const std::string_view chunk : chunks)
        ok = ok && std::fwrite(chunk.data(), 1, chunk.size(), file) == chunk.size();
    ok = ok && std::fflush(file) == 0;
    const int err = ok ? 0 : errno;
    ok = std::fclose(file) == 0 && ok;
    if (ok)
        return {};
    return std::make_error_code(err != 0 ? static_cast<std::errc>(err) : std::errc::io_error);
}

// utils.cpp:862
static std::error_code write_in_place(const std::string &path, std::initializer_list<std::string_view> chunks, bool binary)
{
    static auto *mutex = new std::mutex();
    std::lock_guard<std::mutex> guard(*mutex);
    return write_whole_file(path, chunks, binary);
}

// utils.cpp:869
std::error_code write_file_atomically(const std::string &path, std::initializer_list<std::string_view> chunks, bool binary)
{
    boost::system::error_code bec;
    const boost::filesystem::file_status target = boost::filesystem::symlink_status(path, bec);
    const bool target_exists = ! bec && boost::filesystem::exists(target);
    if (target_exists && boost::filesystem::is_symlink(target)) {
        const boost::filesystem::path resolved = boost::filesystem::canonical(path, bec);
        if (! bec && boost::filesystem::is_regular_file(resolved, bec))
            return write_file_atomically(resolved.string(), chunks, binary);
    }
    if (target_exists && ! boost::filesystem::is_regular_file(target))
        return write_in_place(path, chunks, binary);

    static std::atomic<unsigned> counter{0};
    const std::string tmp_path = path + "." + std::to_string(get_current_pid()) + "." + std::to_string(counter++) + ".tmp";
    if (const std::error_code ec = write_whole_file(tmp_path, chunks, binary)) {
        std::remove(tmp_path.c_str());
        if (! target_exists)
            return ec;
        BOOST_LOG_TRIVIAL(warning) << "Cannot create a temporary beside " << path << " (" << ec.message() << "); writing in place";
        return write_in_place(path, chunks, binary);
    }
    if (target_exists)
        boost::filesystem::permissions(tmp_path, target.permissions(), bec);
    if (const std::error_code ec = rename_file(tmp_path, path)) {
        std::remove(tmp_path.c_str());
        BOOST_LOG_TRIVIAL(warning) << "Cannot replace " << path << " (" << ec.message() << "); writing in place";
        return write_in_place(path, chunks, binary);
    }
    return {};
}

// utils.cpp:1292
bool is_path_within_root(const std::string &rel_path, const boost::filesystem::path &root)
{
    auto is_separator = [](char c) { return c == '/' || c == '\\'; };
    if (rel_path.empty() || is_separator(rel_path.front()) || (rel_path.size() > 1 && rel_path[1] == ':'))
        return false;
    // The filesystem calls stop at a NUL, so they would act on a shorter path than the one checked here.
    if (rel_path.find('\0') != std::string::npos)
        return false;
    for (size_t start = 0; start <= rel_path.size();) {
        size_t end = start;
        while (end < rel_path.size() && !is_separator(rel_path[end]))
            ++end;
        if (rel_path.compare(start, end - start, "..") == 0)
            return false;
        start = end + 1;
    }
    // Resolve against the canonical root so a symlink inside it cannot lead back out.
    try {
        std::string root_str = boost::filesystem::weakly_canonical(root).string();
        while (!root_str.empty() && (root_str.back() == '/' || root_str.back() == boost::filesystem::path::preferred_separator))
            root_str.pop_back();
        const std::string full_str = boost::filesystem::weakly_canonical(root / rel_path).string();
        return full_str.compare(0, root_str.size(), root_str) == 0 &&
               (full_str.size() == root_str.size() || full_str[root_str.size()] == boost::filesystem::path::preferred_separator);
    } catch (const boost::filesystem::filesystem_error &) {
        return false;
    }
}

// utils.cpp:2333 (non-WIN32 branch)
boost::filesystem::path extended_path(const boost::filesystem::path &path) { return path; }

// utils.cpp:1812
std::string format_diameter_to_str(double diameter, int precision)
{
    double candidates[] = {0.2, 0.4, 0.6, 0.8};
    double best = *std::min_element(std::begin(candidates), std::end(candidates), [diameter](double a, double b) { return std::abs(a - diameter) < std::abs(b - diameter); });
    std::ostringstream oss;
    oss << std::fixed << std::setprecision(precision) << best;
    return oss.str();
}

// (is_vendor_installed reads data_dir() and lives beside that adapter in
// orca_bridge.cpp, so tools linking the engine archive without the bridge
// do not pull the bridge in through this file.)

// utils.cpp:2078
std::set<std::string> vendor_names_in(const boost::filesystem::path &dir)
{
    std::set<std::string> names;
    for (auto &dir_entry : boost::filesystem::directory_iterator(dir)) {
        const auto &path = dir_entry.path();
        if (Slic3r::is_json_file(path.string()) || path.extension() == ".opc")
            names.insert(path.stem().string());
    }
    return names;
}

} // namespace Slic3r

// --- glTF / FBX textured import (blocked on the assimp library, which is
// not part of the closure): the importer's own failure contract — false plus
// a message — so Model::read_from_file reports the file as unreadable. ---
#include "libslic3r/Format/AssimpImport.hpp"
namespace Slic3r {
bool load_assimp_textured_model(const std::string &, TexturedMesh &, std::string *error_message) {
    if (error_message) *error_message = "glTF and FBX import are not available in this build";
    return false;
}
} // namespace Slic3r

// --- temporary_dir: iOS sets TMPDIR to the app container's tmp — real impl ---
namespace Slic3r {
static std::string orcapad_temporary_dir;
void set_temporary_dir(const std::string &path) { orcapad_temporary_dir = path; }
const std::string &temporary_dir() {
    if (orcapad_temporary_dir.empty()) {
        const char *tmp = getenv("TMPDIR");
        orcapad_temporary_dir = tmp ? tmp : "/tmp";
    }
    return orcapad_temporary_dir;
}
} // namespace Slic3r

// --- utils.cpp string/path helpers needed by Format/3mf.cpp + bbs_3mf.cpp.
// utils.cpp itself is not portable (compiled boost::log/locale, real TBB,
// libproc, ObjC++ MacUtils); these bodies are copied VERBATIM from the
// pinned utils.cpp (non-Windows branches) so behaviour is identical.
#include <cstring>
#include <errno.h>
namespace Slic3r {

// utils.cpp:1291
std::string xml_escape(std::string text, bool is_marked /* = false*/)
{
    std::string::size_type pos = 0;
    for (;;)
    {
        pos = text.find_first_of("\"\'&<>", pos);
        if (pos == std::string::npos)
            break;

        std::string replacement;
        switch (text[pos])
        {
        case '\"': replacement = "&quot;"; break;
        case '\'': replacement = "&apos;"; break;
        case '&':  replacement = "&amp;";  break;
        case '<':  replacement = is_marked ? "<" :"&lt;"; break;
        case '>':  replacement = is_marked ? ">" :"&gt;"; break;
        default: break;
        }

        text.replace(pos, 1, replacement);
        pos += replacement.size();
    }

    return text;
}

// utils.cpp:1321
std::string xml_escape_double_quotes_attribute_value(std::string text)
{
    std::string::size_type pos = 0;
    for (;;) {
        pos = text.find_first_of("\"&<\r\n\t", pos);
        if (pos == std::string::npos) break;

        std::string replacement;
        switch (text[pos]) {
        case '\"': replacement = "&quot;"; break;
        case '&': replacement = "&amp;"; break;
        case '<': replacement = "&lt;"; break;
        case '\r': replacement = "&#xD;"; break;
        case '\n': replacement = "&#xA;"; break;
        case '\t': replacement = "&#x9;"; break;
        default: break;
        }

        text.replace(pos, 1, replacement);
        pos += replacement.size();
    }

    return text;
}

// utils.cpp:1346
std::string xml_unescape(std::string s)
{
    std::string ret;
    std::string::size_type i = 0;
    std::string::size_type pos = 0;
    while (i < s.size()) {
        std::string rep;
        if (s[i] == '&') {
            if (s.substr(i, 4) == "&lt;") {
                ret += s.substr(pos, i - pos) + "<";
                i += 4;
                pos = i;
            }
            else if (s.substr(i, 4) == "&gt;") {
                ret += s.substr(pos, i - pos) + ">";
                i += 4;
                pos = i;
            }
            else if (s.substr(i, 5) == "&amp;") {
                ret += s.substr(pos, i - pos) + "&";
                i += 5;
                pos = i;
            }
            else {
                ++i;
            }
        }
        else {
            ++i;
        }
    }

    ret += s.substr(pos);
    return ret;
}

// utils.cpp:1209
std::string string_printf(const char *format, ...)
{
    va_list args1;
    va_start(args1, format);
    va_list args2;
    va_copy(args2, args1);

    static const size_t INITIAL_LEN = 200;
    std::string buffer(INITIAL_LEN, '\0');

    int bufflen = ::vsnprintf(buffer.data(), INITIAL_LEN - 1, format, args1);

    if (bufflen >= int(INITIAL_LEN)) {
        buffer.resize(size_t(bufflen) + 1);
        ::vsnprintf(buffer.data(), buffer.size(), format, args2);
    }

    buffer.resize(bufflen);
    va_end(args2);
    va_end(args1);

    return buffer;
}

// utils.cpp:1162 (non-WIN32 branch)
std::string decode_path(const char *src) { return src; }

// utils.cpp:1251. Upstream returns {} when the name cannot be determined.
// The iOS sandbox forbids inspecting other processes (no /proc, no public
// libproc), so only this process' own name is determinable — exactly the
// upstream failure contract for every other pid.
std::string get_process_name(int pid)
{
    if (pid != 0 && pid != int(::getpid())) return {};
#ifdef __APPLE__
    return getprogname();
#else
    return program_invocation_short_name;
#endif
}

} // namespace Slic3r
