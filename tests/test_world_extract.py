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
       MAX_FACE_POINTS = 16, MAX_GRID_SIZE = 8, MAX_SHADER_STAGES = 4,
       NUM_TEXTURE_BUNDLES = 2, TCGEN_TEXTURE = 1, SS_OPAQUE = 3, SS_SEE_THROUGH = 5 };
enum { GLS_ATEST_GT_0 = 1, GLS_ATEST_LT_80 = 2, GLS_ATEST_GE_80 = 4,
       GLS_ATEST_BITS = 7, GLS_SRCBLEND_BITS = 8, GLS_DSTBLEND_BITS = 16 };
typedef struct { unsigned texnum; } image_t;
typedef struct {
    image_t *image[1];
    int isLightmap, isVideoMap, numTexMods, tcGen, numImageAnimations;
} textureBundle_t;
typedef struct { unsigned stateBits; textureBundle_t bundle[NUM_TEXTURE_BUNDLES]; } shaderStage_t;
typedef struct shader {
    shaderStage_t *stages[MAX_SHADER_STAGES];
    struct shader *remappedShader;
    float sort;
    unsigned qr_surface_light;
    int isSky, numUnfoggedPasses, numDeforms, defaultShader;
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

#include "world_extract.h"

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

int main(void) {
    image_t diffuse = {7}, light = {8}, grate = {65535};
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
    assert(extract(&model) && world.omitted == 1 && world.triangles == 1 && world.materials == 1);
    surfaces[1].shader = &cutout;
    mask.stateBits = GLS_ATEST_LT_80;
    assert(extract(&model) && world.omitted == 1 && world.triangles == 1);
    mask.stateBits = GLS_ATEST_GT_0;
    assert(extract(&model) && world.table[1].cutoff == 1.0f / 255.0f);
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
            (work / "check.c").write_text(SOURCE, encoding="utf-8", newline="\n")
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", include,
                            "check.c", "-o", "check.exe"], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "check.exe"], cwd=work, env=env, check=True, timeout=10)
