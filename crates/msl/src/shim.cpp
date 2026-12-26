// SPIR-V from rdna::translate::native to MSL with the port's binding model (docs/macos/METAL.md,
// "Resources and binding"; the indices are mirrored in src/lib.rs):
//
// - set 0 (the program's own buffers: SGPR data, resource tables): discrete device buffers,
//   binding b at [[buffer(b)]] for b < 24, bindings 32..34 at 24..26;
// - push constants (128 bytes) at [[buffer(27)]];
// - the bindless heap: set 1's bindings each become their own device argument buffer (tier 2),
//   sampled views (binding 0) at [[buffer(28)]], storage views (1) at 29, samplers (2) at 30.
//   Each is an array of 8-byte resource ids from offset 0; the typed arrays aliasing one binding
//   are views of the same array (SPIRV-Cross's reinterpret casts).

#include "spirv_msl.hpp"
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

using namespace spirv_cross;

static char *dup(const std::string &s) {
    char *p = static_cast<char *>(std::malloc(s.size() + 1));
    std::memcpy(p, s.c_str(), s.size() + 1);
    return p;
}

static constexpr uint32_t PUSH_BUFFER = 27;
static constexpr uint32_t HEAP_BUFFER0 = 28;

// The clip-space W every vertex function exports (`DS_W_LOCATION`), read per vertex by pixel
// functions that need linear barycentrics beside the perspective ones (Metal gives one kind).
static constexpr uint32_t DS_W_LOCATION = 31;

static void replace_all(std::string &s, const std::string &from, const std::string &to) {
    size_t at = 0;
    while ((at = s.find(from, at)) != std::string::npos) {
        s.replace(at, from.size(), to);
        at += to.size();
    }
}

// The line of `s` holding `needle`, as [start, end) with its newline.
static bool line_of(const std::string &s, const std::string &needle, size_t &a, size_t &b) {
    size_t at = s.find(needle);
    if (at == std::string::npos) return false;
    a = s.rfind('\n', at);
    a = a == std::string::npos ? 0 : a + 1;
    b = s.find('\n', at);
    b = b == std::string::npos ? s.size() : b + 1;
    return true;
}

// Per-vertex inputs (PerVertexKHR arrays of 3, named `ds_pv<id>` before the compile, `ds_pvf<id>`
// where the translation reads a flat-shaded attribute there): SPIRV-Cross declares them as three
// flattened members and copies them into a local array.
//
// `vertex_value<T>` (MSL 4.0) reads garbage on macOS 27.2 with an M3 Max (each `get` a denormal,
// 2026-12-15), so by default each vertex's value is the pixel's interpolated one: the title's
// own sums of them, P0 + i*(P1-P0) + j*(P2-P0) for an interpolated attribute and
// b0*P0 + i*P1 + j*P2 for a flat one, come out the same, their weights adding up to one. A flat
// attribute's raw 32 bits hold two halves the title interpolates itself (`v_fma_mix_f32`, e.g.
// foliage UVs): the vertex stage hands their halves apart at locations 64+2L and 65+2L
// (`pad_outputs` in vkmtl), interpolated, and the pixel stage packs them again. `VKM_PV=vv`:
// `vertex_value` as before.
static bool pv_vertex_value() {
    const char *pv = getenv("VKM_PV");
    return pv && !strcmp(pv, "vv");
}

