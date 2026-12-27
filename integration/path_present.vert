#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
layout(location=0) out vec2 uv;

void main() {
    // One oversized triangle. Vulkan's positive-height viewport maps
    // (-1, -1) to the top left, matching the compute image origin.
    uv = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    gl_Position = vec4(uv * 2.0 - 1.0, 0.0, 1.0);
}
