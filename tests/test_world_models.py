# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise animated actor extraction on the CPU with a synthetic loaded model."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


SOURCE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include <assert.h>
#include <limits.h>
#include <math.h>
#include <stddef.h>
#ifdef _WIN32
#include <windows.h>
#include <stdlib.h>
#define QR_WORLD_TRANSPORT
#endif
#include "world_bus.h"

// Keep the packet layout and leave space for sentinels after each producer limit.
#undef QR_WORLD_TRIANGLES
#undef QR_WORLD_MATERIALS
#define QR_WORLD_TRIANGLES 3u
#define QR_WORLD_MATERIALS 2u
#undef QR_WORLD_PREFIX
#define QR_WORLD_PREFIX offsetof(QRWorld, vertices)
#undef QR_ACTOR_PREFIX
#define QR_ACTOR_PREFIX offsetof(QRWorld, uv)
#define QR_TEXTURES 64

// Minimal renderer inputs for the real material lookup and vertex writer.
enum { MAX_MAP_DRAW_SURFS = 64, MAX_MAP_DRAW_VERTS = 256, MAX_MAP_DRAW_INDEXES = 512,
       MAX_FACE_POINTS = 16, MAX_GRID_SIZE = 8, MAX_SHADER_STAGES = 4, TR_MAX_TEXMODS = 4,
       NUM_TEXTURE_BUNDLES = 2, TCGEN_TEXTURE = 1, TCGEN_ENVIRONMENT_MAPPED = 2, TCGEN_LIGHTMAP = 3,
       GL_ADD = 0x104, SS_OPAQUE = 3, SS_SEE_THROUGH = 5, SS_BLEND0 = 9, SS_BLEND1 = 10 };
enum { GLS_ATEST_GT_0 = 0x10000000, GLS_ATEST_LT_80 = 0x20000000, GLS_ATEST_GE_80 = 0x40000000,
       GLS_ATEST_BITS = 0x70000000, GLS_SRCBLEND_BITS = 0x0f, GLS_DSTBLEND_BITS = 0xf0,
       GLS_SRCBLEND_ONE = 0x02, GLS_DSTBLEND_ONE = 0x20, GLS_DSTBLEND_SRC_ALPHA = 0x50,
       GLS_SRCBLEND_DST_COLOR = 3, GLS_DSTBLEND_ZERO = 0x10, GLS_DSTBLEND_ONE_MINUS_DST_ALPHA = 0x80,
       GLS_SRCBLEND_ZERO = 1, GLS_DSTBLEND_SRC_COLOR = 0x30, GL_MODULATE = 0x2100,
       GLS_DEPTHMASK_TRUE = 0x100,
       GLS_SRCBLEND_SRC_ALPHA = 0x05, GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA = 0x60 };
enum { IMGFLAG_CLAMPTOEDGE = 0x40 };
typedef struct { unsigned texnum, flags; } image_t;
enum { GF_SIN = 1, GF_SQUARE };
enum { TMOD_SCROLL = 1, TMOD_TURBULENT, TMOD_SCALE, TMOD_ROTATE, TMOD_STRETCH,
       TMOD_TRANSFORM, TMOD_ENTITY_TRANSLATE };
typedef struct {
    int type;
    float scroll[2], scale[2], rotateSpeed, matrix[2][2], translate[2];
    struct { float base, amplitude, phase, frequency; int func; } wave;
} texModInfo_t;
typedef struct {
    image_t *image[3];
    int isLightmap, isVideoMap, numTexMods, tcGen, numImageAnimations;
    texModInfo_t *texMods;
} textureBundle_t;
typedef struct { float base, amplitude, phase, frequency; int func; } waveForm_t;
enum { CGEN_IDENTITY = 0, CGEN_VERTEX = 1, CGEN_WAVEFORM = 2, CGEN_IDENTITY_LIGHTING = 3, CGEN_LIGHTING_DIFFUSE = 4,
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
    unsigned qr_surface_light;
    float qr_sun_direction[3], qr_sun_irradiance[3];
    int qr_sun_state;
    int isSky, numUnfoggedPasses, numDeforms, defaultShader, polygonOffset;
    int multitextureEnv;
    double timeOffset, clampTime;
} shader_t;
typedef enum { SF_FACE, SF_TRIANGLES, SF_GRID, SF_MD3 } surfaceType_t;
typedef struct { surfaceType_t *data; shader_t *shader; } msurface_t;
typedef struct { msurface_t *firstSurface; int numSurfaces; } bmodel_t;
typedef struct { float xyz[3], st[2], normal[3]; } drawVert_t;
typedef struct {
    surfaceType_t surfaceType;
    struct { float normal[3]; } plane;
    int numPoints, numIndices, ofsIndices;
    float points[3][8];
} srfSurfaceFace_t;
typedef struct {
    surfaceType_t surfaceType;
    int numVerts, numIndexes;
    int *indexes;
    drawVert_t *verts;
} srfTriangles_t;
typedef struct { surfaceType_t surfaceType; int width, height; drawVert_t verts[9]; } srfGridMesh_t;
#include "world_extract.h"

// Synthetic in-memory records. All offsets are measured from their own header.
#define MD3_XYZ_SCALE (1.0f / 64.0f)
#define FUNCTABLE_SIZE 1024
enum { MOD_MESH = 1, RF_WRAP_FRAMES = 2, MAX_SKIN_SURFACES = 256,
       MD3_IDENT = 0x33504449, MD3_VERSION = 15, MD3_MAX_LODS = 3,
       MD3_MAX_FRAMES = 1024, MD3_MAX_SURFACES = 32, MD3_MAX_SHADERS = 256,
       MD3_MAX_VERTS = 4096, MD3_MAX_TRIANGLES = 8192 };
typedef struct {
    int ident, version;
    char name[64];
    int flags, numFrames, numTags, numSurfaces, numSkins, ofsFrames, ofsTags, ofsSurfaces, ofsEnd;
} md3Header_t;
typedef struct {
    int ident;
    char name[64];
    int flags, numFrames, numShaders, numVerts, numTriangles;
    int ofsTriangles, ofsShaders, ofsSt, ofsXyzNormals, ofsEnd;
} md3Surface_t;
typedef struct { int indexes[3]; } md3Triangle_t;
typedef struct { char name[64]; int shaderIndex; } md3Shader_t;
typedef struct { float st[2]; } md3St_t;
typedef struct { short xyz[3], normal; } md3XyzNormal_t;
typedef struct { int type, numLods, dataSize; md3Header_t *md3[MD3_MAX_LODS]; bmodel_t *bmodel; } model_t;
typedef struct {
    float origin[3], axis[3][3], backlerp;
    int renderfx, frame, oldframe, customShader, customSkin, skinNum, reType, hModel, nonNormalizedAxes;
} refEntity_t;
typedef struct { char name[64]; shader_t *shader; } skinSurface_t;
typedef struct { int numSurfaces; skinSurface_t *surfaces; } skin_t;
typedef struct {
    bmodel_t *bmodels;
    msurface_t *surfaces;
    int numsurfaces;
    const char *entityString;
    int numBModels;
} world_t;
static struct {
    world_t *world;
    int numModels;
    model_t *models[4];
    int numShaders, numSkins;
    shader_t *shaders[5], *defaultShader;
    skin_t *skins[2];
    image_t *whiteImage;
    float sinTable[FUNCTABLE_SIZE];
} tr;
#include "world_models.h"