static bool patch_per_vertex(std::string &msl, const std::vector<std::string> &names, std::string &err) {
    static const char *which[3] = {"first", "second", "third"};
    bool vv = pv_vertex_value();
    bool unhalf = false;
    std::vector<std::pair<std::string, std::string>> own; // (a half's name here, the input it already is)
    auto half = [&](const std::string &m) {
        for (auto &o : own)
            if (o.first == m) return o.second;
        return m;
    };
    for (auto &n : names) {
        size_t a, b;
        if (!line_of(msl, " " + n + "_0 [[", a, b)) {
            err = "per-vertex input " + n + " not found in the MSL";
            return false;
        }
        std::string line = msl.substr(a, b - a);
        size_t ind = line.find_first_not_of(' ');
        size_t sp = line.find(' ', ind);
        std::string ty = line.substr(ind, sp - ind);
        if (vv) {
            msl.replace(a, b - a, line.substr(0, ind) + "vertex_value<" + ty + ">" + line.substr(sp));
        } else if (n.compare(0, 6, "ds_pvf") == 0) {
            size_t u = line.find("[[user(locn");
            if (u == std::string::npos) {
                err = "per-vertex input " + n + " without a location";
                return false;
            }
            unsigned loc = unsigned(strtoul(line.c_str() + u + 11, nullptr, 10));
            std::string pad = line.substr(0, ind);
            std::string uty = "uint" + ty.substr(5); // (float4: uint4)
            // (A half the translation reads itself, `rdna`'s `pv_part`, is an input already.)
            std::string halves;
            for (unsigned h = 0; h < 2; h++) {
                std::string at = " [[user(locn" + std::to_string(64 + 2 * loc + h) + ")]];", mine = n + "_h" + std::to_string(h);
                size_t have = msl.find(at);
                if (have == std::string::npos) {
                    halves += pad + ty + " " + mine + at + "\n";
                } else {
                    size_t nb = msl.rfind(' ', have - 1) + 1;
                    own.push_back({mine, msl.substr(nb, have - nb)});
                }
            }
            msl.replace(a, b - a, halves + pad + uty + " " + n + "_r [[user(locn" + std::to_string(128 + loc) + "), flat]];\n");
            unhalf = true;
        }
        for (int k = 1; k < 3; k++) {
            if (line_of(msl, " " + n + "_" + std::to_string(k) + " [[", a, b)) msl.erase(a, b - a);
        }
        for (int k = 0; k < 3; k++) {
            std::string from = "in." + n + "_" + std::to_string(k) + ";";
            if (vv)
                replace_all(msl, from, "in." + n + "_0.get(vertex_index::" + which[k] + ");");
            else if (n.compare(0, 6, "ds_pvf") == 0)
                replace_all(msl, from, "ds_unhalf(in." + half(n + "_h0") + ", in." + half(n + "_h1") + ", in." + n + "_r);");
            else if (k)
                replace_all(msl, from, "in." + n + "_0;");
        }
    }
    if (unhalf) {
        size_t at = msl.find("struct main0_in");
        if (at == std::string::npos) {
            err = "no main0_in for the per-vertex halves";
            return false;
        }
        msl.insert(at, "// A flat attribute's two halves, interpolated apart, packed again; the provoking vertex's raw\n"
                       "// bits where a half is not a finite number (bytes, not halves: 0xFF.. is a NaN half).\n"
                       "static inline float ds_unhalf(float l, float h, uint r) { return isfinite(l) && isfinite(h) ? as_type<float>(half2(half(l), half(h))) : as_type<float>(r); }\n"
                       "static inline float2 ds_unhalf(float2 l, float2 h, uint2 r) { return float2(ds_unhalf(l.x, h.x, r.x), ds_unhalf(l.y, h.y, r.y)); }\n"
                       "static inline float3 ds_unhalf(float3 l, float3 h, uint3 r) { return float3(ds_unhalf(l.x, h.x, r.x), ds_unhalf(l.y, h.y, r.y), ds_unhalf(l.z, h.z, r.z)); }\n"
                       "static inline float4 ds_unhalf(float4 l, float4 h, uint4 r) { return float4(ds_unhalf(l.x, h.x, r.x), ds_unhalf(l.y, h.y, r.y), ds_unhalf(l.z, h.z, r.z), ds_unhalf(l.w, h.w, r.w)); }\n\n");
    }
    return true;
}

// Splits a parameter list at its top-level commas.
static std::vector<std::string> split_params(const std::string &s) {
    std::vector<std::string> v;
    int depth = 0;
    size_t start = 0;
    for (size_t i = 0; i < s.size(); i++) {
        char c = s[i];
        if (c == '<' || c == '(' || c == '[') depth++;
        else if (c == '>' || c == ')' || c == ']') depth--;
        else if (c == ',' && depth == 0) {
            v.push_back(s.substr(start, i - start));
            start = i + 1;
        }
    }
    if (start < s.size()) v.push_back(s.substr(start));
    for (auto &p : v) {
        size_t a = p.find_first_not_of(' '), b = p.find_last_not_of(' ');
        p = a == std::string::npos ? "" : p.substr(a, b - a + 1);
    }
    return v;
}

