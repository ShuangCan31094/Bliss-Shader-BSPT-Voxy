========================================================================
 Bliss-Shader-BSPT [Voxy支持版] — Voxy 远景 (LOD) 适配说明
========================================================================

本包在官方 Bliss-Shader-BSPT-main 的基础上加入 Voxy 支持。
适配参照 Voxy 官方 Wiki（github.com/Null-MC/voxy/wiki 主页与 Voxy.json 规范页），
所有 voxy.json 字段、取值与 patch 约定均按规范实现。

------------------------------------------------------------------------
一、适配原理（为什么改这几个文件）
------------------------------------------------------------------------

这个光影包自带一整套 Distant Horizons (DH) 支持：`dh*` 前缀的纹理/矩阵/参数
散布在 composite、deferred、final 等约 20 个文件里，负责「LOD 深度如何参与
延迟管线、LOD 雾、LOD 水面 SSR」等全部逻辑。

适配核心思路：让 Voxy 复用这条现成的 DH 管线——

  1) lib/settings.glsl 顶部新增一块 `#ifdef VOXY` 宏映射：
       dhDepthTex0 / dhDepthTex -> vxDepthTexTrans（含半透明的 LOD 深度）
       dhDepthTex1              -> vxDepthTexOpaque（仅不透明的 LOD 深度）
       dhProjection             -> vxProj
       dhProjectionInverse      -> vxProjInv
       dhPreviousProjection     -> vxProjPrev
       dhNearPlane              -> dhVoxyNearPlane   （值见 shaders.properties）
       dhFarPlane               -> dhVoxyFarPlane
       dhRenderDistance         -> dhVoxyRenderDistance
     同时强制 `#define DISTANT_HORIZONS`。这样整条主管线（深度互换 swappedDepth、
     边界雾、SSAO、云、TAA 速度矢量、final 阶段）在装 Voxy 时自动接管 LOD，
     原有的 0 个 pass 文件都不用改。

  2) shaders.properties 新增 `#ifdef VOXY` 的自定义 uniform：
       dhVoxyNearPlane / dhVoxyFarPlane 直接从 Voxy 自己的投影矩阵 vxProj
       反解（透视投影恒等式 n=P[3][2]/(P[2][2]-1), f=P[3][2]/(P[2][2]+1)），
       退化时回退 16.0 / 48000.0；dhVoxyRenderDistance = vxRenderDistance*16。
       这样 LOD 雾、SSR 偏差、深度线性化与 LOD 深度缓冲保持同一基准。
     同时把 DH 程序的启用条件改为 `&& !defined VOXY`：装了 Voxy 后由 Voxy
     负责远景，DH 自己的 dh_terrain/dh_water 程序不再启用（两 mod 同时安装
     时不会互相打架）。

  3) 每个维度目录新增三个 Voxy 专属文件（详见第二节）。

