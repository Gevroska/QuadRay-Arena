// SPDX-License-Identifier: GPL-2.0-or-later
// Private to the GL1 renderer translation unit. See NOTICE.md and COPYING.
#pragma once
#include <float.h>
#include <math.h>
#include <stddef.h>

// Inspect the IEEE-754 representation even under fast-math optimization.
static int qr_world_finite(float value) {
    uint32_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return (bits & 0x7f800000u) != 0x7f800000u;
}

static const shader_t *qr_world_shader(const shader_t *shader) {
    return shader && shader->remappedShader ? shader->remappedShader : shader;
}

static int qr_world_base_uv(const shader_t *shader, const textureBundle_t *base, QRWorldUV *out);
static int qr_world_uv_value(double value);

static unsigned qr_world_texture_id(const image_t *image, const unsigned *texture_ids) {
    unsigned texnum = image ? image->texnum : 0;
    return texnum && texnum < 65536u ? texture_ids[texnum] : 0;
}

// A static proxy uses the first frame. Require the complete source sequence
// to be registered and addressable before accepting it.
static unsigned qr_world_emission_image(const textureBundle_t *bundle, const unsigned *texture_ids) {
    int count = bundle->numImageAnimations;
    if (bundle->isLightmap || bundle->isVideoMap || bundle->numTexMods ||
        bundle->tcGen != TCGEN_TEXTURE || count < 0 ||
        (size_t)count > sizeof(bundle->image) / sizeof(bundle->image[0])) return 0;
    unsigned first = qr_world_texture_id(bundle->image[0], texture_ids);
    if (!first || first >= QR_TEXTURES) return 0;
    for (int frame = 1; frame < count; ++frame) {
        unsigned id = qr_world_texture_id(bundle->image[frame], texture_ids);
        if (!id || id >= QR_TEXTURES) return 0;
    }
    return first;
}

// Only the compiler light enters the static scene. The native animated
// draws still supply the visible effect. GL1 may merge the first two adds.
static int qr_world_light_only(const shader_t *shader, const unsigned *texture_ids,
                               QRWorldMaterial *material) {
    unsigned intensity = shader->qr_surface_light;
    int passes = shader->numUnfoggedPasses;
    if (!intensity || intensity > 65535u || shader->defaultShader || shader->numDeforms ||
        passes < 1 || passes > MAX_SHADER_STAGES ||
        (shader->multitextureEnv && shader->multitextureEnv != GL_ADD)) return 0;
    unsigned texture = 0;
    for (int i = 0; i < passes; ++i) {
        const shaderStage_t *stage = shader->stages[i];
        if (!stage || stage->stateBits != (GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE)) return 0;
        const textureBundle_t *base = stage->bundle, *extra = base + 1;
        unsigned image = qr_world_emission_image(base, texture_ids);
        if (!image) return 0;
        if (!i) {
            if (base->numImageAnimations < 2) return 0;
            texture = image;
        }
        if (!i && shader->multitextureEnv == GL_ADD) {
            if (!qr_world_emission_image(extra, texture_ids)) return 0;
        } else if (extra->image[0] || extra->isVideoMap || extra->isLightmap ||
                   extra->numImageAnimations || extra->numTexMods) return 0;
    }
    *material = (QRWorldMaterial){texture, QR_WORLD_LIGHT_ONLY | (intensity << 16), 0.0f, 0.7f};
    return 1;
}

// A still texture can pulse through vertex color. Require a bounded wave
// and no shader time clamp. GL1 supplies the tint on the additive draw.
static int qr_world_pulse(const shader_t *shader, const shaderStage_t *stage, int shape, float max_hz) {
    if (stage->rgbGen != CGEN_WAVEFORM ||
        (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP) ||
        !qr_world_uv_value(shader->clampTime) || shader->clampTime != 0 ||
        !qr_world_uv_value(shader->timeOffset)) return 0;
    const waveForm_t *wave = &stage->rgbWave;
    return (int)wave->func == shape &&
           qr_world_finite(wave->base) && wave->base >= 0 && wave->base <= 1 &&
           qr_world_finite(wave->amplitude) && wave->amplitude > 0 && wave->amplitude <= 1 &&
           qr_world_finite(wave->phase) && fabsf(wave->phase) <= 1 &&
           qr_world_finite(wave->frequency) && wave->frequency > 0 && wave->frequency <= max_hz;
}

// A destination-color / source-alpha blend leaves the lightmap and
// diffuse in separate passes. Keep the final native glow over the traced
// diffuse. Its compiler light still contributes to indirect and direct rays.
static int qr_world_split_lamp(const shader_t *shader, const textureBundle_t *base,
                               const unsigned *texture_ids) {
    if (shader->defaultShader || shader->numDeforms || shader->multitextureEnv ||
        base != shader->stages[1]->bundle ||
        shader->stages[0]->stateBits != GLS_DEPTHMASK_TRUE ||
        shader->stages[1]->stateBits != (GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_SRC_ALPHA) ||
        shader->stages[2]->stateBits != (GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE) ||
        !qr_world_pulse(shader, shader->stages[2], GF_SIN, 16.0f)) return 0;

    unsigned ids[3];
    for (int i = 0; i < 3; ++i) {
        const shaderStage_t *stage = shader->stages[i];
        const textureBundle_t *map = stage->bundle, *extra = map + 1;
        // A generated specular alpha here adds lightmap intensity without
        // masking geometry. The traced material supplies its own highlights.
        if (i < 2 && stage->rgbGen != CGEN_IDENTITY) return 0;
        if (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP &&
            !(i == 1 && stage->alphaGen == AGEN_LIGHTING_SPECULAR)) return 0;
        if (!!map->isLightmap != (i == 0) ||
            map->tcGen != (i ? TCGEN_TEXTURE : TCGEN_LIGHTMAP) ||
            map->isVideoMap || map->numTexMods || map->numImageAnimations ||
            extra->isLightmap || extra->isVideoMap || extra->numTexMods ||
            extra->numImageAnimations || extra->image[0]) return 0;
        for (size_t j = 1; j < sizeof(map->image) / sizeof(map->image[0]); ++j)
            if (map->image[j] || extra->image[j]) return 0;
        ids[i] = qr_world_texture_id(map->image[0], texture_ids);
        if (!ids[i] || ids[i] >= QR_TEXTURES) return 0;
    }
    return ids[0] != ids[1] && ids[0] != ids[2] && ids[1] != ids[2];
}