typedef struct {
    md3Surface_t surface;
    md3Triangle_t triangle;
    md3Shader_t shaders[2];
    md3St_t uv[3];
    md3XyzNormal_t poses[2][3];
} Part;
typedef struct { md3Header_t header; Part part; } Actor;
typedef struct { md3Header_t header; Part parts[2]; } Pair;
static const Actor fixture = {
    .header = {.ident = MD3_IDENT, .version = MD3_VERSION, .numFrames = 2, .numSurfaces = 1,
               .ofsSurfaces = offsetof(Actor, part), .ofsEnd = sizeof(Actor)},
    .part = {
        .surface = {.ident = SF_MD3, .name = "panel", .numFrames = 2, .numShaders = 2,
                    .numVerts = 3, .numTriangles = 1, .ofsTriangles = offsetof(Part, triangle),
                    .ofsShaders = offsetof(Part, shaders), .ofsSt = offsetof(Part, uv),
                    .ofsXyzNormals = offsetof(Part, poses), .ofsEnd = sizeof(Part)},
        .triangle = {{2, 0, 1}},
        .shaders = {{.shaderIndex = 1}, {.shaderIndex = 2}},
        .uv = {{{0, 0}}, {{1, 0}}, {{-0.5f, 1.25f}}},
        .poses = {
            {{{-64, 0, 0}, 0x4040}, {{0, 192, 0}, -32704}, {{64, -128, 192}, 0}},
            {{{192, 0, 0}, 0x4040}, {{0, 192, 0}, -32704}, {{320, 128, -64}, 64}}
        }
    }
};
static const refEntity_t pose = {
    .origin = {10, 20, 30}, .axis = {{0, 1, 0}, {-1, 0, 0}, {0, 0, 1}},
    .frame = 1, .oldframe = 0, .backlerp = 0.25f
};
static Actor actor;
static model_t model;
static refEntity_t entity;
static QRWorld world;
static QRWorldLookup lookup;
static uint32_t surface_mask;
static unsigned texture_ids[65536];
static image_t images[5];
static shaderStage_t stages[5];
static shader_t shaders[5];
static skinSurface_t entries[] = {{"other", &shaders[2]}, {"panel", &shaders[3]}};
static skin_t skin = {2, entries};

static void reset(void) {
    actor = fixture;
    model = (model_t){.type = MOD_MESH, .numLods = 1, .dataSize = sizeof(actor), .md3 = {&actor.header}};
    entity = pose;
    memset(&world, 0, offsetof(QRWorld, vertices));
    memset(&lookup, 0, sizeof(lookup));
    world.state = 1;
    world.generation = 17;
    world.vertices[9].tint = 123;
    world.table[2].texture = 456;
}

static int append(void) {
    surface_mask = UINT32_MAX;
    int ok = qr_world_md3(&world, &lookup, &model, &entity, texture_ids, &surface_mask);
    assert(world.state == 1 && world.generation == 17);
    assert(world.vertices[9].tint == 123 && world.table[2].texture == 456);
    return ok;
}

static void vector(const float *v, float x, float y, float z) {
    assert(fabsf(v[0] - x) < 1e-5f && fabsf(v[1] - y) < 1e-5f && fabsf(v[2] - z) < 1e-5f);
}

static void motion(void) {
    reset();
    assert(append() && world.triangles == 1 && world.surfaces == 1 && !world.omitted);
    assert(surface_mask == 1u);
    QRWorldVertex *v = world.vertices;
    // The first index selects vertex 2. Blend 3/4 of +X with 1/4 of +Z, then rotate.
    vector(v[0].xyz, 9, 24, 30);
    vector(v[0].normal, 0, 3 / sqrtf(10), 1 / sqrtf(10));
    assert(v[0].uv[0] == -0.5f && v[0].uv[1] == 1.25f);
    vector(v[1].xyz, 10, 22, 30);
    vector(v[1].normal, -1, 0, 0);
    vector(v[2].xyz, 7, 20, 30);
    vector(v[2].normal, 0, -1, 0);
    entity.backlerp = 0;
    assert(append());
    vector(v[3].xyz, 8, 25, 29);
    entity.backlerp = 1;
    assert(append());
    vector(v[6].xyz, 12, 21, 33);
    assert(world.triangles == QR_WORLD_TRIANGLES && world.materials == 1);
    assert(!append());

    reset();
    entity.frame = 3;
    assert(append());
    vector(v[0].xyz, 12, 21, 33);
    entity.renderfx = RF_WRAP_FRAMES;
    assert(append());
    vector(v[3].xyz, 9, 24, 30);
    assert(entity.frame == 3 && entity.oldframe == 0);

    // Under nonuniform scaling normals follow the inverse transpose.
    entity.axis[0][1] = 2;
    QRWorldVertex p = {.xyz = {3, 4, 5}, .normal = {1, 1, 0}, .material = 7, .tint = 8};
    assert(qr_actor_transform(&p, &entity));
    vector(p.xyz, 6, 26, 35);
    vector(p.normal, -2 / sqrtf(5), 1 / sqrtf(5), 0);
    assert(p.material == 7 && p.tint == 8);
    p = (QRWorldVertex){0};
    assert(qr_actor_transform(&p, &entity));
    vector(p.normal, 0, 0, 0);
    entity.axis[0][1] = 0;
    assert(!qr_actor_transform(&p, &entity));
}

static void materials(void) {
    // An actor with an alpha cover still uses the original single-image approximation.
    reset();
    shaderStage_t cover = stages[2];
    cover.stateBits = GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
    shaders[1].numUnfoggedPasses = 2;
    shaders[1].stages[1] = &cover;
    assert(append() && world.materials == 1 && world.table[0].texture == 11);
    assert(world.table[0].flags == 1 && !world.table[0].cutoff);
    shaders[1].stages[1] = NULL;
    shaders[1].numUnfoggedPasses = 1;

    reset();
    assert(append() && world.materials == 1 && world.table[0].texture == 11);
    entity.skinNum = 3;
    assert(append() && world.materials == 2 && world.table[1].texture == 12);
    assert(world.vertices[0].material == 0 && world.vertices[3].material == 1);
    entity.customSkin = 1;
    assert(!append()); // A third material would overflow before the triangle limit.

    reset();
    entity.customSkin = 1;
    assert(append() && world.table[0].texture == 13);
    entity.customShader = 4;
    assert(append() && world.table[1].texture == 14);
    entity.customShader = 0;
    assert(append() && world.materials == 2 && world.vertices[6].material == 0);
    reset();
    entity.customSkin = 1;
    actor.part.surface.name[0] = 'x';
    assert(append() && world.table[0].texture == 10 && world.approximate == 1);
    reset();
    entity.customSkin = tr.numSkins;
    assert(append() && world.table[0].texture == 11);

    reset();
    stages[1].stateBits = GLS_SRCBLEND_BITS;
    assert(append() && world.surfaces == 1 && world.omitted == 1 && !world.triangles);
    assert(!surface_mask);
    stages[1].stateBits = 0;
    shaders[1].numDeforms = 1;
    assert(append() && world.surfaces == 2 && world.omitted == 2 && !world.triangles);
    shaders[1].numDeforms = 0;
}