------------------------------------------------------------------------
二、新增文件（每个维度目录一套，共 5 套）
------------------------------------------------------------------------

  world0 / world0_Aether / world0_Twilight_Forest / world-1 / world1 下：

  voxy.json                Voxy 程序描述文件，关键字段：
    - "opaqueDrawBuffers":   [1,7,8]     —— LOD 不透明地形写哪些 colortex
    - "translucentDrawBuffers":[16,7,11,14] —— LOD 水/半透明写哪些 colortex
      （前向颜色写进 Voxy 专属的干净缓冲 colortex16，由 composite3 移植回
      colortex2，见 voxy_translucent.glsl 说明——直接写 colortex2 会与
      延迟管线冲突，把远景水打成死白）
    - "blending": 半透明附件按 Eclipse 参考配置：默认 SRC_ALPHA,
      ONE_MINUS_SRC_ALPHA, ONE_MINUS_DST_ALPHA, ONE；colortex11（索引 2）
      覆盖写（off）
    - "excludeLodsFromVanillaDepth": true —— LOD 不写原版深度，防止实体/
      粒子被错误遮挡判定
    - "taaOffset": 与主相机完全一致的 TAA 抖动序列（lib/TAA_jitter.glsl 的
      offsets[framemod8]，RESPONSIVE_TAA 时切换 4 帧序列、关 TAA 时退化为 0），
      否则远景 TAA 收敛会与近景错位
    - "uniforms"/"samplers": patch 用到的全部 uniform 与采样器清单。
      按 Wiki 规范，这些声明由 Voxy 自动注入，patch 内不允许自己声明。

  voxy_opaque.glsl         LOD 不透明地形 patch（逐字移植自包内 DH_solid）：
    - G-buffer 契约与 DH 完全一致：colortex1 = encodeVec2 打包的反照率+世界
      空间法线+光照图+0.65 LOD 材质掩码；colortex7.a=0；colortex8 = 自发光/SSS
    - 世界空间法线由 Voxy 的 face id 解码（quads.frag 已做背面翻转）
    - 保留 DH 的 DH_NOISE_TEXTURE 远景抖动去色带
    - 自发光沿用 DH_solid.vsh 的光照图启发式 (lightMap.x >= 0.95)
    - SSS：树叶 (block.56) → colortex8.b=1.0、雪 (block.81) → 0.5，数值与
      DH_solid.vsh (DH_BLOCK_LEAVES / DH_BLOCK_SNOW) 一致；由「Voxy 设置 →
      LOD 区块次表面散射」开关控制（缺 DH 材质 ID，改用 Iris 方块 ID）

  voxy_translucent.glsl    LOD 水/半透明 patch（移植自 DH_translucent，并按
                           近景 all_translucent.fsh 的契约补全 G-buffer，
                           架构参照 Eclipse 的 Voxy 实装）：
    - colortex16 = 前向水面颜色（fresnel 编码进 alpha）。patch 跑在所有
      Iris 阶段之前，直接写 colortex2 会和延迟管线冲突（发白），所以先落
      到 Voxy 专属的干净缓冲，再由 composite3 在 LOD 像素 (depthtex0>=1.0)
      移植回 colortex2——composite3 的 blendForwardRendering / 折射 / 雾
      链路照常消费，近景像素原样透传不受影响
    - colortex7  = vec4(Albedo, 材质掩码)，1.0=水 / 0.7=玻璃等
    - colortex11 = 切线空间水波法线 + 玻璃染色（composite3 折射效果必需，
      缺了它远景水会和近景颜色对不上）
    - colortex14 = 光照图（composite1 的延迟高光必需）
    - 水面波形用 getWaveNormal 按绝对世界坐标采样，与近景同一套水波
    - 水的识别：block.properties 的 block.8 (mc_Entity.x == 8)，即 Voxy 的
      customId；缺失映射时回退「生物群系染色」判据（原版半透明方块里只有水带 tint）
    - 天空反射：colortex4 天空图用 Voxy/主相机两组逆矩阵 × 两个天空块共
      4 组采样取最亮，并叠加一层程序化天空渐变保底——patch 跑在所有 Iris
      阶段之前，colortex4 可能是上一帧内容，保底保证远景水永远有随视角
      变化的反射，不会发黑
    - SSR：按 Eclipse 方案真做屏幕空间反射——rayTrace 对 depthtex0（原版
      遮挡，>=1.0 即无原版几何）步进、对 vxDepthTexOpaque（LOD 不透明深度）
      命中判定，命中后用 gbuffer 矩阵 + vxProjPrev 重投影取上一帧 colortex5
      历史色；由「Voxy 设置 → LOD 区块屏幕空间反射」开关控制，
      TAA_UPSCALING（渲染缩放）下自动退回天空反射
    - 太阳高光保留包内自己的 GGX（WATER_SUN_SPECULAR）

------------------------------------------------------------------------
三、被修改的原有文件
------------------------------------------------------------------------

  shaders/lib/settings.glsl      新增 VOXY 宏映射块 + VOXY_PROGRAM 模式块 +
                                 「VOXY SETTINGS」选项区（VOXY_AMBIENT_OCCLUSION /
                                 VOXY_SSS / VOXY_REFLECTIONS，默认全开）；装
                                 Voxy 时把这三个选项重映射到 DH_AMBIENT_OCCLUSION /
                                 DH_SUBSURFACE_SCATTERING / DH_SCREENSPACE_
                                 REFLECTIONS 三个既有门控——AO/SSO、SSS、SSR
                                 的消费端代码（composite1、composite 侧、patch）
                                 一行不用改
  shaders/lib/projections.glsl   uniform 声明与 gl_ProjectionMatrix 函数加
                                 #ifndef VOXY_PROGRAM 守卫（Voxy patch 是
                                 #version 460 core，不允许重复声明 uniform、
                                 没有 compatibility 内建）
  shaders/lib/Shadow_Params.glsl far / dhRenderDistance 声明加同上守卫
  shaders/lib/scene_controller.glsl  Morning/Noon/Evening/Night 声明加守卫
  shaders/shaders.properties     DH 程序启用条件加 !defined VOXY；
                                 新增 dhVoxy* 自定义 uniform 求值；
                                 Mod_support 屏新增 [VOXY_SETTINGS] 子屏
  shaders/lang/en_us.lang        新增「Voxy Settings」屏与三个选项的名称
  shaders/lang/zh_cn.lang        同上（中文）
  dimensions/composite3.fsh      Voxy 移植桥（v2.00 起从 deferred1 挪到这里）：
                                 LOD 像素 (depthtex0>=1.0) 把 colortex16 移植
                                 进 colortex2，原版像素（水/手/手持物）透传；
                                 deferred1 恢复上游原样（RENDERTARGETS 4,12）
  dimensions/composite5.fsh      新增 colortex16 声明（RGBA16F，每帧 clear）

  不装 Voxy 时所有改动均为空操作，原包行为完全不变；装 DH 不装 Voxy 时
  走原 DH 路径；两 mod 同时装时 Voxy 优先、DH 程序自动关闭。