// The compiler light describes the composite. Only recognize an immediate
// additive glow over a depth-writing diffuse and lightmap draw.
static int qr_world_composited(const shader_t *shader, const textureBundle_t *base,
                               const unsigned *texture_ids) {
    if (shader->numUnfoggedPasses == 3)
        return qr_world_split_lamp(shader, base, texture_ids);
    if (shader->defaultShader || shader->numDeforms || shader->numUnfoggedPasses != 2 ||
        shader->multitextureEnv != GL_MODULATE || shader->stages[0]->stateBits != GLS_DEPTHMASK_TRUE ||
        shader->stages[1]->stateBits != (GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE)) return 0;
    const textureBundle_t *first = shader->stages[0]->bundle;
    if ((base != first && base != first + 1) || base->tcGen != TCGEN_TEXTURE ||
        base->numTexMods || base->numImageAnimations) return 0;
    const textureBundle_t *baked = base == first ? first + 1 : first;
    if (!baked->isLightmap || baked->isVideoMap || baked->numTexMods ||
        baked->numImageAnimations) return 0;
    unsigned light = qr_world_texture_id(baked->image[0], texture_ids);
    if (!light || light >= QR_TEXTURES) return 0;
    const textureBundle_t *glow = shader->stages[1]->bundle, *extra = glow + 1;
    if (extra->image[0] || extra->isVideoMap || extra->isLightmap || extra->numImageAnimations ||
        extra->numTexMods) return 0;
    unsigned image = qr_world_emission_image(glow, texture_ids);
    if (!image) return 0;
    if (glow->numImageAnimations >= 2) return 1;
    if (glow->numImageAnimations != 0) return 0;
    const shaderStage_t *stage = shader->stages[1];
    if (qr_world_pulse(shader, stage, GF_SIN, 8.0f)) return 1;

    // A constant glow already supplies the visible lamp detail. Keep the
    // area source for other rays without lighting the entire camera tile.
    // With no explicit color generator, GL1 defaults an additive pass
    // to identity lighting. Its constant gain is already in the draw.
    if ((stage->rgbGen != CGEN_IDENTITY && stage->rgbGen != CGEN_IDENTITY_LIGHTING) ||
        (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP) ||
        image == light || image == qr_world_texture_id(base->image[0], texture_ids)) return 0;
    for (size_t i = 1; i < sizeof(glow->image) / sizeof(glow->image[0]); ++i)
        if (glow->image[i] || extra->image[i]) return 0;
    return 1;
}

// Validate modifiers omitted by a two-image approximation. Matrix and
// entity offsets are only eligible for a stationary base fallback.
static int qr_world_valid_mods(const textureBundle_t *bundle, int stationary_base) {
    if (!bundle->texMods || bundle->numTexMods < 1 || bundle->numTexMods > TR_MAX_TEXMODS)
        return 0;
    for (int i = 0; i < bundle->numTexMods; ++i) {
        const texModInfo_t *mod = &bundle->texMods[i];
        if (mod->type == TMOD_ROTATE) {
            if (!qr_world_uv_value(mod->rotateSpeed)) return 0;
        } else if (mod->type == TMOD_SCALE || mod->type == TMOD_SCROLL) {
            const float *pair = mod->type == TMOD_SCALE ? mod->scale : mod->scroll;
            if (!qr_world_uv_value(pair[0]) || !qr_world_uv_value(pair[1])) return 0;
        } else if (mod->type == TMOD_TURBULENT || mod->type == TMOD_STRETCH) {
            if (mod->type == TMOD_STRETCH && !qr_world_uv_value(mod->wave.base)) return 0;
            if (!qr_world_uv_value(mod->wave.amplitude) || !qr_world_uv_value(mod->wave.phase) ||
                !qr_world_uv_value(mod->wave.frequency)) return 0;
        } else if (stationary_base && mod->type == TMOD_TRANSFORM) {
            for (int j = 0; j < 2; ++j)
                if (!qr_world_uv_value(mod->matrix[j][0]) || !qr_world_uv_value(mod->matrix[j][1]) ||
                    !qr_world_uv_value(mod->translate[j])) return 0;
        } else if (!stationary_base || mod->type != TMOD_ENTITY_TRANSLATE) return 0;
    }
    return 1;
}

// These layers use one registered image and an exact modifier chain.
static unsigned qr_world_layer_image(const textureBundle_t *map, int baked, int mods,
                                     const unsigned *ids) {
    if (!!map->isLightmap != baked || map->tcGen != (baked ? TCGEN_LIGHTMAP : TCGEN_TEXTURE) ||
        map->isVideoMap || map->numImageAnimations || map->numTexMods != mods ||
        (mods && !qr_world_valid_mods(map, 0))) return 0;
    for (size_t j = 1; j < sizeof(map->image) / sizeof(map->image[0]); ++j)
        if (map->image[j]) return 0;
    unsigned image = qr_world_texture_id(map->image[0], ids);
    return image < QR_TEXTURES ? image : 0;
}

static int qr_world_single_layer(const shaderStage_t *stage) {
    const textureBundle_t *extra = stage->bundle + 1;
    if (extra->isLightmap || extra->isVideoMap || extra->numImageAnimations || extra->numTexMods)
        return 0;
    for (size_t j = 0; j < sizeof(extra->image) / sizeof(extra->image[0]); ++j)
        if (extra->image[j]) return 0;
    return 1;
}

// GL1 divides by the stretch wave. Keep the denominator clear of zero.
static int qr_world_stretch(const texModInfo_t *mod) {
    return mod->type == TMOD_STRETCH && mod->wave.func == GF_SIN &&
           mod->wave.base - fabs(mod->wave.amplitude) >= 0.125;
}

#ifdef QR_MATERIAL_USE
// Both callers pass the effective shader after exactly one remap. A local
// resolver supplies a reviewed selector, never a pointer or a resource name.
// Do not infer coverage from a texture or the state of the first pass alone.
static unsigned qr_world_use(const shader_t *shader, const unsigned *ids, unsigned image) {
    if (!shader || !image || image > QR_WORLD_IMAGE_MASK || shader->sort != SS_OPAQUE ||
        shader->numUnfoggedPasses != 1 || shader->isSky || shader->defaultShader ||
        shader->numDeforms || shader->polygonOffset || shader->qr_surface_light) return 0;
    const shaderStage_t *stage = shader->stages[0];
    if (!stage || !stage->active || stage->isDetail || stage->stateBits != GLS_DEPTHMASK_TRUE ||
        (stage->rgbGen != CGEN_IDENTITY && stage->rgbGen != CGEN_IDENTITY_LIGHTING) ||
        (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP) ||
        qr_world_layer_image(stage->bundle, 0, 0, ids) != image) return 0;
    for (int i = 1; i < MAX_SHADER_STAGES; ++i)
        if (shader->stages[i]) return 0;
    if (shader->multitextureEnv) {
        if (shader->multitextureEnv != GL_MODULATE ||
            !qr_world_layer_image(stage->bundle + 1, 1, 0, ids)) return 0;
    } else if (!qr_world_single_layer(stage)) return 0;
    unsigned use = QR_MATERIAL_USE(shader);
    return use <= 65535u ? use : 0;
}