static void lit_skin(void) {
    // The paint is the second pass. Its generated specular alpha is not
    // a hole in the mesh, even when the underlying image has transparency.
    shaderStage_t light = stages[1], paint = stages[2];
    light.active = paint.active = 1;
    light.stateBits = GLS_DEPTHMASK_TRUE;
    light.rgbGen = CGEN_LIGHTING_DIFFUSE;
    light.alphaGen = AGEN_SKIP;
    paint.stateBits = GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_SRC_ALPHA;
    paint.rgbGen = CGEN_IDENTITY;
    paint.alphaGen = AGEN_LIGHTING_SPECULAR;
    shader_t active = {.sort = SS_OPAQUE, .numUnfoggedPasses = 2, .stages = {&light, &paint}};
    shaders[3].remappedShader = &active;
    tr.whiteImage = &images[1];
    reset();
    entity.customSkin = 1;
    model.numLods = 2;
    model.md3[1] = model.md3[0];
    lookup.actor_flags = QR_ACTOR_NO_SHADOW;
    assert(append() && world.table[0].texture == 12 && !world.table[0].cutoff);
    assert(world.table[0].flags == (1u | QR_ACTOR_NO_SHADOW) && world.approximate == 1);
    assert(world.vertices[0].uv[0] == -0.5f && world.vertices[0].uv[1] == 1.25f);
    light.alphaGen = AGEN_IDENTITY;
    entity.backlerp = 0.75f;
    assert(append() && world.materials == 1 && world.vertices[3].material == 0);
    // Keep an unrelated mesh with an ordinary base on the original path.
    entity.customSkin = 0;
    assert(append() && world.table[1].texture == 11 && world.vertices[6].material == 1);
    reset();
    entity.customSkin = 1;
    paint.alphaGen = AGEN_IDENTITY;
    assert(append() && world.table[0].texture == 11);
    paint.alphaGen = AGEN_LIGHTING_SPECULAR;
    tr.whiteImage = &images[4];
    assert(append() && world.materials == 1);
    tr.whiteImage = &images[1];
    paint.bundle[0].numTexMods = 1;
    assert(append() && world.materials == 1);
    tr.whiteImage = NULL;
    shaders[3].remappedShader = NULL;
}

static void unlit_identity(void) {
    shaderStage_t identity = stages[1];
    identity.active = 1;
    identity.stateBits = GLS_DEPTHMASK_TRUE;
    shader_t active = {.sort = SS_OPAQUE, .numUnfoggedPasses = 1, .stages = {&identity}};
    shaders[3].remappedShader = &active;
    reset();
    entity.customSkin = 1;
    qr_continuous = 0;
    assert(append() && world.table[0].texture == 11 && !world.table[0].flags);
    qr_continuous = 1;
    assert(append() && world.materials == 2 && world.triangles == 2 && !world.omitted);
    assert(world.table[1].texture == 11 && world.table[1].flags == QR_ACTOR_UNLIT);
    assert(world.vertices[3].material == 1 && !world.table[1].cutoff && world.approximate == 1);
    identity.alphaGen = AGEN_SKIP;
    assert(append() && world.materials == 2 && world.vertices[6].material == 1);

    // Both surfaces share a texture. Only the matching skin surface gets
    // the unlit flag, independently of the order at either detail level.
    Pair levels[2] = {0};
    for (int i = 0; i < 2; ++i) {
        levels[i].header = fixture.header;
        levels[i].header.ofsEnd = sizeof(Pair);
        levels[i].header.numSurfaces = 2;
        levels[i].parts[0] = levels[i].parts[1] = fixture.part;
        memcpy(levels[i].parts[1 - i].surface.name, "other", sizeof("other"));
    }
    shaderStage_t lit = identity;
    lit.rgbGen = CGEN_IDENTITY_LIGHTING;
    shader_t other = active;
    other.stages[0] = &lit;
    shaders[2].remappedShader = &other;
    const unsigned masks[] = {0, QR_ACTOR_INDIRECT, QR_ACTOR_NO_SHADOW,
                              QR_ACTOR_INDIRECT | QR_ACTOR_NO_SHADOW};
    for (int i = 0; i < 2; ++i) for (int m = 0; m < 4; ++m) {
        reset();
        entity.customSkin = 1;
        model.numLods = 2;
        model.dataSize = sizeof(levels);
        model.md3[0] = &levels[i].header;
        model.md3[1] = &levels[1 - i].header;
        lookup.actor_flags = masks[m];
        assert(append() && world.materials == 2 && world.surfaces == 2);
        assert(surface_mask == 3u);
        assert(world.triangles == 2 && !world.omitted && world.approximate == 1);
        assert(world.table[i].flags == (QR_ACTOR_UNLIT | masks[m]));
        assert(world.table[1 - i].flags == masks[m] && lookup.actor_flags == masks[m]);
        assert(world.table[i].texture == 11 && world.table[1 - i].texture == 11);
        for (int j = 0; j < 6; ++j) assert(world.vertices[j].material == (unsigned)j / 3);
    }
    shaders[2].remappedShader = NULL;
    shaders[3].remappedShader = NULL;

    // Unsupported inputs must decline the new class. The existing source
    // validator still decides whether to approximate, omit or reject them.
    #define DECLINE(field, value) do { \
        shaderStage_t stage = identity; \
        shader_t test = active; \
        test.stages[0] = &stage; \
        field = value; \
        assert(!qr_md3_unlit(&test, texture_ids)); \
    } while (0)
    assert(qr_md3_unlit(&active, texture_ids));
    DECLINE(test.isSky, 1);
    DECLINE(test.defaultShader, 1);
    DECLINE(test.numDeforms, 1);
    DECLINE(test.polygonOffset, 1);
    DECLINE(test.sort, SS_SEE_THROUGH);
    DECLINE(test.qr_surface_light, 1);
    DECLINE(test.qr_sun_state, 1);
    DECLINE(test.multitextureEnv, GL_ADD);
    DECLINE(test.numUnfoggedPasses, 2);
    DECLINE(test.stages[0], NULL);
    DECLINE(test.stages[MAX_SHADER_STAGES - 1], &stages[2]);
    DECLINE(stage.active, 0);
    DECLINE(stage.isDetail, 1);
    DECLINE(stage.stateBits, 0);
    DECLINE(stage.stateBits, GLS_DEPTHMASK_TRUE | GLS_ATEST_GE_80);
    DECLINE(stage.stateBits, GLS_DEPTHMASK_TRUE | GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE);
    DECLINE(stage.rgbGen, CGEN_IDENTITY_LIGHTING);
    DECLINE(stage.rgbGen, CGEN_VERTEX);
    DECLINE(stage.alphaGen, AGEN_VERTEX);
    DECLINE(stage.bundle[0].tcGen, TCGEN_ENVIRONMENT_MAPPED);
    DECLINE(stage.bundle[0].image[0], NULL);
    for (int i = 0; i < 2; ++i) {
        DECLINE(stage.bundle[i].isLightmap, 1);
        DECLINE(stage.bundle[i].isVideoMap, 1);
        DECLINE(stage.bundle[i].numTexMods, 1);
        DECLINE(stage.bundle[i].numImageAnimations, 1);
        DECLINE(stage.bundle[i].image[2], &images[2]);
    }
    DECLINE(stage.bundle[1].image[0], &images[2]);
    #undef DECLINE
    unsigned saved = texture_ids[images[1].texnum];
    texture_ids[images[1].texnum] = 0;
    assert(!qr_md3_unlit(&active, texture_ids));
    texture_ids[images[1].texnum] = QR_TEXTURES;
    assert(!qr_md3_unlit(&active, texture_ids));
    texture_ids[images[1].texnum] = saved;
    qr_continuous = 0;
}

static void native_environment(void) {
    reset();
    shaderStage_t base = stages[1], add = stages[2];
    base.bundle[0].tcGen = TCGEN_ENVIRONMENT_MAPPED;
    base.stateBits = GLS_DEPTHMASK_TRUE;
    add.stateBits = GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE;
    add.bundle[0].numTexMods = 1;
    shader_t active = {.sort = SS_OPAQUE, .numUnfoggedPasses = 2, .stages = {&base, &add}};
    shaders[1].remappedShader = &active;
    qr_continuous = 0;
    assert(append() && world.table[0].flags == 1u);
    qr_continuous = 1;
    assert(append() && world.triangles == 2 && !world.omitted && world.materials == 2);
    assert(world.table[1].flags == (1u | QR_ACTOR_INDIRECT) && !lookup.actor_flags);
    assert(world.vertices[3].material == 1 && world.table[1].texture == 12);
    reset();
    model.numLods = 2;
    model.md3[1] = model.md3[0];
    assert(append() && world.table[0].flags == 1u);
    reset();
    lookup.actor_flags = QR_ACTOR_NO_SHADOW;
    assert(append() && world.table[0].flags == (1u | QR_ACTOR_INDIRECT | QR_ACTOR_NO_SHADOW));
    assert(lookup.actor_flags == QR_ACTOR_NO_SHADOW);
    add.stateBits |= 0x20000u;
    assert(!qr_md3_native_base(&active, texture_ids));
    add.stateBits &= ~0x20000u;
    active.numUnfoggedPasses = 1;
    assert(qr_md3_native_base(&active, texture_ids));
    base.bundle[1] = add.bundle[0];
    assert(!qr_md3_native_base(&active, texture_ids));
    active.multitextureEnv = GL_ADD;
    assert(qr_md3_native_base(&active, texture_ids));
    base.bundle[0].tcGen = TCGEN_TEXTURE;
    assert(!qr_md3_native_base(&active, texture_ids));
    shaders[1].remappedShader = NULL;
    qr_continuous = 0;
}

