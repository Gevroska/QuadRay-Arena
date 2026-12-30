# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise static world extraction on the CPU with synthetic renderer inputs."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


SOURCE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include <assert.h>
#include <math.h>
#include <stddef.h>
#include "world_bus.h"

// Keep the real packet layout. Lower the producer limits to hit both boundaries
// with a few triangles, leaving space for a sentinel beyond the last write.
#undef QR_WORLD_TRIANGLES
#undef QR_WORLD_MATERIALS
#define QR_WORLD_TRIANGLES 10u
#define QR_WORLD_MATERIALS 2u

// Only the fields consumed by the extractor. No renderer headers or view state.
#define QR_TEXTURES 8192
enum { MAX_MAP_DRAW_SURFS = 64, MAX_MAP_DRAW_VERTS = 256, MAX_MAP_DRAW_INDEXES = 512,
       MAX_FACE_POINTS = 16, MAX_GRID_SIZE = 8, MAX_SHADER_STAGES = 8, TR_MAX_TEXMODS = 4,
       NUM_TEXTURE_BUNDLES = 2, TCGEN_TEXTURE = 1, TCGEN_ENVIRONMENT_MAPPED = 2,
       TCGEN_LIGHTMAP = 3, GL_ADD = 0x104,
       SS_OPAQUE = 3, SS_SEE_THROUGH = 5, SS_BLEND0 = 9, SS_BLEND1 = 10 };
enum { GLS_ATEST_GT_0 = 0x10000000, GLS_ATEST_LT_80 = 0x20000000, GLS_ATEST_GE_80 = 0x40000000,
       GLS_ATEST_BITS = 0x70000000, GLS_SRCBLEND_BITS = 0x0f, GLS_DSTBLEND_BITS = 0xf0,
       GLS_SRCBLEND_ONE = 0x02, GLS_DSTBLEND_ONE = 0x20, GLS_DSTBLEND_SRC_ALPHA = 0x50,
       GLS_SRCBLEND_DST_COLOR = 3, GLS_DSTBLEND_ZERO = 0x10, GLS_DSTBLEND_ONE_MINUS_DST_ALPHA = 0x80,
       GLS_SRCBLEND_ZERO = 1, GLS_DSTBLEND_SRC_COLOR = 0x30, GLS_DSTBLEND_ONE_MINUS_SRC_COLOR = 0x40,
       GL_MODULATE = 0x2100,
       GLS_DEPTHMASK_TRUE = 0x100, GLS_DEPTHFUNC_EQUAL = 0x20000,
       GLS_SRCBLEND_SRC_ALPHA = 0x05, GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA = 0x60 };
enum { IMGFLAG_CLAMPTOEDGE = 0x40 };
typedef struct { unsigned texnum, flags; } image_t;
enum { TMOD_SCROLL = 1, TMOD_TURBULENT, TMOD_SCALE, TMOD_ROTATE, TMOD_STRETCH,
       TMOD_TRANSFORM, TMOD_ENTITY_TRANSLATE };
enum { GF_SIN = 1, GF_SQUARE };
typedef struct {
    int type;
    float scroll[2], scale[2], rotateSpeed, matrix[2][2], translate[2];
    struct { float base, amplitude, phase, frequency; int func; } wave;
} texModInfo_t;
typedef struct {
    image_t *image[2];
    int isLightmap, isVideoMap, numTexMods, tcGen, numImageAnimations;
    texModInfo_t *texMods;
} textureBundle_t;
typedef struct { float base, amplitude, phase, frequency; int func; } waveForm_t;
enum { CGEN_IDENTITY = 0, CGEN_VERTEX = 1, CGEN_WAVEFORM = 2, CGEN_IDENTITY_LIGHTING = 3,
       AGEN_IDENTITY = 0, AGEN_SKIP = 1, AGEN_VERTEX = 2, AGEN_LIGHTING_SPECULAR = 3 };
typedef struct {
    unsigned stateBits;
    textureBundle_t bundle[NUM_TEXTURE_BUNDLES];
    int rgbGen, alphaGen, active, isDetail;
    waveForm_t rgbWave;
} shaderStage_t;
typedef struct shader {
    shaderStage_t *stages[MAX_SHADER_STAGES];
    struct shader *remappedShader;
    float sort;
    double timeOffset, clampTime;
    unsigned qr_surface_light;
    float qr_sun_direction[3], qr_sun_irradiance[3];
    int qr_sun_state;
    int isSky, numUnfoggedPasses, numDeforms, defaultShader, multitextureEnv, polygonOffset;
    char name[64];
} shader_t;
typedef enum { SF_FACE, SF_TRIANGLES, SF_GRID, SF_SKIP } surfaceType_t;
typedef struct { surfaceType_t *data; shader_t *shader; } msurface_t;
typedef struct { msurface_t *firstSurface; int numSurfaces; } bmodel_t;
typedef struct { float xyz[3], st[2], normal[3]; } drawVert_t;
typedef struct {
    surfaceType_t surfaceType;
    struct { float normal[3]; } plane;
    int numPoints, numIndices, ofsIndices;
    float points[3][8];
    int indices[3];
} srfSurfaceFace_t;
typedef struct {
    surfaceType_t surfaceType;
    int numVerts, numIndexes;
    int *indexes;
    drawVert_t *verts;
} srfTriangles_t;
typedef struct { surfaceType_t surfaceType; int width, height; drawVert_t verts[9]; } srfGridMesh_t;

// Model the renderer's shared token buffer, including quoted origin triples.
#include <stdio.h>
#include <string.h>
#define SS_PORTAL 1
#define Q_stricmp strcmp
static char *entities;
#define QR_WORLD_PORTALS entities
static char *COM_Parse(char **s) {
    static char token[128];
    char *start = *s;
    while (*start == ' ') ++start;
    token[0] = 0;
    if (!*start) {
        *s = NULL;
        return token;
    }
    int quoted = *start == '"';
    start += quoted;
    size_t n = strcspn(start, quoted ? "\"" : " ");
    if (n >= sizeof(token)) { *s = NULL; return token; }
    memcpy(token, start, n);
    token[n] = 0;
    *s = start + n + (quoted && start[n]);
    return token;
}
#define QR_MATERIAL_USE(shader) ((unsigned)(shader)->name[0])
#include "world_extract.h"
#include "sun_parser.h"
#ifdef _WIN32
#define MARK_CASECMP _stricmp
#else
#include <strings.h>
#define MARK_CASECMP strcasecmp
#endif
#undef Q_stricmp
#define Q_stricmp MARK_CASECMP
#include "player_mark.h"

static QRWorld world;
static unsigned texture_ids[65536] = {[7] = 12, [8] = 98, [65535] = 31};

static int extract(const bmodel_t *model) {
    memset(&world, 0, offsetof(QRWorld, vertices));
    world.state = 1;
    world.generation = 17;
    int ok = qr_extract_world(&world, model, texture_ids);
    assert(world.state == 1 && world.generation == 17);
    return ok;
}

static void no_sun(const bmodel_t *model) {
    float direction[3] = {1, 2, 3}, rgb[3] = {4, 5, 6};
    assert(!qr_world_sun(model, direction, rgb));
    for (int i = 0; i < 3; ++i) assert(!direction[i] && !rgb[i]);
}

static void check_sun_parser(void) {
    const char *invalid[] = {NULL, "", "bogus", "-", "e2", ".e1", "2x", "0x10", "0.1.2",
                             "1e", "1e+", "1e9999", "1e-9999", "1e40", "NaN", "inf", "1 2"};
    errno = EDOM;
    for (size_t i = 0; i < sizeof invalid / sizeof *invalid; ++i)
        assert(!qr_sun_number(invalid[i], 1) && errno == EDOM);
    assert(qr_sun_number("+.25", 0) && qr_sun_number("2.55e2", 0));
    assert(qr_sun_number("-45", 1) && !qr_sun_number("-45", 0));
    surfaceType_t face = SF_FACE;
    shader_t sky = {.isSky = 1};
    msurface_t surface = {&face, &sky};
    bmodel_t model = {&surface, 1};
    float direction[3], rgb[3];
    const float axis[3] = {1, 0, 0}, other[3] = {0, 1, 0}, light[3] = {255, 0, 0};
    qr_sun_note(&sky, 1, axis, light);
    qr_sun_note(&sky, 1, axis, light);
    assert(qr_world_sun(&model, direction, rgb) && direction[0] == 1 && rgb[0] == 1);
    qr_sun_note(&sky, 1, other, light);
    qr_sun_note(&sky, 1, axis, light);
    no_sun(&model);
    sky = (shader_t){.isSky = 1};
    qr_sun_note(&sky, qr_sun_number("bogus", 1), axis, light);
    qr_sun_note(&sky, 1, axis, light);
    no_sun(&model);
    sky = (shader_t){.isSky = 1};
    qr_sun_note(&sky, 1, axis, light);
    qr_sun_note(&sky, 1, axis, other);
    no_sun(&model);
}

static void check_sun(void) {
    surfaceType_t face = SF_FACE, mesh = SF_TRIANGLES, grid = SF_GRID, skip = SF_SKIP;
    shader_t sky = {.isSky = 1, .qr_sun_direction = {-0.60012f, 0, 0.80016f},
                    .qr_sun_irradiance = {510, 0, 127.5f}};
    shader_t none = {.isSky = 1}, opaque = sky, other = sky;
    opaque.isSky = 0;
    msurface_t surfaces[] = {{&face, &opaque}, {&skip, &sky}, {&mesh, &none}, {&grid, &other}};
    bmodel_t model = {surfaces, 3};
    float direction[3], rgb[3];
    no_sun(NULL);
    no_sun(&model); // Ignore non-sky directives and unsupported surfaces.
    opaque.remappedShader = &sky;
    sky.remappedShader = &none; // Resolve exactly one link.
    model.numSurfaces = 4;
    other.qr_sun_direction[0] = -0.6f;
    other.qr_sun_direction[2] = 0.8f;
    assert(qr_world_sun(&model, direction, rgb));
    assert(fabsf(direction[0] + 0.6f) < 1e-6f && !direction[1] &&
           fabsf(direction[2] - 0.8f) < 1e-6f);
    assert(rgb[0] == 2 && !rgb[1] && rgb[2] == 0.5f);
    other.qr_sun_direction[2] *= -1;
    no_sun(&model);
    other.qr_sun_direction[2] *= -1;
    other.qr_sun_irradiance[0] += 1;
    no_sun(&model);
    other.qr_sun_irradiance[0] = NAN;
    no_sun(&model);
    opaque.remappedShader = NULL;
    other.remappedShader = &opaque;
    no_sun(&model);
    other.remappedShader = NULL;
    other.qr_sun_irradiance[0] = 65504.0f * 255;
    assert(qr_world_sun(&model, direction, rgb) && rgb[0] == 65504.0f);
    const float invalid[] = {-1, NAN, INFINITY, 65504.0f * 255 + 1};
    for (size_t i = 0; i < sizeof invalid / sizeof *invalid; ++i) {
        other.qr_sun_irradiance[0] = invalid[i];
        no_sun(&model);
    }
    other.qr_sun_irradiance[0] = 1;
    other.qr_sun_direction[0] = NAN;
    no_sun(&model);
    other.qr_sun_direction[0] = 0;
    no_sun(&model);
    other.qr_sun_direction[2] = 0;
    no_sun(&model);
    other.qr_sun_direction[2] = 1;
    surfaces[0].data = NULL;
    no_sun(&model);
    model.numSurfaces = MAX_MAP_DRAW_SURFS + 1;
    no_sun(&model);
}

static void check_unlayered(const shader_t *shader) {
    QRWorldMaterial material, original;
    QRWorldUV uv;
    assert(qr_world_material(shader, texture_ids, &material, &uv) == 1);
    assert(!memcmp(&uv, &(QRWorldUV){0}, sizeof(uv)));
    assert(qr_world_source(shader, texture_ids, &original) == 1);
    assert(!(material.flags & 0xfffcu) && material.flags == original.flags);
    assert(material.texture == original.texture && material.cutoff == original.cutoff);
}

static void check_base_uv(const bmodel_t *model, QRWorldUV expected) {
    assert(extract(model) && world.materials == 1 && world.approximate == 1);
    assert(world.table[0].texture == 12 && world.table[0].flags == (1u | 31u << 2));
    assert(!memcmp(&world.uv[0], &expected, sizeof(expected)));
    assert(world.vertices[0].uv[0] == -2.5f && world.vertices[0].uv[1] == 3.25f);

    // Exercise every valid and malformed modifier chain without a cover too.
    shader_t single = *qr_world_shader(model->firstSurface->shader);
    single.numUnfoggedPasses = 1;
    msurface_t surface = {model->firstSurface->data, &single};
    assert(extract(&(bmodel_t){&surface, 1}) && world.materials == 1);
    unsigned flags = single.stages[0]->bundle[0].numTexMods ? 1u : 0u;
    if (memcmp(&expected, &(QRWorldUV){0}, sizeof(expected))) flags |= QR_WORLD_BASE_UV;
    assert(world.table[0].texture == 12 && world.table[0].flags == flags);
    assert(world.approximate == (flags & 1u));
    assert(!memcmp(&world.uv[0], &expected, sizeof(expected)));
}