// Verify the actual GL units as two distinct bindings. Different registered
// images can share an ID after content deduplication.
static inline unsigned qr_draw_use(const shader_t *shader, const unsigned *ids,
                                   unsigned first, unsigned second, unsigned combine,
                                   unsigned tex0, unsigned tex1, int environment) {
    unsigned use = qr_world_use(shader, ids, first);
    if (!use) return 0;
    const textureBundle_t *bundle = shader->stages[0]->bundle;
    if (tex0 != bundle->image[0]->texnum) return 0;
    if (shader->multitextureEnv) {
        if (combine != 1 || environment != GL_MODULATE || tex1 != bundle[1].image[0]->texnum ||
            second != qr_world_texture_id(bundle[1].image[0], ids)) return 0;
    } else if (combine || second) return 0;
    return QR_DRAW_USE_V1 | use;
}
#endif

// A lightmapped surface can carry one moving pulse, or a stationary pulse
// followed by a moving glow. GL1 may fold just the lightmap into the base.
// Both additive draws already reach the camera with the original vertex
// colors and UVs. Keep the compiler light for secondary rays only.
static int qr_world_moving_glow(const shader_t *shader, const textureBundle_t *base,
                                const unsigned *ids) {
    int folded = shader->multitextureEnv == GL_MODULATE;
    int layers = shader->numUnfoggedPasses + folded;
    if ((layers != 3 && layers != 4) || (!folded && shader->multitextureEnv) ||
        shader->sort != SS_OPAQUE || shader->defaultShader || shader->numDeforms ||
        shader->polygonOffset || base != shader->stages[0]->bundle) return 0;
    const unsigned add = GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE;
    const unsigned states[] = {GLS_DEPTHMASK_TRUE, GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO, add, add};
    for (int i = 0; i < shader->numUnfoggedPasses; ++i) {
        const shaderStage_t *stage = shader->stages[i];
        if (!stage->active || stage->isDetail || stage->stateBits != states[i ? i + folded : 0] ||
            (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP) ||
            (i < 2 - folded && stage->rgbGen != CGEN_IDENTITY) ||
            ((i || !folded) && !qr_world_single_layer(stage))) return 0;
    }
    const shaderStage_t *pulse = shader->stages[2 - folded];
    const shaderStage_t *moving = shader->stages[layers - 1 - folded];
    if (!qr_world_pulse(shader, pulse, GF_SIN, 16.0f)) return 0;
    int stretch = layers == 4 && moving->rgbGen == CGEN_WAVEFORM;
    unsigned diffuse = qr_world_layer_image(base, 0, 0, ids);
    unsigned light = qr_world_layer_image(folded ? base + 1 : shader->stages[1]->bundle, 1, 0, ids);
    unsigned glow = qr_world_layer_image(moving->bundle, 0, stretch ? 1 : 2, ids);
    if (!diffuse || !light || !glow || diffuse == light || glow == diffuse || glow == light) return 0;
    if (layers == 4) {
        unsigned still = qr_world_layer_image(pulse->bundle, 0, 0, ids);
        if (!still || still == diffuse || still == light) return 0;
    }
    const texModInfo_t *mods = moving->bundle[0].texMods;
    if (stretch) return qr_world_pulse(shader, moving, GF_SQUARE, 16.0f) && qr_world_stretch(mods);
    return (layers == 3 || moving->rgbGen == CGEN_IDENTITY || moving->rgbGen == CGEN_IDENTITY_LIGHTING) &&
           mods[0].type == TMOD_SCALE && mods[0].scale[0] > 0 && mods[0].scale[1] > 0 &&
           mods[1].type == TMOD_SCROLL;
}

// The static atlas cannot express stretch before rotation. Keep the base
// stationary and identify the outer cover for native replay of both inner
// alpha layers. Never set the paired-rotation bit for this five-pass layout.
static unsigned qr_world_moving_cover(const shader_t *shader, const unsigned *ids) {
    if (shader->numUnfoggedPasses != 5 || shader->multitextureEnv || shader->sort != SS_OPAQUE ||
        shader->defaultShader || shader->numDeforms || shader->polygonOffset || shader->qr_surface_light ||
        !qr_world_uv_value(shader->clampTime) || shader->clampTime != 0 ||
        !qr_world_uv_value(shader->timeOffset)) return 0;
    const unsigned alpha = GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
    const unsigned states[] = {GLS_DEPTHMASK_TRUE, alpha, alpha, alpha,
                               GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ONE_MINUS_DST_ALPHA};
    unsigned images[5];
    for (int i = 0; i < 5; ++i) {
        const shaderStage_t *stage = shader->stages[i];
        if (!stage->active || stage->isDetail || stage->stateBits != states[i] ||
            stage->rgbGen != CGEN_IDENTITY ||
            (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP) ||
            !qr_world_single_layer(stage)) return 0;
        images[i] = qr_world_layer_image(stage->bundle, i == 4, i < 3 ? 2 : 0, ids);
        if (!images[i]) return 0;
        if (i < 3) {
            const texModInfo_t *mods = stage->bundle[0].texMods;
            if (mods[i ? 0 : 1].type != TMOD_ROTATE || !qr_world_stretch(&mods[i ? 1 : 0])) return 0;
        }
    }
    for (int i = 0; i < 4; ++i)
        if (images[i] == images[4]) return 0;
    return images[0] == images[3] ? 0 : images[3];
}