------------------------------------------------------------------------
四、Voxy 设置（Mod 设置 → Mod support → Voxy Settings）
------------------------------------------------------------------------

  - LOD 区块环境光遮蔽 (VOXY_AMBIENT_OCCLUSION)：LOD 地形的 SSAO，走包内
    composite1 既有 DH AO 链路
  - LOD 区块次表面散射 (VOXY_SSS)：远景树叶（全强度）与雪（半强度）的
    透光效果，走 colortex8.b 既有链路
  - LOD 区块屏幕空间反射 (VOXY_REFLECTIONS)：远景水的 SSR（命中 LOD 不透明
    深度 + 原版深度历史重投影）；关闭时远景水保留天空反射 + 太阳高光

------------------------------------------------------------------------
五、已知取舍（与 DH 路径的差异）
------------------------------------------------------------------------

  1. Voxy patch 禁止 discard 与导数（dFdx/dFdy），因此 DH 的
     DH_OVERDRAW_PREVENTION（近距过绘削减）在 LOD 上不生效；Voxy 自己会
     裁剪 vanilla 视距内的 LOD，一般无可见影响。
  2. DH 材质 ID（AEROCHROME 染色、发光方块材质）Voxy 不提供：自发光退化为
     光照图启发式，AEROCHROME 模式对远景树叶不生效；树叶/雪 SSS 改用 Iris
     方块 ID 实现（见 voxy_opaque.glsl）。
  3. LOD 水面的 SSR 读上一帧 colortex5 历史色：镜头高速平移时反射可能有一帧
     的拖影/滞后，与近景 SSR 行为一致；TAA_UPSCALING 开启时 LOD SSR 自动关闭。
  4. patch 读 colortex4 天空/光照数据是上一帧的值（渲染顺序决定），天空
     变化慢，通常不可感知；第一帧可能有一次极短的暗反射。
  5. TAA_UPSCALING（渲染缩放）开启时主缓冲为 0.75 分辨率，而 Voxy LOD 始终
     全分辨率，屏幕空间后处理在 LOD 边缘可能有细微错位。默认该选项是关的。
  6. 同屏同时装 DH + Voxy：Voxy 接管，DH 的 dh_terrain/dh_water/dhShadow
     程序自动禁用，不会双份渲染。

------------------------------------------------------------------------
六、安装与验证
------------------------------------------------------------------------

  1. 需要 Iris 1.7+ 与 Voxy（0.2.x+），Voxy 设置里把 LOD 渲染距离拉高。
  2. 与原包一样放进 shaderpacks/ 即可；「光影包设置」里所有原选项照常可用。
  3. 本适配经过静态自检（json 结构、drawBuffers 与 patch 输出对齐、禁用
     特性扫描、dh* 改名映射覆盖、未声明标识符排查），但未实机编译验证。
     若加载后远景异常，请把 Iris 日志中 Voxy 相关报错反馈给适配者。

------------------------------------------------------------------------
七、v1.98 变更（LOD 水面与近景水面的最终一致性修正）
------------------------------------------------------------------------