static void check_uv_modifiers(surfaceType_t *face) {
    image_t background = {7, 0}, cover = {65535, 0};
    texModInfo_t mods[] = {
        {.type = TMOD_SCROLL, .scroll = {0.25f, -0.5f}},
        {.type = TMOD_TURBULENT, .wave = {0, 0.125f, -0.75f, 4, GF_SIN}},
        {.type = TMOD_SCALE, .scale = {-2, 0.5f}}
    };
    shaderStage_t base = {.bundle = {{.image = {&background}, .tcGen = TCGEN_TEXTURE,
                                      .texMods = mods, .numTexMods = 3}}};
    shaderStage_t alpha = {.stateBits = 0x65,
                           .bundle = {{.image = {&cover}, .tcGen = TCGEN_TEXTURE}}};
    shader_t shader = {.sort = SS_OPAQUE, .numUnfoggedPasses = 2,
                       .timeOffset = -1.25, .stages = {&base, &alpha}};
    shader_t proxy = {.remappedShader = &shader, .timeOffset = 5, .clampTime = 1};
    shader_t other = shader;
    other.timeOffset = 2;
    msurface_t surfaces[] = {{face, &proxy}, {face, &other}, {face, &shader}};
    bmodel_t model = {surfaces, 1};
    QRWorldUV inactive = {0};
    QRWorldUV full = {{0.25f, -0.5f}, {-2, 0.5f}, 0.125f, -0.75f, 4, -1.25f};
    check_base_uv(&model, full);
    model.numSurfaces = 3;
    assert(extract(&model) && world.materials == 2 && world.approximate == 3);
    assert(world.vertices[0].material == 0 && world.vertices[3].material == 1 &&
           world.vertices[6].material == 0 && world.uv[1].offset == 2);
    other.timeOffset = shader.timeOffset;
    assert(extract(&model) && world.materials == 1);
    shaderStage_t still = base;
    still.bundle[0].numTexMods = 0;
    other.stages[0] = &still;
    assert(extract(&model) && world.materials == 2);
    assert(!memcmp(&world.uv[1], &inactive, sizeof(inactive)));
    model.numSurfaces = 1;

    // Neither actor path should inherit a previously written static transform.
    QRWorldLookup lookup = {0};
    world.materials = world.surfaces = world.triangles = world.approximate = 0;
    assert(qr_world_brush(&world, &lookup, &model, texture_ids));
    assert(world.materials == 1 && world.table[0].flags == 1u);
    assert(!memcmp(&world.uv[0], &inactive, sizeof(inactive)));
    assert(qr_world_intern(&world, &lookup, world.table[0]) == 0);

    textureBundle_t *bundle = &base.bundle[0];
    bundle->numTexMods = 1;
    check_base_uv(&model, (QRWorldUV){.scroll = {0.25f, -0.5f}, .scale = {1, 1}, .offset = -1.25f});
    bundle->texMods = mods + 1;
    check_base_uv(&model, (QRWorldUV){{0}, {1, 1}, 0.125f, -0.75f, 4, -1.25f});
    bundle->texMods = mods + 2;
    check_base_uv(&model, (QRWorldUV){.scale = {-2, 0.5f}, .offset = -1.25f});
    texModInfo_t corner = {.type = TMOD_SCALE, .scale = {0, 0}};
    bundle->texMods = &corner;
    shader.timeOffset = 0;
    check_base_uv(&model, (QRWorldUV){.phase = 1.0f});
    shader.timeOffset = -1.25;
    bundle->texMods = NULL;
    check_base_uv(&model, inactive);
    bundle->texMods = mods;
    const int counts[] = {-1, 0, 4};
    for (size_t i = 0; i < sizeof counts / sizeof *counts; ++i) {
        bundle->numTexMods = counts[i];
        check_base_uv(&model, inactive);
    }
    bundle->numTexMods = 2;
    check_base_uv(&model, (QRWorldUV){{0.25f, -0.5f}, {1, 1}, 0.125f, -0.75f, 4, -1.25f});
    bundle->texMods = mods + 1;
    check_base_uv(&model, (QRWorldUV){{0}, {-2, 0.5f}, 0.125f, -0.75f, 4, -1.25f});
    texModInfo_t pair[2];
    bundle->texMods = pair;
    for (int i = 0; i < 3; ++i) {
        pair[0] = mods[i];
        for (int j = 0; j <= i; ++j) {
            pair[1] = mods[j];
            check_base_uv(&model, inactive);
        }
    }
    // Two common three-stage backgrounds. Leave the cover stationary.
    texModInfo_t tail[] = {mods[1], {.type = TMOD_SCALE, .scale = {2, 4}}, mods[0]};
    bundle->texMods = tail;
    bundle->numTexMods = 3;
    QRWorldUV wrapped = {{0.125f, -0.125f}, {2, 4}, 0.125f, -0.75f, 4, -1.25f};
    check_base_uv(&model, wrapped);
    background.flags = IMGFLAG_CLAMPTOEDGE;
    check_base_uv(&model, inactive);
    background.flags = 0;
    const float bad_scales[] = {0, 0.5f, -2, 3, 4097, NAN, INFINITY};
    for (size_t j = 0; j < sizeof bad_scales / sizeof *bad_scales; ++j) {
        tail[1].scale[1] = bad_scales[j];
        check_base_uv(&model, inactive);
    }
    tail[1].scale[1] = 4;
    uint32_t tiny = 1;
    memcpy(&tail[2].scroll[0], &tiny, sizeof tiny);
    check_base_uv(&model, inactive);
    tail[2].scroll[0] = -FLT_MIN;
    check_base_uv(&model, inactive);
    tail[2].scroll[0] = -2 * FLT_MIN;
    wrapped.scroll[0] = -FLT_MIN;
    check_base_uv(&model, wrapped);
    tail[2].scroll[0] = 8192;
    check_base_uv(&model, inactive);
    tail[1] = mods[0];
    tail[2] = mods[2];
    check_base_uv(&model, full);
    tail[0] = mods[0];
    check_base_uv(&model, inactive);
    bundle->texMods = pair;
    bundle->numTexMods = 2;
    pair[0] = mods[0];
    pair[1] = mods[2];
    check_base_uv(&model, (QRWorldUV){.scroll = {0.25f, -0.5f}, .scale = {-2, 0.5f}, .offset = -1.25f});
    pair[1].type = TMOD_ROTATE;
    check_base_uv(&model, inactive);
    bundle->texMods = mods;
    bundle->numTexMods = 3;
    shader.clampTime = 10;
    check_base_uv(&model, inactive);
    shader.clampTime = NAN;
    check_base_uv(&model, inactive);
    shader.clampTime = 0;
    const double offsets[] = {NAN, INFINITY, -4096.00001, 1e100};
    for (size_t i = 0; i < sizeof offsets / sizeof *offsets; ++i) {
        shader.timeOffset = offsets[i];
        check_base_uv(&model, inactive);
    }
    shader.timeOffset = full.offset = -4096;
    float *fields[] = {mods[0].scroll, mods[0].scroll + 1, mods[2].scale, mods[2].scale + 1,
                       &mods[1].wave.amplitude, &mods[1].wave.phase, &mods[1].wave.frequency};
    const float invalid[] = {NAN, -INFINITY, 4097, -4097};
    for (size_t i = 0; i < sizeof fields / sizeof *fields; ++i) {
        float saved = *fields[i];
        for (size_t j = 0; j < sizeof invalid / sizeof *invalid; ++j) {
            *fields[i] = invalid[j];
            check_base_uv(&model, inactive);
        }
        *fields[i] = saved;
    }
    mods[0].scroll[0] = full.scroll[0] = 4096;
    check_base_uv(&model, full);
    base.stateBits = GLS_ATEST_GE_80;
    assert(extract(&model) && world.table[0].cutoff == 0.5f);
    assert(world.table[0].flags == (1u | QR_WORLD_BASE_UV));
    assert(!memcmp(&world.uv[0], &full, sizeof(full)));
}

static void check_selected_uv(surfaceType_t *face) {
    image_t image = {7, 0}, light = {8, 0};
    texModInfo_t scroll = {.type = TMOD_SCROLL, .scroll = {2, -3}};
    texModInfo_t scale = {.type = TMOD_SCALE, .scale = {0.5f, 4}};
    textureBundle_t diffuse = {.image = {&image}, .tcGen = TCGEN_TEXTURE,
                               .numTexMods = 1, .texMods = &scroll};
    textureBundle_t baked = {.image = {&light}, .isLightmap = 1};
    shaderStage_t combined = {.bundle = {baked, diffuse}};
    shaderStage_t first = {.bundle = {baked}}, second = {.bundle = {diffuse}};
    second.bundle[0].texMods = &scale;
    shader_t a = {.sort = SS_OPAQUE, .stages = {&combined}, .numUnfoggedPasses = 1,
                  .qr_surface_light = 960, .timeOffset = 2};
    shader_t b = a;
    b.numUnfoggedPasses = 2;
    b.stages[0] = &first;
    b.stages[1] = &second;
    shader_t proxy = {.remappedShader = &b, .clampTime = 1};
    msurface_t surfaces[] = {{face, &a}, {face, &proxy}, {face, &b}};
    bmodel_t model = {surfaces, 3};
    const unsigned flags = 1u | QR_WORLD_BASE_UV | (960u << 16);
    QRWorldUV scrolling = {.scroll = {2, -3}, .scale = {1, 1}, .offset = 2};
    QRWorldUV scaled = {.scale = {0.5f, 4}, .offset = 2};
    assert(extract(&model) && world.materials == 2 && world.approximate == 3);
    assert(world.table[0].texture == 12 && world.table[1].texture == 12);
    assert(world.table[0].flags == flags && world.table[1].flags == flags);
    assert(!memcmp(&world.uv[0], &scrolling, sizeof(scrolling)));
    assert(!memcmp(&world.uv[1], &scaled, sizeof(scaled)));
    assert(world.vertices[0].material == 0 && world.vertices[3].material == 1 &&
           world.vertices[6].material == 1);

    // Reusing an image cannot override the selection by UV rank or pass order.
    first.bundle[0] = diffuse;
    first.bundle[0].tcGen = 0;
    assert(extract(&model) && world.materials == 2);
    assert(!memcmp(&world.uv[1], &scaled, sizeof(scaled)));
    first.bundle[0] = diffuse;
    assert(extract(&model) && world.materials == 1);
    assert(!memcmp(&world.uv[0], &scrolling, sizeof(scrolling)));
    first.bundle[0].numImageAnimations = 2;
    assert(extract(&model) && world.materials == 2);
    assert(world.table[1].flags == (1u | 960u << 16));
    assert(!memcmp(&world.uv[1], &(QRWorldUV){0}, sizeof(QRWorldUV)));

    model.numSurfaces = 1;
    a.qr_surface_light = 0;
    combined.stateBits = GLS_ATEST_GT_0;
    a.sort = SS_SEE_THROUGH;
    assert(extract(&model) && world.table[0].flags == (1u | QR_WORLD_BASE_UV));
    assert(world.table[0].cutoff == FLT_MIN);
    assert(!memcmp(&world.uv[0], &scrolling, sizeof(scrolling)));
    QRWorldMaterial actor;
    assert(qr_world_source(&a, texture_ids, &actor) == 1 && actor.flags == 1u);
    assert(actor.cutoff == world.table[0].cutoff && actor.cutoff > 0.0f);
    // Motion shifts the ray between transparent padding and alpha byte 1.
    // Even the first quarter of the bilinear footprint passes GT_0.
    for (int step = 0; step <= 4; ++step) {
        float alpha = (float)step / (4.0f * 255.0f);
        assert((alpha >= actor.cutoff) == (alpha > 0.0f));
    }
    QRWorldLookup lookup = {0};
    world.materials = world.surfaces = world.triangles = world.approximate = 0;
    assert(qr_world_brush(&world, &lookup, &model, texture_ids));
    assert(world.table[0].flags == 1u && !memcmp(&world.uv[0], &(QRWorldUV){0}, sizeof(QRWorldUV)));

    combined.stateBits = 0;
    a.sort = SS_OPAQUE;
    combined.bundle[1].tcGen = 0;
    check_unlayered(&a);
    combined.bundle[1] = diffuse;
    combined.bundle[1].isVideoMap = 1;
    check_unlayered(&a);
    combined.bundle[1] = diffuse;
    image.texnum = 0;
    check_unlayered(&a);
    image.texnum = 7;
    a.isSky = 1;
    assert(extract(&model) && world.table[0].flags == 3u);
    assert(!memcmp(&world.uv[0], &(QRWorldUV){0}, sizeof(QRWorldUV)));
}

static void check_lamp(const shader_t *shader, unsigned expected) {
    QRWorldMaterial material;
    QRWorldUV uv;
    assert(qr_world_material(shader, texture_ids, &material, &uv) == 1);
    assert(material.flags == expected && !memcmp(&uv, &(QRWorldUV){0}, sizeof(uv)));
    assert(qr_world_source(shader, texture_ids, &material) == 1);
    assert(material.flags == (expected & ~QR_WORLD_COMPOSITED));
}