// Paired rotation v1 uses the two atlas rectangles three times. The
// rotating inner image and the stationary cover must share an image ID.
// Reject uncertain stage combinations before writing any UV fields.
static unsigned qr_world_spinning_pair(const shader_t *shader, const unsigned *ids, QRWorldUV *out) {
    if (shader->numUnfoggedPasses != 4 || shader->sort != SS_OPAQUE ||
        shader->defaultShader || shader->numDeforms || shader->qr_surface_light ||
        !qr_world_uv_value(shader->clampTime) || shader->clampTime != 0 ||
        !qr_world_uv_value(shader->timeOffset)) return 0;
    const unsigned alpha = GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
    const unsigned states[4] = {GLS_DEPTHMASK_TRUE, alpha, alpha,
                                GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ONE_MINUS_DST_ALPHA};
    unsigned image[4];
    for (int i = 0; i < 4; ++i) {
        const shaderStage_t *stage = shader->stages[i];
        const textureBundle_t *bundle = stage->bundle, *extra = bundle + 1;
        image[i] = qr_world_texture_id(bundle->image[0], ids);
        if (!image[i] || image[i] >= QR_TEXTURES || stage->stateBits != states[i] ||
            bundle->isVideoMap || bundle->numImageAnimations ||
            !!bundle->isLightmap != (i == 3) || bundle->tcGen != (i == 3 ? TCGEN_LIGHTMAP : TCGEN_TEXTURE) ||
            extra->isVideoMap || extra->isLightmap || extra->numImageAnimations || extra->numTexMods ||
            bundle->numTexMods != (i < 2 ? 2 : 0)) return 0;
        for (size_t j = 0; j < sizeof(bundle->image) / sizeof(bundle->image[0]); ++j)
            if ((j && bundle->image[j]) || extra->image[j]) return 0;
        if (i < 3 && (stage->rgbGen != CGEN_IDENTITY ||
            (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP))) return 0;
        if (i < 2 && (!qr_world_valid_mods(bundle, 0) ||
            bundle->texMods[0].type != TMOD_ROTATE || bundle->texMods[1].type != TMOD_STRETCH ||
            bundle->texMods[1].wave.func != GF_SIN)) return 0;
    }
    if (image[1] != image[2] || image[0] == image[1] ||
        image[3] == image[0] || image[3] == image[1]) return 0;
    const texModInfo_t *a = shader->stages[0]->bundle[0].texMods;
    const texModInfo_t *b = shader->stages[1]->bundle[0].texMods;
    if (a[1].wave.base != b[1].wave.base || a[1].wave.amplitude != b[1].wave.amplitude ||
        a[1].wave.phase != b[1].wave.phase || a[1].wave.base - fabs(a[1].wave.amplitude) < 0.125)
        return 0;
    *out = (QRWorldUV){{a->rotateSpeed, b->rotateSpeed}, {a[1].wave.base, a[1].wave.amplitude},
                       a[1].wave.frequency, b[1].wave.frequency, a[1].wave.phase, (float)shader->timeOffset};
    return image[1];
}

// GL1 can fold a view-dependent additive pass into the opaque base. Keep
// the stationary alpha cover in either layout. Traced lighting supplies
// the reflections and irradiance, so neither the environment nor the
// final filter lightmap belongs in the albedo.
static unsigned qr_world_environment_cover(const shader_t *shader, const unsigned *ids,
                                            QRWorldUV *uv) {
    int merged = shader->multitextureEnv == GL_ADD;
    if (shader->numUnfoggedPasses != 4 - merged || (!merged && shader->multitextureEnv) ||
        shader->defaultShader || shader->polygonOffset || shader->numDeforms || shader->qr_surface_light ||
        !qr_world_uv_value(shader->clampTime) || !qr_world_uv_value(shader->timeOffset)) return 0;
    const unsigned states[] = {GLS_DEPTHMASK_TRUE, GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE,
                               GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA,
                               GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO};
    for (int pass = 0; pass < shader->numUnfoggedPasses; ++pass) {
        const shaderStage_t *stage = shader->stages[pass];
        const textureBundle_t *extra = stage->bundle + 1;
        int layer = pass ? pass + merged : 0;
        // The last lightmap may retain destination color where alpha is low.
        // Neither lighting blend changes which stationary cover supplies albedo.
        int alpha_filter = layer == 3 &&
            stage->stateBits == (GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ONE_MINUS_DST_ALPHA);
        if (!stage->active || stage->isDetail || (stage->stateBits != states[layer] && !alpha_filter) ||
            (stage->rgbGen != CGEN_IDENTITY && stage->rgbGen != CGEN_IDENTITY_LIGHTING) ||
            (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP)) return 0;
        if (merged && !pass) {
            if (stage->rgbGen != CGEN_IDENTITY) return 0;
            continue;
        }
        if (extra->isVideoMap || extra->isLightmap || extra->numImageAnimations || extra->numTexMods) return 0;
        for (size_t j = 0; j < sizeof(extra->image) / sizeof(extra->image[0]); ++j)
            if (extra->image[j]) return 0;
    }
    const textureBundle_t *base = shader->stages[0]->bundle;
    const textureBundle_t *layers[] = {base, merged ? base + 1 : shader->stages[1]->bundle,
                                       shader->stages[2 - merged]->bundle, shader->stages[3 - merged]->bundle};
    const int coords[] = {TCGEN_TEXTURE, TCGEN_ENVIRONMENT_MAPPED, TCGEN_TEXTURE, TCGEN_LIGHTMAP};
    unsigned image[4];
    for (int i = 0; i < 4; ++i) {
        const textureBundle_t *bundle = layers[i];
        if ((int)bundle->tcGen != coords[i] || !!bundle->isLightmap != (i == 3) ||
            bundle->isVideoMap || bundle->numImageAnimations || (i && bundle->numTexMods)) return 0;
        for (size_t j = 1; j < sizeof(bundle->image) / sizeof(bundle->image[0]); ++j)
            if (bundle->image[j]) return 0;
        image[i] = qr_world_texture_id(bundle->image[0], ids);
        if (!image[i] || image[i] >= QR_TEXTURES) return 0;
        for (int j = 0; j < i; ++j)
            if (image[i] == image[j]) return 0;
    }

    if (base->numTexMods && !qr_world_valid_mods(base, 1)) return 0;
    const texModInfo_t *mods = base->texMods;
    // Preserve the existing UV record for supported scale-last chains.
    // Other valid transforms can still use the cover over a stationary base.
    if (base->numTexMods == 3 && mods[0].type == TMOD_SCALE && mods[1].type == TMOD_SCROLL &&
        mods[2].type == TMOD_TURBULENT && shader->clampTime == 0 &&
        !(base->image[0]->flags & IMGFLAG_CLAMPTOEDGE)) {
        // For positive integer k, k * fract(scroll / k) differs from
        // fract(scroll) only by whole tiles. Turbulence needs one shared k.
        float k = mods[0].scale[0];
        // A rounded scroll quotient accumulates phase error with time.
        // Power-of-two scaling preserves normal binary32 speeds exactly.
        if (k >= 1 && k == mods[0].scale[1] && k == floorf(k) &&
            !((unsigned)k & ((unsigned)k - 1u))) {
            *uv = (QRWorldUV){{mods[1].scroll[0] / k, mods[1].scroll[1] / k}, {k, k},
                              mods[2].wave.amplitude / k, mods[2].wave.phase,
                              mods[2].wave.frequency, (float)shader->timeOffset};
        }
    }
    return image[2];
}