// A rect list's vertex stage (Metal has no geometry stage; the Vulkan path's is
// `rdna::translate::gs::rect_list_gs`): the translated function becomes `ds_vs`, and the entry
// point draws rectangle r of the draw as vertices 6r..6r+5, the triangles (v0, v1, v2) and
// (v2, v1, v3) of the title's triangle (v0, v1, v2) = vertices 3r..3r+2, with v3 = v1 + v2 - v0 for
// the position and every output (as the geometry stage computes it). The draw's vertex count is
// 2x the title's (6 per 3).
// The draw's index in a multi-draw (`gl_DrawID`): SPIRV-Cross reads it from a buffer of its own
// (`spvDrawIndex`), at an index set 0's bindings already hold, and nothing wrote it there: each
// draw of a multi-draw read another's data (the title's culled draws: their vertices flew across
// the screen, the depth pass's black bars, the shadow map's dark scene). It is read from the
// push constants' word 63 instead (`VKM_DRAW_ID_WORD`: vkmtl writes each draw's index there).
static bool patch_draw_index(std::string &msl, std::string &err) {
    size_t at = msl.find("constant uint* spvDrawIndex [[buffer(");
    if (at == std::string::npos) return true;
    size_t end = msl.find(")]]", at);
    if (end == std::string::npos) {
        err = "spvDrawIndex without its buffer";
        return false;
    }
    end += 3;
    // (The push constants' parameter, if the stage has one: `constant T& name [[buffer(27)]]`.)
    std::string push;
    size_t pb = msl.find(" [[buffer(" + std::to_string(PUSH_BUFFER) + ")]]");
    if (pb != std::string::npos) {
        size_t ns = msl.rfind(' ', pb - 1);
        push = msl.substr(ns + 1, pb - ns - 1);
    }
    if (push.empty()) {
        msl.replace(at, end - at, "constant uint* ds_push_words [[buffer(" + std::to_string(PUSH_BUFFER) + ")]]");
        replace_all(msl, "*spvDrawIndex", "ds_push_words[63]");
    } else {
        size_t a = at, b = end;
        if (msl.compare(b, 2, ", ") == 0) b += 2;
        else if (a >= 2 && msl.compare(a - 2, 2, ", ") == 0) a -= 2;
        msl.erase(a, b - a);
        replace_all(msl, "*spvDrawIndex", "(reinterpret_cast<constant uint*>(&" + push + "))[63]");
    }
    return true;
}

static bool rect_wrap(std::string &msl, std::string &err) {
    const std::string head = "vertex main0_out main0(";
    size_t at = msl.find(head);
    if (at == std::string::npos) {
        err = "rect list: no vertex entry point";
        return false;
    }
    size_t close = msl.find(")\n{", at);
    if (close == std::string::npos) {
        err = "rect list: entry point's parameters not found";
        return false;
    }
    std::vector<std::string> params = split_params(msl.substr(at + head.size(), close - at - head.size()));
    std::string plain, names;
    bool has_vid = false;
    for (auto &p : params) {
        size_t attr = p.find(" [[");
        std::string decl = attr == std::string::npos ? p : p.substr(0, attr);
        size_t sp = decl.find_last_of(" &*");
        std::string name = decl.substr(sp + 1);
        if (!plain.empty()) {
            plain += ", ";
            names += ", ";
        }
        plain += decl;
        if (name == "gl_VertexIndex") {
            has_vid = true;
            names += "VID";
        } else {
            names += name;
        }
    }
    if (!has_vid) {
        err = "rect list: the vertex stage does not read its vertex index";
        return false;
    }
    // The outputs to combine.
    std::vector<std::string> members;
    size_t so = msl.find("struct main0_out\n{\n");
    if (so == std::string::npos) {
        err = "rect list: no output struct";
        return false;
    }
    size_t se = msl.find("};", so);
    std::string body = msl.substr(so, se - so);
    size_t ln = body.find("{\n") + 2;
    while (ln < body.size()) {
        size_t e = body.find('\n', ln);
        if (e == std::string::npos) break;
        std::string l = body.substr(ln, e - ln);
        size_t attr = l.find(" [[");
        if (attr != std::string::npos) {
            std::string decl = l.substr(0, attr);
            members.push_back(decl.substr(decl.find_last_of(' ') + 1));
        }
        ln = e + 1;
    }
    std::string entry = msl.substr(at, close - at + 1);
    msl.replace(at, close - at + 1, "static inline main0_out ds_vs(" + plain + ")");
    std::string w = "\n\n" + entry + "\n{\n";
    w += "    uint ds_r = gl_VertexIndex / 6u, ds_c = gl_VertexIndex % 6u;\n";
    w += "    // (Corners: v0 v1 v2, v2 v1 v3.)\n";
    w += "    uint ds_k = ds_c < 3u ? ds_c : (ds_c == 3u ? 2u : (ds_c == 4u ? 1u : 3u));\n";
    w += "    uint ds_v0 = ds_r * 3u;\n";
    auto call = [&](const std::string &vid) {
        std::string n = names;
        replace_all(n, "VID", vid);
        return "ds_vs(" + n + ")";
    };
    w += "    if (ds_k < 3u)\n        return " + call("ds_v0 + ds_k") + ";\n";
    w += "    main0_out a = " + call("ds_v0") + ";\n";
    w += "    main0_out b = " + call("ds_v0 + 1u") + ";\n";
    w += "    main0_out c = " + call("ds_v0 + 2u") + ";\n";
    w += "    main0_out out = b;\n";
    for (auto &m : members) w += "    out." + m + " = b." + m + " + c." + m + " - a." + m + ";\n";
    w += "    return out;\n}\n";
    size_t end = msl.find("\n}\n", at);
    msl.insert(end + 3, w);
    return true;
}

