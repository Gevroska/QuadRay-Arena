// SPDX-License-Identifier: GPL-2.0-or-later
// GL1 renderer thread only. Include after world_extract.h.
#pragma once
#include <float.h>
#include <math.h>

// Renderer-thread scratch. Only a rejected continuous diagnostic may export
// these bounded categories. No entity indices or resource data leave the call.
enum QRSceneIssue {
    QR_SCENE_UNKNOWN = 0, QR_SCENE_LIGHT, QR_SCENE_MAP, QR_SCENE_MEMORY,
    QR_SCENE_ACTOR, QR_SCENE_MESH, QR_SCENE_MATERIAL, QR_SCENE_POSE,
    QR_SCENE_BLEND, QR_SCENE_AXIS, QR_SCENE_TRANSFORM, QR_SCENE_BRUSH, QR_SCENE_CAPACITY
};
static enum QRSceneIssue qr_scene_issue;
static int qr_continuous; // Set by QR_CaptureActors before collecting the main view.

// The three entity axes are the columns of the local-to-world transform.
// The cofactor matrix gives the inverse transpose up to determinant scale.
static int qr_actor_transform(QRWorldVertex *vertex, const refEntity_t *entity) {
    qr_scene_issue = QR_SCENE_TRANSFORM;
    if (!vertex || !entity) return 0;
    for (int i = 0; i < 3; ++i) {
        if (!qr_world_finite(vertex->xyz[i]) || !qr_world_finite(vertex->normal[i]) ||
            !qr_world_finite(entity->origin[i])) return 0;
        for (int j = 0; j < 3; ++j)
            if (!qr_world_finite(entity->axis[i][j])) return 0;
    }
    double cof[3][3], det = 0;
    for (int i = 0; i < 3; ++i) {
        const float *a = entity->axis[(i + 1) % 3];
        const float *b = entity->axis[(i + 2) % 3];
        for (int j = 0; j < 3; ++j) {
            int k = (j + 1) % 3, l = (j + 2) % 3;
            cof[i][j] = (double)a[k] * b[l] - (double)a[l] * b[k];
        }
    }
    for (int j = 0; j < 3; ++j) det += entity->axis[0][j] * cof[0][j];
    if (det == 0) {
        qr_scene_issue = QR_SCENE_AXIS;
        return 0;
    }
    double normal[3] = {0}, squared = 0;
    float position[3];
    for (int j = 0; j < 3; ++j) {
        double p = entity->origin[j];
        for (int i = 0; i < 3; ++i) {
            p += (double)entity->axis[i][j] * vertex->xyz[i];
            normal[j] += cof[i][j] * vertex->normal[i];
        }
        if (p < -FLT_MAX || p > FLT_MAX) return 0;
        position[j] = (float)p;
        squared += normal[j] * normal[j];
    }
    double scale = squared > 0 ? (det < 0 ? -1.0 : 1.0) / sqrt(squared) : 0;
    for (int j = 0; j < 3; ++j) {
        vertex->xyz[j] = position[j];
        vertex->normal[j] = (float)(normal[j] * scale);
    }
    return 1;
}

// Only inspect host-endian, renderer-owned MD3 records. Each subarray must
// fit in its own surface, even when another surface follows immediately.
static int qr_md3_array(int end, int offset, size_t count, size_t stride) {
    return offset >= (int)sizeof(md3Surface_t) && !(offset & 3) && offset <= end &&
           count <= (size_t)(end - offset) / stride;
}

static int qr_md3_layout(const md3Surface_t *s, int frames, int available) {
    if (s->ident != SF_MD3 || s->numFrames != frames ||
        s->ofsEnd < (int)sizeof(*s) || s->ofsEnd > available || (s->ofsEnd & 3) ||
        s->numVerts < 3 || s->numVerts > MD3_MAX_VERTS ||
        s->numTriangles < 1 || s->numTriangles > MD3_MAX_TRIANGLES ||
        s->numShaders < 0 || s->numShaders > MD3_MAX_SHADERS ||
        !memchr(s->name, 0, sizeof(s->name))) return 0;
    return qr_md3_array(s->ofsEnd, s->ofsTriangles, s->numTriangles, sizeof(md3Triangle_t)) &&
           qr_md3_array(s->ofsEnd, s->ofsSt, s->numVerts, sizeof(md3St_t)) &&
           qr_md3_array(s->ofsEnd, s->ofsXyzNormals, (size_t)frames * s->numVerts,
                        sizeof(md3XyzNormal_t)) &&
           (!s->numShaders || qr_md3_array(s->ofsEnd, s->ofsShaders, s->numShaders,
                                            sizeof(md3Shader_t)));
}