// Keep the outermost stationary cover of a contiguous straight-alpha chain.
// On an unrelated or malformed pass preserve the original first-pair fallback.
static unsigned qr_world_cover(const shader_t *shader, const unsigned *texture_ids, int base_uv) {
    unsigned immediate = 0, outer = 0;
    unsigned coverage = GLS_ATEST_BITS | GLS_SRCBLEND_BITS | GLS_DSTBLEND_BITS;
    for (int i = 0; i < shader->numUnfoggedPasses; ++i) {
        if (i > 1 && (!base_uv || shader->defaultShader || shader->numDeforms)) return immediate;
        const shaderStage_t *stage = shader->stages[i];
        const textureBundle_t *bundle = stage->bundle, *extra = bundle + 1;
        unsigned id = qr_world_texture_id(bundle->image[0], texture_ids);
        if (!id || id >= QR_TEXTURES || bundle->isVideoMap || bundle->numImageAnimations ||
            extra->image[0] || extra->isVideoMap || extra->isLightmap ||
            extra->numImageAnimations || extra->numTexMods) return immediate;
        if (bundle->isLightmap) {
            unsigned blend = stage->stateBits & coverage;
            if (i == shader->numUnfoggedPasses - 1 && !bundle->numTexMods &&
                (blend == (GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO) ||
                 blend == (GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ONE_MINUS_DST_ALPHA) ||
                 blend == (GLS_SRCBLEND_ZERO | GLS_DSTBLEND_SRC_COLOR))) return outer;
            return immediate;
        }
        // Generated color or alpha requires the original stage data. Vertex
        // alpha replaced by texture alpha could hide the entire base.
        if (stage->rgbGen != CGEN_IDENTITY ||
            (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP) ||
            bundle->tcGen != TCGEN_TEXTURE) return immediate;
        if (!i) continue;
        if ((stage->stateBits & coverage) !=
            (GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA)) return immediate;
        if (bundle->numTexMods) {
            if (!qr_world_valid_mods(bundle, 0)) return immediate;
        } else {
            outer = id;
            if (i == 1) immediate = id;
        }
    }
    return outer;
}

// The producer writes white vertex tint. Retain the native draw whenever
// inverse coverage could depend on generated alpha or a second image.
static unsigned qr_world_inverse_cutout(const shader_t *shader, const unsigned *texture_ids) {
    const shaderStage_t *stage = shader->stages[0];
    if (shader->numUnfoggedPasses != 1 || shader->multitextureEnv || shader->polygonOffset ||
        shader->numDeforms || shader->defaultShader || shader->qr_surface_light ||
        !stage->active || stage->isDetail || stage->stateBits != (GLS_DEPTHMASK_TRUE | GLS_ATEST_LT_80) ||
        stage->rgbGen != CGEN_IDENTITY ||
        (stage->alphaGen != AGEN_IDENTITY && stage->alphaGen != AGEN_SKIP)) return 0;
    for (int i = 1; i < MAX_SHADER_STAGES; ++i)
        if (shader->stages[i]) return 0;
    const textureBundle_t *base = stage->bundle, *extra = base + 1;
    if (base->tcGen != TCGEN_TEXTURE || base->isLightmap || base->isVideoMap ||
        base->numTexMods || base->numImageAnimations || extra->image[0] || extra->isLightmap ||
        extra->isVideoMap || extra->numTexMods || extra->numImageAnimations) return 0;
    for (size_t i = 1; i < sizeof(base->image) / sizeof(base->image[0]); ++i)
        if (base->image[i] || extra->image[i]) return 0;
    unsigned id = qr_world_texture_id(base->image[0], texture_ids);
    return id < QR_TEXTURES ? id : 0;
}

// Return 1 for a usable approximation, 0 to omit, -1 to reject the packet.
// The first pass controls coverage. Only static geometry supplies a
// UV record and admits sky, light-only effects and covers. Actors pass NULL.
static int qr_world_material(const shader_t *shader, const unsigned *texture_ids,
                             QRWorldMaterial *material, QRWorldUV *static_uv) {
    if (static_uv) *static_uv = (QRWorldUV){0};
    shader = qr_world_shader(shader);
    if (!shader) return -1;
    if (!qr_world_finite(shader->sort)) return -1;
    if (shader->isSky) {
        if (!static_uv) return 0;
        *material = (QRWorldMaterial){0, 3u, 0.0f, 1.0f};
        return 1;
    }
    if (static_uv && (shader->sort == SS_BLEND0 || shader->sort == SS_BLEND1))
        return qr_world_light_only(shader, texture_ids, material);
    if (shader->sort != SS_OPAQUE && shader->sort != SS_SEE_THROUGH) return 0;
    int passes = shader->numUnfoggedPasses;
    if (passes < 0 || passes > MAX_SHADER_STAGES) return -1;
    if (!passes) return 0;
    if (!shader->stages[0]) return -1;
    unsigned state = shader->stages[0]->stateBits;
    unsigned mask = state & GLS_ATEST_BITS;
    unsigned blend = state & (GLS_SRCBLEND_BITS | GLS_DSTBLEND_BITS);
    if (!mask && (blend || shader->sort == SS_SEE_THROUGH)) return 0;
    if (mask == GLS_ATEST_LT_80) {
        unsigned id = qr_world_inverse_cutout(shader, texture_ids);
        if (!id) return 0;
        *material = (QRWorldMaterial){id, 0, -0.5f, 0.7f};
        return 1;
    }
    if (mask && mask != GLS_ATEST_GE_80 && mask != GLS_ATEST_GT_0) return -1;
    // GT_0 compares filtered alpha. A partly covered tap can be positive
    // but below one byte step. The ray test is inclusive and zero disables
    // it, so use the smallest positive normal float as its lower bound.
    material->cutoff = mask == GLS_ATEST_GE_80 ? 0.5f : mask ? FLT_MIN : 0.0f;
    material->roughness = 0.7f;
    material->texture = 0;
    material->flags = shader->defaultShader || shader->numDeforms || blend;

    // Prefer a base-UV image to a generated environment or detail layer.
    // An opacity mask must come from the coverage pass itself.
    int best = 0;
    const textureBundle_t *selected = NULL;
    for (int i = 0; i < passes; ++i) {
        const shaderStage_t *stage = shader->stages[i];
        if (!stage) return -1;
        for (int j = 0; j < NUM_TEXTURE_BUNDLES; ++j) {
            const textureBundle_t *bundle = &stage->bundle[j];
            if (bundle->isLightmap) continue;
            if (bundle->isVideoMap) {
                material->flags = 1;
                continue;
            }
            if (!bundle->image[0]) continue;
            if (best || bundle->numTexMods || bundle->numImageAnimations ||
                bundle->tcGen != TCGEN_TEXTURE) material->flags = 1;
            if (mask && i) continue;
            unsigned id = qr_world_texture_id(bundle->image[0], texture_ids);
            if (id >= QR_TEXTURES) return -1;
            if (!id) {
                material->flags = 1;
                continue;
            }
            int rank = bundle->tcGen == TCGEN_TEXTURE ? 2 : 1;
            if (rank > best) {
                best = rank;
                material->texture = id;
                selected = bundle;
            }
        }
    }
    if (!best) {
        if (mask) return -1;
        material->flags = 1; // Texture zero selects the neutral white atlas texel.
    }
    // The same image can occur with different coordinates in several passes.
    // A cover already identifies a static material with an optional base UV.
    int has_uv = static_uv && selected && selected->tcGen == TCGEN_TEXTURE &&
                 !selected->numImageAnimations && selected->numTexMods &&
                 qr_world_base_uv(shader, selected, static_uv);
    unsigned cover = 0;
    if (static_uv && !mask && passes > 1 && selected == shader->stages[0]->bundle) {
        if (!shader->multitextureEnv)
            cover = qr_world_cover(shader, texture_ids, !selected->numTexMods || has_uv);
        if (!cover && !has_uv) cover = qr_world_moving_cover(shader, texture_ids);
        if (!cover) cover = qr_world_environment_cover(shader, texture_ids, static_uv);
    }
    if (!cover && !has_uv && static_uv && !mask && selected == shader->stages[0]->bundle) {
        cover = qr_world_spinning_pair(shader, texture_ids, static_uv);
        if (cover) material->flags |= QR_WORLD_BASE_UV;
    }
    if (cover) material->flags |= 1u | (cover << 2);
    else if (has_uv) material->flags |= 1u | QR_WORLD_BASE_UV;
    if (shader->qr_surface_light) {
        material->flags |= 1u | (shader->qr_surface_light << 16);
        if (static_uv && selected && !mask && !cover &&
            shader->qr_surface_light <= 65535u && (qr_world_composited(shader, selected, texture_ids) ||
            qr_world_moving_glow(shader, selected, texture_ids)))
            material->flags |= QR_WORLD_COMPOSITED;
    }
    return 1;
}

