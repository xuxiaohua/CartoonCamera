#include <metal_stdlib>
using namespace metal;

// 与 Swift 侧 AvatarParams 结构体严格对齐（40 字节）
struct AvatarParams {
    float2 center;      // 头部椭圆中心（像素坐标，y 向下）
    float2 axes;        // 头部椭圆半轴（像素）
    float  roll;        // 头部旋转角（弧度，Vision roll）
    float  avatarIndex; // 该人当前头像序号（0~23）
    float2 pad0;
    float2 pad1;
};

// 头像替换内核（多人版）：
// 最多 8 个头部椭圆，各自贴不同的 Q 版头像（羽化边缘、跟随头部旋转、over 逐层合成）
// 未检测到人脸 → 整帧保持原样
kernel void avatarKernel(
    texture2d<float, access::read>   input  [[texture(0)]],
    texture2d<float, access::sample> mask   [[texture(1)]],
    texture2d<float, access::sample> avatar [[texture(2)]],
    texture2d<float, access::write>  output [[texture(3)]],
    sampler s [[sampler(0)]],
    constant AvatarParams *heads [[buffer(0)]],
    constant int &headCount [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint2 outSize = uint2(output.get_width(), output.get_height());
    if (gid.x >= outSize.x || gid.y >= outSize.y) return;

    float3 color = input.read(gid).rgb;
    if (headCount <= 0) {
        output.write(float4(color, 1.0), gid);
        return;
    }

    float2 pos = float2(gid) + 0.5;

    // 人像蒙版：修剪椭圆超出人体轮廓的部分（如侧脸时头部后方）
    float2 uv = pos / float2(outSize);
    float m = mask.get_width() > 0 ? mask.sample(s, uv).r : 1.0;
    float person = smoothstep(0.06, 0.22, m);

    for (int i = 0; i < headCount; ++i) {
        AvatarParams p = heads[i];
        if (p.axes.x <= 1.0 || p.axes.y <= 1.0) continue;

        float2 d = pos - p.center;
        float r2 = dot(d, d);
        // 粗剔除：离椭圆外接圆太远直接跳过
        float maxR = max(p.axes.x, p.axes.y) * 1.15;
        if (r2 > maxR * maxR) continue;

        // 跟随头部旋转（Vision roll 为视觉逆时针，此处采样取正角）
        float c = cos(p.roll), sn = sin(p.roll);
        float2 q = float2(c * d.x - sn * d.y, sn * d.x + c * d.y);
        float2 n = q / p.axes;
        float r = length(n);

        // 椭圆羽化边缘
        float shape = 1.0 - smoothstep(0.86, 1.0, r);
        if (shape <= 0.0) continue;

        // 核心区域（脸）始终替换；外圈由蒙版修剪
        float core = 1.0 - smoothstep(0.55, 0.85, r);
        float alpha = shape * max(core, person);
        if (alpha <= 0.003) continue;

        // 头像图集 4 列 x 6 行（24 个头像）；椭圆归一化坐标 n∈[-1,1] 映射到图集单元
        int idx = int(p.avatarIndex) % 24;
        int col = idx % 4, row = idx / 4;
        float2 cellOrigin = float2(float(col) * 0.25, float(row) / 6.0);
        float2 aUV = cellOrigin + float2((n.x + 1.0) * 0.5,
                                         (n.y + 1.0) * 0.5) * float2(0.25, 1.0 / 6.0);
        float4 av = avatar.sample(s, aUV);

        // 头像纹理为预乘 alpha，标准 over 逐层合成
        float a = av.a * alpha;
        color = color * (1.0 - a) + av.rgb;
    }

    output.write(float4(color, 1.0), gid);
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