static void check_composited(surfaceType_t *face) {
    image_t diffuse = {7, 0}, light = {8, 0}, frame = {65535, 0}, other = {9, 0};
    textureBundle_t base = {.image = {&diffuse}, .tcGen = TCGEN_TEXTURE};
    textureBundle_t baked = {.image = {&light}, .isLightmap = 1};
    textureBundle_t sequence = {.image = {&frame, &other}, .tcGen = TCGEN_TEXTURE,
                                .numImageAnimations = 2};
    const unsigned add = GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE;
    shaderStage_t first = {.stateBits = GLS_DEPTHMASK_TRUE, .bundle = {base, baked}};
    shaderStage_t separate = {.bundle = {baked}}, filter = {.bundle = {base}};
    shaderStage_t glow = {.stateBits = add, .bundle = {sequence}};
    shader_t shader = {.sort = SS_OPAQUE, .stages = {&first, &glow},
                       .numUnfoggedPasses = 2, .qr_surface_light = 17, .multitextureEnv = GL_MODULATE};
    shader_t lamp = shader;
    lamp.numUnfoggedPasses = 1;
    const unsigned plain = (17u << 16) | 1u, composite = plain | QR_WORLD_COMPOSITED;
    texture_ids[9] = 23;
    check_lamp(&lamp, plain);
    shader.multitextureEnv = 0;
    check_lamp(&shader, plain);
    shader.multitextureEnv = GL_MODULATE;
    check_lamp(&shader, composite);
    msurface_t surfaces[] = {{face, &shader}, {face, &lamp}};
    bmodel_t model = {surfaces, 2};
    assert(extract(&model) && world.materials == 2 && world.approximate == 2);
    assert(world.table[0].texture == 12 && world.table[1].texture == 12);
    assert(world.table[0].flags == composite && world.table[1].flags == plain);
    assert(world.vertices[0].uv[0] == -2.5f && world.vertices[0].uv[1] == 3.25f);
    QRWorldLookup lookup = {0};
    world.materials = world.surfaces = world.triangles = world.approximate = 0;
    assert(qr_world_brush(&world, &lookup, &model, texture_ids));
    assert(world.materials == 1 && world.table[0].flags == plain);

    first.bundle[0] = baked;
    first.bundle[1] = base;
    check_lamp(&shader, composite);

    // A steady additive map must have its own registered texture. Identity
    // alpha may be elided, and the diffuse can occupy either base slot.
    shaderStage_t steady = {.stateBits = add, .rgbGen = CGEN_IDENTITY, .alphaGen = AGEN_SKIP,
                            .bundle = {{.image = {&frame}, .tcGen = TCGEN_TEXTURE}}};
    shader.stages[1] = &steady;
    check_lamp(&shader, composite);
    first.bundle[0] = base;
    first.bundle[1] = baked;
    steady.alphaGen = AGEN_IDENTITY;
    check_lamp(&shader, composite);
    assert(extract(&model) && world.materials == 2 && world.table[0].texture == 12);
    assert(world.table[0].flags == composite && world.table[1].flags == plain);
    lookup = (QRWorldLookup){0};
    world.materials = world.surfaces = world.triangles = world.approximate = 0;
    assert(qr_world_brush(&world, &lookup, &model, texture_ids));
    assert(world.materials == 1 && world.table[0].flags == plain);

    // Additive passes with no explicit color generator use this constant.
    steady.rgbGen = CGEN_IDENTITY_LIGHTING;
    check_lamp(&shader, composite);
    steady.alphaGen = AGEN_VERTEX;
    check_lamp(&shader, plain);
    steady.alphaGen = AGEN_IDENTITY;
    const shaderStage_t identity = steady;
    #define REJECT_STEADY(field, value) do { steady.field = (value); check_lamp(&shader, plain); steady = identity; } while (0)
    REJECT_STEADY(rgbGen, CGEN_VERTEX);
    REJECT_STEADY(rgbGen, CGEN_WAVEFORM);
    REJECT_STEADY(alphaGen, AGEN_VERTEX);
    REJECT_STEADY(bundle[0].numImageAnimations, -1);
    REJECT_STEADY(bundle[0].numImageAnimations, 1);
    REJECT_STEADY(bundle[0].image[0], NULL);
    REJECT_STEADY(bundle[0].image[0], &diffuse);
    REJECT_STEADY(bundle[0].image[0], &light);
    REJECT_STEADY(bundle[0].image[1], &other);
    REJECT_STEADY(bundle[1].image[1], &other);
    REJECT_STEADY(bundle[0].numTexMods, 1);
    REJECT_STEADY(bundle[0].tcGen, 0);
    REJECT_STEADY(bundle[0].isVideoMap, 1);
    REJECT_STEADY(bundle[0].isLightmap, 1);
    REJECT_STEADY(bundle[1], baked);
    REJECT_STEADY(stateBits, 0);
    REJECT_STEADY(stateBits, add | GLS_DEPTHFUNC_EQUAL);
    #undef REJECT_STEADY
    unsigned saved_id = texture_ids[frame.texnum];
    texture_ids[frame.texnum] = texture_ids[light.texnum];
    check_lamp(&shader, plain);
    texture_ids[frame.texnum] = texture_ids[diffuse.texnum];
    check_lamp(&shader, plain);
    texture_ids[frame.texnum] = 0;
    check_lamp(&shader, plain);
    texture_ids[frame.texnum] = QR_TEXTURES;
    assert(!extract(&model));
    texture_ids[frame.texnum] = saved_id;
    first.bundle[0] = baked;
    first.bundle[1] = base;

    // A stationary map can pulse through vertex color instead of image changes.
    shaderStage_t pulse = {.stateBits = add, .rgbGen = CGEN_WAVEFORM, .alphaGen = AGEN_SKIP,
                           .rgbWave = {0, 1, -1, 8, GF_SIN},
                           .bundle = {{.image = {&frame}, .tcGen = TCGEN_TEXTURE}}};
    shader.stages[1] = &pulse;
    check_lamp(&shader, composite);
    first.bundle[0] = base;
    first.bundle[1] = baked;
    pulse.alphaGen = AGEN_IDENTITY;
    pulse.rgbWave = (waveForm_t){1, 0.25f, 1, 0.5f, GF_SIN};
    check_lamp(&shader, composite);
    assert(extract(&model) && world.materials == 2 && world.table[0].texture == 12);
    assert(world.table[0].flags == composite && world.table[1].flags == plain);
    lookup = (QRWorldLookup){0};
    world.materials = world.surfaces = world.triangles = world.approximate = 0;
    assert(qr_world_brush(&world, &lookup, &model, texture_ids));
    assert(world.materials == 1 && world.table[0].flags == plain);

    pulse.rgbWave = (waveForm_t){0.5f, 0.5f, 0, 1, GF_SIN};
    check_lamp(&shader, composite);
    const shaderStage_t valid = pulse;
    #define REJECT_PULSE(field, value) do { pulse.field = (value); check_lamp(&shader, plain); pulse = valid; } while (0)
    REJECT_PULSE(rgbGen, CGEN_VERTEX);
    REJECT_PULSE(alphaGen, AGEN_VERTEX);
    REJECT_PULSE(rgbWave.func, 0);
    REJECT_PULSE(rgbWave.base, -0.01f);
    REJECT_PULSE(rgbWave.base, 1.01f);
    REJECT_PULSE(rgbWave.base, NAN);
    REJECT_PULSE(rgbWave.amplitude, 0);
    REJECT_PULSE(rgbWave.amplitude, -0.25f);
    REJECT_PULSE(rgbWave.amplitude, 1.01f);
    REJECT_PULSE(rgbWave.amplitude, NAN);
    REJECT_PULSE(rgbWave.amplitude, INFINITY);
    REJECT_PULSE(rgbWave.phase, -1.01f);
    REJECT_PULSE(rgbWave.phase, 1.01f);
    REJECT_PULSE(rgbWave.phase, NAN);
    REJECT_PULSE(rgbWave.frequency, 0);
    REJECT_PULSE(rgbWave.frequency, -1);
    REJECT_PULSE(rgbWave.frequency, 8.01f);
    REJECT_PULSE(rgbWave.frequency, NAN);
    REJECT_PULSE(bundle[0].numImageAnimations, 1);
    REJECT_PULSE(bundle[0].numImageAnimations, -1);
    REJECT_PULSE(bundle[0].image[0], NULL);
    REJECT_PULSE(bundle[0].numTexMods, 1);
    REJECT_PULSE(bundle[0].isVideoMap, 1);
    REJECT_PULSE(bundle[0].isLightmap, 1);
    REJECT_PULSE(bundle[0].tcGen, 0);
    REJECT_PULSE(bundle[1], baked);
    REJECT_PULSE(stateBits, add | GLS_DEPTHFUNC_EQUAL);
    #undef REJECT_PULSE
    shader.clampTime = 1;
    check_lamp(&shader, plain);
    shader.clampTime = NAN;
    check_lamp(&shader, plain);
    shader.clampTime = 0;
    shader.timeOffset = -4096;
    check_lamp(&shader, composite);
    shader.timeOffset = 4096;
    check_lamp(&shader, composite);
    const double invalid_offsets[] = {-4096.5, 4096.5, NAN, INFINITY, -INFINITY};
    for (size_t i = 0; i < sizeof(invalid_offsets) / sizeof(*invalid_offsets); ++i) {
        shader.timeOffset = invalid_offsets[i];
        check_lamp(&shader, plain);
    }
    shader.timeOffset = 0;
    shader.stages[1] = &glow;
    first.bundle[0] = base;
    first.bundle[1] = (textureBundle_t){0};
    check_lamp(&shader, plain);
    shader.numUnfoggedPasses = 3;
    shader.stages[1] = &separate;
    shader.stages[2] = &glow;
    check_lamp(&shader, plain);
    shader.stages[0] = &separate;
    shader.stages[1] = &first;
    check_lamp(&shader, plain);
    shader.stages[0] = &first;
    first.bundle[1] = baked;
    shader.stages[1] = &filter;
    check_lamp(&shader, plain);
    shader.stages[1] = &glow;
    shader.stages[2] = &filter;
    check_lamp(&shader, plain);
    shader.numUnfoggedPasses = 2;
    first.bundle[1].image[0] = NULL;
    check_lamp(&shader, plain);
    first.bundle[1] = baked;

    shader.qr_surface_light = 0;
    check_lamp(&shader, 1u);
    shader.qr_surface_light = 17;
    shader.numDeforms = 1;
    check_lamp(&shader, plain);
    shader.numDeforms = 0;
    first.stateBits = 0;
    check_lamp(&shader, plain);
    first.stateBits = GLS_DEPTHMASK_TRUE | GLS_DEPTHFUNC_EQUAL;
    check_lamp(&shader, plain);
    first.stateBits = GLS_DEPTHMASK_TRUE | GLS_ATEST_GE_80;
    check_lamp(&shader, plain);
    first.stateBits = GLS_DEPTHMASK_TRUE;
    first.bundle[0] = sequence;
    check_lamp(&shader, plain);
    first.bundle[0] = base;
    first.bundle[0].numTexMods = 1;
    check_lamp(&shader, plain);
    first.bundle[0] = base;
    first.bundle[0].tcGen = 0;
    check_lamp(&shader, plain);
    first.bundle[0] = base;
    diffuse.texnum = 0;
    check_lamp(&shader, plain);
    diffuse.texnum = 7;

    const unsigned blends[] = {0, GLS_SRCBLEND_ONE, GLS_DSTBLEND_ONE,
                               GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA,
                               add | GLS_ATEST_GT_0, add | GLS_DEPTHFUNC_EQUAL,
                               add | GLS_DEPTHMASK_TRUE};
    for (size_t i = 0; i < sizeof blends / sizeof *blends; ++i) {
        glow.stateBits = blends[i];
        check_lamp(&shader, plain);
    }
    glow.stateBits = add;
    glow.bundle[1] = baked;
    check_lamp(&shader, plain);
    glow.bundle[1] = (textureBundle_t){0};
    glow.bundle[0].tcGen = 0;
    check_lamp(&shader, plain);
    glow.bundle[0] = sequence;
    glow.bundle[0].numTexMods = 1;
    check_lamp(&shader, plain);
    glow.bundle[0] = sequence;
    glow.bundle[0].isVideoMap = 1;
    check_lamp(&shader, plain);
    glow.bundle[0] = sequence;
    const int counts[] = {-1, 0, 1, 3};
    for (size_t i = 0; i < sizeof counts / sizeof *counts; ++i) {
        glow.bundle[0].numImageAnimations = counts[i];
        check_lamp(&shader, plain);
    }
    glow.bundle[0] = sequence;
    glow.bundle[0].image[1] = NULL;
    check_lamp(&shader, plain);
    glow.bundle[0] = sequence;
    texture_ids[9] = QR_TEXTURES;
    check_lamp(&shader, plain);
    texture_ids[9] = 0;
    check_lamp(&shader, plain);
}