static void malformed(void) {
    // Start each rejection case with fresh output. A failed packet is discarded.
    #define REJECT(field, value) do { reset(); field = (value); assert(!append()); } while (0)
    REJECT(model.dataSize, sizeof(actor) - 1);
    REJECT(actor.header.ofsSurfaces, -4);
    REJECT(actor.header.ofsSurfaces, INT_MAX);
    REJECT(actor.header.numSurfaces, 2);
    REJECT(actor.header.numFrames, MD3_MAX_FRAMES + 1);
    REJECT(actor.part.surface.ofsEnd, sizeof(Part) + 4);
    REJECT(actor.part.surface.ofsTriangles, -4);
    REJECT(actor.part.surface.ofsShaders, sizeof(Part));
    REJECT(actor.part.surface.ofsSt, offsetof(Part, uv) + 1);
    REJECT(actor.part.surface.ofsXyzNormals, offsetof(Part, poses) + 4);
    REJECT(actor.part.surface.numFrames, 1);
    REJECT(actor.part.surface.numTriangles, INT_MAX);
    REJECT(actor.part.surface.numVerts, MD3_MAX_VERTS + 1);
    REJECT(actor.part.triangle.indexes[2], -1);
    REJECT(actor.part.triangle.indexes[2], 3);
    REJECT(actor.part.shaders[0].shaderIndex, tr.numShaders);
    REJECT(actor.part.uv[1].st[0], NAN);
    REJECT(entity.customShader, tr.numShaders);
    REJECT(entity.skinNum, -1);
    REJECT(entity.backlerp, NAN);
    REJECT(entity.backlerp, 1.25f);
    REJECT(entity.backlerp, -0.25f);
    assert(qr_scene_issue == QR_SCENE_BLEND);
    REJECT(entity.origin[2], INFINITY);
    REJECT(entity.axis[2][2], 0);
    assert(qr_scene_issue == QR_SCENE_AXIS);
    #undef REJECT
}

#ifdef _WIN32
enum { MAX_MOD_KNOWN = 4, MAX_MAP_MODELS = 1024, MOD_BRUSH = 2, MAX_REFENTITIES = 1023, RT_MODEL = 1,
       RF_FIRST_PERSON = 4, RF_THIRD_PERSON = 8, RF_DEPTHHACK = 16, RF_NOSHADOW = 32, RF_CROSSHAIR = 64, RF_MINLIGHT = 128 };
typedef struct { refEntity_t e; } wrapped_t;
typedef struct { float origin[3], color[3], radius; int additive; } dlight_t;
typedef struct {
    int time, num_entities, num_dlights;
    wrapped_t *entities;
    dlight_t *dlights;
    unsigned qr_serial, qr_snapshot, qr_brush[8];
} trRefdef_t;
static struct { trRefdef_t refdef; } backEnd;
static struct { LONG connected, epoch; } bus = {1, 23}, *shared = &bus;
static int connect_native(void) { return 1; }
static unsigned *ids = texture_ids;
static volatile LONG64 *qr_view_stamp;
#include "world_frame.h"

// Exercise the retained frame buffer with one shared mesh and brush texture.
static void actor_visibility(void) {
    int indices[] = {0, 1, 2};
    drawVert_t verts[3] = {{.xyz = {1, 2, 0}}, {.xyz = {2, 2, 0}}, {.xyz = {1, 3, 0}}};
    srfTriangles_t face = {SF_TRIANGLES, 3, 3, indices, verts};
    msurface_t surface = {&face.surfaceType, &shaders[1]};
    bmodel_t models[] = {{&surface, 1}, {&surface, 1}};
    world_t map = {models, &surface, 1, "{}", 2};
    model_t brush = {.type = MOD_BRUSH, .bmodel = &models[1]};
    tr.world = &map;
    tr.models[2] = &brush;
    wrapped_t submitted[] = {{entity}, {entity}, {entity}};
    submitted[1].e.hModel = 2;
    backEnd.refdef.entities = submitted;
    backEnd.refdef.num_entities = 3;
    const int both = RF_THIRD_PERSON | RF_NOSHADOW;
    const int effects[] = {RF_THIRD_PERSON, RF_NOSHADOW, both};
    const unsigned masks[] = {0x4000u, 0x8000u, 0xc000u};
    QRWorld *retained = qr_actors;
    for (int i = 0; i < 3; ++i) {
        submitted[0].e.renderfx = effects[i];
        submitted[1].e.renderfx = effects[i] == both ? RF_NOSHADOW : effects[i];
        QR_CaptureActors(4, 2048);
        assert(!qr_frame.failed && !qr_frame.skipped && !qr_frame.approximate && !qr_frame.omitted);
        assert(qr_actors == retained && qr_actors->triangles == 3 && qr_actors->materials == 2);
        assert(qr_actors->table[0].texture == 11 && qr_actors->table[0].flags == masks[i]);
        assert(qr_actors->table[1].texture == 11 && !qr_actors->table[1].flags);
        // A door still blocks light when the engine suppresses its stencil shadow.
        int first_plain = effects[i] == RF_THIRD_PERSON ? 6 : 3;
        for (int j = 0; j < 9; ++j) assert(qr_actors->vertices[j].material == (unsigned)(j >= first_plain));
        vector(qr_actors->vertices[3].xyz, 8, 21, 30);
    }

    // Empty draw ranges need no triangles. Keep tracing the two real
    // models and still reject negative counts and invalid ranges.
    models[1].numSurfaces = 0;
    for (int i = 0; i < 2; ++i) {
        models[1].firstSurface = &surface + i;
        QR_CaptureActors(4, 2048);
        assert(!qr_frame.failed && qr_frame.skipped == 1 && qr_actors->triangles == 2);
        assert(qr_actors->surfaces == 2 && qr_actors->materials == 2);
    }
    models[1].firstSurface = NULL;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_BRUSH);
    models[1].firstSurface = &surface;
    models[1].numSurfaces = -1;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_BRUSH);
    models[1].numSurfaces = 2;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_BRUSH);
    models[1].numSurfaces = 1;

    // Both flags coexist with a shader's emission, approximation and alpha test.
    submitted[1].e.renderfx = both;
    shaders[1].qr_surface_light = 17;
    stages[1].stateBits = GLS_ATEST_GE_80;
    backEnd.refdef.num_entities = 2;
    QR_CaptureActors(4, 2048);
    assert(!qr_frame.failed && qr_frame.approximate == 2 && qr_actors->materials == 2);
    assert(qr_actors->table[1].flags == ((17u << 16) | 0x4001u));
    assert(qr_actors->table[0].flags == ((17u << 16) | 0xc001u) && qr_actors->table[0].cutoff == 0.5f);
    assert(qr_extract_world(&world, &models[0], texture_ids));
    assert(world.table[0].flags == ((17u << 16) | 1u));
    shaders[1].qr_surface_light = stages[1].stateBits = 0;

    backEnd.refdef.num_entities = 1;
    submitted[0].e.renderfx = RF_NOSHADOW;
    memset(submitted[0].e.axis, 0, sizeof(submitted[0].e.axis));
    submitted[0].e.axis[0][2] = 1;
    QR_CaptureActors(4, 2048);
    assert(!qr_frame.failed && qr_frame.skipped == 1 && !qr_frame.bytes);
    submitted[0].e.renderfx = 0;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_AXIS);
    submitted[0].e.renderfx = RF_NOSHADOW;
    submitted[0].e.axis[0][2] = NAN;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_TRANSFORM);
    submitted[0].e = entity;
    submitted[0].e.renderfx = both | RF_FIRST_PERSON;
    submitted[1].e.renderfx = both | RF_DEPTHHACK;
    submitted[2].e.renderfx = both;
    submitted[2].e.reType = 0;
    backEnd.refdef.num_entities = 3;
    QR_CaptureActors(4, 2048);
    assert(!qr_frame.failed && qr_frame.skipped == 3 && !qr_frame.bytes && !qr_actors->materials);
    submitted[0].e.hModel = 0;
    submitted[0].e.renderfx = both;
    submitted[1].e.renderfx = both;
    brush.bmodel = &models[0];
    submitted[2].e = entity;
    QR_CaptureActors(4, 2048);
    assert(!qr_frame.failed && qr_frame.skipped == 2 && !qr_frame.approximate);
    assert(qr_actors == retained && qr_actors->triangles == 1 && !qr_actors->table[0].flags);
    tr.models[2] = NULL;
    tr.world = NULL;
    backEnd.refdef.entities = NULL;
    backEnd.refdef.num_entities = 0;
}