// Suppress the split environment draw only if extraction kept its cover.
// The merged GL_ADD form has no independent draw to suppress.
static inline int qr_world_traced_environment(const shader_t *shader, const unsigned *ids,
                                               unsigned primary, unsigned state) {
    const shader_t *actual = qr_world_shader(shader);
    QRWorldMaterial material = {0};
    QRWorldUV uv;
    if (!actual || actual->numUnfoggedPasses != 4 || actual->multitextureEnv ||
        state != (GLS_SRCBLEND_ONE | GLS_DSTBLEND_ONE) || !primary ||
        qr_world_material(shader, ids, &material, &uv) != 1 || !(material.flags & 0x7ffcu)) return 0;
    const textureBundle_t *layer = actual->stages[1]->bundle;
    return layer->tcGen == TCGEN_ENVIRONMENT_MAPPED &&
           qr_world_texture_id(layer->image[0], ids) == primary;
}

static int qr_world_source(const shader_t *shader, const unsigned *texture_ids,
                           QRWorldMaterial *material) {
    return qr_world_material(shader, texture_ids, material, NULL);
}

// GL1 stores shader clocks in double precision. Check before narrowing even
// under fast-math, where a floating comparison alone can miss NaN.
static int qr_world_uv_value(double value) {
    uint64_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return (bits & 0x7ff0000000000000ull) != 0x7ff0000000000000ull && fabs(value) <= 4096.0;
}

// Capture complete ordered subsets of scroll -> turbulence -> scale.
// Leave the caller's zero sentinel untouched on any unsupported input.
static int qr_world_base_uv(const shader_t *shader, const textureBundle_t *base, QRWorldUV *out) {
    if (!base->texMods || base->numTexMods < 1 || base->numTexMods > 3 ||
        !qr_world_uv_value(shader->clampTime) || shader->clampTime != 0 ||
        !qr_world_uv_value(shader->timeOffset)) return 0;
    QRWorldUV uv = {.scale = {1, 1}, .offset = (float)shader->timeOffset};
    // Turbulence depends on position, so it commutes with translation.
    // Normalize complete three-step chains into the existing GPU order.
    int index[] = {0, 1, 2};
    const texModInfo_t *mods = base->texMods;
    if (base->numTexMods == 3 && mods[0].type == TMOD_TURBULENT) {
        index[0] = mods[1].type == TMOD_SCROLL ? 1 : 2;
        index[1] = 0;
        index[2] = 3 - index[0];
        if (mods[index[0]].type != TMOD_SCROLL || mods[index[2]].type != TMOD_SCALE) return 0;
    }
    int order = 0;
    for (int i = 0; i < base->numTexMods; ++i) {
        const texModInfo_t *mod = &mods[index[i]];
        if (mod->type == TMOD_SCROLL && order < 1) {
            memcpy(uv.scroll, mod->scroll, sizeof(uv.scroll));
            order = 1;
        } else if (mod->type == TMOD_TURBULENT && order < 2) {
            // GL1 turbulence ignores the waveform's base term.
            uv.amplitude = mod->wave.amplitude;
            uv.phase = mod->wave.phase;
            uv.frequency = mod->wave.frequency;
            order = 2;
        } else if (mod->type == TMOD_SCALE && order < 3) {
            memcpy(uv.scale, mod->scale, sizeof(uv.scale));
            order = 3;
        } else return 0;
    }
    if (!qr_world_uv_value(uv.scroll[0]) || !qr_world_uv_value(uv.scroll[1]) ||
        !qr_world_uv_value(uv.scale[0]) || !qr_world_uv_value(uv.scale[1]) ||
        !qr_world_uv_value(uv.amplitude) || !qr_world_uv_value(uv.phase) ||
        !qr_world_uv_value(uv.frequency)) return 0;
    if (index[0] == 2) {
        // Moving the scroll before scale changes the wrap by whole tiles.
        // Require repeat addressing and exact division on each axis.
        if (!base->image[0] || (base->image[0]->flags & IMGFLAG_CLAMPTOEDGE)) return 0;
        for (int axis = 0; axis < 2; ++axis) {
            float k = uv.scale[axis];
            if (k < 1 || k != floorf(k) || ((unsigned)k & ((unsigned)k - 1u))) return 0;
            // Fast-math can treat a subnormal input as zero during comparison.
            float minimum = FLT_MIN * k;
            uint32_t speed, threshold;
            memcpy(&speed, &uv.scroll[axis], sizeof speed);
            memcpy(&threshold, &minimum, sizeof threshold);
            speed &= 0x7fffffffu;
            if (speed && speed < threshold) return 0;
            uv.scroll[axis] /= k;
        }
    }
    // A genuine zero scale samples a fixed corner. Distinguish it from
    // the inactive record using a phase with zero turbulence amplitude.
    if (uv.scale[0] == 0 && uv.scale[1] == 0 && uv.amplitude == 0 &&
        uv.phase == 0 && uv.frequency == 0 && uv.offset == 0 &&
        uv.scroll[0] == 0 && uv.scroll[1] == 0) uv.phase = 1.0f;
    *out = uv;
    return 1;
}