static void check_split_pulse(surfaceType_t *face) {
    image_t light = {8, 0}, diffuse = {7, 0}, glow = {65535, 0};
    const unsigned filter = GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_SRC_ALPHA;
    const unsigned add = GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE;
    shaderStage_t passes[] = {
        {.stateBits = GLS_DEPTHMASK_TRUE, .rgbGen = CGEN_IDENTITY, .alphaGen = AGEN_SKIP,
         .bundle = {{.image = {&light}, .tcGen = TCGEN_LIGHTMAP, .isLightmap = 1}}},
        {.stateBits = filter, .rgbGen = CGEN_IDENTITY, .alphaGen = AGEN_IDENTITY,
         .bundle = {{.image = {&diffuse}, .tcGen = TCGEN_TEXTURE}}},
        {.stateBits = add, .rgbGen = CGEN_WAVEFORM, .alphaGen = AGEN_SKIP,
         .rgbWave = {0.375f, 0.125f, -0.75f, 16, GF_SIN},
         .bundle = {{.image = {&glow}, .tcGen = TCGEN_TEXTURE}}}
    };
    shader_t shader = {.sort = SS_OPAQUE, .stages = {passes, passes + 1, passes + 2},
                       .numUnfoggedPasses = 3, .qr_surface_light = 29};
    const unsigned plain = (29u << 16) | 1u, composite = plain | QR_WORLD_COMPOSITED;
    check_lamp(&shader, composite);

    // Both surfaces select the middle image. Only the static composite
    // needs a separate material key, even when the diffuse texture is shared.
    shader_t fallback = shader;
    fallback.multitextureEnv = GL_MODULATE;
    check_lamp(&fallback, plain);
    msurface_t surfaces[] = {{face, &shader}, {face, &fallback}};
    bmodel_t model = {surfaces, 2};
    assert(extract(&model) && world.materials == 2 && world.approximate == 2);
    assert(world.table[0].texture == 12 && world.table[0].flags == composite);
    assert(world.table[1].texture == 12 && world.table[1].flags == plain);
    assert(world.vertices[0].material == 0 && world.vertices[3].material == 1);
    assert(world.vertices[0].uv[0] == -2.5f && world.vertices[0].uv[1] == 3.25f);
    QRWorldLookup lookup = {0};
    world.materials = world.surfaces = world.triangles = world.approximate = 0;
    assert(qr_world_brush(&world, &lookup, &model, texture_ids));
    assert(world.materials == 1 && world.table[0].texture == 12 && world.table[0].flags == plain);

    passes[1].alphaGen = AGEN_LIGHTING_SPECULAR;
    check_lamp(&shader, composite);
    passes[0].alphaGen = passes[2].alphaGen = AGEN_IDENTITY;
    passes[1].alphaGen = AGEN_SKIP;
    passes[2].rgbWave = (waveForm_t){1, 1, 1, 0.25f, GF_SIN};
    shader.timeOffset = -4096;
    check_lamp(&shader, composite);
    passes[2].rgbWave = (waveForm_t){0, 0.25f, -1, 11, GF_SIN};
    shader.timeOffset = 4096;
    check_lamp(&shader, composite);
    shader.timeOffset = 0;
    const shader_t valid = shader;
    shader.numUnfoggedPasses = 2;
    check_lamp(&shader, plain);
    shader.numUnfoggedPasses = 4;
    shader.stages[3] = passes + 2;
    check_lamp(&shader, plain);
    shader = valid;
    shader.qr_surface_light = 0;
    check_lamp(&shader, 1u);
    shader = valid;
    shader.defaultShader = 1;
    check_lamp(&shader, plain);
    shader = valid;
    shader.numDeforms = 1;
    check_lamp(&shader, plain);
    shader = valid;
    shader.clampTime = 0.25;
    check_lamp(&shader, plain);
    shader = valid;
    shader.timeOffset = 4096.25;
    check_lamp(&shader, plain);
    shader.timeOffset = NAN;
    check_lamp(&shader, plain);
    shader = valid;

    #define REJECT_SPLIT(index, field, value) do { \
        shaderStage_t saved = passes[index]; \
        passes[index].field = (value); \
        check_lamp(&shader, plain); \
        passes[index] = saved; \
    } while (0)
    REJECT_SPLIT(0, stateBits, 0);
    REJECT_SPLIT(0, stateBits, GLS_DEPTHMASK_TRUE | GLS_DEPTHFUNC_EQUAL);
    REJECT_SPLIT(1, stateBits, GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO);
    REJECT_SPLIT(1, stateBits, GLS_SRCBLEND_ONE | GLS_DSTBLEND_SRC_ALPHA);
    REJECT_SPLIT(1, stateBits, filter | GLS_DEPTHMASK_TRUE);
    REJECT_SPLIT(2, stateBits, filter);
    REJECT_SPLIT(2, stateBits, add | GLS_ATEST_GT_0);
    REJECT_SPLIT(0, bundle[0].tcGen, TCGEN_TEXTURE);
    REJECT_SPLIT(0, bundle[0].isLightmap, 0);
    REJECT_SPLIT(0, alphaGen, AGEN_LIGHTING_SPECULAR);
    REJECT_SPLIT(2, alphaGen, AGEN_LIGHTING_SPECULAR);
    REJECT_SPLIT(2, rgbGen, CGEN_IDENTITY);
    REJECT_SPLIT(2, rgbWave.func, 0);
    REJECT_SPLIT(2, rgbWave.base, -0.01f);
    REJECT_SPLIT(2, rgbWave.base, 1.01f);
    REJECT_SPLIT(2, rgbWave.amplitude, 0);
    REJECT_SPLIT(2, rgbWave.amplitude, 1.01f);
    REJECT_SPLIT(2, rgbWave.phase, -1.01f);
    REJECT_SPLIT(2, rgbWave.phase, 1.01f);
    REJECT_SPLIT(2, rgbWave.frequency, 0);
    REJECT_SPLIT(2, rgbWave.frequency, 16.01f);
    REJECT_SPLIT(2, rgbWave.frequency, NAN);
    for (int i = 0; i < 3; ++i) {
        REJECT_SPLIT(i, rgbGen, CGEN_IDENTITY_LIGHTING);
        REJECT_SPLIT(i, alphaGen, AGEN_VERTEX);
        if (i) {
            REJECT_SPLIT(i, bundle[0].tcGen, TCGEN_LIGHTMAP);
            REJECT_SPLIT(i, bundle[0].isLightmap, 1);
        }
        REJECT_SPLIT(i, bundle[0].image[0], NULL);
        REJECT_SPLIT(i, bundle[0].image[1], &glow);
        REJECT_SPLIT(i, bundle[0].numImageAnimations, 1);
        REJECT_SPLIT(i, bundle[0].numTexMods, 1);
        REJECT_SPLIT(i, bundle[0].isVideoMap, 1);
        REJECT_SPLIT(i, bundle[1].image[0], &diffuse);
        REJECT_SPLIT(i, bundle[1].image[1], &glow);
        REJECT_SPLIT(i, bundle[1].numImageAnimations, 1);
        REJECT_SPLIT(i, bundle[1].numTexMods, 1);
        REJECT_SPLIT(i, bundle[1].isVideoMap, 1);
        REJECT_SPLIT(i, bundle[1].isLightmap, 1);

        // Distinct image pointers may still alias the same registered ID.
        unsigned *id = &texture_ids[passes[i].bundle[0].image[0]->texnum], original = *id;
        *id = texture_ids[passes[(i + 1) % 3].bundle[0].image[0]->texnum];
        check_lamp(&shader, plain);
        *id = 0;
        check_lamp(&shader, plain);
        *id = QR_TEXTURES;
        if (i == 0) check_lamp(&shader, plain);
        else assert(!extract(&model));
        *id = original;
    }
    #undef REJECT_SPLIT
    check_lamp(&shader, composite);
}

static void check_animated_glow(surfaceType_t *face) {
    image_t diffuse = {7, 0}, baked = {8, 0}, pulse = {65535, 0}, ring = {9, IMGFLAG_CLAMPTOEDGE};
    texture_ids[9] = 23;
    const unsigned add = GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE;
    const unsigned filter = GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO;
    const unsigned plain = (100u << 16) | 1u, composite = plain | QR_WORLD_COMPOSITED;
    texModInfo_t stretch = {.type = TMOD_STRETCH, .wave = {1.2f, 0.8f, 0, 1.5f, GF_SIN}};
    texModInfo_t moving[] = {{.type = TMOD_SCALE, .scale = {2, 0.5f}},
                             {.type = TMOD_SCROLL, .scroll = {0, -0.75f}}};
    shaderStage_t passes[] = {
        {.active = 1, .stateBits = GLS_DEPTHMASK_TRUE, .rgbGen = CGEN_IDENTITY, .alphaGen = AGEN_SKIP,
         .bundle = {{.image = {&diffuse}, .tcGen = TCGEN_TEXTURE}}},
        {.active = 1, .stateBits = filter, .rgbGen = CGEN_IDENTITY, .alphaGen = AGEN_SKIP,
         .bundle = {{.image = {&baked}, .tcGen = TCGEN_LIGHTMAP, .isLightmap = 1}}},
        {.active = 1, .stateBits = add, .rgbGen = CGEN_WAVEFORM, .alphaGen = AGEN_IDENTITY,
         .rgbWave = {0.5f, 0.5f, 0, 1.5f, GF_SIN},
         .bundle = {{.image = {&pulse}, .tcGen = TCGEN_TEXTURE}}},
        {.active = 1, .stateBits = add, .rgbGen = CGEN_WAVEFORM, .alphaGen = AGEN_SKIP,
         .rgbWave = {0.5f, 0.5f, 0.25f, 1.5f, GF_SQUARE},
         .bundle = {{.image = {&ring}, .tcGen = TCGEN_TEXTURE, .numTexMods = 1, .texMods = &stretch}}}
    };
    for (int folded = 0; folded < 2; ++folded) {
        shader_t shader = {.sort = SS_OPAQUE, .qr_surface_light = 100, .numUnfoggedPasses = 4 - folded,
                           .multitextureEnv = folded ? GL_MODULATE : 0};
        shader.stages[0] = passes;
        if (folded) passes[0].bundle[1] = passes[1].bundle[0];
        for (int i = 1 + folded; i < 4; ++i) shader.stages[i - folded] = passes + i;
        check_lamp(&shader, composite);
        shader_t remapped = {.remappedShader = &shader};
        msurface_t surface = {face, &remapped};
        bmodel_t model = {&surface, 1};
        assert(extract(&model) && world.materials == 1 && world.triangles == 1);
        assert(world.table[0].texture == 12 && world.table[0].flags == composite && !world.table[0].cutoff);
        assert(!qr_world_traced_environment(&remapped, texture_ids, 31, add));
        assert(!qr_world_traced_environment(&remapped, texture_ids, 23, add));

        #define DENY_GLOW(field, value) do { field = (value); check_lamp(&shader, plain); } while (0)
        DENY_GLOW(shader.polygonOffset, 1); shader.polygonOffset = 0;
        DENY_GLOW(shader.numDeforms, 1); shader.numDeforms = 0;
        DENY_GLOW(shader.clampTime, 1); shader.clampTime = 0;
        DENY_GLOW(passes[0].stateBits, 0); passes[0].stateBits = GLS_DEPTHMASK_TRUE;
        if (!folded) {
            DENY_GLOW(passes[1].stateBits, filter | GLS_DEPTHFUNC_EQUAL); passes[1].stateBits = filter;
        }
        DENY_GLOW(passes[2].stateBits, add | GLS_DEPTHMASK_TRUE); passes[2].stateBits = add;
        DENY_GLOW(passes[3].stateBits, add | GLS_ATEST_GT_0); passes[3].stateBits = add;
        DENY_GLOW(passes[3].alphaGen, AGEN_VERTEX); passes[3].alphaGen = AGEN_SKIP;
        DENY_GLOW(passes[3].rgbWave.func, GF_SIN); passes[3].rgbWave.func = GF_SQUARE;
        DENY_GLOW(passes[2].rgbWave.func, GF_SQUARE); passes[2].rgbWave.func = GF_SIN;
        DENY_GLOW(passes[3].bundle[0].texMods, NULL); passes[3].bundle[0].texMods = &stretch;
        DENY_GLOW(stretch.wave.func, GF_SQUARE); stretch.wave.func = GF_SIN;
        DENY_GLOW(stretch.wave.base, 0.8f); stretch.wave.base = 1.2f;
        DENY_GLOW(stretch.wave.frequency, NAN); stretch.wave.frequency = 1.5f;
        DENY_GLOW(texture_ids[9], 0); texture_ids[9] = 23;
        DENY_GLOW(passes[3].bundle[1].image[1], &pulse); passes[3].bundle[1].image[1] = NULL;
        check_lamp(&shader, composite);

        const shaderStage_t saved = passes[3];
        passes[2].rgbWave = (waveForm_t){1, 0.1f, 0, 0.5f, GF_SIN};
        passes[3].rgbGen = CGEN_IDENTITY;
        passes[3].bundle[0].numTexMods = 2;
        passes[3].bundle[0].texMods = moving;
        check_lamp(&shader, composite);
        passes[3].rgbGen = CGEN_IDENTITY_LIGHTING;
        check_lamp(&shader, composite);
        DENY_GLOW(moving[0].scale[0], -2); moving[0].scale[0] = 2;
        DENY_GLOW(passes[3].rgbGen, CGEN_VERTEX);
        passes[3] = saved;

        shader.numUnfoggedPasses--;
        passes[2].bundle[0].numTexMods = 2;
        passes[2].bundle[0].texMods = moving;
        check_lamp(&shader, composite);
        DENY_GLOW(moving[0].type, TMOD_SCROLL); moving[0].type = TMOD_SCALE;
        DENY_GLOW(moving[1].scroll[0], INFINITY); moving[1].scroll[0] = 0;
        DENY_GLOW(passes[2].bundle[0].numTexMods, 1);
        passes[2].bundle[0].numTexMods = 0;
        passes[2].bundle[0].texMods = NULL;
        #undef DENY_GLOW
    }
    texture_ids[9] = 0;
}

static void check_moving_cover(surfaceType_t *face) {
    image_t base = {7, 0}, inner = {9, 0}, outer = {65535, 0}, light = {8, 0};
    texture_ids[9] = 23;
    texModInfo_t ground[] = {{.type = TMOD_STRETCH, .wave = {1, 0.2f, 0, 1, GF_SIN}},
                             {.type = TMOD_ROTATE, .rotateSpeed = 35}};
    texModInfo_t move[] = {{.type = TMOD_ROTATE, .rotateSpeed = -45},
                           {.type = TMOD_STRETCH, .wave = {1, -0.5f, 0.25f, 2, GF_SIN}}};
    const unsigned alpha = GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
    shaderStage_t passes[] = {
        {.active = 1, .stateBits = GLS_DEPTHMASK_TRUE,
         .bundle = {{.image = {&base}, .tcGen = TCGEN_TEXTURE, .numTexMods = 2, .texMods = ground}}},
        {.active = 1, .stateBits = alpha, .alphaGen = AGEN_SKIP,
         .bundle = {{.image = {&inner}, .tcGen = TCGEN_TEXTURE, .numTexMods = 2, .texMods = move}}},
        {.active = 1, .stateBits = alpha,
         .bundle = {{.image = {&outer}, .tcGen = TCGEN_TEXTURE, .numTexMods = 2, .texMods = move}}},
        {.active = 1, .stateBits = alpha, .bundle = {{.image = {&outer}, .tcGen = TCGEN_TEXTURE}}},
        {.active = 1, .stateBits = GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ONE_MINUS_DST_ALPHA,
         .bundle = {{.image = {&light}, .tcGen = TCGEN_LIGHTMAP, .isLightmap = 1}}}
    };
    shader_t shader = {.sort = SS_OPAQUE, .numUnfoggedPasses = 5,
                       .stages = {passes, passes + 1, passes + 2, passes + 3, passes + 4}};
    msurface_t surface = {face, &shader};
    bmodel_t model = {&surface, 1};
    assert(extract(&model) && world.materials == 1 && world.triangles == 1);
    assert(world.table[0].texture == 12 && world.table[0].flags == (1u | (31u << 2)));
    assert(!memcmp(&world.uv[0], &(QRWorldUV){0}, sizeof(QRWorldUV)));
    QRWorldMaterial actor;
    assert(qr_world_source(&shader, texture_ids, &actor) == 1 && actor.flags == 1 && actor.texture == 12);
    #define DENY_COVER(field, value) do { \
        unsigned char previous[sizeof(field)]; \
        memcpy(previous, &(field), sizeof(previous)); \
        (field) = (value); \
        assert(extract(&model) && world.table[0].flags == (1u | (shader.qr_surface_light << 16))); \
        memcpy(&(field), previous, sizeof(previous)); \
    } while (0)
    DENY_COVER(shader.qr_surface_light, 1);
    DENY_COVER(shader.polygonOffset, 1);
    DENY_COVER(shader.numDeforms, 1);
    DENY_COVER(ground[0].wave.func, GF_SQUARE);
    DENY_COVER(ground[1].type, TMOD_SCROLL);
    DENY_COVER(move[1].wave.amplitude, 1.0f);
    DENY_COVER(move[0].rotateSpeed, NAN);
    DENY_COVER(passes[1].stateBits, alpha | GLS_DEPTHMASK_TRUE);
    DENY_COVER(passes[2].bundle[0].texMods, NULL);
    DENY_COVER(passes[2].alphaGen, AGEN_VERTEX);
    DENY_COVER(passes[3].bundle[0].numTexMods, 1);
    DENY_COVER(passes[3].bundle[1].image[0], &inner);
    DENY_COVER(passes[4].stateBits, GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO);
    DENY_COVER(passes[4].bundle[0].isLightmap, 0);
    #undef DENY_COVER
    texture_ids[9] = 0;
}