// Compare the actual wire bytes, including compact actor payload and
// the first byte beyond the reserved frame. No partial tail is permitted.
static void check_ranges(unsigned version, unsigned triangles, unsigned lamps,
                         unsigned room, unsigned count, const uint32_t *expected) {
    static unsigned char bytes[48 + 64 + QR_ACTOR_PREFIX + 360 + 41];
    QR_CaptureActors(4, 2048);
    assert(!qr_frame.failed && qr_actors && qr_actors->triangles == triangles);
    unsigned actors = QR_ACTOR_PREFIX + triangles * 120;
    unsigned offset = 48 + lamps * 32;
    unsigned base = offset + actors, length = base + (count ? 16 + count * 12 : 0);
    assert(base + room < sizeof(bytes) && qr_frame_size(base + room) == length);
    bytes[length] = 123;
    qr_write_frame(bytes);
    QRActorHeader header;
    memcpy(&header, bytes, 48);
    assert(header.version == 0x51524600u + version && header.bytes == actors);
    assert(header.count == (lamps << 16) && bytes[length] == 123 && !header.failed);
    if (version & 0x10) {
        QRPoint spot;
        memcpy(&spot, bytes + 48, sizeof(spot));
        assert(spot.reserved == 0x4fffbffe && spot.radius == 1.0f);
    }
    assert(!memcmp(bytes + offset, qr_actors, QR_ACTOR_PREFIX));
    assert(!memcmp(bytes + offset + QR_ACTOR_PREFIX, qr_actors->vertices, triangles * 120));
    if (count) {
        uint32_t prefix[] = {0x51525001u, backEnd.refdef.qr_serial, backEnd.refdef.qr_snapshot, count};
        assert(!memcmp(bytes + base, prefix, sizeof(prefix)));
        assert(!memcmp(bytes + base + sizeof(prefix), expected, count * 12));
    }
}

static void pickup_ranges(void) {
    trRefdef_t *view = &backEnd.refdef;
    trRefdef_t saved = *view;
    wrapped_t items[2] = {{entity}, {entity}};
    Pair mixed = {fixture.header, {fixture.part, fixture.part}};
    mixed.header.numSurfaces = 2;
    mixed.header.ofsEnd = sizeof(mixed);
    mixed.parts[1].shaders[0].shaderIndex = 2;
    model_t pickup = {.type = MOD_MESH, .numLods = 1, .dataSize = sizeof(mixed), .md3 = {&mixed.header}};
    model_t *saved_model = tr.models[2];
    shaderStage_t blend = stages[1];
    blend.stateBits = GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
    *view = (trRefdef_t){.time = 2048, .num_entities = 1, .entities = items,
                         .qr_serial = 1, .qr_snapshot = 40};
    const unsigned keys[] = {256,256,257,258,260,0,261,0,262,263,263,264};
    for (unsigned frame = 0; frame < sizeof(keys) / sizeof(keys[0]); ++frame) {
        double yaw = (view->time & 2047) * (6.283185307179586 / 2048.0);
        float x = 1.5 * cos(yaw), y = 1.5 * sin(yaw);
        items[0].e = (refEntity_t){.renderfx = RF_MINLIGHT, .hModel = 1, .reType = RT_MODEL,
            .nonNormalizedAxes = 1, .axis = {{x,y,0},{-y,x,0},{0,0,1.5f}},
            .origin = {10,20,30 + (float)frame}};
        items[1] = items[0];
        view->num_entities = frame == 3 ? 2 : 1;
        if (frame == 5) items[0].e.axis[2][2] = 1.4f;
        if (frame == 7) items[0].e.renderfx = 0;
        if (frame == 2) view->qr_serial++;
        if (frame >= 9) {
            // Keep the opaque triangle and texture identical. Only its surface index changes.
            tr.models[2] = &pickup;
            items[0].e.hModel = 2;
            shaders[1].stages[0] = frame == 11 ? &blend : &stages[1];
            shaders[2].stages[0] = frame == 11 ? &stages[1] : &blend;
        }
        QR_CaptureActors(4, 2048);
        assert(!qr_frame.failed && qr_actors->triangles == (unsigned)view->num_entities);
        if (frame >= 9) {
            assert(qr_actors->surfaces == 2 && qr_frame.omitted == 1 && qr_actors->table[0].texture == 11);
            assert(qr_current_pickups.count == 1 && qr_current_pickups.entries[0].surface_mask ==
                   (frame == 11 ? 2u : 1u));
        }
        if (frame == 5 || frame == 7) assert(!qr_ranges.count);
        else {
            assert(qr_ranges.count == (unsigned)view->num_entities && qr_ranges.magic == 0x51525002u);
            assert(qr_ranges.ranges[0][0] == keys[frame] && qr_ranges.ranges[0][1] == 0 &&
                   qr_ranges.ranges[0][2] == 1);
            if (frame == 3) assert(qr_ranges.ranges[1][0] == 259);
            static unsigned char packet[48 + QR_ACTOR_PREFIX + 240 + 40];
            unsigned size = qr_frame_size(sizeof(packet));
            assert(size == 48 + QR_ACTOR_PREFIX + qr_ranges.count * 120 + 16 + qr_ranges.count * 12);
            qr_write_frame(packet);
            QRActorHeader header;
            memcpy(&header, packet, sizeof(header));
            assert(header.version == 0x51524605u && !header.count);
            uint32_t expected[] = {0x51525002u, view->qr_serial, view->qr_snapshot, qr_ranges.count,
                                   keys[frame], 0, 1, 259, 1, 1};
            assert(!memcmp(packet + 48 + header.bytes, expected, 16 + qr_ranges.count * 12));
        }
        view->qr_serial++;
        view->qr_snapshot++;
        view->time += 16;
    }
    shaders[1].stages[0] = &stages[1];
    shaders[2].stages[0] = &stages[2];
    tr.models[2] = saved_model;
    *view = saved;
}

