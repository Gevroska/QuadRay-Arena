// SPDX-License-Identifier: GPL-2.0-or-later
// GPL-2.0-or-later local experiment. Changed 2026-12-26.
#pragma once
#define QR_TRI 12288
typedef struct {
    float eye[3],forward[3],left[3],up[3],tanX,tanY;
    int count,overflow;
    float xyz[QR_TRI*3][3];
} QRScene;
extern QRScene qr_scene;
extern int qr_in_scene,qr_ready;
extern unsigned char qr_pre[960*540*4];
extern float qr_depth[960*540];