// R_LoadMD3 has already normalized surface names and registered shader IDs.
// A valid custom skin with no matching surface selects the default shader.
static const shader_t *qr_md3_shader(const md3Surface_t *s, const refEntity_t *e) {
    int handle = e->customShader;
    if (!handle) {
        if (e->customSkin > 0 && e->customSkin < tr.numSkins) {
            const skin_t *skin = tr.skins[e->customSkin];
            if (!skin || skin->numSurfaces < 0 || skin->numSurfaces > MAX_SKIN_SURFACES ||
                (skin->numSurfaces && !skin->surfaces)) return NULL;
            for (int i = 0; i < skin->numSurfaces; ++i) {
                const char *name = skin->surfaces[i].name;
                if (!memchr(name, 0, sizeof(skin->surfaces[i].name))) return NULL;
                if (!strcmp(name, s->name)) return skin->surfaces[i].shader;
            }
            return tr.defaultShader;
        }
        if (!s->numShaders) return tr.defaultShader;
        if (e->skinNum < 0) return NULL;
        const unsigned char *base = (const unsigned char *)s;
        const md3Shader_t *choices = (const md3Shader_t *)(base + s->ofsShaders);
        handle = choices[e->skinNum % s->numShaders].shaderIndex;
    }
    return handle >= 0 && handle < tr.numShaders ? tr.shaders[handle] : NULL;
}

static void qr_md3_normal(uint16_t packed, float result[3]) {
    unsigned step = FUNCTABLE_SIZE / 256, quarter = FUNCTABLE_SIZE / 4;
    unsigned azimuth = (packed >> 8) * step, polar = (packed & 255u) * step;
    result[0] = tr.sinTable[(azimuth + quarter) % FUNCTABLE_SIZE] * tr.sinTable[polar];
    result[1] = tr.sinTable[azimuth] * tr.sinTable[polar];
    result[2] = tr.sinTable[(polar + quarter) % FUNCTABLE_SIZE];
}

static int qr_md3_pose(QRWorld *out, const md3Surface_t *s, const refEntity_t *e,
                       int frame, int oldframe, float back, unsigned material) {
    if ((unsigned)s->numTriangles > QR_WORLD_TRIANGLES - out->triangles) return 0;
    const unsigned char *base = (const unsigned char *)s;
    const md3Triangle_t *tri = (const md3Triangle_t *)(base + s->ofsTriangles);
    const md3St_t *uv = (const md3St_t *)(base + s->ofsSt);
    const md3XyzNormal_t *poses = (const md3XyzNormal_t *)(base + s->ofsXyzNormals);
    const md3XyzNormal_t *now = poses + (size_t)frame * s->numVerts;
    const md3XyzNormal_t *old = poses + (size_t)oldframe * s->numVerts;
    float front = 1.0f - back;
    // Non-reentrant renderer scratch. No borrowed pointers survive the call.
    static QRWorldVertex posed[MD3_MAX_VERTS];
    for (int i = 0; i < s->numVerts; ++i) {
        float xyz[3], n[3], previous[3];
        qr_md3_normal((uint16_t)now[i].normal, n);
        qr_md3_normal((uint16_t)old[i].normal, previous);
        for (int j = 0; j < 3; ++j) {
            xyz[j] = (old[i].xyz[j] * back + now[i].xyz[j] * front) * MD3_XYZ_SCALE;
            n[j] = previous[j] * back + n[j] * front;
        }
        if (!qr_world_vertex(&posed[i], material, xyz, uv[i].st, n) ||
            !qr_actor_transform(&posed[i], e)) return 0;
        qr_scene_issue = QR_SCENE_POSE;
    }
    QRWorldVertex *dst = out->vertices + 3 * out->triangles;
    for (int i = 0; i < s->numTriangles; ++i) {
        for (int j = 0; j < 3; ++j) {
            int index = tri[i].indexes[j];
            if (index < 0 || index >= s->numVerts) return 0;
            *dst++ = posed[index];
        }
    }
    out->triangles += (unsigned)s->numTriangles;
    return 1;
}