static void brush_ranges(QRWorld *section) {
    int indices[] = {0, 1, 2};
    drawVert_t verts[3] = {{.xyz = {0, 0, 0}}, {.xyz = {1, 0, 0}}, {.xyz = {0, 1, 0}}};
    srfTriangles_t face = {SF_TRIANGLES, 3, 3, indices, verts};
    surfaceType_t aperture = SF_FACE;
    shader_t sky = {.qr_sun_direction = {1, 0, 0}, .qr_sun_irradiance = {255, 0, 0}};
    msurface_t surfaces[] = {{&aperture, &sky}, {&face.surfaceType, &shaders[1]},
                             {&face.surfaceType, &shaders[2]}};
    bmodel_t models[257] = {{surfaces, 1}, {surfaces + 1, 1}};
    models[255] = models[256] = models[1];
    world_t map = {models, surfaces, 3, "{}", 257};
    model_t high = {.type = MOD_BRUSH, .bmodel = &models[255]};
    model_t low = {.type = MOD_BRUSH, .bmodel = &models[1]};
    tr.world = &map;
    tr.numModels = 4;
    tr.models[2] = &high;
    tr.models[3] = &low;
    wrapped_t entries[] = {{entity}, {entity}, {entity}};
    entries[0].e.hModel = 2;
    entries[0].e.renderfx = RF_NOSHADOW;
    entries[2].e.hModel = 3;
    trRefdef_t *view = &backEnd.refdef;
    *view = (trRefdef_t){.time = 5678, .num_entities = 3, .entities = entries,
                         .qr_serial = 17, .qr_snapshot = 53, .qr_brush = {2u, [7] = 1u << 31}};
    section->generation = (unsigned)++shared->epoch;
    const uint32_t initial[] = {255, 0, 1, 1, 2, 1}, reordered[] = {1, 0, 1, 255, 2, 1};
    pickup_ranges();
    // Two tracked movers surround an untracked MD3 with handle 1.
    check_ranges(5, 3, 0, 40, 2, initial);
    check_ranges(2, 3, 0, 39, 0, NULL);
    wrapped_t swap = entries[0];
    entries[0] = entries[2];
    entries[2] = swap;
    ++view->qr_serial;
    check_ranges(5, 3, 0, 40, 2, reordered);
    view->qr_brush[7] = 0;
    check_ranges(5, 3, 0, 28, 1, reordered);
    view->qr_brush[0] = 0;
    check_ranges(2, 3, 0, 40, 0, NULL);
    view->qr_brush[0] = 2;
    view->qr_serial = 0;
    check_ranges(2, 3, 0, 40, 0, NULL);
    view->qr_serial = 19;
    view->qr_snapshot = 0;
    check_ranges(2, 3, 0, 40, 0, NULL);
    view->qr_snapshot = 54;

    // Aliased handles and skipped duplicates cannot identify the mover.
    high.bmodel = low.bmodel;
    check_ranges(2, 3, 0, 40, 0, NULL);
    entries[2].e.renderfx = RF_FIRST_PERSON;
    check_ranges(2, 2, 0, 40, 0, NULL);
    entries[2].e.renderfx = RF_DEPTHHACK;
    check_ranges(2, 2, 0, 40, 0, NULL);
    entries[2].e.reType = 0;
    check_ranges(5, 2, 0, 28, 1, reordered);
    view->num_entities = 1;
    refEntity_t *item = &entries[0].e;
    item->renderfx = RF_THIRD_PERSON;
    check_ranges(2, 1, 0, 40, 0, NULL);
    item->renderfx = RF_CROSSHAIR;
    check_ranges(2, 1, 0, 40, 0, NULL);
    item->renderfx = RF_NOSHADOW;
    item->axis[2][2] = -1;
    check_ranges(2, 1, 0, 40, 0, NULL);
    item->axis[2][2] = 2;
    check_ranges(2, 1, 0, 40, 0, NULL);
    item->axis[2][2] = 1;
    verts[2].xyz[1] = 0.0001f;
    item->origin[0] = 65536;
    check_ranges(2, 1, 0, 40, 0, NULL);
    item->origin[0] = 10;
    verts[2].xyz[1] = 1;
    indices[2] = 1;
    check_ranges(2, 1, 0, 40, 0, NULL);
    indices[2] = 2;
    models[1].numSurfaces = 2;
    shaders[2].numDeforms = 1;
    check_ranges(2, 2, 0, 40, 0, NULL);
    shaders[2].numDeforms = 0;
    stages[2].stateBits = GLS_SRCBLEND_BITS;
    check_ranges(2, 1, 0, 40, 0, NULL);
    assert(qr_frame.omitted == 1);
    stages[2].stateBits = 0;
    const uint32_t pair[] = {1, 0, 2};
    check_ranges(5, 2, 0, 28, 1, pair);
    models[1].numSurfaces = 1;

    // The highest out-of-mask model remains valid geometry. Never wrap
    // its mask bit or dereference a misaligned or one-past pointer.
    low.bmodel = &models[256];
    check_ranges(2, 1, 0, 40, 0, NULL);
    low.bmodel = models + 257;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_BRUSH);
    low.bmodel = (bmodel_t *)((unsigned char *)models + 1);
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_BRUSH);
    low.bmodel = models + 1;
    map.numBModels = -1;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_BRUSH);
    map.numBModels = 257;
    view->num_entities = 2;
    entries[1].e.axis[2][2] = 0;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && !qr_ranges.count && qr_frame_size(4096) == 48);
    view->num_entities = 1;
    map.entityString = "{ classname light origin \"0 0 0\" target aim }"
                       "{ classname target_position targetname aim origin \"0 0 -64\" }";
    section->generation = (unsigned)++shared->epoch;
    check_ranges(0x15, 1, 1, 28, 1, reordered);
    check_ranges(0x13, 1, 1, 27, 0, NULL);
    sky.isSky = 1;
    section->generation = (unsigned)++shared->epoch;
    check_ranges(0x16, 1, 2, 28, 1, reordered);
    check_ranges(0x14, 1, 2, 27, 0, NULL);
    sky.isSky = 0;
    map.entityString = "{ classname light origin \"1 2 3\" light 10 }";
    section->generation = (unsigned)++shared->epoch;
    check_ranges(5, 1, 1, 28, 1, reordered);
    check_ranges(3, 1, 1, 27, 0, NULL);
    sky.isSky = 1;
    section->generation = (unsigned)++shared->epoch;
    check_ranges(6, 1, 2, 28, 1, reordered);
    check_ranges(4, 1, 2, 27, 0, NULL);
    assert(qr_frame_size(48) == 48 && qr_frame.failed && !qr_ranges.count && !qr_range_bytes);
    // Even a valid witness cannot upgrade one-shot diagnostics.
    section->state = 2;
    qr_continuous = 0;
    check_ranges(1, 1, 0, 40, 0, NULL);
    qr_continuous = 1;
    section->state = 4;
    check_ranges(6, 1, 2, 28, 1, reordered);
    QR_EndCapture();
    assert(!qr_ranges.count && !qr_range_bytes && !qr_frame.version);
    tr.models[2] = tr.models[3] = NULL;
    tr.numModels = 3;
    tr.world = NULL;
    *view = (trRefdef_t){0};
}