// One-based links distinguish cutoffs, overlays, UVs, approximations and emission levels.
typedef struct {
    uint16_t first[QR_TEXTURES];
    uint16_t next[QR_WORLD_MATERIALS];
    unsigned actor_flags; // Replaced per submitted entity. Zero for the static lookup.
} QRWorldLookup;

static int qr_world_intern_uv(QRWorld *out, QRWorldLookup *lookup, QRWorldMaterial material,
                              QRWorldUV uv) {
    unsigned image = material.texture;
#ifdef QR_MATERIAL_USE
    if ((image & 0xe000u) == QR_WORLD_USE_V1 && (image >> 16)) image &= QR_WORLD_IMAGE_MASK;
#endif
    if (image >= QR_TEXTURES) return -1;
    uint16_t *head = &lookup->first[image];
    for (unsigned link = *head; link; link = lookup->next[link - 1]) {
        const QRWorldMaterial *saved = &out->table[link - 1];
        if (saved->texture == material.texture && saved->flags == material.flags &&
            saved->cutoff == material.cutoff &&
            !memcmp(&out->uv[link - 1], &uv, sizeof(uv)))
            return (int)link - 1;
    }
    if (out->materials >= QR_WORLD_MATERIALS) return -1;
    unsigned index = out->materials++;
    out->table[index] = material;
    out->uv[index] = uv;
    lookup->next[index] = *head;
    *head = (uint16_t)(index + 1);
    return (int)index;
}

static int qr_world_intern(QRWorld *out, QRWorldLookup *lookup, QRWorldMaterial material) {
    // Apply visibility to the key after static cover selection. The caller
    // still has the original shader flags for approximation accounting.
    material.flags |= lookup->actor_flags;
    return qr_world_intern_uv(out, lookup, material, (QRWorldUV){0});
}

static int qr_world_vertex(QRWorldVertex *vertex, unsigned material, const float *xyz,
                           const float *uv, const float *normal) {
    for (int i = 0; i < 3; ++i)
        if (!qr_world_finite(xyz[i]) || !qr_world_finite(normal[i])) return 0;
    if (!qr_world_finite(uv[0]) || !qr_world_finite(uv[1])) return 0;
    memcpy(vertex->xyz, xyz, sizeof(vertex->xyz));
    memcpy(vertex->uv, uv, sizeof(vertex->uv));
    memcpy(vertex->normal, normal, sizeof(vertex->normal));
    vertex->material = material;
    vertex->tint = 0xffffffffu; // No original baked vertex lighting.
    return 1;
}

static int qr_world_indexed(QRWorld *out, const surfaceType_t *data, unsigned material) {
    const srfSurfaceFace_t *face = NULL;
    const drawVert_t *verts = NULL;
    const int *indices;
    int points, count;
    if (*data == SF_FACE) {
        face = (const srfSurfaceFace_t *)data;
        points = face->numPoints;
        count = face->numIndices;
        if (points < 3 || points > MAX_FACE_POINTS) return 0;
        size_t offset = offsetof(srfSurfaceFace_t, points) + points * sizeof(face->points[0]);
        if ((size_t)face->ofsIndices != offset) return 0;
        indices = (const int *)((const unsigned char *)face + offset);
    } else {
        const srfTriangles_t *mesh = (const srfTriangles_t *)data;
        points = mesh->numVerts;
        count = mesh->numIndexes;
        indices = mesh->indexes;
        verts = mesh->verts;
        if (!indices || !verts || points < 3 || points > MAX_MAP_DRAW_VERTS) return 0;
    }
    if (count < 3 || count > MAX_MAP_DRAW_INDEXES || count % 3 ||
        (unsigned)count / 3 > QR_WORLD_TRIANGLES - out->triangles) return 0;
    QRWorldVertex *dst = out->vertices + 3 * out->triangles;
    const float sky_uv[2] = {0, 0};
    int sky = out->table[material].flags == 3u;
    for (int i = 0; i < count; ++i) {
        int index = indices[i];
        if (index < 0 || index >= points) return 0;
        if (face) {
            const float *point = face->points[index];
            if (!qr_world_vertex(dst + i, material, point, sky ? sky_uv : point + 3,
                                 face->plane.normal)) return 0;
        } else {
            const drawVert_t *v = &verts[index];
            if (!qr_world_vertex(dst + i, material, v->xyz, sky ? sky_uv : v->st, v->normal))
                return 0;
        }
    }
    out->triangles += (unsigned)count / 3;
    return 1;
}

// Use all stitched rows and columns. Preserve the GL1 diagonal and winding.
static int qr_world_grid(QRWorld *out, const srfGridMesh_t *grid, unsigned material) {
    int width = grid->width, height = grid->height;
    if (width < 2 || width > MAX_GRID_SIZE || height < 2 || height > MAX_GRID_SIZE)
        return 0;
    unsigned triangles = 2u * (width - 1) * (height - 1);
    if (triangles > QR_WORLD_TRIANGLES - out->triangles) return 0;
    QRWorldVertex *dst = out->vertices + 3 * out->triangles;
    const float sky_uv[2] = {0, 0};
    int sky = out->table[material].flags == 3u;
    const int offsets[] = {0, width, 1, 1, width, width + 1};
    for (int y = 0; y < height - 1; ++y) {
        for (int x = 0; x < width - 1; ++x) {
            for (int i = 0; i < 6; ++i) {
                const drawVert_t *v = &grid->verts[y * width + x + offsets[i]];
                if (!qr_world_vertex(dst++, material, v->xyz, sky ? sky_uv : v->st, v->normal))
                    return 0;
            }
        }
    }
    out->triangles += triangles;
    return 1;
}

static int qr_world_valid_model(const bmodel_t *model) {
    return model && model->firstSurface && model->numSurfaces > 0 &&
           model->numSurfaces <= MAX_MAP_DRAW_SURFS;
}

static int qr_world_geometry(surfaceType_t type) {
    return type == SF_FACE || type == SF_TRIANGLES || type == SF_GRID;
}