static void check_proxy(const shader_t *shader, unsigned expected) {
    QRWorldMaterial material;
    QRWorldUV uv = {.offset = 1};
    assert(!qr_world_source(shader, texture_ids, &material));
    assert(qr_world_material(shader, texture_ids, &material, &uv) == (expected != 0));
    assert(!memcmp(&uv, &(QRWorldUV){0}, sizeof(uv)));
    if (expected) {
        assert(material.flags == (0x8003u | (expected << 16)));
        assert(material.texture == 31 && !material.cutoff && material.roughness == 0.7f);
    }
}

static void check_light_only(surfaceType_t *face) {
    image_t first = {65535, 0}, next = {7, 0}, halo = {8, 0};
    textureBundle_t animation = {.image = {&first, &next}, .tcGen = TCGEN_TEXTURE,
                                 .numImageAnimations = 2};
    textureBundle_t still = {.image = {&halo}, .tcGen = TCGEN_TEXTURE};
    const unsigned add = GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE;
    shaderStage_t a = {.stateBits = add, .bundle = {animation}};
    shaderStage_t b = a, c = {.stateBits = add, .bundle = {still}};
    shader_t shader = {.sort = SS_BLEND0, .numUnfoggedPasses = 3, .stages = {&a, &b, &c},
                       .qr_surface_light = 65535};
    shader_t remap = {.remappedShader = &shader};
    check_proxy(&remap, 65535);
    msurface_t surfaces[] = {{face, &shader}, {face, &remap}};
    bmodel_t model = {surfaces, 2};
    assert(extract(&model) && world.materials == 1 && world.triangles == 2);
    assert(world.approximate == 2 && !world.omitted && world.table[0].flags == 0xffff8003u);
    assert(world.table[0].texture == 31 && !memcmp(&world.uv[0], &(QRWorldUV){0}, sizeof(QRWorldUV)));
    assert(world.vertices[0].uv[0] == -2.5f && world.vertices[0].uv[1] == 3.25f);
    QRWorldLookup lookup = {0};
    memset(&world, 0, offsetof(QRWorld, vertices));
    assert(qr_world_brush(&world, &lookup, &model, texture_ids));
    assert(world.omitted == 2 && !world.materials && !world.triangles);

    shader.qr_surface_light = 65536;
    check_proxy(&shader, 0);
    shader.qr_surface_light = 0;
    check_proxy(&shader, 0);
    shader.qr_surface_light = 1;
    shader.sort = SS_SEE_THROUGH;
    check_proxy(&shader, 0);
    shader.sort = SS_OPAQUE;
    check_proxy(&shader, 0);
    shader.sort = SS_BLEND1;
    check_proxy(&shader, 1);
    shader.numDeforms = 1;
    check_proxy(&shader, 0);
    shader.numDeforms = 0;
    shader.defaultShader = 1;
    check_proxy(&shader, 0);
    shader.defaultShader = 0;
    const unsigned invalid[] = {0, add | GLS_DEPTHMASK_TRUE, add | GLS_ATEST_GT_0,
                                add | GLS_DEPTHFUNC_EQUAL, GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE};
    for (int i = 0; i < 3; ++i) {
        shaderStage_t *stage = shader.stages[i];
        for (size_t j = 0; j < sizeof invalid / sizeof *invalid; ++j) {
            stage->stateBits = invalid[j];
            check_proxy(&shader, 0);
        }
        stage->stateBits = add;
        shader.stages[i] = NULL;
        check_proxy(&shader, 0);
        shader.stages[i] = stage;
    }
    const int counts[] = {-1, 0, 1, 3};
    for (size_t i = 0; i < sizeof counts / sizeof *counts; ++i) {
        a.bundle[0].numImageAnimations = counts[i];
        check_proxy(&shader, 0);
    }
    a.bundle[0] = animation;
    a.bundle[0].tcGen = 0;
    check_proxy(&shader, 0);
    a.bundle[0] = animation;
    a.bundle[0].numTexMods = 1;
    check_proxy(&shader, 0);
    a.bundle[0] = animation;
    b.bundle[0].isVideoMap = 1;
    check_proxy(&shader, 0);
    b.bundle[0] = animation;
    c.bundle[0].isLightmap = 1;
    check_proxy(&shader, 0);
    c.bundle[0] = still;
    first.texnum = 0;
    check_proxy(&shader, 0);
    first.texnum = 65535;
    texture_ids[7] = QR_TEXTURES;
    check_proxy(&shader, 0);
    texture_ids[7] = 12;
    shader.numUnfoggedPasses = MAX_SHADER_STAGES + 1;
    check_proxy(&shader, 0);
    shader.numUnfoggedPasses = 1;
    check_proxy(&shader, 1);
    a.bundle[1] = still;
    check_proxy(&shader, 0);
    shader.multitextureEnv = GL_MODULATE;
    check_proxy(&shader, 0);
    shader.multitextureEnv = GL_ADD;
    check_proxy(&shader, 1);
    a.bundle[1] = (textureBundle_t){0};
    check_proxy(&shader, 0);
}

static void check_spin_cover(surfaceType_t *face) {
    image_t background = {7, 0}, overlay = {65535, 0}, light = {8, 0}, other = {9, 0};
    texture_ids[9] = 47;
    texModInfo_t mods[2][2] = {
        {{.type = TMOD_ROTATE, .rotateSpeed = 17.5f},
         {.type = TMOD_STRETCH, .wave = {0.5f, -0.375f, 0.25f, 1.75f, GF_SIN}}},
        {{.type = TMOD_ROTATE, .rotateSpeed = -26},
         {.type = TMOD_STRETCH, .wave = {0.5f, -0.375f, 0.25f, 3.5f, GF_SIN}}}
    };
    const unsigned alpha = GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
    shaderStage_t passes[] = {
        {.stateBits = GLS_DEPTHMASK_TRUE, .alphaGen = AGEN_SKIP,
         .bundle = {{.image = {&background}, .tcGen = TCGEN_TEXTURE, .numTexMods = 2, .texMods = mods[0]}}},
        {.stateBits = alpha,
         .bundle = {{.image = {&overlay}, .tcGen = TCGEN_TEXTURE, .numTexMods = 2, .texMods = mods[1]}}},
        {.stateBits = alpha, .alphaGen = AGEN_SKIP,
         .bundle = {{.image = {&overlay}, .tcGen = TCGEN_TEXTURE}}},
        {.stateBits = GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ONE_MINUS_DST_ALPHA,
         .bundle = {{.image = {&light}, .tcGen = TCGEN_LIGHTMAP, .isLightmap = 1}}}
    };
    shader_t shader = {.sort = SS_OPAQUE, .numUnfoggedPasses = 4, .timeOffset = -2.125,
                       .stages = {passes, passes + 1, passes + 2, passes + 3}};
    msurface_t surface = {face, &shader};
    bmodel_t model = {&surface, 1};
    // The minimum stretch is exactly 1/8, including for negative amplitude.
    const float expected[8] = {17.5f, -26, 0.5f, -0.375f, 1.75f, 3.5f, 0.25f, -2.125f};
    assert(extract(&model) && world.materials == 1 && world.approximate == 1);
    assert(world.table[0].texture == 12 && world.table[0].flags == (1u | QR_WORLD_BASE_UV | (31u << 2)));
    assert(!memcmp(&world.uv[0], expected, sizeof(expected)));
    QRWorldMaterial actor;
    assert(qr_world_source(&shader, texture_ids, &actor) == 1);
    assert(actor.flags == 1u && actor.texture == 12);

    // Change one field at a time. A rejected chain keeps the ordinary approximation.
    #define REJECT_SPIN(field, value) do { \
        unsigned char saved[sizeof(field)]; \
        memcpy(saved, &(field), sizeof(saved)); \
        (field) = (value); \
        assert(extract(&model) && world.materials == 1); \
        assert(world.table[0].flags == (1u | (shader.qr_surface_light << 16))); \
        assert(!memcmp(&world.uv[0], &(QRWorldUV){0}, sizeof(QRWorldUV))); \
        memcpy(&(field), saved, sizeof(saved)); \
    } while (0)
    REJECT_SPIN(shader.numUnfoggedPasses, 3);
    REJECT_SPIN(shader.numDeforms, 1);
    REJECT_SPIN(shader.qr_surface_light, 73);
    REJECT_SPIN(shader.clampTime, 0.5);
    REJECT_SPIN(shader.clampTime, NAN);
    REJECT_SPIN(shader.timeOffset, INFINITY);
    REJECT_SPIN(passes[0].stateBits, 0);
    REJECT_SPIN(passes[1].stateBits, alpha | GLS_DEPTHMASK_TRUE);
    REJECT_SPIN(passes[2].stateBits, alpha | GLS_ATEST_GT_0);
    REJECT_SPIN(passes[2].bundle[0].numTexMods, 1);
    REJECT_SPIN(passes[2].bundle[0].image[0], &other);
    REJECT_SPIN(passes[3].stateBits, GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO);
    REJECT_SPIN(passes[3].bundle[0].isLightmap, 0);
    REJECT_SPIN(passes[3].bundle[0].tcGen, TCGEN_TEXTURE);
    REJECT_SPIN(passes[3].bundle[0].numTexMods, 1);
    for (int i = 0; i < 4; ++i) {
        REJECT_SPIN(passes[i].bundle[1].image[0], &other);
        REJECT_SPIN(passes[i].bundle[0].numImageAnimations, 1);
        REJECT_SPIN(passes[i].bundle[0].isVideoMap, 1);
        if (i == 3) continue;
        REJECT_SPIN(passes[i].rgbGen, CGEN_IDENTITY_LIGHTING);
        REJECT_SPIN(passes[i].alphaGen, AGEN_VERTEX);
        REJECT_SPIN(passes[i].bundle[0].tcGen, TCGEN_LIGHTMAP);
    }
    for (int i = 0; i < 2; ++i) {
        REJECT_SPIN(passes[i].bundle[0].numTexMods, 1);
        REJECT_SPIN(passes[i].bundle[0].texMods, NULL);
        REJECT_SPIN(mods[i][0].type, TMOD_SCROLL);
        REJECT_SPIN(mods[i][1].type, TMOD_SCALE);
        REJECT_SPIN(mods[i][0].rotateSpeed, NAN);
        REJECT_SPIN(mods[i][1].wave.func, 0);
        REJECT_SPIN(mods[i][1].wave.frequency, INFINITY);
    }
    REJECT_SPIN(mods[1][1].wave.base, 0.75f);
    REJECT_SPIN(mods[1][1].wave.amplitude, 0.375f);
    REJECT_SPIN(mods[1][1].wave.phase, -0.25f);
    REJECT_SPIN(texture_ids[7], 0);
    REJECT_SPIN(texture_ids[65535], 0);
    REJECT_SPIN(texture_ids[8], 0);
    REJECT_SPIN(texture_ids[65535], 12);
    REJECT_SPIN(texture_ids[8], 12);
    REJECT_SPIN(texture_ids[8], 31);
    #undef REJECT_SPIN
    mods[0][1].wave.base = mods[1][1].wave.base = 0.484375f;
    check_unlayered(&shader);
    texture_ids[9] = 0;
}

static void check_wrapped_uv(const QRWorldUV *uv, const texModInfo_t *mods) {
    const double times[] = {-64.875, -9.25, -1.25, -0.5, 0, 0.125, 7.25, 31.7, 119.5, 2048.0, 36000.0};
    for (size_t i = 0; i < sizeof times / sizeof *times; ++i) {
        double t = times[i] - uv->offset;
        for (int j = 0; j < 2; ++j) {
            double st = world.vertices[0].uv[j];
            const float *xyz = world.vertices[0].xyz;
            double spatial = j ? xyz[1] : xyz[0] + xyz[2];
            int slot = (int)(spatial + (uv->phase + uv->frequency * t) * 1024) & 1023;
            float wave = (float)sin(slot * (2 * acos(-1.0) / 1023));
            double original = mods[1].scroll[j] * t;
            double packed = uv->scroll[j] * t;
            float gl = st * mods[0].scale[j] + (float)(original - floor(original)) + mods[2].wave.amplitude * wave;
            float traced = (st + (float)(packed - floor(packed)) + uv->amplitude * wave) * uv->scale[j];
            // Repeat sampling identifies coordinates differing by whole tiles.
            assert(fabs(remainder(gl - traced, 1.0)) < 0.00001);
        }
    }
}