// Some skins light white first and multiply the actual paint into it.
// The second pass weights the lit destination by a generated specular
// alpha. Trace the paint with our own lighting and keep opaque coverage.
static unsigned qr_md3_skin_paint(const shader_t *active, const unsigned *texture_ids) {
    if (active->numUnfoggedPasses != 2 || active->sort != SS_OPAQUE || active->defaultShader ||
        active->multitextureEnv || active->polygonOffset || active->qr_surface_light) return 0;
    const shaderStage_t *light = active->stages[0], *paint = active->stages[1];
    if (!light || !paint || light->stateBits != GLS_DEPTHMASK_TRUE ||
        light->rgbGen != CGEN_LIGHTING_DIFFUSE || !tr.whiteImage ||
        light->bundle[0].image[0] != tr.whiteImage ||
        (light->alphaGen != AGEN_SKIP && light->alphaGen != AGEN_IDENTITY) ||
        paint->stateBits != (GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_SRC_ALPHA) ||
        paint->rgbGen != CGEN_IDENTITY || paint->alphaGen != AGEN_LIGHTING_SPECULAR) return 0;
    for (int i = 0; i < 2; ++i) {
        const shaderStage_t *stage = active->stages[i];
        const textureBundle_t *base = stage->bundle, *extra = base + 1;
        if (!stage->active || stage->isDetail || base->tcGen != TCGEN_TEXTURE ||
            base->isLightmap || base->isVideoMap || base->numTexMods || base->numImageAnimations ||
            extra->image[0] || extra->isLightmap || extra->isVideoMap ||
            extra->numTexMods || extra->numImageAnimations) return 0;
    }
    unsigned id = qr_world_texture_id(paint->bundle[0].image[0], texture_ids);
    return id < QR_TEXTURES ? id : 0;
}

// A single identity pass uses the texture's own color. Keep the opaque
// geometry and the entity's visibility policy for every ray and LOD.
static int qr_md3_unlit(const shader_t *active, const unsigned *texture_ids) {
    if (!qr_continuous || !active || active->isSky || active->defaultShader ||
        active->numDeforms || active->polygonOffset || active->sort != SS_OPAQUE ||
        active->qr_surface_light || active->qr_sun_state || active->multitextureEnv ||
        active->numUnfoggedPasses != 1) return 0;
    const shaderStage_t *stage = active->stages[0];
    if (!stage || !stage->active || stage->isDetail || stage->stateBits != GLS_DEPTHMASK_TRUE ||
        stage->rgbGen != CGEN_IDENTITY ||
        (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP)) return 0;
    for (int i = 1; i < MAX_SHADER_STAGES; ++i)
        if (active->stages[i]) return 0;
    const textureBundle_t *base = stage->bundle, *extra = base + 1;
    if (base->tcGen != TCGEN_TEXTURE || base->isLightmap || base->isVideoMap ||
        base->numTexMods || base->numImageAnimations || extra->image[0] ||
        extra->isLightmap || extra->isVideoMap || extra->numTexMods ||
        extra->numImageAnimations) return 0;
    for (size_t i = 1; i < sizeof(base->image) / sizeof(base->image[0]); ++i)
        if (base->image[i] || extra->image[i]) return 0;
    unsigned id = qr_world_texture_id(base->image[0], texture_ids);
    return id && id < QR_TEXTURES;
}

// The primary camera needs GL1's view-dependent coordinates. The native
// draw packet already carries them, including the second UV set when GL1
// folds an additive texture into the opaque draw. Both callers supply the
// active shader after one remap. Keep the offscreen diagnostic self-contained.
static int qr_md3_native_base(const shader_t *active, const unsigned *texture_ids) {
    if (!qr_continuous || !active || active->isSky || active->defaultShader ||
        active->numDeforms || active->sort != SS_OPAQUE ||
        active->numUnfoggedPasses < 1 || active->numUnfoggedPasses > 2) return 0;
    const shaderStage_t *first = active->stages[0];
    if (!first || first->stateBits != GLS_DEPTHMASK_TRUE) return 0;
    const textureBundle_t *base = &first->bundle[0];
    if (base->tcGen != TCGEN_ENVIRONMENT_MAPPED || base->isLightmap ||
        base->isVideoMap || base->numImageAnimations) return 0;
    unsigned id = qr_world_texture_id(base->image[0], texture_ids);
    if (!id || id >= QR_TEXTURES) return 0;
    const textureBundle_t *add = &first->bundle[1];
    if (active->numUnfoggedPasses == 2) {
        const shaderStage_t *second = active->stages[1];
        if (add->image[0] || add->isVideoMap || !second ||
            second->stateBits != (GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE) ||
            second->bundle[1].image[0] || second->bundle[1].isVideoMap) return 0;
        add = &second->bundle[0];
    } else if (!add->image[0]) {
        return !add->isVideoMap;
    } else if (active->multitextureEnv != GL_ADD) return 0;
    id = qr_world_texture_id(add->image[0], texture_ids);
    return id && id < QR_TEXTURES && add->tcGen == TCGEN_TEXTURE &&
           !add->isLightmap && !add->isVideoMap && !add->numImageAnimations;
}