对照近景半透明管线 lib/specular.glsl 的逐行行为，修正 LOD 水面反射合成中
最后两处与近景不一致的地方（改动文件：五个维度的 voxy_translucent.glsl）：

  1) SSR 未命中时的天空回退不再乘光照图遮罩。近景的 screenSpaceReflections
     在未命中时把 backgroundReflectMask 强制为 1.0（裸天空），此前 LOD 水面
     在阴影/树荫下比相邻近景水面更暗，这是远近水面色差的最后来源。
     SSR 命中时行为不变（TAA 历史色整体替换背景）。
  2) 太阳高光项与近景一致：乘 SUN_SPECULAR_MULT、且不再乘光照图遮罩
     （近景的 lightSourceReflection 本来就不受 skylight 衰减）。
  3) SSR 关闭（VOXY_REFLECTIONS=off 或 TAA_UPSCALING）时保留光照图遮罩的
     背景反射，与近景 SSR 关闭时的行为一致。

  修改文件：shaders/{world-1,world0,world0_Aether,world0_Twilight_Forest,
  world1}/voxy_translucent.glsl（五份保持逐字节一致）。

实机验证建议（对照「LOD 水面 vs 视距内水面」）：
  a. 开阔湖面/海面，把相机架在 LOD 边界正上方，让近景水与远景水同框：
     白天看颜色与天空倒影是否无缝；黄昏/夜晚看太阳/月亮高光带是否连续。
  b. 站在岸边看向远处：近景水应有折射（能看到水底扭曲），LOD 水面按包内
     composite3 同一折射链路处理，远处偏平属正常（LOD 没有水下方块几何）。
  c. 阴影/树荫下的水面：近景与 LOD 的亮度现在应一致（v1.98 修正点）。
  d. 把「Voxy Settings → LOD 区块屏幕空间反射」关掉再开，对比是否只有
     SSR（景物倒影）消失，天空反射与太阳高光保留。
  e. 若 LOD 水面整体异常（死白/消失/无高光），先看 Iris 日志里 Voxy
     patch 的编译报错，再反馈。

2026-11-25 适配自 Bliss-Shader-BSPT-main (v1.9)；2026-11-26 修订至 v2.02

------------------------------------------------------------------------
八、v1.99 变更（修复 LOD 水面 SSR 误命中导致的大面积死暗）
------------------------------------------------------------------------

症状：远景 LOD 水面几乎整片呈死暗蓝色（像被一大块阴影盖住），只有左下角
近景原版水面正常——实际是 LOD 水的屏幕空间反射（SSR）在开阔水面上几乎
每条掠射光线都误判"命中"，反射取到错误的 TAA 历史色。

根因（改动文件：五个维度的 voxy_translucent.glsl 的 lodRayTrace）：

  1) 旧的命中判定在窗口深度空间里比对 vxDepthTexOpaque 的原始深度
     （minZ = spos.z - 0.00025/lod_ld(spos.z) 偏置窗口）。透视投影的窗口
     深度在 16..48000 的距离区间上严重非线性：128 块距离处偏置窗口就有
     全区间的 ~9%，而 20km 外的 LOD 海底与清屏值全都挤在窗口深度 ~1.0，
     与掠射光线的深度前沿无法区分 → 几乎必误命中。
  2) 改为视图空间交叉判定（v8 已验证方案）：用 vxProjInv 把当前光线采样点
     与深度样本都反投影成视图空间 z，命中条件 = 表面落在 [上一采样点,
     当前采样点] 之间——与步长无关、掠射角不漏，且与深度缓冲的正/反向
     Z 编码无关。
  3) 命中前增加 sp ∈ (0,1) 严格区间守卫，排除 vxDepthTexOpaque 的清屏值
     （旧代码里光线深度前沿越过 1.0 后，清屏值 1.0 会被当成"命中"）。

  删除了不再使用的 lod_ld()。命中后的重投影、天空回退、太阳高光逻辑
  均未改动。修改文件：shaders/{world-1,world0,world0_Aether,
  world0_Twilight_Forest,world1}/voxy_translucent.glsl（五份逐字节一致）。

实机验证建议：
  a. 开阔海面看向地平线：远景水应恢复天空反射的亮度，与近景水衔接自然，
     不再整片死暗；左下角近景水面与此前一致。
  b. 水面倒影仍应能看到近处岛屿/地形（真命中不受影响）。
  c. 若反射整片消失（只剩天空反射与太阳高光），说明交叉判定过严，把
     voxy_translucent.glsl 里 FORWARD_SSR_QUALITY 调高（步长更细）或
     反馈日志。

------------------------------------------------------------------------
九、v2.00 变更（修复 LOD 水面只在屏幕左下角生效的根因）
------------------------------------------------------------------------