static void check_player_mark(void) {
    const unsigned blend = GLS_SRCBLEND_ZERO | GLS_DSTBLEND_ONE_MINUS_SRC_COLOR;
    image_t image = {7, 0};
    shaderStage_t stage = {.stateBits = blend, .active = 1,
        .bundle = {{.image = {&image}, .tcGen = TCGEN_TEXTURE}}};
    shader_t mark = {.name = "markshadow", .numUnfoggedPasses = 1, .polygonOffset = 1,
                     .stages = {&stage}};
    assert(QR_PlayerMark(&mark, texture_ids, 12, blend));
    assert(!QR_PlayerMark(NULL, texture_ids, 12, blend));
    assert(!QR_PlayerMark(&mark, texture_ids, 98, blend));
    assert(!QR_PlayerMark(&mark, texture_ids, 12, blend | GLS_DEPTHMASK_TRUE));
    shader_t other = mark;
    strcpy(other.name, "markShadowOther");
    assert(!QR_PlayerMark(&other, texture_ids, 12, blend));
    mark.remappedShader = &other;
    assert(!QR_PlayerMark(&mark, texture_ids, 12, blend));
    mark.remappedShader = NULL;
    mark.polygonOffset = 0;
    assert(!QR_PlayerMark(&mark, texture_ids, 12, blend));
    mark.polygonOffset = 1;
    mark.numUnfoggedPasses = 2;
    assert(!QR_PlayerMark(&mark, texture_ids, 12, blend));
    mark.numUnfoggedPasses = 1;
    stage.bundle[1].image[0] = &image;
    assert(!QR_PlayerMark(&mark, texture_ids, 12, blend));
    stage.bundle[1].image[0] = NULL;
    stage.stateBits = GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
    assert(!QR_PlayerMark(&mark, texture_ids, 12, stage.stateBits));
    assert(!QR_PlayerMark(&mark, texture_ids, 12, blend));
}

static void check_environment_cover(surfaceType_t *face) {
    image_t background = {7, 0}, reflection = {9, 0}, cover = {65535, 0}, light = {8, 0};
    texture_ids[9] = 23;
    texModInfo_t mods[] = {
        {.type = TMOD_SCALE, .scale = {2, 2}},
        {.type = TMOD_SCROLL, .scroll = {0.25f, -0.5f}},
        {.type = TMOD_TURBULENT, .wave = {0, 0.125f, -0.75f, 4}}
    };
    shaderStage_t base = {.active = 1, .stateBits = GLS_DEPTHMASK_TRUE, .alphaGen = AGEN_SKIP,
                          .bundle = {{.image = {&background}, .tcGen = TCGEN_TEXTURE,
                                      .numTexMods = 3, .texMods = mods}}};
    shaderStage_t env = {.active = 1, .stateBits = GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE,
                         .alphaGen = AGEN_SKIP,
                         .bundle = {{.image = {&reflection}, .tcGen = TCGEN_ENVIRONMENT_MAPPED}}};
    shaderStage_t top = {.active = 1, .stateBits = GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA,
                         .bundle = {{.image = {&cover}, .tcGen = TCGEN_TEXTURE}}};
    shaderStage_t filter = {.active = 1, .stateBits = GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO,
                            .bundle = {{.image = {&light}, .tcGen = TCGEN_LIGHTMAP, .isLightmap = 1}}};
    shader_t shader = {.sort = SS_OPAQUE, .numUnfoggedPasses = 4, .timeOffset = -1.25,
                       .stages = {&base, &env, &top, &filter}};
    msurface_t surface = {face, &shader};
    bmodel_t model = {&surface, 1};
    const unsigned layered = 1u | (31u << 2);
    QRWorldUV expected = {{0.125f, -0.25f}, {2, 2}, 0.0625f, -0.75f, 4, -1.25f};
    for (int merged = 0; merged <= 1; ++merged) {
        if (merged) {
            shader.multitextureEnv = GL_ADD;
            shader.numUnfoggedPasses = 3;
            base.bundle[1] = env.bundle[0];
            shader.stages[1] = &top;
            shader.stages[2] = &filter;
            shader.stages[3] = NULL;
        }
        assert(extract(&model) && world.materials == 1 && world.approximate == 1);
        assert(world.table[0].texture == 12 && world.table[0].flags == layered);
        assert(!world.table[0].cutoff && !memcmp(&world.uv[0], &expected, sizeof(expected)));
        assert(world.vertices[0].uv[0] == -2.5f && world.vertices[0].uv[1] == 3.25f);
        check_wrapped_uv(&world.uv[0], mods);
        QRWorldMaterial actor;
        assert(qr_world_source(&shader, texture_ids, &actor) == 1);
        assert(actor.texture == 12 && actor.flags == 1u);

        // The cover has its own stationary coordinates, independent of base animation.
        assert(qr_world_traced_environment(&shader, texture_ids, 23, env.stateBits) == !merged);
        assert(!qr_world_traced_environment(&shader, texture_ids, 12, env.stateBits));
        assert(!qr_world_traced_environment(&shader, texture_ids, 23, top.stateBits));
        mods[0].scale[0] = mods[0].scale[1] = 4;
        assert(extract(&model) && world.table[0].flags == layered);
        check_wrapped_uv(&world.uv[0], mods);
        mods[0].scale[0] = mods[0].scale[1] = 3;
        mods[1].scroll[0] = 4096;
        assert(extract(&model) && world.table[0].flags == layered);
        assert(!memcmp(&world.uv[0], &(QRWorldUV){0}, sizeof(QRWorldUV)));
        mods[1].scroll[0] = 0.25f;
        const float unsupported[][2] = {{0, 0}, {-2, -2}, {0.5f, 0.5f}, {2, 3}};
        for (size_t i = 0; i < sizeof unsupported / sizeof *unsupported; ++i) {
            memcpy(mods[0].scale, unsupported[i], sizeof(mods[0].scale));
            assert(extract(&model) && world.table[0].flags == layered);
            assert(!memcmp(&world.uv[0], &(QRWorldUV){0}, sizeof(QRWorldUV)));
        }
        mods[0].scale[0] = mods[0].scale[1] = 2;
        background.flags = IMGFLAG_CLAMPTOEDGE;
        assert(extract(&model) && world.table[0].flags == layered);
        assert(!memcmp(&world.uv[0], &(QRWorldUV){0}, sizeof(QRWorldUV)));
        background.flags = 0;
        const int omitted[] = {TMOD_ROTATE, TMOD_TRANSFORM, TMOD_ENTITY_TRANSLATE};
        for (size_t i = 0; i < sizeof omitted / sizeof *omitted; ++i) {
            mods[0].type = omitted[i];
            assert(extract(&model) && world.table[0].flags == layered);
            assert(!memcmp(&world.uv[0], &(QRWorldUV){0}, sizeof(QRWorldUV)));
        }
        mods[0].type = TMOD_SCALE;
        texModInfo_t previous[] = {mods[1], mods[2], mods[0]};
        base.bundle[0].texMods = previous;
        assert(extract(&model) && world.table[0].flags == layered);
        QRWorldUV original = {{0.25f, -0.5f}, {2, 2}, 0.125f, -0.75f, 4, -1.25f};
        assert(!memcmp(&world.uv[0], &original, sizeof(original)));
        base.bundle[0].texMods = mods;

        #define REJECT_ENV(field, value) do { \
            unsigned char saved[sizeof(field)]; \
            memcpy(saved, &(field), sizeof(saved)); \
            (field) = (value); \
            assert(extract(&model) && world.materials == 1); \
            assert(!(world.table[0].flags & 0x7ffeu)); \
            assert(!memcmp(&world.uv[0], &(QRWorldUV){0}, sizeof(QRWorldUV))); \
            memcpy(&(field), saved, sizeof(saved)); \
        } while (0)
        REJECT_ENV(shader.multitextureEnv, GL_MODULATE);
        if (merged) REJECT_ENV(base.rgbGen, CGEN_IDENTITY_LIGHTING);
        else {
            env.rgbGen = base.rgbGen = top.rgbGen = CGEN_IDENTITY_LIGHTING;
            assert(extract(&model) && world.table[0].flags == layered);
            env.rgbGen = base.rgbGen = top.rgbGen = CGEN_IDENTITY;
        }
        REJECT_ENV(shader.numDeforms, 1);
        REJECT_ENV(shader.defaultShader, 1);
        REJECT_ENV(shader.polygonOffset, 1);
        REJECT_ENV(shader.qr_surface_light, 73);
        REJECT_ENV(base.stateBits, 0);
        REJECT_ENV(base.bundle[0].texMods, NULL);
        REJECT_ENV(base.bundle[0].numTexMods, TR_MAX_TEXMODS + 1);
        REJECT_ENV(mods[0].type, -1);
        mods[0].type = TMOD_TRANSFORM;
        REJECT_ENV(mods[0].matrix[0][1], NAN);
        REJECT_ENV(mods[0].translate[1], INFINITY);
        mods[0].type = TMOD_SCALE;
        REJECT_ENV(mods[0].scale[1], NAN);
        REJECT_ENV(mods[1].scroll[0], INFINITY);
        REJECT_ENV(mods[2].wave.phase, 4097);
        REJECT_ENV(shader.timeOffset, NAN);
        REJECT_ENV(top.stateBits, top.stateBits | GLS_ATEST_GT_0);
        REJECT_ENV(top.bundle[0].numTexMods, 1);
        top.bundle[0].isVideoMap = 1;
        assert(!qr_world_traced_environment(&shader, texture_ids, 23, env.stateBits));
        top.bundle[0].isVideoMap = 0;
        REJECT_ENV(filter.stateBits, GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE);
        REJECT_ENV(filter.stateBits, GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ONE);
        unsigned original_filter = filter.stateBits;
        filter.stateBits = GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ONE_MINUS_DST_ALPHA;
        assert(extract(&model) && world.materials == 1 && world.table[0].flags == layered);
        assert(world.table[0].texture == 12 && !memcmp(&world.uv[0], &expected, sizeof(expected)));
        assert(qr_world_traced_environment(&shader, texture_ids, 23, env.stateBits) == !merged);
        REJECT_ENV(filter.stateBits, filter.stateBits | GLS_DEPTHMASK_TRUE);
        REJECT_ENV(filter.bundle[0].isLightmap, 0);
        REJECT_ENV(top.alphaGen, AGEN_VERTEX);
        filter.stateBits = original_filter;
        REJECT_ENV(filter.bundle[0].isLightmap, 0);
        REJECT_ENV(filter.bundle[0].tcGen, TCGEN_TEXTURE);
        REJECT_ENV(filter.bundle[0].numTexMods, 1);
        if (!merged) REJECT_ENV(env.stateBits, top.stateBits);
        textureBundle_t *reflection_map = merged ? &base.bundle[1] : &env.bundle[0];
        REJECT_ENV(reflection_map->tcGen, TCGEN_TEXTURE);
        REJECT_ENV(reflection_map->numTexMods, 1);
        REJECT_ENV(reflection_map->isLightmap, 1);
        REJECT_ENV(reflection_map->isVideoMap, 1);
        REJECT_ENV(reflection_map->image[0], NULL);
        REJECT_ENV(texture_ids[9], 0);
        REJECT_ENV(texture_ids[9], 12);
        REJECT_ENV(texture_ids[8], 0);
        REJECT_ENV(texture_ids[65535], 0);
        for (int i = 0; i < shader.numUnfoggedPasses; ++i) {
            shaderStage_t *s = shader.stages[i];
            REJECT_ENV(s->active, 0);
            REJECT_ENV(s->isDetail, 1);
            REJECT_ENV(s->rgbGen, CGEN_VERTEX);
            REJECT_ENV(s->alphaGen, AGEN_VERTEX);
            REJECT_ENV(s->bundle[0].numImageAnimations, 1);
            REJECT_ENV(s->bundle[0].image[1], &reflection);
            REJECT_ENV(s->bundle[1].image[1], &reflection);
        }
        #undef REJECT_ENV
    }
    texture_ids[9] = 0;
}