// Append LOD zero for both visible and off-camera submissions. The caller
// owns this frame's lookup and packet and must discard both on failure.
// The mask identifies the exact subset emitted in immutable surface order.
static int qr_world_md3(QRWorld *out, QRWorldLookup *lookup, const model_t *model,
                        const refEntity_t *entity, const unsigned *texture_ids, uint32_t *surface_mask) {
    qr_scene_issue = QR_SCENE_MESH;
    if (!surface_mask) return 0;
    *surface_mask = 0;
    if (!out || !lookup || !model || !entity || !texture_ids || model->type != MOD_MESH ||
        model->numLods < 1 || model->numLods > MD3_MAX_LODS ||
        model->dataSize < (int)sizeof(md3Header_t) || out->triangles > QR_WORLD_TRIANGLES ||
        out->materials > QR_WORLD_MATERIALS || out->omitted > out->surfaces ||
        out->approximate > out->surfaces - out->omitted) return 0;
    if ((unsigned)tr.numSkins > sizeof(tr.skins) / sizeof(tr.skins[0]) ||
        (unsigned)tr.numShaders > sizeof(tr.shaders) / sizeof(tr.shaders[0])) return 0;
    const md3Header_t *header = model->md3[0];
    if (!header || header->ident != MD3_IDENT || header->version != MD3_VERSION ||
        header->numFrames < 1 || header->numFrames > MD3_MAX_FRAMES ||
        header->numSurfaces < 0 || header->numSurfaces > MD3_MAX_SURFACES || header->numSurfaces > 32 ||
        (unsigned)header->numSurfaces > UINT32_MAX - out->surfaces ||
        header->ofsSurfaces < (int)sizeof(*header) || (header->ofsSurfaces & 3) ||
        header->ofsSurfaces > header->ofsEnd || header->ofsEnd > model->dataSize) return 0;
    int frame = entity->frame, old = entity->oldframe;
    if (entity->renderfx & RF_WRAP_FRAMES) {
        frame %= header->numFrames;
        old %= header->numFrames;
    }
    if (frame < 0 || frame >= header->numFrames || old < 0 || old >= header->numFrames)
        frame = old = 0;
    float back = frame == old ? 0 : entity->backlerp;
    if (!qr_world_finite(back) || back < 0 || back > 1) {
        qr_scene_issue = QR_SCENE_BLEND;
        return 0;
    }
    int offset = header->ofsSurfaces;
    for (int i = 0; i < header->numSurfaces; ++i) {
        qr_scene_issue = QR_SCENE_MESH;
        int available = header->ofsEnd - offset;
        if (available < (int)sizeof(md3Surface_t)) return 0;
        const md3Surface_t *s = (const md3Surface_t *)((const unsigned char *)header + offset);
        if (!qr_md3_layout(s, header->numFrames, available)) return 0;
        offset += s->ofsEnd;
        ++out->surfaces;
        qr_scene_issue = QR_SCENE_MATERIAL;
        const shader_t *shader = qr_md3_shader(s, entity);
        if (!shader) return 0;
        const shader_t *active = qr_world_shader(shader);
        if (active->numDeforms < 0 || active->numUnfoggedPasses < 0 ||
            active->numUnfoggedPasses > MAX_SHADER_STAGES) return 0;
        if (active->numDeforms || (active->numUnfoggedPasses > 0 && active->stages[0] &&
            (active->stages[0]->stateBits & (GLS_SRCBLEND_BITS | GLS_DSTBLEND_BITS)))) {
            ++out->omitted;
            continue;
        }
        QRWorldMaterial material;
        int source = qr_world_source(shader, texture_ids, &material);
        if (source < 0) return 0;
        if (!source) {
            ++out->omitted;
            continue;
        }
        unsigned paint = qr_md3_skin_paint(active, texture_ids);
        if (paint) material.texture = paint;
        else if (qr_md3_unlit(active, texture_ids))
            material.flags = QR_ACTOR_UNLIT;
        // Hide only this surface from primary rays. Keep the entity's shadow
        // policy and leave the lookup flags unchanged for adjacent surfaces.
        // The rasterizer chooses a projected LOD independently. A different
        // shader at that LOD could otherwise leave a hole in both paths.
        else if (model->numLods == 1 && qr_md3_native_base(active, texture_ids))
            material.flags |= QR_ACTOR_INDIRECT;
        int index = qr_world_intern(out, lookup, material);
        qr_scene_issue = QR_SCENE_POSE;
        if (index < 0 || !qr_md3_pose(out, s, entity, frame, old, back, (unsigned)index))
            return 0;
        *surface_mask |= 1u << i;
        if (material.flags & 1u) ++out->approximate;
    }
    return 1;
}