症状（v1.99 及之前一直存在）：正常的 LOD 水面（波纹、反射、光照齐全）只
出现在屏幕左下角一块矩形里，其余水面上是"没有水面"的水底原色；矩形位置
随窗口大小变化（两次截图 x 比例恒为 534/窗口宽，y 随窗口高变）。

根因：v1.98 把 colortex16 -> colortex2 的移植放在 deferred1 里，而
deferred1.vsh 按上游设计把整个 pass 压缩渲染到
  max(0.25, vec2(18+258*2, 258) * texelSize)
的角视口内——这是为 colortex4 的 534x258 图集区域准备的，移植被一并圈了
进去，全屏其余像素的 colortex2 保持清零，LOD 水色从未送达。

修复（不碰 deferred1 的上游图集逻辑，零副作用）：
  1) 移植整体挪到 composite3.fsh（该 pass 天然全屏运行）：LOD 像素
     (depthtex0 >= 1.0) 读 colortex16，其余像素透传 colortex2。手/手持
     方块/原版水的 depthtex0 恒 < 1.0，自动走透传分支，不受移植影响。
  2) deferred1.fsh 恢复上游原样（RENDERTARGETS 4,12，无 VOXY 分支）。
  3) v1.99 的 SSR 视图空间交叉判定保留不变（移植修复后它才真正生效）。

修改文件：shaders/dimensions/composite3.fsh、shaders/dimensions/deferred1.fsh。

实机验证：任意方向看向远景海面，整屏水色/波纹/反射应一致，不再有左下角
矩形分界；手持物与手显示正常。

------------------------------------------------------------------------
十、v2.02 变更（撤销 v2.01 日/月盘面方案；说明「光影自带水面渲染覆盖 LOD」的现状）
------------------------------------------------------------------------

按需求调整，撤销 v2.01：水面不再叠加显式日/月盘面图像，水体配置里不再
出现「日月盘面倒影 / 盘面反射强度」两个选项。代码完全回到 v2.00 状态，
唯一差异是本 README。

同时回答一个常见问题：能不能「直接把光影自带的水面渲染全部覆盖到 LOD
区域」？——v2.00 起的架构本来就是这件事。说明如下：

  1) 光影的原版水面渲染程序（all_translucent 等 gbuffer 程序）只能画
     原版方块几何；LOD 区域在原版渲染管线里没有几何，所以「覆盖」唯一
     的实现方式就是 Voxy patch。而本适配的 voxy_translucent.glsl 正是
     逐行移植自光影近景水面的同一套代码（同一 lib/ 库、同一 composite
     链路：折射、雾、TAA、SSR 全部复用），渲染逻辑与近景水一致。
  2) 天空/云的倒影：deferred 会把体渲染云画进 colortex4 的「天空+云」
     图集，LOD 水的背景反射 skyCloudsFromTex 采的正是这个区域，与近景
     水完全同源——云层反射本来就存在，不缺。
  3) 唯一与近景不同的客观限制：colortex4 天空图集里只有大气散射，没有
     日/月盘本体（盘面由原版天空几何绘制，反射管线"看不见"它），所以
     水面光源倒影由包内 GGX 高光（WATER_SUN_SPECULAR）承担，近景与 LOD
     用的也是同一份高光代码。v2.01 曾试图叠加程序化盘面，现已按要求
     撤销；若要更强的光源反射，可在光影设置里调高「太阳高光倍率」类
     选项（包内既有 WATER_SUN_SPECULAR 相关设置）。

撤销涉及的文件（全部恢复 v2.00 原文）：lib/settings.glsl（删除
WATER_SUN_DISC_REFLECTION / SUN_DISC_INTENSITY）、lib/specular.glsl
（删除近景盘面代码块）、lang/{en_us,zh_cn}.lang（删除两条选项文案）、
五个维度的 voxy_translucent.glsl（删除 LOD 盘面代码块）。

------------------------------------------------------------------------
十一、v2.06 变更（LOD 水面反射参数与近景逐行对齐）
------------------------------------------------------------------------