static void check_outer_cover(surfaceType_t *face) {
    image_t background = {7, 0}, moving = {9, 0}, cover = {65535, 0}, light = {8, 0};
    texture_ids[9] = 23;
    texModInfo_t mods[] = {
        {.type = TMOD_SCROLL, .scroll = {0.25f, -0.5f}},
        {.type = TMOD_TURBULENT, .wave = {0, 0.125f, -0.75f, 4, GF_SIN}},
        {.type = TMOD_SCALE, .scale = {-2, 0.5f}}
    };
    texModInfo_t turn[] = {
        {.type = TMOD_ROTATE, .rotateSpeed = -45},
        {.type = TMOD_STRETCH, .wave = {1, 0.25f, 0, 2, GF_SIN}}
    };
    texModInfo_t shrink[] = {
        {.type = TMOD_ROTATE, .rotateSpeed = 30},
        {.type = TMOD_SCALE, .scale = {0.5f, 0.5f}}
    };
    const unsigned alpha = GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
    shaderStage_t base = {.stateBits = GLS_DEPTHMASK_TRUE,
                          .bundle = {{.image = {&background}, .tcGen = TCGEN_TEXTURE,
                                      .numTexMods = 3, .texMods = mods}}};
    shaderStage_t inner = {.stateBits = alpha, .alphaGen = AGEN_SKIP,
                           .bundle = {{.image = {&moving}, .tcGen = TCGEN_TEXTURE,
                                       .numTexMods = 2, .texMods = turn}}};
    shaderStage_t middle = inner;
    shaderStage_t outer = {.stateBits = alpha, .bundle = {{.image = {&cover}, .tcGen = TCGEN_TEXTURE}}};
    shaderStage_t baked = {.stateBits = 0x13, .bundle = {{.image = {&light}, .isLightmap = 1}}};
    shader_t shader = {.sort = SS_OPAQUE, .numUnfoggedPasses = 5,
                       .stages = {&base, &inner, &middle, &outer, &baked}};
    msurface_t surface = {face, &shader};
    bmodel_t model = {&surface, 1};
    QRWorldUV expected = {{0.25f, -0.5f}, {-2, 0.5f}, 0.125f, -0.75f, 4, 0};
    unsigned layered = 1u | (31u << 2), unlayered = 1u | QR_WORLD_BASE_UV;
    assert(extract(&model) && world.materials == 1 && world.approximate == 1);
    assert(world.table[0].texture == 12 && world.table[0].flags == layered);
    assert(!memcmp(&world.uv[0], &expected, sizeof(expected)));
    QRWorldMaterial actor;
    assert(qr_world_source(&shader, texture_ids, &actor) == 1);
    assert(actor.flags == 1u && actor.texture == 12);
    baked.stateBits = 0;
    assert(extract(&model) && world.table[0].flags == unlayered);
    baked.stateBits = GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE;
    assert(extract(&model) && world.table[0].flags == unlayered);
    baked.stateBits = GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ONE_MINUS_DST_ALPHA;
    assert(extract(&model) && world.table[0].flags == layered);
    baked.stateBits = GLS_SRCBLEND_ZERO | GLS_DSTBLEND_SRC_COLOR;
    assert(extract(&model) && world.table[0].flags == layered);
    middle.bundle[0].texMods = shrink;
    assert(extract(&model) && world.table[0].flags == layered);
    shader.numUnfoggedPasses = 4;
    assert(extract(&model) && world.table[0].flags == layered);
    inner.bundle[0].numTexMods = 0;
    assert(extract(&model) && world.table[0].flags == layered);
    middle.stateBits = GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE;
    assert(extract(&model) && world.table[0].flags == (1u | (23u << 2)));
    inner.bundle[0].numTexMods = 2;
    assert(extract(&model) && world.table[0].flags == unlayered);
    assert(!memcmp(&world.uv[0], &expected, sizeof(expected)));
    middle = inner;
    middle.stateBits |= GLS_ATEST_GT_0;
    assert(extract(&model) && world.table[0].flags == unlayered);
    middle = baked;
    assert(extract(&model) && world.table[0].flags == unlayered);
    middle = inner;
    middle.bundle[1] = baked.bundle[0];
    assert(extract(&model) && world.table[0].flags == unlayered);
    middle = inner;
    middle.bundle[0].numImageAnimations = 2;
    assert(extract(&model) && world.table[0].flags == unlayered);
    middle = inner;
    middle.bundle[0].texMods = NULL;
    assert(extract(&model) && world.table[0].flags == unlayered);
    middle = inner;
    middle.bundle[0].numTexMods = TR_MAX_TEXMODS + 1;
    assert(extract(&model) && world.table[0].flags == unlayered);
    middle = inner;
    turn[1].wave.frequency = NAN;
    assert(extract(&model) && world.table[0].flags == unlayered);
    turn[1].wave.frequency = 2;
    outer.alphaGen = AGEN_VERTEX;
    assert(extract(&model) && world.table[0].flags == unlayered);
    outer.alphaGen = AGEN_SKIP;
    outer.rgbGen = CGEN_VERTEX;
    assert(extract(&model) && world.table[0].flags == unlayered);
    outer.rgbGen = CGEN_IDENTITY;
    outer.bundle[0].tcGen = 0;
    assert(extract(&model) && world.table[0].flags == unlayered);
    outer.bundle[0].tcGen = TCGEN_TEXTURE;
    outer.bundle[0].numTexMods = 2;
    outer.bundle[0].texMods = turn;
    assert(extract(&model) && world.table[0].flags == unlayered);
    outer.bundle[0].numTexMods = 0;
    shader.numUnfoggedPasses = 5;
    shader.stages[4] = &base;
    assert(extract(&model) && world.table[0].flags == unlayered);
    shaderStage_t malformed = inner;
    malformed.bundle[0].texMods = NULL;
    shader.stages[4] = &malformed;
    assert(extract(&model) && world.table[0].flags == unlayered);
    shader.stages[4] = &baked;
    mods[0].type = TMOD_ROTATE;
    assert(extract(&model) && world.table[0].flags == 1u);
    mods[0].type = TMOD_SCROLL;
    texture_ids[9] = 0;
    assert(extract(&model) && world.table[0].flags == unlayered);
    texture_ids[9] = QR_TEXTURES;
    assert(!extract(&model));
    texture_ids[9] = 0;
}

static void check_layers(surfaceType_t *face) {
    image_t background = {7, 0}, cover = {65535, 0}, other = {9, 0}, light = {8, 0};
    shaderStage_t base = {.bundle = {{.image = {&background}, .tcGen = TCGEN_TEXTURE,
                                      .numTexMods = 2}}};
    shaderStage_t alpha = {.stateBits = 0x65,
                           .bundle = {{.image = {&cover}, .tcGen = TCGEN_TEXTURE}}};
    shaderStage_t baked = {.bundle = {{.image = {&light}, .isLightmap = 1}}};
    shader_t floor = {.sort = SS_OPAQUE, .numUnfoggedPasses = 3, .qr_surface_light = 960,
                      .stages = {&base, &alpha, &baked}};
    shaderStage_t alternate = alpha;
    alternate.bundle[0].image[0] = &other;
    shader_t second = floor;
    second.stages[1] = &alternate;
    msurface_t surfaces[] = {{face, &floor}, {face, &second}, {face, &floor}};
    bmodel_t model = {surfaces, 3};
    texture_ids[9] = QR_TEXTURES - 1;
    assert(extract(&model) && world.materials == 2 && world.approximate == 3);
    assert(world.table[0].texture == 12 && world.table[1].texture == 12);
    assert(world.table[0].flags == (1u | 31u << 2 | 960u << 16));
    assert(world.table[1].flags == (1u | 8191u << 2 | 960u << 16));
    assert(!world.table[0].cutoff && !world.vertices[0].material &&
           world.vertices[3].material == 1 && !world.vertices[6].material);
    QRWorldMaterial m;
    QRWorldUV uv;
    assert(qr_world_source(&floor, texture_ids, &m) == 1);
    assert(m.texture == 12 && m.flags == (1u | 960u << 16));

    floor.numUnfoggedPasses = 2;
    floor.qr_surface_light = 0;
    base.bundle[0].numTexMods = 0;
    alpha.stateBits |= 0x100; // Unrelated depth state.
    assert(qr_world_material(&floor, texture_ids, &m, &uv) == 1 && m.flags == (1u | 31u << 2));
    base.stateBits = GLS_ATEST_GE_80;
    check_unlayered(&floor);
    base.stateBits = 0;
    const unsigned unsupported[] = {0, 0x22, 0x55, 0x65 | GLS_ATEST_GT_0};
    for (size_t i = 0; i < sizeof unsupported / sizeof *unsupported; ++i) {
        alpha.stateBits = unsupported[i];
        check_unlayered(&floor);
    }
    alpha.stateBits = 0x65;
    // The parser may elide identity alpha. A zero vertex alpha must never
    // be replaced with the cover's own potentially opaque alpha channel.
    alpha.alphaGen = AGEN_SKIP;
    assert(qr_world_material(&floor, texture_ids, &m, &uv) == 1 && m.flags == (1u | 31u << 2));
    alpha.alphaGen = AGEN_VERTEX;
    check_unlayered(&floor);
    alpha.alphaGen = AGEN_IDENTITY;
    alpha.rgbGen = CGEN_VERTEX;
    check_unlayered(&floor);
    alpha.rgbGen = CGEN_IDENTITY;
    base.rgbGen = CGEN_VERTEX;
    check_unlayered(&floor);
    base.rgbGen = CGEN_IDENTITY;
    alpha.bundle[0].numTexMods = 1;
    check_unlayered(&floor);
    alpha.bundle[0].numTexMods = 0;
    for (int i = 0; i < 2; ++i) {
        textureBundle_t *bundle = floor.stages[i]->bundle;
        textureBundle_t saved = bundle[0];
        bundle[1] = baked.bundle[0];
        check_unlayered(&floor);
        bundle[1] = (textureBundle_t){0};
        bundle[0].tcGen = 0;
        check_unlayered(&floor);
        bundle[0] = saved;
        bundle[0].numImageAnimations = 2;
        check_unlayered(&floor);
        bundle[0] = saved;
        bundle[0].isVideoMap = 1;
        check_unlayered(&floor);
        bundle[0] = saved;
        bundle[0].isLightmap = 1;
        check_unlayered(&floor);
        bundle[0] = saved;
        bundle[0].image[0] = NULL;
        check_unlayered(&floor);
        bundle[0] = saved;
        unsigned *id = &texture_ids[saved.image[0]->texnum], original = *id;
        *id = 0;
        check_unlayered(&floor);
        *id = QR_TEXTURES;
        assert(qr_world_material(&floor, texture_ids, &m, &uv) == -1);
        *id = original;
    }
    texture_ids[9] = 0;
}