static void frame_packet(void) {
    reset();
    HANDLE handle = NULL;
    QRWorld *section = qr_world_map(&handle);
    assert(section && handle);
    entity.hModel = 1;
    entity.reType = RT_MODEL;
    wrapped_t entries[3] = {{entity}, {entity}, {entity}};
    entries[1].e.renderfx = RF_FIRST_PERSON;
    tr.numModels = 3;
    tr.models[1] = &model;
    dlight_t point = {{-3, 5, 6}, {1, 0.5f, 0}, 16, 1};
    backEnd.refdef = (trRefdef_t){1234, 3, 1, entries, &point, 0, 0, {0}};
    QR_CaptureActors(2, 1024);
    unsigned char bytes[48 + 32 + QR_ACTOR_PREFIX + 240];
    assert(qr_frame_size(32) == 0 && qr_frame_size(47) == 0 && !qr_frame.failed);
    assert(qr_frame_size(sizeof(bytes)) == sizeof(bytes));
    qr_write_frame(bytes);
    QRActorHeader header;
    QRPoint light;
    memcpy(&header, bytes, 48);
    memcpy(&light, bytes + 48, 32);
    assert(header.version == 0x51524601u && header.generation == 23 && header.skipped == 1);
    assert(header.time_ms == 1234 && header.near_plane == 2 && header.far_plane == 1024);
    assert(header.additive == 1 && header.count == 1 && !header.failed);
    vector(light.xyz, -3, 5, 6);
    vector(light.rgb, 64, 32, 0);
    assert(qr_actors->state == 3 && qr_actors->triangles == 2 && qr_actors->materials == 1);
    assert(qr_actors->version == 0x51525703u && header.bytes == QR_ACTOR_PREFIX + 240);
    assert(!memcmp(bytes+80, qr_actors, QR_ACTOR_PREFIX));
    assert(!memcmp(bytes+80+QR_ACTOR_PREFIX, qr_actors->vertices, 240));
    assert(qr_frame_size(sizeof(bytes)-1) == 48 && qr_frame.failed && !qr_frame.bytes);
    assert(qr_frame_size(48) == 48 && qr_frame_size(47) == 0);
    section->generation = (unsigned)shared->epoch;
    section->state = 4;
    QR_CaptureActors(2, 1024);
    assert(!qr_frame.version && !qr_actors);
    shared->epoch++;
    backEnd.refdef.num_dlights = 33;
    QR_CaptureActors(2, 1024);
    assert(qr_frame_size(sizeof(bytes)) == 48 && qr_frame.failed);
    shared->epoch++;
    assert(!qr_frame_size(sizeof(bytes)));
    backEnd.refdef.num_dlights = 0;
    section->generation = (unsigned)shared->epoch;
    section->state = 4;
    QR_CaptureActors(2, 1024);
    assert(!qr_frame.version && !qr_actors);
    ++shared->epoch;
    section->generation = (unsigned)shared->epoch;
    qr_continuous = 1;
    QR_CaptureActors(2, 1024);
    assert(qr_actors && qr_actors->triangles == 2 && !qr_frame.failed);
    LONG64 stamp = ((LONG64)7 << 32) | (unsigned)backEnd.refdef.time;
    qr_write_frame(bytes);
    memcpy(&header, bytes, 48);
    assert(header.version == 0x51524602u && header.failed == 0);
    qr_view_stamp = &stamp;
    qr_write_frame(bytes);
    memcpy(&header, bytes, 48);
    assert(header.failed == 7 && !qr_frame.failed);
    ++stamp;
    qr_write_frame(bytes);
    memcpy(&header, bytes, 48);
    assert(header.failed == 0);
    --stamp;
    assert(qr_frame_size(48) == 48 && qr_frame.failed);
    qr_write_frame(bytes);
    memcpy(&header, bytes, 48);
    assert(header.failed == 0x80000000u && !header.bytes);
    assert(header.omitted == (0x51520000u | QR_SCENE_CAPACITY));
    qr_view_stamp = NULL;
    QRWorld *retained = qr_actors;
    backEnd.refdef.num_entities = 0;
    QR_CaptureActors(4, 2048);
    assert(qr_actors == retained && !qr_actors->triangles && !qr_frame.bytes);
    assert(!qr_frame.failed && qr_frame.near_plane == 4);
    world_t map = {0};
    map.entityString = "{ classname light origin \"1 2 3\" light 10 }";
    tr.world = &map;
    backEnd.refdef.num_dlights = 1;
    QR_CaptureActors(4, 2048);
    assert(qr_frame_size(sizeof(bytes)) == 112 && qr_frame_lamps == 1);
    qr_write_frame(bytes);
    memcpy(&header, bytes, 48);
    assert(header.version == 0x51524603u && header.count == 65537 && header.additive == 1);
    memcpy(&light, bytes + 48, 32);
    vector(light.xyz, -3, 5, 6);
    memcpy(&light, bytes + 80, 32);
    vector(light.xyz, 1, 2, 3);
    vector(light.rgb, 25, 25, 25);
    unsigned char mixed[112 + QR_ACTOR_PREFIX + 120];
    backEnd.refdef.num_entities = 1;
    qr_view_stamp = &stamp;
    QR_CaptureActors(4, 2048);
    assert(qr_frame_size(sizeof(mixed)) == sizeof(mixed));
    qr_write_frame(mixed);
    memcpy(&header, mixed, 48);
    assert(header.version == 0x51524603u && header.failed == 7 && header.count == 65537);
    assert(header.bytes == QR_ACTOR_PREFIX + 120 && !memcmp(mixed + 112, qr_actors, QR_ACTOR_PREFIX));
    assert(!memcmp(mixed + 112 + QR_ACTOR_PREFIX, qr_actors->vertices, 120));
    backEnd.refdef.num_entities = 0;
    qr_view_stamp = NULL;
    map.entityString = "{";
    QR_CaptureActors(4, 2048);
    assert(qr_frame_size(112) == 112 && qr_frame_lamps == 1);
    assert(qr_frame_size(111) == 48 && qr_frame.failed && !qr_frame_lamps);
    qr_write_frame(bytes);
    memcpy(&header, bytes, 48);
    assert(!header.count && header.failed == 0x80000000u);
    assert(header.omitted == (0x51520000u | QR_SCENE_CAPACITY) && header.additive == 1);
    ++shared->epoch;
    section->generation = (unsigned)shared->epoch;
    QR_CaptureActors(4, 2048);
    assert(qr_frame_size(sizeof(bytes)) == 48 && qr_frame.failed && !qr_frame_lamps);
    ++shared->epoch;
    section->generation = (unsigned)shared->epoch;
    map.entityString = "{}";
    backEnd.refdef.num_dlights = 33;
    QR_CaptureActors(4, 2048);
    assert(qr_frame_size(sizeof(bytes)) == 48);
    qr_write_frame(bytes);
    memcpy(&header, bytes, 48);
    assert(header.failed == 0x80000000u && header.omitted == (0x51520000u | QR_SCENE_LIGHT));
    backEnd.refdef.num_dlights = 0;
    QR_CaptureActors(4, 2048);
    assert(qr_frame_size(48) == 48 && !qr_frame.failed && !qr_frame_lamps);

    // Sun capture is per map and must see a real registered sky surface.
    surfaceType_t aperture = SF_FACE;
    shader_t sky = {.isSky = 1, .qr_sun_direction = {-1, 0, 0}, .qr_sun_irradiance = {255, 0, 0}};
    msurface_t opening = {&aperture, &sky};
    bmodel_t terrain = {&opening, 1};
    map.bmodels = &terrain;
    map.numsurfaces = 1;
    map.surfaces = &opening;
    ++shared->epoch;
    section->generation = (unsigned)shared->epoch;
    QR_CaptureActors(4, 2048);
    assert(qr_frame_size(80) == 80 && qr_frame_lamps == 1);
    qr_write_frame(bytes);
    memcpy(&header, bytes, 48);
    memcpy(&light, bytes + 48, 32);
    assert(header.version == 0x51524604u && header.count == 65536 && !header.additive);
    assert(light.reserved == 1 && !light.radius);
    vector(light.xyz, -1, 0, 0);
    vector(light.rgb, 1, 0, 0);
    // A changed shader cannot alter a cached generation. A fresh generation
    // must not leak the previous sky even if the remaining lamp count matches.
    sky.isSky = 0;
    QR_CaptureActors(4, 2048);
    assert(qr_frame_size(80) == 80);
    ++shared->epoch;
    section->generation = (unsigned)shared->epoch;
    map.entityString = "{ classname light origin \"1 2 3\" light 10 }";
    QR_CaptureActors(4, 2048);
    assert(qr_frame_size(80) == 80);
    qr_write_frame(bytes);
    memcpy(&header, bytes, 48);
    memcpy(&light, bytes + 48, 32);
    assert(header.version == 0x51524603u && !light.reserved);
    map.entityString = "{}";
    ++shared->epoch;
    section->generation = (unsigned)shared->epoch;
    QR_CaptureActors(4, 2048);
    assert(qr_frame_size(48) == 48 && !qr_frame_lamps);
    // One fully collapsed respawn, one view weapon and one visible actor.
    backEnd.refdef.num_entities = 3;
    refEntity_t *item = &entries[0].e;
    memset(item->axis, 0, sizeof(item->axis));
    item->axis[0][1] = -0.0f;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_AXIS);
    item->nonNormalizedAxes = 1;
    QR_CaptureActors(4, 2048);
    assert(!qr_frame.failed && qr_frame.skipped == 2 && qr_actors->triangles == 1);
    item->origin[2] = NAN;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_TRANSFORM);
    item->origin[2] = entity.origin[2];
    item->axis[0][0] = NAN;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_TRANSFORM);
    uint32_t tiny = 1;
    memcpy(&item->axis[0][0], &tiny, sizeof(tiny));
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_AXIS);
    item->axis[0][0] = 0.001f;
    QR_CaptureActors(4, 2048);
    assert(qr_frame.failed && qr_scene_issue == QR_SCENE_AXIS);
    item->axis[1][1] = item->axis[2][2] = 0.001f;
    QR_CaptureActors(4, 2048);
    assert(!qr_frame.failed && qr_frame.skipped == 1 && qr_actors->triangles == 2);
    entries[0].e = entity;
    actor_visibility();
    brush_ranges(section);
    assert(!qr_world_retire(section, (unsigned)shared->epoch + 1));
    assert(qr_world_retire(section, (unsigned)shared->epoch));
    assert(!qr_world_retire(section, (unsigned)shared->epoch));
    QR_CaptureActors(4, 2048);
    assert(!qr_frame.version && !qr_actors && !qr_stream_world);
    ++shared->epoch;
    section->generation = (unsigned)shared->epoch;
    section->state = -1;
    QR_CaptureActors(4, 2048);
    assert(!qr_frame.version);
    QR_EndCapture();
    assert(!qr_actors);
    assert(UnmapViewOfFile(section) && CloseHandle(handle));
}
#endif