按"LOD 水面反射必须与原光影参数一致"的要求，把五个维度的
voxy_translucent.glsl 中仍使用 DH 简化版/近似版的反射项替换为
lib/specular.glsl 近景水路径的逐行移植：

  1) Fresnel：改用 shlickFresnelRoughness(roughness=0)，再由 F0 求
     reflectanceForAlpha。旧的 pow(1+NdotV,5) 在掠射角会到 1.0，而近景
     水面粗糙度 0 时上限约 0.954；现在远近水面边缘亮度一致。
  2) 镜面反射高光（GGX）：改用与 lib/specular.glsl 完全相同的
     D / F / k2 公式（r2 = max(r*r, 0.0001)）；旧的 DH 版 GGX 的 D
     分母不同，太阳/月亮高光带形状与近景不一致。
  3) 水面阳光反射：光源方向不再用"夜晚翻转太阳方向"近似，改为与
     all_translucent.vsh 完全一致：按 sunElevation 判定白天太阳/夜晚月亮，
     月亮方向按 dot(-moon, sun) 规则修正；高光仍乘 SUN_SPECULAR_MULT、
     且不受 skylight 衰减。
  4) 天空背景反射的 lightmap 遮罩严格使用 parameters.lightMap.y
     （近景用 lightmap.y），不再对 x/y 取 max。
  5) SNELLS_WINDOW 水下反射率改用近景的 0.54/0.1 曲线，不再是 DH 版
     pow(1.5+NdotV,25)。

参数值未改：f0 = 0.02、roughness = 0、WATER_SUN_SPECULAR、
SUN_SPECULAR_MULT 均来自光影原设置；没有新增水面反射开关。

修改文件：shaders/{world-1,world0,world0_Aether,world0_Twilight_Forest,
world1}/voxy_translucent.glsl（五份逐字节一致）、同目录 voxy.json
（新增 sunElevation uniform）、VOXY-README.txt（本文档）。

------------------------------------------------------------------------

------------------------------------------------------------------------
十二、v2.07 变更（补上 LOD 阳光高光 + SSR 与近景衔接）
------------------------------------------------------------------------

实机截图暴露出两个 v2.06 没修到根上的问题，本次一并修复：

  1) LOD 水面完全没有太阳/月亮高光。根因不是 GGX 参数，而是 Voxy 只向
     patch 注入了 `VOXY` 宏，不会注入 `OVERWORLD_SHADER` / `NETHER_SHADER`
     / `END_SHADER`。因此 voxy_translucent.glsl 里
     `#ifdef OVERWORLD_SHADER` 的整段直接光、太阳向量、WATER_SUN_SPECULAR
     从未编译——设置里开了「水面阳光反射」也永远不生效。
     修复：在每个维度的 patch 文件开头显式定义维度宏：
       world0 / world0_Aether / world0_Twilight_Forest -> OVERWORLD_SHADER
       world-1 -> NETHER_SHADER
       world1  -> END_SHADER
     这样 LOD 水面走的是与近景 all_translucent 相同的光照/高光分支。
     五个 patch 文件从此不再逐字节一致（维度宏不同），其余代码仍一致。

  2) LOD SSR 与视距内反射断档。旧的 lodRayTrace 只在
     `depthtex0 >= 1.0`（没有原版几何）时才去查 vxDepthTexOpaque，等于
     主动跳过了视距内的原版不透明几何——而近景 SSR 命中的正是这些东西
     （截图里发光柱子在近景水有倒影、LOD 水没有）。
     修复：
       - 改用 depthtex1（原版不透明深度，和近景 deferred1 写入
         colortex4.a 的源完全一致）作为第一命中源；
       - 没有原版命中时才查 vxDepthTexOpaque（LOD 地形）；
       - 原版命中后用 toScreenSpace + vxProj 把视图空间表面转回 Voxy
         裁剪深度，保证后续 vxProjPrev 重投影取 colortex5 历史色正确；
       - voxy.json samplers 新增 depthtex1。

参数仍未改：f0=0.02、roughness=0、SUN_SPECULAR_MULT、WATER_SUN_SPECULAR
全部沿用原光影设置；高光与倒影现在都应能在 LOD 边界连续。

修改文件：shaders/{world-1,world0,world0_Aether,world0_Twilight_Forest,
world1}/voxy_translucent.glsl、同目录 voxy.json、VOXY-README.txt。

------------------------------------------------------------------------
------------------------------------------------------------------------
十三、v2.08 变更（LOD 屏幕空间阴影参数与视距内区块对齐）
------------------------------------------------------------------------