static int set0_buffer(uint32_t b) {
    if (b < 24) return int(b);
    if (b >= 32 && b < 35) return int(24 + b - 32);
    return -1;
}

extern "C" {

// Flags.
enum : uint32_t {
    // MSL 4.0 (vertex_value) instead of 3.2.
    DS_MSL_V4 = 1u << 0,
    // Vertex stage of a rect-list draw: wrapped to draw each rectangle as two triangles, 6
    // vertices (`rect_wrap`).
    DS_MSL_RECT = 1u << 1,
    // Vertex stage: position y negated (Vulkan's viewport convention on Metal).
    DS_MSL_FLIP_Y = 1u << 2,
    // Vertex stage of a point-list pipeline: the point size written (1 unless the stage writes it).
    DS_MSL_POINTS = 1u << 3,
};

// Translates `n` words; 0 and *out (MSL) on success, else nonzero and *err. Free both with
// ds_msl_free.
int ds_spv_to_msl(const uint32_t *words, size_t n, uint32_t flags, char **out, char **err) {
    *out = nullptr;
    *err = nullptr;
    try {
        CompilerMSL c(words, n);
        auto model = c.get_execution_model();

        CompilerMSL::Options o = c.get_msl_options();
        o.platform = CompilerMSL::Options::macOS;
        if (flags & DS_MSL_V4)
            o.set_msl_version(4, 0);
        else
            o.set_msl_version(3, 2);
        o.argument_buffers = true;
        o.argument_buffers_tier = CompilerMSL::Options::ArgumentBuffersTier::Tier2;
        o.pad_fragment_output_components = true;
        // (Vulkan's framebuffer y points down, Metal's NDC y up: a vertex stage's position y
        // negated, the viewport then given as Vulkan's, either sign of its height.)
        // (Point lists: Metal needs the point size written.)
        if (flags & DS_MSL_POINTS) {
            o.enable_point_size_builtin = true;
            o.enable_point_size_default = true;
            o.default_point_size = 1.0f;
        }
        c.set_msl_options(o);
        if (flags & DS_MSL_FLIP_Y) {
            auto co = c.get_common_options();
            co.vertex.flip_vert_y = true;
            c.set_common_options(co);
        }

        ShaderResources r = c.get_shader_resources();

        // Pixel stage: per-vertex inputs and the linear barycentrics (see the patches above).
        std::vector<std::string> per_vertex;
        bool linear_from_w = false;
        if (model == spv::ExecutionModelFragment) {
            bool persp = false;
            uint32_t lin = 0;
            for (auto &res : r.builtin_inputs) {
                if (res.builtin == spv::BuiltInBaryCoordKHR) persp = true;
                if (res.builtin == spv::BuiltInBaryCoordNoPerspKHR) lin = res.resource.id;
            }
            for (auto &res : r.stage_inputs) {
                if (!c.has_decoration(res.id, spv::DecorationPerVertexKHR)) continue;
                c.unset_decoration(res.id, spv::DecorationPerVertexKHR);
                bool flat = c.get_name(res.id) == "ds_pvflat";
                std::string n = (flat ? "ds_pvf" : "ds_pv") + std::to_string(uint32_t(res.id));
                c.set_name(res.id, n);
                per_vertex.push_back(n);
            }
            if (persp && lin) {
                c.unset_decoration(lin, spv::DecorationBuiltIn);
                c.set_decoration(lin, spv::DecorationLocation, DS_W_LOCATION);
                c.set_name(lin, "ds_bl");
                linear_from_w = true;
            }
            if ((!per_vertex.empty() || linear_from_w) && !(flags & DS_MSL_V4) && pv_vertex_value()) {
                *err = dup("per-vertex inputs need MSL 4.0");
                return 3;
            }
        }

        // The heap's bindings, each its own set (1 + binding) at binding 0.
        auto move_heap = [&](const SmallVector<Resource> &v) {
            for (auto &res : v) {
                if (c.get_decoration(res.id, spv::DecorationDescriptorSet) != 1) continue;
                uint32_t b = c.get_decoration(res.id, spv::DecorationBinding);
                c.set_decoration(res.id, spv::DecorationDescriptorSet, 1 + b);
                c.set_decoration(res.id, spv::DecorationBinding, 0);
            }
        };
        move_heap(r.separate_images);
        move_heap(r.storage_images);
        move_heap(r.separate_samplers);
        move_heap(r.sampled_images);

        c.add_discrete_descriptor_set(0);
        for (uint32_t s = 1; s <= 3; s++) {
            c.set_argument_buffer_device_address_space(s, true);
            MSLResourceBinding ab;
            ab.stage = model;
            ab.desc_set = s;
            ab.binding = kArgumentBufferBinding;
            ab.msl_buffer = HEAP_BUFFER0 + s - 1;
            c.add_msl_resource_binding(ab);
            MSLResourceBinding e;
            e.stage = model;
            e.desc_set = s;
            e.binding = 0;
            e.count = 0;
            e.msl_buffer = 0;
            e.msl_texture = 0;
            e.msl_sampler = 0;
            c.add_msl_resource_binding(e);
        }

        auto bind0 = [&](const SmallVector<Resource> &v) -> bool {
            for (auto &res : v) {
                if (c.get_decoration(res.id, spv::DecorationDescriptorSet) != 0) continue;
                uint32_t b = c.get_decoration(res.id, spv::DecorationBinding);
                int m = set0_buffer(b);
                if (m < 0) {
                    *err = dup("set 0 binding " + std::to_string(b) + " has no buffer index");
                    return false;
                }
                MSLResourceBinding rb;
                rb.stage = model;
                rb.desc_set = 0;
                rb.binding = b;
                rb.msl_buffer = uint32_t(m);
                c.add_msl_resource_binding(rb);
            }
            return true;
        };
        if (!bind0(r.storage_buffers) || !bind0(r.uniform_buffers)) return 2;
        // (Set 0's images and samplers, the runtime's own kernels' (the upscaler's): texture and
        // sampler index = the binding, as vkmtl binds them, `vkm_CmdBindDescriptorSets`.)
        auto bind0_tex = [&](const SmallVector<Resource> &v, bool sampler) {
            for (auto &res : v) {
                if (c.get_decoration(res.id, spv::DecorationDescriptorSet) != 0) continue;
                uint32_t b = c.get_decoration(res.id, spv::DecorationBinding);
                MSLResourceBinding rb;
                rb.stage = model;
                rb.desc_set = 0;
                rb.binding = b;
                if (sampler) rb.msl_sampler = b;
                else rb.msl_texture = b, rb.msl_sampler = b;
                c.add_msl_resource_binding(rb);
            }
        };
        bind0_tex(r.storage_images, false);
        bind0_tex(r.separate_images, false);
        bind0_tex(r.sampled_images, false);
        bind0_tex(r.separate_samplers, true);

        MSLResourceBinding pc;
        pc.stage = model;
        pc.desc_set = kPushConstDescSet;
        pc.binding = kPushConstBinding;
        pc.msl_buffer = PUSH_BUFFER;
        c.add_msl_resource_binding(pc);

        std::string msl = c.compile();
        std::string perr;
        if (!patch_per_vertex(msl, per_vertex, perr)) {
            *err = dup(perr);
            return 4;
        }
        if (linear_from_w && !pv_vertex_value()) {
            // (Metal's own linear kind: `center_no_perspective` beside the perspective one.)
            size_t a, b;
            if (!line_of(msl, " ds_bl [[", a, b)) {
                *err = dup("linear barycentrics input not found in the MSL");
                return 4;
            }
            std::string line = msl.substr(a, b - a);
            size_t at = line.find(" [[");
            msl.replace(a, b - a, line.substr(0, at) + " [[barycentric_coord, center_no_perspective]];\n");
        } else if (linear_from_w) {
            size_t a, b;
            if (!line_of(msl, " ds_bl [[", a, b)) {
                *err = dup("linear barycentrics input not found in the MSL");
                return 4;
            }
            std::string line = msl.substr(a, b - a);
            size_t ind = line.find_first_not_of(' ');
            msl.replace(a, b - a, line.substr(0, ind) + "vertex_value<float> ds_w [[user(locn" + std::to_string(DS_W_LOCATION) + ")]];\n");
            // (The perspective kind's member, as SPIRV-Cross names it: gl_BaryCoordEXT.)
            std::string bp = "gl_BaryCoordEXT";
            if (line_of(msl, "[[barycentric_coord", a, b)) {
                std::string l = msl.substr(a, b - a);
                size_t e = l.find(" [[barycentric_coord");
                size_t s0 = l.rfind(' ', e - 1);
                bp = l.substr(s0 + 1, e - s0 - 1);
            }
            replace_all(msl, "in.ds_bl", "ds_linear(in." + bp + ", in.ds_w)");
            size_t at = msl.find("struct main0_in");
            msl.insert(at, "// Linear barycentrics from the perspective ones and each vertex's clip W.\n"
                           "static inline float3 ds_linear(float3 p, vertex_value<float> w)\n{\n"
                           "    float3 l = p * float3(w.get(vertex_index::first), w.get(vertex_index::second), w.get(vertex_index::third));\n"
                           "    return l / (l.x + l.y + l.z);\n}\n\n");
        }
        if (!patch_draw_index(msl, perr)) {
            *err = dup(perr);
            return 6;
        }
        if (model == spv::ExecutionModelVertex && (flags & DS_MSL_RECT) && !rect_wrap(msl, perr)) {
            *err = dup(perr);
            return 5;
        }
        // Vertex stage: clip W for the pixel stages above.
        if (model == spv::ExecutionModelVertex && pv_vertex_value() && msl.find("gl_Position [[position") != std::string::npos) {
            size_t a, b;
            if (line_of(msl, "gl_Position [[position", a, b)) {
                std::string line = msl.substr(a, b - a);
                size_t ind = line.find_first_not_of(' ');
                msl.insert(b, line.substr(0, ind) + "float ds_w [[user(locn" + std::to_string(DS_W_LOCATION) + ")]];\n");
                replace_all(msl, "return out;", "out.ds_w = out.gl_Position.w;\n    return out;");
            }
        }
        // The translator decorates every float add, subtract and multiply NoContraction (the
        // hardware rounds each), which SPIRV-Cross writes as calls of `[[clang::optnone]]`
        // helpers (spvFMul = fma(l, r, 0), spvFAdd = fma(1, l, r), ...). optnone keeps them real
        // function calls in the AIR: 2,066 calls in csaa75, a GPU call each (registers saved, a
        // stack). Without it each is inlined as the same single fma, rounded the same: the results
        // bit for bit as before. (Metal's safe math mode does not fold fma(l, r, 0) into a
        // multiply: -0 differs.)
        replace_all(msl, "[[clang::optnone]] ", "");
        *out = dup(msl);
        return 0;
    } catch (const std::exception &e) {
        *err = dup(e.what());
        return 1;
    }
}

void ds_msl_free(char *p) { std::free(p); }

// The translator's build (`build.rs`: a hash of SPIRV-Cross's and this file's sources).
unsigned long long ds_msl_build(void) { return DS_MSL_BUILD; }
}
