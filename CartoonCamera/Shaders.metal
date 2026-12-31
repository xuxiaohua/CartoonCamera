#include <metal_stdlib>
using namespace metal;

// 亮度
static inline float lum(float3 c) {
    return dot(c, float3(0.299, 0.587, 0.114));
}

// 卡通化内核：
// 人像区域（蒙版）做色阶量化 + Sobel 描边，背景保持原样
kernel void cartoonKernel(
    texture2d<float, access::read>   input   [[texture(0)]],
    texture2d<float, access::sample> mask    [[texture(1)]],
    texture2d<float, access::write>  output  [[texture(2)]],
    sampler                          maskSampler [[sampler(0)]],
    constant float4 &headRect [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint2 outSize = uint2(output.get_width(), output.get_height());
    if (gid.x >= outSize.x || gid.y >= outSize.y) return;

    int w = int(input.get_width());
    int h = int(input.get_height());
    int x = int(gid.x), y = int(gid.y);

    // 越界保护（输入与输出同尺寸，正常不会触发）
    x = min(max(x, 0), w - 1);
    y = min(max(y, 0), h - 1);
    int cl = max(x - 1, 0), cr = min(x + 1, w - 1);
    int cu = max(y - 1, 0), cd = min(y + 1, h - 1);

    // 原始颜色（中心）
    float3 center = input.read(uint2(x, y)).rgb;

    // ---- 人像蒙版（小分辨率，双线性放大到当前像素）----
    float2 uv = (float2(gid) + 0.5) / float2(outSize);
    float m = 0.0;
    if (mask.get_width() > 0) {
        m = mask.sample(maskSampler, uv).r;
    }
    // 仅头部区域卡通化：人脸框(xMin,yMin,xMax,yMax，归一化，原点左下)
    float px = uv.x, py = 1.0 - uv.y;
    float inHead = smoothstep(headRect.x - 0.02, headRect.x + 0.02, px)
                 * (1.0 - smoothstep(headRect.z - 0.02, headRect.z + 0.02, px))
                 * smoothstep(headRect.y - 0.02, headRect.y + 0.02, py)
                 * (1.0 - smoothstep(headRect.w - 0.02, headRect.w + 0.02, py));
    // 检测到脸：整个头部区域都卡通化（阈值放低，头发侧脸也不漏）
    // 没检测到脸：回退为全身人像卡通
    float person;
    if (headRect.z > headRect.x + 0.01) {
        person = smoothstep(0.10, 0.35, m) * inHead;
    } else {
        person = smoothstep(0.30, 0.70, m);
    }

    // ---- 3x3 邻域（同时用于平滑与 Sobel，不增加采样开销）----
    float3 tl = input.read(uint2(cl, cu)).rgb;
    float3 t  = input.read(uint2(x,  cu)).rgb;
    float3 tr = input.read(uint2(cr, cu)).rgb;
    float3 l  = input.read(uint2(cl, y )).rgb;
    float3 r  = input.read(uint2(cr, y )).rgb;
    float3 bl = input.read(uint2(cl, cd)).rgb;
    float3 b  = input.read(uint2(x,  cd)).rgb;
    float3 br = input.read(uint2(cr, cd)).rgb;

    // ---- Sobel 边缘强度 ----
    float gx = (lum(tr) + 2.0 * lum(r) + lum(br))
             - (lum(tl) + 2.0 * lum(l) + lum(bl));
    float gy = (lum(bl) + 2.0 * lum(b) + lum(br))
             - (lum(tl) + 2.0 * lum(t) + lum(tr));
    float edge = length(float2(gx, gy));

    // ---- 卡通效果：邻域平滑 → 色阶量化 → 提饱和 ----
    float3 avg = (tl + t + tr + l + center + r + bl + b + br) / 9.0;
    const float levels = 8.0;
    float3 quant = floor(avg * levels + 0.5) / levels;
    float gray = dot(quant, float3(0.299, 0.587, 0.114));
    quant = clamp(gray + (quant - gray) * 1.3, 0.0, 1.0);
    // 阴影略提亮、高光略压暗，接近赛璐璐观感
    quant = mix(quant, quant * 0.92 + 0.06, smoothstep(0.0, 0.4, 1.0 - gray));

    // 细描边（深蓝黑，阈值略高让线条更纤细）
    float3 cartoon = (edge > 0.42) ? float3(0.10, 0.09, 0.16) : quant;

    // 只有蒙版内（人像）用卡通色，背景原样输出
    output.write(float4(mix(center, cartoon, person), 1.0), gid);
}

// 预览拷贝内核：把处理后的帧按"等比铺满"方式画到屏幕 drawable
kernel void coverCopyKernel(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::write>  dst [[texture(1)]],
    sampler s [[sampler(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint2 dstSize = uint2(dst.get_width(), dst.get_height());
    if (gid.x >= dstSize.x || gid.y >= dstSize.y) return;

    float2 uv = (float2(gid) + 0.5) / float2(dstSize);
    float2 srcSize = float2(src.get_width(), src.get_height());

    float srcAspect = srcSize.x / srcSize.y;
    float dstAspect = float(dstSize.x) / float(dstSize.y);

    if (srcAspect > dstAspect) {
        float scale = dstAspect / srcAspect;   // 源更宽：横向裁切
        uv.x = (uv.x - 0.5) * scale + 0.5;
    } else {
        float scale = srcAspect / dstAspect;   // 源更高：纵向裁切
        uv.y = (uv.y - 0.5) * scale + 0.5;
    }

    dst.write(float4(src.sample(s, uv).rgb, 1.0), gid);
}