按「LOD 植物/方块/树叶的屏幕空间阴影参数要与原光影 vanilla 区块一致」的要求，
把直光着色（dimensions/composite1.fsh，SCREENSPACE_CONTACT_SHADOWS /
SSRT_Shadows 路径）中仅对 DH/LOD 像素生效的三处特有参数统一为 vanilla 取值：

  1) march 偏置：上游对 LOD 像素（depthCheck）用 1.25，vanilla 像素为 0.3；
     现统一为 0.3。
  2) 起笔位置：上游对 LOD 像素沿平直法线额外偏移 max(0.08, 距离*0.0025) 格
     （150m 处约 0.37 格，会把光线起点推进相邻几何），vanilla 像素直接从表面
     起笔；现移除该偏移，LOD 与 vanilla 一样从表面起笔。
  3) SSS 累积窗口（SSRT_Shadows 的 SSSdistanceScale）：上游用 dhFarPlane 做
     swapperlinZ 线性化，而 swapperlinZ 的逆映射恒等于 2d/(d+_far)，窗口在
     远景恒接近 1.0——任何命中都会计入 SS_directLight.g；虚高的 SS_shadows
     经 SubsurfaceScattering_sun 的 exp(-4*SS_shadows)（LOD 像素
     shadowMapFalloff2=0，无 mix 保护）把远景树叶的次表面散射压到接近 0，
     是远景树冠发闷发黑的主因之一。现改为 vanilla 同距离曲线：
       窗口 = 1 / (1 + (2d/(d + far*4)) * 32)，d 为像素视图距离
     （与 vanilla 分支的 swapperlinZ(position.z, near, far*4) 数学上完全等价），
     即 LOD 像素在同一距离下获得与 vanilla 区块完全相同的 SSS 累积窗口。

  保持不变的部分：命中阈值公式 0.035/(1+L) 与 16 步固定步长（两种像素共用同一
  公式，块数容差在同等距离下本就一致）；近远平面线性化取 dhNearPlane/dhFarPlane
  与深度源 dhDepthTex1（= vxDepthTexOpaque）——这两项是 Voxy 深度空间的坐标
  契约，不属于可调参数。

  新增宏 VOXY_LOD_SSRT_MATCH_VANILLA（lib/settings.glsl，默认 1）：置 0 可
  一键恢复上游 DH 专用参数。真实 DH（不装 Voxy）同样受益于该对齐。

已知限制（数据层差异，非参数差异）：
  - 视距内区块的植物投影主要来自 shadow map（软阴影带过滤），LOD 几何不在
    shadow atlas 内，直光阴影只能来自屏幕空间光线步进，远景植被的投影颗粒感
    天然高于近景；
  - LOD 深度缓冲分辨率低于近景，屏幕空间光线的等效命中窗口（±3.5%×距离）在
    远景覆盖更多相邻几何，极远处的密植草丛仍会比近景显暗。这是屏幕空间阴影在
    远距离的固有表现——vanilla 区块若放到同等距离也会有同样表现。

------------------------------------------------------------------------
------------------------------------------------------------------------
十四、v2.09 变更（恶地/干旱群系常驻尘霾默认关闭）
------------------------------------------------------------------------

现象：恶地（含疏林恶地）的 LOD 台地整体发白、发灰、泛粉，像蒙了一层暖灰
"尘霾"，越远越重，200m 外趋于饱和；灌木无投影、画面发平。

原因（排查结论：这是光影自带「生物群系特定环境」的干旱尘霾，不是 LOD 渲染
错误，也不是 Voxy 数据错误）：
  - shaders.properties 用「相机所在群系」驱动 uniform：恶地类群系
    biome_precipitation == PPT_NONE → smoothBiome_Dry 恒为 1（与本帧看的
    是哪个像素无关，整个画面统一生效）；
  - lib/climate_settings.glsl 的 BiomeFogDensity 据此给体雾叠加
    DRY_UNIFORM_DENSITY 0.1（均匀尘霾）+ DRY_CLOUDY_DENSITY 0.2（噪声团块
    尘雾），雾色 DRY_R/G/B = 1.0/0.9/0.8（暖白）→ 橙红陶瓦被洗成淡粉、
    橄榄色草被洗成灰绿；
  - 该雾沿视线积分（光学深度 = 密度 × 距离/8）。强度坡道 maxDistance 在
    水平距离 ≤128m 恒为全强、128→256m 线性衰减到 0——因此对一切 ≥256m 的
    像素，视线内雾总量趋于同一常数（≈ 2.4 × 高度衰减系数），不再随距离
    增长：整个 LOD 区域表现为"均匀蒙尘"的饱和态。视线路径越贴近雾起始
    高度（FOG_START_HEIGHT 60 → y≈63 以下）越接近全密度，低地/中远景
    普遍达到 40-70%；
  - vanilla 区块放到同等距离会获得完全相同的雾（雾与像素是不是 LOD 无关），
    但 vanilla 区块通常只存在到 128-256m，重雾霾区几乎只出现在 LOD 地形上，
    视觉上就成了「LOD 方块颜色不对」。