int main(void) {
    (void)qr_extract_world;
    for (int i = 0; i < FUNCTABLE_SIZE; ++i)
        tr.sinTable[i] = sinf(i * 6.28318530718f / FUNCTABLE_SIZE);
    tr.numShaders = 5;
    tr.numSkins = 2;
    tr.skins[1] = &skin;
    for (int i = 0; i < tr.numShaders; ++i) {
        tr.shaders[i] = &shaders[i];
        shaders[i].sort = SS_OPAQUE;
        shaders[i].numUnfoggedPasses = 1;
        shaders[i].stages[0] = &stages[i];
        stages[i].bundle[0].tcGen = TCGEN_TEXTURE;
        stages[i].bundle[0].image[0] = &images[i];
        images[i].texnum = 1 + i;
        texture_ids[1 + i] = 10 + i;
    }
    tr.defaultShader = &shaders[0];
    tr.defaultShader->defaultShader = 1;
    motion();
    materials();
    lit_skin();
    unlit_identity();
    native_environment();
    malformed();
#ifdef _WIN32
    frame_packet();
#endif
    return 0;
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("gcc"), "External lab and gcc required")
class WorldModelTests(unittest.TestCase):
    @unittest.skipUnless(os.name == "nt", "Windows client observer")
    def test_view_continuity(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        recipe = (include / "native.edits").read_text(encoding="utf-8").splitlines()
        first = recipe.index("+static unsigned QR_ViewIdentity(int time) {")
        end = next(i for i in range(first, len(recipe)) if recipe[i].startswith("@@ "))
        self.assertTrue(all(line.startswith("+") for line in recipe[first:end]))
        observer = "\n".join(line[1:] for line in recipe[first:end])
        code = r"""
#include "native_bus.h"
#include <assert.h>

enum { PACKET_BACKUP=8, PACKET_MASK=7, CA_ACTIVE=3, SNAPFLAG_NOT_ACTIVE=2,
       SNAPFLAG_SERVERCOUNT=4, RDF_NOWORLDMODEL=1 };
typedef struct { int clientNum, pm_type, eFlags, pm_flags, persistant[16]; } playerState_t;
typedef struct { int valid, messageNum, serverTime, snapFlags; playerState_t ps; } clSnapshot_t;
typedef struct { int time, x, y, width, height, rdflags; } refdef_t;
static struct { int state; } clc = { CA_ACTIVE };
static struct { clSnapshot_t snap, snapshots[PACKET_BACKUP]; } cl;
static LONG64 stamp;
static QRBus *unused;
#define qr_connect() ((QRBus *)&unused)
#define QR_BrushIdentity(sample, time) ((void)0)
#define getenv(name) "1"
""" + observer + r"""
static refdef_t view = { 100, 0, 0, QR_W, QR_H, 0 };
static unsigned submit(int time) {
    view.time = time;
    QR_SubmitViewIdentity(&view);
    assert((unsigned)stamp == (unsigned)time);
    return (unsigned)(stamp >> 32);
}
int main(void) {
    qr_view_stamp = &stamp;
    assert(!submit(100));
    cl.snap.valid=1;
    cl.snap.messageNum=8;
    cl.snapshots[7]=(clSnapshot_t){.valid=1,.messageNum=7,.serverTime=90};
    cl.snapshots[0]=(clSnapshot_t){.valid=1,.messageNum=8,.serverTime=115};
    playerState_t *ps=&cl.snapshots[0].ps;
    ps->eFlags=4;
    assert(submit(100)==1 && submit(114)==1 && submit(115)==2);
    ps->eFlags|=64;
    ps->persistant[0]++;
    assert(submit(116)==2);
    ps->persistant[4]++;
    assert(submit(117)==3);
    ps->clientNum++;
    assert(submit(118)==4);
    ps->pm_flags=4096;
    assert(submit(119)==5);
    ps->pm_type++;
    assert(submit(120)==6);
    ps->persistant[3]++;
    assert(submit(121)==7);
    cl.snapshots[0].snapFlags=SNAPFLAG_SERVERCOUNT;
    assert(submit(122)==8);
    assert(submit(121)==9);
    LONG64 prior=stamp;
    view.time++;
    view.rdflags=RDF_NOWORLDMODEL;
    QR_SubmitViewIdentity(&view);
    assert(stamp==prior);
    view.rdflags=0;
    cl.snapshots[0].snapFlags=SNAPFLAG_NOT_ACTIVE;
    assert(!submit(123));
    cl.snapshots[0].snapFlags=SNAPFLAG_SERVERCOUNT;
    assert(submit(124)==10);
    cl.snapshots[0].messageNum=16;
    cl.snap.messageNum=16;
    assert(submit(125)==11);
    assert(!submit(20));
    return 0;
}
"""
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="view-stamp-") as tmp:
            work = Path(tmp)
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            (work / "observer.c").write_text(code, encoding="utf-8", newline="\n")
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", include,
                            "observer.c", "-o", "observer.exe"], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "observer.exe"], cwd=work, env=env, check=True, timeout=10)

    def test_synthetic_actor(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="world-models-") as tmp:
            work = Path(tmp)
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            env.pop("QR_DESKTOP", None)
            env.pop("QR_PATH_VIEW", None)
            env.update(QR_SESSION="Local\\QRArena" + os.urandom(16).hex(), QR_TRACE_WORLD="1")
            (work / "check.c").write_text(SOURCE, encoding="utf-8", newline="\n")
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", include,
                            "check.c", "-o", "check.exe", "-lm"], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "check.exe"], cwd=work, env=env, check=True, timeout=10)