// Renderer thread, once per map. Borrow bmodel zero during capture. Only
// supported sky surfaces can supply a direction toward the sun in Quake axes.
// Zero both outputs on missing, invalid or conflicting directives.
static int qr_world_sun(const bmodel_t *model, float direction[3], float irradiance[3]) {
    if (!direction || !irradiance) return 0;
    memset(direction, 0, 3 * sizeof(float));
    memset(irradiance, 0, 3 * sizeof(float));
    if (!qr_world_valid_model(model)) return 0;
    float unit[3] = {0}, rgb[3] = {0};
    int found = 0;
    for (int i = 0; i < model->numSurfaces; ++i) {
        const msurface_t *surface = &model->firstSurface[i];
        if (!surface->data) return 0;
        if (!qr_world_geometry(*surface->data)) continue;
        const shader_t *shader = qr_world_shader(surface->shader);
        if (!shader || !qr_world_finite(shader->sort)) return 0;
        if (!shader->isSky) continue;
        if (shader->qr_sun_state < 0) return 0;
        const float *d = shader->qr_sun_direction, *light = shader->qr_sun_irradiance;
        float length2 = 0;
        for (int j = 0; j < 3; ++j) {
            if (!qr_world_finite(d[j]) || fabsf(d[j]) > 1.001f ||
                !qr_world_finite(light[j]) || light[j] < 0 || light[j] > 65504.0f * 255.0f)
                return 0;
            length2 += d[j] * d[j];
        }
        if (!(light[0] || light[1] || light[2])) continue;
        if (fabsf(length2 - 1.0f) > 0.001f) return 0;
        float length = sqrtf(length2);
        for (int j = 0; j < 3; ++j) {
            float value = d[j] / length;
            if (found && (fabsf(value - unit[j]) > 0.00001f || light[j] != rgb[j])) return 0;
            if (!found) {
                unit[j] = value;
                rgb[j] = light[j];
            }
        }
        found = 1;
    }
    // A fast-math float reciprocal can round the upper bound above 65504.
    for (int j = 0; j < 3; ++j) rgb[j] = fminf(rgb[j] / 255.0f, 65504.0f);
    if (!(rgb[0] || rgb[1] || rgb[2])) return 0;
    memcpy(direction, unit, sizeof(unit));
    memcpy(irradiance, rgb, sizeof(rgb));
    return 1;
}

#ifdef QR_WORLD_PORTALS
// Use a local cursor into the immutable map, independent of the current
// visibility set. The game places untargeted portal surfaces at mirrors.
// A targeted or ambiguous plane must never become a reflector.
static int qr_world_mirror(const srfSurfaceFace_t *face, char *cursor) {
    if (!cursor || face->numPoints < 3 || face->numPoints > MAX_FACE_POINTS) return 0;
    float norm = 0;
    for (int j = 0; j < 3; ++j) norm += face->plane.normal[j] * face->plane.normal[j];
    if (!qr_world_finite(norm) || fabsf(norm - 1.0f) > 0.001f) return 0;
    int found = 0;
    while (cursor) {
        const char *token = COM_Parse(&cursor);
        if (!*token) return cursor ? 0 : found;
        if (strcmp(token, "{")) return 0;
        int portal = 0, target = 0, valid = 0, seen = 0;
        float origin[3];
        for (;;) {
            token = COM_Parse(&cursor);
            if (!*token || !strcmp(token, "{")) return 0;
            if (!strcmp(token, "}")) break;
            int kind = !Q_stricmp(token, "classname") ? 1 :
                       !Q_stricmp(token, "target") ? 2 : !Q_stricmp(token, "origin") ? 3 : 0;
            if (kind && (seen & (1 << kind))) return 0;
            seen |= 1 << kind;
            token = COM_Parse(&cursor);
            if (!cursor || !strcmp(token, "}") || !strcmp(token, "{")) return 0;
            if (kind == 1) portal = !Q_stricmp(token, "misc_portal_surface");
            if (kind == 2) target = 1;
            if (kind == 3) {
                char extra;
                valid = sscanf(token, "%f %f %f %c", origin, origin+1, origin+2, &extra) == 3;
            }
        }
        if (!portal) continue;
        if (!valid) return 0;
        float distance = 0;
        for (int j = 0; j < 3; ++j)
            distance += (origin[j] - face->points[0][j]) * face->plane.normal[j];
        if (!qr_world_finite(distance)) return 0;
        if (fabsf(distance) > 64.0f) continue;
        if (target) return 0;
        found = 1;
    }
    return found;
}
#endif

// Append one contiguous brush model, including its nonvisible surfaces.
static int qr_world_append(QRWorld *out, QRWorldLookup *lookup, const bmodel_t *model,
                           const unsigned *texture_ids, int static_world) {
    if (!qr_world_valid_model(model)) return 0;
    out->surfaces += (unsigned)model->numSurfaces;
    for (int i = 0; i < model->numSurfaces; ++i) {
        const msurface_t *surface = &model->firstSurface[i];
        const surfaceType_t *data = surface->data;
        if (!data) return 0;
        if (!qr_world_geometry(*data)) {
            ++out->omitted;
            continue;
        }
        QRWorldMaterial material;
        QRWorldUV uv;
        int result = qr_world_material(surface->shader, texture_ids, &material,
                                       static_world ? &uv : NULL);
        if (result < 0) return 0;
#ifdef QR_WORLD_PORTALS
        const shader_t *shader = qr_world_shader(surface->shader);
        if (!result && static_world && *data == SF_FACE && shader->sort == SS_PORTAL &&
            !shader->defaultShader && !shader->numDeforms &&
            qr_world_mirror((const srfSurfaceFace_t *)data, QR_WORLD_PORTALS)) {
            material = (QRWorldMaterial){0, QR_WORLD_MIRROR, 0.0f, 0.0f};
            result = 1;
        }
#endif
        if (!result) {
            ++out->omitted;
            continue;
        }
#ifdef QR_MATERIAL_USE
        if (static_world && !material.flags && material.cutoff == 0.0f) {
            unsigned use = qr_world_use(qr_world_shader(surface->shader), texture_ids, material.texture);
            if (use) material.texture |= QR_WORLD_USE_V1 | (use << 16);
        }
#endif
        int index = static_world
            ? qr_world_intern_uv(out, lookup, material, uv)
            : qr_world_intern(out, lookup, material);
        if (index < 0) return 0;
        if (*data == SF_GRID) {
            if (!qr_world_grid(out, (const srfGridMesh_t *)data, (unsigned)index)) return 0;
        } else if (!qr_world_indexed(out, data, (unsigned)index)) {
            return 0;
        }
        if (material.flags & 1u) ++out->approximate;
    }
    return 1;
}

static int qr_world_brush(QRWorld *out, QRWorldLookup *lookup, const bmodel_t *model,
                          const unsigned *texture_ids) {
    return qr_world_append(out, lookup, model, texture_ids, 0);
}

// Renderer thread, once per generation after registration. Borrow the loaded
// bmodel zero and 65536-entry image map for this call only. The caller owns a
// fresh writing slot and publishes only on success (1). Discard all partial
// output on failure (0). No protocol state, generation or engine writes here.
static int qr_extract_world(QRWorld *out, const bmodel_t *model, const unsigned *texture_ids) {
    if (!out || !texture_ids || out->surfaces || out->omitted || out->approximate ||
        out->materials || out->triangles) return 0;
    QRWorldLookup lookup = {0};
    return qr_world_append(out, &lookup, model, texture_ids, 1) && out->triangles != 0;
}