处理（v2.09）：lib/settings.glsl 中 DRY_UNIFORM_DENSITY、DRY_CLOUDY_DENSITY
默认值 0.1/0.2 → 0.0。正午段的全局均匀雾/团块雾默认本就是 0，晴天无雨雾、
大气霾 2400m 内可忽略、边界雾只在 LOD 世界边缘 1/3 生效——关闭后恶地正午
无霾，色板回到与原版一致的无雾观感，且近景/远景、vanilla/LOD 完全一致。

  - 想恢复尘霾观感：光影选项 → 生物群系特定环境 → DRY_ENV →
    「均匀雾气密度 / 云雾密度」实时可调（沼泽/丛林/黑森林/雪地的群系雾
    不受影响）；
  - 疏林恶地的草本身是稀树草原橄榄色调（原版群系着色 #BFB755 系），不是
    渲染问题。

同帧其他现象的归属（本次不处理，原因如下）：
  - 灌木无投影、画面发平：LOD 几何不在 shadow atlas 内（无投射阴影），
    LOD 像素也没有 SSAO——数据层固有差异，v2.08 已把屏幕空间阴影参数与
    vanilla 对齐；带过滤的软阴影/SSAO 仍只存在于视距内区块；
  - 方块面上的细黑线/黑色矩形轮廓：Voxy LOD 网格在不同分辨率层级衔接处的
    裂缝（T 型接缝、丢失面透出暗色），属 LOD 数据生成产物，光影侧无法
    修复；重登世界/更新 Voxy/重建 LOD 数据可缓解；
  - 灌木顶面偶发白色"霜斑"闪烁（15.10.23 → 15.10.32 两帧间消退）：VL 雾
    时域滤波在相机快速移动时对 LOD 深度的重投影残影 + LOD 层级切换的
    纹理重采样。干旱尘霾清零后其可见度会大幅下降。

------------------------------------------------------------------------
------------------------------------------------------------------------
十五、v2.10 变更（Voxy LOD 关闭 DH 噪声抖动，消除颜色闪烁）
------------------------------------------------------------------------

现象：LOD 地表颜色持续闪烁/发花，相机一动整片颗粒明暗重排；偶发灌木顶面
白色"霜斑"忽现忽消（15.10 / 15.49 两批截图）。对两张同秒截图做逐像素
回归：两帧平均亮度相同（91.8 vs 91.9），差异为局部颗粒重排（高频 ±3
为主）——不是曝光振荡，也非雾残留。

原因：lib/settings.glsl 默认开启 DH_NOISE_TEXTURE（"DH 噪声贴图"，
NOISE_INTENSITY 12 → 反照率上叠加 ±12% 的随机亮度颗粒，中灰处最强）。
它本是为 DH 的纯色 LOD 伪造纹理细节、弱化与近景区块过渡用的；五份
voxy_opaque.glsl 沿用同一宏，Voxy LOD 也吃到了。其颗粒量化网格步数随
相机距离在 NOISE_RESOLUTION(16)→2 间连续变化，相机每移动一点，整个噪声
场就重新随机一次——LOD 表面整片颜色闪烁；正向噪声把颜色推向白色，经
TAA/雾时域残影拖出白霜斑块。v2.09 清掉尘霾后对比度升高，颗粒闪烁反而
更显眼。

Voxy LOD 本身就带真实降采样纹理（画面里的马赛克纹样即 Voxy 纹理图集），
噪声纯属叠加干扰。

处理（v2.10）：settings.glsl 的 VOXY 重映射块中 `#undef DH_NOISE_TEXTURE`
——Voxy 下自动关闭 DH 噪声，LOD 颜色稳定为真实纹理色；真实 DH（不装
Voxy）行为不变，该选项仍可在 光影选项 → DH 支持 → DH 支持设置 里控制。
DH_TAA_JITTER 等其余选项不变。

验证建议：装 (11) 后原地旋转/平移相机，LOD 地表应不再出现整片颗粒明暗
重排，白霜斑块消失。若仍感觉画面有轻微的整体明暗"呼吸"，那是自动曝光
对高对比画面的正常响应（光影选项 → 曝光设置 → AUTO_EXPOSURE 关闭可
对比验证；实测两张同秒截图平均亮度相同，本包默认曝光本身相当稳定）。