int main(void) {
    check_sun_parser();
    check_sun();
    image_t diffuse = {7, 0}, light = {8, 0}, grate = {65535, 0};
    shaderStage_t solid = {.bundle = {
        {.image = {&light}, .isLightmap = 1},
        {.image = {&diffuse}, .tcGen = TCGEN_TEXTURE}
    }};
    shaderStage_t mask = {.stateBits = GLS_ATEST_GE_80,
                          .bundle = {{.image = {&grate}, .tcGen = TCGEN_TEXTURE}}};
    shader_t opaque = {.sort = SS_OPAQUE, .numUnfoggedPasses = 1, .stages = {&solid}};
    shader_t cutout = {.sort = SS_SEE_THROUGH, .numUnfoggedPasses = 1, .stages = {&mask}};
    shader_t sky = {.isSky = 1, .remappedShader = &cutout};
    srfSurfaceFace_t face = {
        .surfaceType = SF_FACE, .plane.normal = {0, 0, 1},
        .numPoints = 3, .numIndices = 3, .ofsIndices = offsetof(srfSurfaceFace_t, indices),
        .points = {{0, 0, 7}, {4, 0, 7}, {0, 2, 7, -2.5f, 3.25f, 0.5f, 0.5f}},
        .indices = {2, 0, 1}
    };
    // Two shader uses of the same image need separate response slots.
    // Repeated and remapped instances of the first should still share.
    {
        shaderStage_t base = {.active = 1, .stateBits = GLS_DEPTHMASK_TRUE,
            .bundle = {{.image = {&diffuse}, .tcGen = TCGEN_TEXTURE}}};
        shader_t left = {.sort = SS_OPAQUE, .stages = {&base}, .numUnfoggedPasses = 1,
                         .name = "A"};
        shader_t right = left;
        right.name[0] = 'B';
        shader_t alias = {.remappedShader = &left};
        msurface_t uses[] = {{&face.surfaceType, &left}, {&face.surfaceType, &right},
                              {&face.surfaceType, &alias}};
        bmodel_t section = {uses, 3};
        assert(extract(&section) && world.materials == 2 && world.triangles == 3);
        assert(world.table[0].texture == 0x0041a00cu && world.table[1].texture == 0x0042a00cu);
        assert(world.vertices[0].material == 0 && world.vertices[3].material == 1 &&
               world.vertices[6].material == 0);
        assert(qr_draw_use(&left, texture_ids, 12, 0, 0, 7, 0, 0) == 0x51550041u);
        assert(!qr_draw_use(&left, texture_ids, 12, 0, 0, 8, 0, 0));
        assert(!qr_draw_use(&left, texture_ids, 12, 98, 1, 7, 8, GL_MODULATE));
        left.multitextureEnv = GL_MODULATE;
        base.bundle[1] = (textureBundle_t){.image = {&light}, .isLightmap = 1,
                                          .tcGen = TCGEN_LIGHTMAP};
        assert(qr_draw_use(&left, texture_ids, 12, 98, 1, 7, 8, GL_MODULATE) == 0x51550041u);
        assert(!qr_draw_use(&left, texture_ids, 12, 98, 1, 7, 8, GL_ADD));
        assert(!qr_draw_use(&left, texture_ids, 12, 98, 1, 7, 7, GL_MODULATE));
        assert(!qr_draw_use(&left, texture_ids, 12, 12, 1, 7, 8, GL_MODULATE));
        assert(!qr_draw_use(&left, texture_ids, 98, 12, 1, 8, 7, GL_MODULATE));
        base.bundle[1].isLightmap = 0;
        assert(!qr_world_use(&left, texture_ids, 12));
        base.bundle[1] = (textureBundle_t){0};
        left.multitextureEnv = 0;
        base.alphaGen = AGEN_VERTEX;
        assert(!qr_world_use(&left, texture_ids, 12));
        base.alphaGen = AGEN_SKIP;
        base.stateBits |= GLS_ATEST_GE_80;
        assert(extract(&section) && world.materials == 1 && world.table[0].texture == 12);
        base.stateBits = GLS_DEPTHMASK_TRUE | GLS_SRCBLEND_ONE;
        assert(!qr_world_use(&left, texture_ids, 12));
        base.stateBits = GLS_DEPTHMASK_TRUE;
        left.numUnfoggedPasses = 2;
        assert(!qr_world_use(&left, texture_ids, 12));
        left.numUnfoggedPasses = 1;
        left.stages[1] = &mask;
        assert(!qr_world_use(&left, texture_ids, 12));
        left.stages[1] = NULL;
        left.qr_surface_light = 100;
        assert(!qr_world_use(&left, texture_ids, 12));
        left.qr_surface_light = 0;
        left.name[0] = 0;
        assert(extract(&section) && world.materials == 2 && world.table[0].texture == 12);
    }
    shader_t portal = {.sort = SS_PORTAL};
    msurface_t window = {&face.surfaceType, &portal};
    bmodel_t room = {&window, 1};
    entities = "{ classname worldspawn } { origin \"0 0 71\" classname misc_portal_surface } "
               "{ classname misc_portal_surface target camera origin \"0 0 72\" }";
    assert(extract(&room) && world.materials == 1 && world.triangles == 1);
    assert(world.table[0].flags == QR_WORLD_MIRROR && world.table[0].texture == 0 &&
           world.table[0].roughness == 0 && world.table[0].cutoff == 0);
    face.plane.normal[2] = 0;
    assert(!extract(&room) && world.omitted == 1);
    face.plane.normal[2] = 1;
    portal.numDeforms = 1;
    assert(!extract(&room) && world.omitted == 1);
    portal.numDeforms = 0;
    char *rejected[] = {NULL, "",
        "{ classname misc_portal_surface origin \"0 0 7\" } \"\" "
        "{ classname misc_portal_surface target remote origin \"0 0 7\" }",
        "{ classname misc_portal_surface origin \"0 0 72\" origin \"0 0 7\" }",
        "{ classname other classname misc_portal_surface origin \"0 0 7\" }",
        "{ classname other origin \"0 0 7\" }",
        "{ classname misc_portal_surface target remote origin \"0 0 7\" }",
        "{ classname misc_portal_surface origin \"0 0 7\" } "
        "{ origin \"0 0 6\" target remote classname misc_portal_surface }",
        "{ classname misc_portal_surface origin \"0 0 72\" }",
        "{ classname misc_portal_surface origin \"0 0 NaN\" }",
        "{ classname misc_portal_surface origin \"0 0\" }",
        "{ classname misc_portal_surface origin \"0 0 7\""};
    for (size_t case_id = 0; case_id < sizeof(rejected)/sizeof(*rejected); ++case_id) {
        entities = rejected[case_id];
        assert(!extract(&room) && world.omitted == 1);
    }
    entities = NULL;
    check_layers(&face.surfaceType);
    check_uv_modifiers(&face.surfaceType);
    check_selected_uv(&face.surfaceType);
    check_composited(&face.surfaceType);
    check_split_pulse(&face.surfaceType);
    check_animated_glow(&face.surfaceType);
    check_moving_cover(&face.surfaceType);
    check_light_only(&face.surfaceType);
    check_outer_cover(&face.surfaceType);
    check_spin_cover(&face.surfaceType);
    check_player_mark();
    check_environment_cover(&face.surfaceType);
    drawVert_t verts[] = {
        {{-500, 0, 0}, {0, 0}, {1, 0, 0}},
        {{-500, 3, 0}, {4, -1}, {1, 0, 0}},
        {{-500, 0, 9}, {0, 1}, {1, 0, 0}}
    };
    int indexes[] = {1, 2, 0};
    srfTriangles_t mesh = {SF_TRIANGLES, 3, 3, indexes, verts};
    srfGridMesh_t grid = {.surfaceType = SF_GRID, .width = 3, .height = 3};
    for (int i = 0; i < 9; ++i) {
        grid.verts[i] = (drawVert_t){{i % 3, i / 3, i == 4 ? 5 : 0}, {i, -i}, {0, 0, -1}};
    }
    surfaceType_t skip = SF_SKIP;
    msurface_t surfaces[] = {
        {&face.surfaceType, &opaque}, {&mesh.surfaceType, &sky}, {&grid.surfaceType, &opaque},
        {&skip, &opaque}, {&face.surfaceType, &opaque}
    };
    bmodel_t model = {surfaces, 4};
    QRWorldVertex *v = world.vertices;
    v[30].tint = 123;
    assert(extract(&model));
    assert(world.surfaces == 4 && world.omitted == 1 && world.approximate == 0);
    assert(world.triangles == 10 && world.materials == 2);
    assert(world.table[0].texture == 12 && world.table[0].flags == 0);
    assert(world.table[1].texture == 31 && world.table[1].cutoff == 0.5f);
    assert(v[0].xyz[1] == 2 && v[0].xyz[2] == 7 && v[0].normal[2] == 1);
    assert(v[0].uv[0] == -2.5f && v[0].uv[1] == 3.25f && v[2].xyz[0] == 4);
    assert(v[3].xyz[0] == -500 && v[3].normal[0] == 1 && v[4].xyz[2] == 9);
    assert(v[3].uv[0] == 4 && v[3].uv[1] == -1);
    for (int i = 0; i < 30; ++i) {
        assert(v[i].material == (unsigned)(i >= 3 && i < 6));
        assert(v[i].tint == 0xffffffffu);
    }
    const int patch[] = {0,3,1, 1,3,4, 1,4,2, 2,4,5, 3,6,4, 4,6,7, 4,7,5, 5,7,8};
    for (int i = 0; i < 24; ++i) {
        const drawVert_t *src = &grid.verts[patch[i]];
        assert(!memcmp(v[6+i].xyz, src->xyz, sizeof src->xyz));
        assert(!memcmp(v[6+i].uv, src->st, sizeof src->st));
    }

    // Faces, meshes and patches share one sky aperture. Ignore stage data,
    // emission and unused UVs, retaining geometry and finite normal checks.
    shader_t aperture = {.isSky = 1, .qr_surface_light = 960, .numUnfoggedPasses = 1,
                         .remappedShader = &opaque};
    shader_t proxy = {.remappedShader = &aperture};
    msurface_t openings[] = {{&face.surfaceType, &proxy}, {&mesh.surfaceType, &proxy},
                             {&grid.surfaceType, &proxy}};
    bmodel_t ceiling = {openings, 3};
    face.points[0][3] = verts[0].st[1] = grid.verts[0].st[0] = NAN;
    assert(extract(&ceiling));
    assert(world.triangles == 10 && !world.omitted && world.approximate == 3 && world.materials == 1);
    assert(world.table[0].texture == 0 && world.table[0].flags == 3 &&
           world.table[0].cutoff == 0 && world.table[0].roughness == 1);
    assert(v[0].xyz[2] == 7 && v[3].xyz[0] == -500 && v[11].xyz[2] == 5);
    for (int i = 0; i < 30; ++i) assert(!v[i].material && !v[i].uv[0] && !v[i].uv[1]);
    verts[0].normal[0] = NAN;
    assert(!extract(&ceiling));
    verts[0].normal[0] = 1;
    QRWorldMaterial material;
    QRWorldLookup lookup = {0};
    memset(&world, 0, offsetof(QRWorld, vertices));
    assert(!qr_world_source(&proxy, texture_ids, &material));
    assert(qr_world_brush(&world, &lookup, &ceiling, texture_ids));
    assert(world.omitted == 3 && !world.materials && !world.triangles);
    face.points[0][3] = verts[0].st[1] = grid.verts[0].st[0] = 0;

    opaque.qr_surface_light = 960;
    assert(extract(&model) && world.approximate == 2);
    assert(world.table[0].flags == (1u | 960u << 16));
    opaque.qr_surface_light = 0;
    // A valid prefix must never turn a truncated or malformed model into success.
    memset(&world, 0, offsetof(QRWorld, vertices));
    world.omitted = 1;
    assert(!qr_extract_world(&world, &model, texture_ids));
    model.numSurfaces = 5;
    assert(!extract(&model) && v[30].tint == 123);
    shaderStage_t third = solid;
    third.bundle[1].image[0] = &light;
    shader_t extra = opaque;
    extra.stages[0] = &third;
    surfaces[2].shader = &extra;
    model.numSurfaces = 3;
    assert(!extract(&model) && world.table[2].texture == 0);
    surfaces[2].shader = &opaque;
    grid.width = MAX_GRID_SIZE + 1;
    assert(!extract(&model));
    grid.width = 3;
    grid.height = 1;
    assert(!extract(&model));
    model.numSurfaces = 2;
    indexes[2] = 3;
    assert(!extract(&model));
    indexes[2] = -1;
    assert(!extract(&model));
    indexes[2] = 0;
    mesh.numIndexes = 2;
    assert(!extract(&model));
    mesh.numIndexes = 3;
    verts[2].st[1] = NAN;
    assert(!extract(&model));
    verts[2].st[1] = 1;

    // Reuse the same storage. A remap must not survive its removal.
    sky.remappedShader = NULL;
    assert(extract(&model) && !world.omitted && world.triangles == 2 && world.materials == 2);
    assert(world.table[1].flags == 3 && v[3].material == 1);
    surfaces[1].shader = &cutout;
    mask.stateBits = GLS_ATEST_LT_80;
    mask.active = 1;
    assert(extract(&model) && world.omitted == 1 && world.triangles == 1);
    mask.stateBits |= GLS_DEPTHMASK_TRUE;
    assert(extract(&model) && !world.omitted && world.triangles == 2 && world.materials == 2);
    assert(world.table[1].texture == 31 && !world.table[1].flags && world.table[1].cutoff == -0.5f);
    assert(qr_world_source(&cutout, texture_ids, &material) == 1);
    assert(!memcmp(&material, &world.table[1], sizeof(material)));
    mask.alphaGen = AGEN_SKIP;
    assert(qr_world_source(&cutout, texture_ids, &material) == 1 && material.cutoff == -0.5f);
    // Both the native draw decision and the world must decline together.
    cutout.stages[MAX_SHADER_STAGES - 1] = &mask;
    assert(!qr_world_source(&cutout, texture_ids, &material));
    assert(extract(&model) && world.omitted == 1 && world.triangles == 1);
    cutout.stages[MAX_SHADER_STAGES - 1] = NULL;
    for (int i = 0; i < 2; ++i) {
        mask.bundle[i].image[1] = &light;
        assert(!qr_world_source(&cutout, texture_ids, &material));
        assert(extract(&model) && world.omitted == 1 && world.triangles == 1);
        mask.bundle[i].image[1] = NULL;
    }
    mask.alphaGen = AGEN_VERTEX;
    assert(!qr_world_source(&cutout, texture_ids, &material));
    assert(extract(&model) && world.omitted == 1 && world.triangles == 1);
    mask.alphaGen = AGEN_IDENTITY;
    mask.rgbGen = CGEN_VERTEX;
    assert(!qr_world_source(&cutout, texture_ids, &material));
    mask.rgbGen = CGEN_IDENTITY;
    cutout.numDeforms = 1;
    assert(!qr_world_source(&cutout, texture_ids, &material));
    cutout.numDeforms = 0;
    cutout.qr_surface_light = 1;
    assert(!qr_world_source(&cutout, texture_ids, &material));
    cutout.qr_surface_light = 0;
    mask.bundle[1].image[0] = &light;
    assert(!qr_world_source(&cutout, texture_ids, &material));
    mask.bundle[1].image[0] = NULL;
    mask.bundle[0].numTexMods = 1;
    assert(!qr_world_source(&cutout, texture_ids, &material));
    mask.bundle[0].numTexMods = 0;
    mask.stateBits |= GLS_SRCBLEND_ONE;
    assert(!qr_world_source(&cutout, texture_ids, &material));
    mask.stateBits = GLS_ATEST_GT_0;
    assert(extract(&model) && world.table[1].cutoff == FLT_MIN);
    texture_ids[65535] = texture_ids[7];
    assert(extract(&model) && world.materials == 2 && v[3].material != v[0].material);
    texture_ids[65535] = QR_TEXTURES;
    assert(!extract(&model));
    texture_ids[65535] = 0;
    assert(!extract(&model));
    model.numSurfaces = 1;
    solid.bundle[1].image[0] = NULL;
    assert(extract(&model) && world.approximate == 1);
    assert(world.table[0].texture == 0 && (world.table[0].flags & 1u));
    solid.bundle[1].image[0] = &diffuse;
    solid.stateBits = GLS_SRCBLEND_BITS;
    assert(!extract(&model)); // All surfaces omitted.
    solid.stateBits = 0;
    face.indices[1] = 3;
    assert(!extract(&model));
    face.indices[1] = 0;
    face.ofsIndices -= sizeof(int);
    assert(!extract(&model));
    model.numSurfaces = -1;
    assert(!extract(&model));
    return 0;
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("gcc"), "External lab and gcc required")
class WorldExtractionTests(unittest.TestCase):
    def test_synthetic_model(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="world-") as tmp:
            work = Path(tmp)
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            # Compile the actual parser additions alongside the synthetic shader.
            edits = (include / "native.edits").read_text(encoding="utf-8")
            helper = edits.split("@@ renderergl1/tr_shader.c 23 0\n", 1)[1].split("@@ ", 1)[0]
            lines = helper.splitlines()
            self.assertTrue(lines and all(line.startswith("+") for line in lines))
            (work / "sun_parser.h").write_text("".join(line[1:] + "\n" for line in lines),
                                               encoding="utf-8", newline="\n")
            start = edits.index("+static int QR_PlayerMark(")
            end = edits.index("+static int QR_SubmitWorld(", start)
            lines = edits[start:end].splitlines()
            self.assertTrue(lines and all(line.startswith("+") for line in lines))
            (work / "player_mark.h").write_text("".join(line[1:] + "\n" for line in lines),
                                                encoding="utf-8", newline="\n")
            (work / "check.c").write_text(SOURCE, encoding="utf-8", newline="\n")
            for flags in ([], ["-O3", "-ffast-math"]):
                with self.subTest(flags=flags):
                    subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", *flags,
                                    "-I", include, "check.c", "-o", "check.exe", "-lm"],
                                   cwd=work, env=env, check=True, timeout=90)
                    subprocess.run([work / "check.exe"], cwd=work, env=env, check=True, timeout=10)
