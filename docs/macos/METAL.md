# The native renderer on Metal 4 (F2a inventory)

This page lists what Regaliant's native renderer takes from Vulkan, and where each item goes in
Metal 4. Decided: native Metal 4 only, with no MoltenVK and no KosmicKrisp. The numbers
come from the clone at `0e9d9f58` and from the probe described below.

## What has to move

On macOS the game runs in "alone" mode: `DS_NATIVE_ALONE=1`, continuous, with native textures
(`native_rt::own()`). In that mode main's translated renderer (`crates/runtime/src/gpu`, about
96k lines) never creates a Vulkan device. The following still has to move:

| Part | Lines | Vulkan density | Notes |
|---|---|---|---|
| `crates/native/src/gpu.rs` | 3.9k | 753 `vk::` | Device, queues, mirror, heap, buffers, images, pipeline layout |
| `crates/native/src/exec.rs` + `exec/*` | 5.4k + 5.5k | ~1,200 | Executor: barriers, copies, draws, dispatches, images, deferred work |
| `crates/runtime/src/native_rt/exec.rs` | 25k | 75 | Mostly guest-side logic; few direct Vulkan calls |
| `native_rt/images.rs`, `tex.rs` | 6.7k | ~210 | Views and samplers, filled from guest memory |
| `native_rt/present.rs` | 3.1k | 584 | Swapchain, HDR, present; uses `gpu::vk::window` |
| `native_rt/upscale.rs`, `native/src/upscale/*` | 2.7k + … | ~550 | DLSS, XeSS, FSR and FSR-FG. All are replaced, not ported |
| `gpu::images`, `gpu::desc`, `gpu::cp` (main) | | some | Format tables and T#/V# decoding. Keep the logic and replace `vk::Format` with our own enum |

The total is 218 distinct Vulkan calls. The most frequent: `cmd_pipeline_barrier(2)` 69,
`free_memory` 47, `destroy_image` 37, `cmd_copy_buffer` 36, `cmd_fill_buffer` 33,
`cmd_clear_color_image` 15, `cmd_dispatch_indirect` 9. Debug and vendor features (device fault,
checkpoints, buffer markers, optical flow, low latency, present id, address-binding report,
memory report) are dropped on Metal, or replaced by Metal's own tools (GPU capture,
`MTLLogState`, shader validation).

## The measured probe

The probe is [`scripts/macos/probe_metal_mem.m`](../../scripts/macos/probe_metal_mem.m). It was
run on the M3 Max (Darwin 27.2) as arm64 and as x86_64 under Rosetta, which is what the runtime
runs as. Both gave the same results:

- Metal 4 family: yes. Apple9. Argument buffers tier 2, up to 500,000 samplers in them. Unified memory.
- `maxBufferLength` is **21.1 GiB**. `recommendedMaxWorkingSetSize` is 28.1 GiB.
- **A 96 GiB placement sparse buffer is accepted**: `newBufferWithLength:options:
  placementSparsePageSize:` with 64 KiB pages, then a `MTLHeapTypePlacement` heap. Mapping 64 MiB
  at +50 GiB with `MTL4CommandQueue updateBufferMappings:` took 30–67 ms, with the time to the
  first call included. A compute kernel then wrote through a raw `device uint*` at
  `gpuAddress + 50 GiB` and read the values back correctly.
- `newBufferWithBytesNoCopy` works up to the length limit: 1 GiB and 16 GiB windows over `mmap`
  memory, GPU writes visible to the CPU at once. **96 GiB is refused.** A NoCopy buffer's
  `gpuAddress` is not its CPU address.

## Memory model: decided, the mirror on placement sparse buffers

On Windows, the game's GPU memory is the **mirror**: one 96 GiB sparse `VkBuffer`
(`MIRROR_SPAN`). Its pages are bound on demand (`queue_bind_sparse`). CPU writes are copied in
(`upload`, "takes"). A written-bit map, `MarksMap`, tracks writes. Every guest GPU address `g` is
`mirror.device_address + (g - base)` inside shaders, through PhysicalStorageBuffer pointers. The
zero-copy host import (`bind_host`, VK_EXT_external_memory_host) appears only in the
`native-gpu` test binary. The game runs the copy path.

The Metal 4 port maps it one to one:

| Mirror on Vulkan | Metal 4 |
|---|---|
| Sparse `VkBuffer` of 96 GiB, device address | `newBufferWithLength:…placementSparsePageSize:MTLSparsePageSize64`, `gpuAddress` |
| `VkDeviceMemory` blocks bound to pages | `MTLHeap` of type `Placement` (`maxCompatiblePlacementSparsePageSize = 64`), a pool of fixed-size heaps |
| `queue_bind_sparse` with a timeline signal | `MTL4CommandQueue updateBufferMappings:heap:operations:count:` then `signalEvent:` on an `MTLSharedEvent` |
| Unbinding | The same call with `MTLSparseTextureMappingModeUnmap` |
| `plan_moves` / `copies` (page moves) | `copyBufferMappingsFromBuffer:` (`MTL4CopySparseBufferMappingOperation`), or a copy plus a remap |
| `upload` (staging copy) | The CPU writes into a shared staging ring, then a blit `copyFromBuffer:` into the private mirror. Unified memory, so the copy is one GPU pass |
| `read` (GPU → CPU write-back) | A blit into a shared buffer, then a wait on the event |

Why not zero-copy: one NoCopy buffer cannot cover the 96 GiB guest GPU range (21 GiB limit), and
NoCopy memory cannot back a placement sparse buffer. Windows runs the same copy model, so the
port changes nothing in behaviour.

Open measurement (F2c): the doubled memory. Guest pages the GPU uses exist twice, in guest
memory and in the mirror. With 36 GB shared, measure the mirror's bound bytes at the first level.
If too high, the fallback is zero-copy windows: NoCopy buffers of at most 21 GiB over the guest's
GPU-visible ranges, plus an address remap in the translated shaders. That is a shader change, so
it is only worth doing if needed.

## Resources and binding

| Vulkan | Metal 4 |
|---|---|
| Bindless heap, set `HEAP_SET`=1: sampled 65,536 float + 2×4,096 int, storage 16,384 + 2×2,048, samplers 2,048 | One argument buffer (tier 2) per kind, made of 8-byte `MTLResourceID` entries (`gpuResourceID`) written by the CPU. Bound once per encoder through an `MTL4ArgumentTable` (`setAddress:atIndex:`). samplers need `supportArgumentBuffers = YES` (the device allows 500,000 in argument buffers, the probe) |
| Several SPIR-V runtime arrays aliasing one binding (one per image type and class, `translate::native::array_var`) | Tier 2 entries carry no type. In MSL the same buffer is declared once per alias (`array<texture2d<float>>`, `array<texturecube<float>>`, …). SPIRV-Cross does not do this on its own: a pre-pass in F2b gives each alias its own argument slot pointing at the same buffer. Risk R2 |
| Push constants, 128 bytes, `ShaderStageFlags::ALL` | `MTL4ArgumentTable setAddress:` to a per-draw slice of a ring buffer, or `setBytes`-style through the argument table's inline data. One fixed buffer index for all stages |
| Uniform and storage buffers (few; the rest are BDA pointers) | Addresses in the argument table |
| Buffer device addresses (`PhysicalStorageBufferAddresses`, Int64 pointers) | `gpuAddress`; MSL `device T*` built from `ulong`. Every buffer reachable that way goes into an `MTLResidencySet` (Metal 4 has no per-encoder `useResource` for queue residency) |
| Memory types, `free_memory`, the budget (VK_EXT_memory_budget) | Private and shared `MTLBuffer`/`MTLTexture`, heaps for transient images; the budget from `currentAllocatedSize` against `recommendedMaxWorkingSetSize` |
| `VkImage` + views (`image_view_min_lod`, swizzles) | `MTLTexture` + `newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:`. Min LOD goes in the sampler (`lodMinClamp`), or the shader clamps it |
| Samplers (including `mirror_clamp_to_edge`, anisotropy, border colors) | `MTLSamplerDescriptor`. Border colours are limited to the three presets: map them, and log the rest |
| Image layouts (7 kinds) | None. Layout transitions disappear |

### Formats

The guest-format table (`gpu::images::vk_format`, 61 gfx10 formats plus the colour and depth
export formats) maps to `MTLPixelFormat` one to one: R/RG/RGBA 8/16/32 in every class, BC1–BC7
(Apple Silicon Macs take BC), `RGB9E5`, `B5G6R5`, `RG11B10Float`, `RGB10A2`. The exceptions:

| Vulkan | Metal on Apple GPUs |
|---|---|
| `D24_UNORM_S8_UINT`, `X8_D24_UNORM_PACK32` | Do not exist. Use `Depth32Float_Stencil8` / `Depth32Float`. The guest layout is 32 bits per texel either way. The depth unpack/pack for guest copies is already a compute pass |
| `D16_UNORM_S8_UINT` | Use `Depth32Float_Stencil8`. Copies to the guest convert to 16-bit depth |
| `A2R10G10B10` (swapchain HDR10) | `BGR10A2Unorm` / `RGBA16Float` on `CAMetalLayer` with an HDR colour space |

## Commands

| Vulkan | Metal 4 |
|---|---|
| Command pools and buffers, one queue per kind | `MTL4CommandAllocator` + `MTL4CommandBuffer` per recording thread, one `MTL4CommandQueue` (compute work goes through the same queue) |
| Timeline semaphores, fences | `MTLSharedEvent` (CPU wait and signal; GPU `waitForEvent`/`signalEvent` on the queue) |
| `cmd_pipeline_barrier2` (69 sites), sync2 | Metal 4 has no automatic hazard tracking. Translate each barrier to an encoder `barrierAfterQueueStages:beforeStages:visibilityOptions:` (inside one encoder) or `MTL4` intra-pass barriers. Keep the executor's own barrier batching. Layout-only barriers do nothing |
| `cmd_begin_rendering` (dynamic rendering) | `MTL4RenderPassDescriptor` → `renderCommandEncoderWithDescriptor:`; load/store actions from the Vulkan attachment info |
| Dynamic state (20 kinds: cull, front face, depth test/write/compare/bounds, stencil ops/masks/ref, bias, topology, primitive restart, rasterizer discard, viewport, scissor, blend constants, line width) | Encoder state: `setCullMode`, `setFrontFacingWinding`, `MTLDepthStencilState` (cache by key), `setDepthBias`, `setStencilReferenceValue`, `setViewports`, `setScissorRects`, `setBlendColor`. Topology class is in the pipeline (`inputPrimitiveTopology`), the exact type in the draw. Primitive restart is always on in Metal for strips: the index value is 0xFFFF/0xFFFFFFFF, as on RDNA. Rasterizer discard goes in the pipeline (`rasterizationEnabled`), so pipeline variants. Depth bounds do not exist: do the test in the fragment shader (variant) or skip it, and log. Line width: 1 only |
| `TRIANGLE_FAN` (guest primitive type 5) | None. Rewrite fan indices (CPU for small draws, compute for indirect) |
| `cmd_draw_indexed_indirect`, `cmd_draw_indirect`, `cmd_dispatch_indirect` | Metal 4 indirect draws and dispatches take an `MTLGPUAddress` directly: a mirror address works without a copy |
| `cmd_draw_*_indirect_count` (2 sites) | No equivalent. A small compute kernel clamps the count by writing `instanceCount = 0` into argument records past the count, then `maxCount` indirect draws run; or an `MTLIndirectCommandBuffer` filled by a kernel. Pick after measuring the draw counts |
| Conditional rendering (2 sites, VK_EXT_conditional_rendering) | No equivalent. Turn the predicated draws into indirect draws whose arguments a kernel zeroes when the predicate is 0 |
| `cmd_copy_buffer`, `_image`, `_buffer_to_image`, `_image_to_buffer`, `cmd_fill_buffer`, `cmd_update_buffer` | `MTL4ComputeCommandEncoder` copy and fill commands (Metal 4 merges blit into compute). `update_buffer` becomes a staging write and a copy |
| `cmd_clear_color_image` (15), `cmd_clear_depth_stencil_image` (8) | A render pass with a clear load action (per level/layer), or a compute fill for storage images |
| `cmd_clear_attachments` (2) | A full-screen quad with the clear values inside the open pass |
| `cmd_blit_image` (5, scaled) | A full-screen triangle sampling the source (the Metal blit neither scales nor filters). Same as Bloodborne's step B |
| Timestamp queries | `MTL4CounterHeap` of type timestamp + `writeTimestampIntoHeap:` |

## Shaders and pipelines

| Vulkan | Metal 4 |
|---|---|
| SPIR-V from `rdna::translate` | SPIRV-Cross → MSL (F2b), then `MTL4Compiler` (`newLibraryWithDescriptor:`) on background threads. Cache the MSL and the binary archives (`MTL4PipelineDataSetSerializer`) in the native cache folder (`native_rt::native_cache`). SPIRV-Cross is C++: call its C API from a `cc`-built static library, or use the `spirv-cross2` crate |
| Capabilities: Int64, subgroup ops (ballot, arithmetic, vote, shuffle), non-uniform indexing, `StorageImage*WithoutFormat`, `ImageGatherExtended`, `ImageCubeArray`, `Sampled1D` | All exist in MSL 3.2+ on Apple9: SIMD-group functions (32 lanes; the translator already handles wave64 on 32-lane hardware), `ulong`, `texture1d`, cube arrays, `read_write` textures with typed access. Storage reads without a format need the access type in the MSL declaration; the translator's class split (float/sint/uint) covers it |
| `GroupNonUniformPartitionedEXT` (NV, optional) | Off: the translator already has the path for devices without it |
| `FragmentBarycentricKHR` | MSL `[[barycentric_coord]]`, supported on Apple9. `bary_gs` is not needed |
| Geometry stage: `rect_list_gs` only (rect lists: a triangle becomes a quad, v3 = v1 + v2 − v0) | Metal has no geometry stage. Take Bloodborne's approach (`mtl_spirv_rectlist`): a vertex shader rewrite that emits two triangles per rectangle (6 vertices per primitive, the fourth computed in the shader), or a mesh shader (`MTL4MeshRenderPipelineDescriptor`). Pick the vertex rewrite first |
| `DrawParameters` (BaseVertex/BaseInstance) | `[[base_vertex]]`, `[[base_instance]]` |
| `graphics_pipeline_library`, `pipeline_creation_cache_control`, `VkPipelineCache` | `MTL4Compiler` with binary archives. Pipeline variants for state Metal fixes at creation (render target formats, sample count, blend, rasterization on/off, write masks) |
| Specialization constants | `MTLFunctionConstantValues` or folding before SPIRV-Cross |

## Presentation, window, upscalers

| Vulkan / Windows | macOS |
|---|---|
| `win32_surface` + swapchain + `present_id`, HDR10 (`A2R10G10B10`, ST.2084) | `CAMetalLayer` in a Cocoa `NSWindow` (`gpu::vk::window` gets a macOS twin): `nextDrawable`, present from the command buffer, EDR (`wantsExtendedDynamicRangeContent`, `kCGColorSpaceITUR_2100_PQ`) |
| Exclusive full screen, resize | `NSWindow toggleFullScreen`, `drawableSize` on resize |
| DLSS, XeSS, FSR 3 and FSR-FG (Windows-only libraries) | MetalFX: `MTLFXTemporalScaler` (the motion vectors and depth DLSS already uses), and later `MTLFXFrameInterpolator` for frame generation. The upscalers' share images (`exec/share.rs`) stay as they are |

## Risks

- **R1: Metal 4 barriers.** Metal 4 resources have no hazard tracking. Every executor barrier must
  map to a correct stage barrier, or images break intermittently. Mitigation: start with a
  conservative barrier (all stages) at every Vulkan barrier site, then narrow it.
- **R2: SPIRV-Cross and the aliased heap arrays.** Several typed runtime arrays share one binding.
  The pre-pass (separate slots, the same argument buffer) has to be proven on the engine's
  shaders in F2b before the executor work starts.
- **R3: doubled memory** (see Memory model). Measure at the first level.
- **R4: Depth formats.** D24 and D16S8 become D32F(S8): depth precision differs slightly from the
  console, and guest copies must convert.
- **R5: Missing state.** Depth bounds, triangle fans and line widths have no Metal equivalent.
  Each needs a fallback and a counter, so the frequency is known.
- **R6: Rosetta.** The renderer runs in the x86_64 process. The probe shows Metal 4 works there,
  and shader compilation runs in Apple's native compiler service. CPU-side encoding cost under
  Rosetta is unknown: measure it in F2c.

## F2b: the programs in MSL (done 2026-12-14)

`crates/msl`: SPIRV-Cross (vendored in `third_party/SPIRV-Cross`, the MSL back end's files, Apache-2.0)
behind a C++ shim (`src/shim.cpp`) that applies the port's binding model, and `msl-check`, the batch
gate: every module translated to MSL and compiled by the system's Metal compiler (MSL 4.0).

The corpus: `native-compile --wavesg --lean --groups --write <corpus> <game>` (the runtime's
default forms; game-derived, so kept in `a private folder`, never in the repo): 16,992 programs of the game's
shader library, 16,989 modules (7,883 compute in three libraries, 994 vertex/NGG, 7,074 pixel; 2
geometry and 1 hull stage are not compiled natively on Windows either).

The binding model the shim gives every function (indices in `msl::*`):

| What | MSL |
|---|---|
| Set 0, the program's own buffers (SGPR data, resource tables) | discrete `device T&`, binding b at `[[buffer(b)]]` (b < 24), bindings 32..34 at 24..26 |
| Push constants (128 bytes) | `[[buffer(27)]]` |
| Heap: sampled views, storage views, samplers (set 1 bindings 0, 1, 2) | three device argument buffers (tier 2) at `[[buffer(28)]]`, `29`, `30`: each an array of 8-byte `MTLResourceID`s from offset 0. The typed arrays the translator declares on one binding are views of the same array (SPIRV-Cross's `spvDescriptorArray` reinterpret casts), so R2 is solved without a pre-pass |
| Clip W for linear barycentrics | every vertex function also writes `[[user(locn31)]]` (the translator uses locations 0..30) |

What Metal does not have, and the shim's answers:

- **One kind of barycentrics a fragment function.** 1,762 of 7,074 pixel programs read the linear
  (no-perspective) kind beside the perspective one (all of a 120-program sample after dead-code
  elimination). The translator now declares the linear kind only where SPI_PS_INPUT_ADDR enables it
  (`translate/mem.rs`). Where both are needed, the shim derives the linear ones from the perspective
  ones and each vertex's clip W: l_i = p_i·w_i / Σ p_j·w_j.
- **PerVertexKHR** (the pixel programs that interpolate attributes themselves, v_interp_mov):
  SPIRV-Cross refuses the decoration in MSL. The shim drops it, and the three flattened inputs become
  one `vertex_value<T>` read with `get(vertex_index::first|second|third)` (MSL 4.0, macOS 26).
- **Geometry stage (rect lists).** `msl::RECT` wraps the vertex function: rectangle r is vertices
  6r..6r+5, the triangles (v0, v1, v2) and (v2, v1, v3) with v3 = v1 + v2 − v0 for the position and
  every output, as `rect_list_gs` computes them. The draw: vertex start 2× the title's first vertex,
  2× its count.

Result (`msl-check <corpus> --threads 12`, 7 min on the M3 Max): **all 16,989 modules
translate to MSL and compile**: 8,895 compute, 994 vertex, 7,074 pixel (0 translation errors).
26 compute modules failed in the parallel run with `XPC_ERROR_CONNECTION_INTERRUPTED`, the Metal
compiler service giving up under 12 parallel compiles of the library's largest modules (7-8 MB of
SPIR-V, particle programs); run alone, all 26 compile, ~9 s each. For the runtime: those modules
are prepared ahead (the preparation, `native_rt::libprep`, then binary archives) and compiled at
most one or two at a time. SPIRV-Cross takes ~19 ms per module on average, Metal ~280 ms.

## F2c: the Metal 4 back end (steps 1-3 done 2026-12-14)

`crates/metal4`: an Objective-C layer (`src/mtl4.m`, a C ABI; built by `cc` like `msl`, no new
crates) and its Rust wrapper. `metal4-check` is its self-test, run as x86_64 under Rosetta like the
runtime:

- **Step 1, device and mirror.** `Gpu`: the device, one `MTL4CommandQueue` with an `MTLSharedEvent`,
  one command allocator, a residency set added to the queue. `Mirror`: the 96 GiB placement sparse
  buffer (`MIRROR_SPAN`), each mapped run a placement heap of its own (`map`/`unmap` through
  `updateBufferMappings`), `upload`/`read` through shared staging buffers on the queue. Measured: the
  mirror in 2-3 ms; maps of 1-256 MiB in 1-28 ms, at offset 0, +17 GiB, +50 GiB and the span's last
  4 MiB; every run's data correct after upload and read; unmap and map again correct.
  Uploads run at ~2-3 GB/s because each makes its own staging buffer: a persistent staging ring
  is the next step there.
- **Step 2, compute.** `Compute`: MSL through `MTL4Compiler` (library, then pipeline from an
  `MTL4LibraryFunctionDescriptor`); `Gpu::dispatch` binds the binding model's buffer indices as
  addresses in an `MTL4ArgumentTable` (31 slots). Checked: a kernel in the binding model's form
  writes through a device address taken from its push constants (buffer 27) into the mirror at
  +17 GiB, and SGPR data at buffer 0, correct; the heap: textures' `gpuResourceID`s at entries 5
  and 1000 of an argument buffer at buffer 28, read through `spvDescriptor<texture2d<float>>` as
  the translated programs declare them, correct.

- **Batches** (the executor's recording unit, a Vulkan command buffer with its timeline signal):
  `Batch` is one MTL4 command buffer with one compute encoder; copies and dispatches in order with
  a conservative barrier between each two (dispatch and blit stages, device visibility: R1's
  starting point); `commit` returns the event value its completion signals, `Gpu::wait(value)`.
  Command allocators come from a ring of 4, each reused only after its last batch is done.
  Measured under Rosetta: 256 MiB uploaded through a 64 MiB staging ring in 16 MiB batches at
  3.3 GB/s with the CPU's fill of the ring included; a batch of 2,000 dispatches, each with its
  own push constants, **2.5 µs of encoding a dispatch** (R6: at ~2,000-5,000 commands a frame,
  5-12 ms of the executor thread), done in 12.7 ms, every result correct.

The executor's seam (read 2026-12-14): the executor records nothing straight into Vulkan outside
two places. Its commands outside draws go through the `Cmds` trait into the deferred list
(`exec/defer.rs`: `DList` of `DCmd`: copy, barrier, fill, update, push constants, bind
pipeline/sets, dispatch (indirect), buffer/image copies, clears, timestamps, conditional
rendering, labels, hooks), which `DList::replay` records on the recording worker. Draws are kept
as `BatchDraw`s (`exec/gfx.rs`: pipeline, set, 8 bytes of push data, dynamic state, depth clear,
`Call` Direct/Indexed/Indirect with an optional count) and recorded per rendering instance
(`cmd_begin_rendering`, the only other direct call). So step 3 is a Metal replayer of `DList`
into a `metal4::Batch` (barriers into the batch's own, `vk::Buffer`/`vk::Image` handles mapped to
Metal objects in the `metal4` layer), and step 4 the same for `BatchDraw` runs into render passes.

### Step 3: vkmtl, the executor on Metal 4 unchanged (done 2026-12-14)

The seam taken in the end is lower than the `DList` replayer above: `crates/vkmtl`, the Vulkan
calls the native renderer makes implemented on Metal 4 in Objective-C (`src/*.m`, against the
vendored `third_party/Vulkan-Headers`), handed to ash as its entry (`ash::Entry::from_static_fn`
over vkmtl's `vkGetInstanceProcAddr`; `native::gpu::vk_entry()` takes it on macOS in place of
the loader). The executor's ~80k lines, its mirror, rings, store and checks run as they are. It
is not a general Vulkan (not MoltenVK): only the subset the renderer uses, with its conventions
built in:

- **Device.** One physical device (Vulkan 1.3 limits and features as the renderer asks them;
  extensions offered: `VK_KHR_fragment_shader_barycentric`, `VK_EXT_external_memory_host`), one
  queue family of 2 queues (MTL4 queues sharing one residency set, committed before a submission
  when it changed).
- **Memory.** Each allocation a placement heap (64 KiB sparse-compatible pages) with one buffer
  over it, at whose offsets buffers bind; host-visible kinds shared and mapped through it; host
  pointers imported as no-copy buffers. Sparse buffers are placement sparse buffers;
  `vkQueueBindSparse` maps 64 KiB tiles of an allocation's heap with `updateBufferMappings`.
- **Descriptors.** The heap's set (image and sampler arrays): one shared buffer of 8-byte
  `gpuResourceID`s per binding, at buffers 28-30; buffer bindings: device addresses at
  `msl`'s set-0 indices; push constants copied per dispatch into the command buffer's upload ring
  at buffer 27. All through one `MTL4ArgumentTable` per command buffer.
- **Pipelines.** Compute: specialization constants written into the SPIR-V as defaults, `msl`
  (MSL 4.0) and `MTL4Compiler`; the workgroup size from LocalSize/LocalSizeId.
- **Commands.** A command buffer is one MTL4 command buffer with its own allocator; dispatches,
  copies (buffers, images, depth/stencil by aspect), fills (a word kernel where the pattern is not
  one byte) and updates in one compute encoder, opened after the queue's earlier work; a Vulkan
  barrier becomes one encoder barrier (dispatch and blit stages) before the next command. Image
  clears are render passes that load the clear value.
- **Sync.** Timeline and binary semaphores and fences on `MTLSharedEvent`s (queue waits and
  signals around each submission's command buffers).
- **Not yet:** graphics pipelines, rendering and draws (step 4), timestamps (zeros), conditional
  rendering, sparse images, swapchain.

Checked with the Windows build's own tests, unchanged, on vkmtl under Rosetta:

| test | result |
|---|---|
| `native-gpu mirror-test` | passed: 32 GiB mirror, 64 KiB pages, three 64 KiB runs written and read back equal |
| `native-gpu image-test` | 8 of 8 images round-trip equal (RGBA8 mips, R32F array, RGBA16F cube, BC1, BC7, 3D R8, D32, D32S8 cleared and read by aspect) |
| `native-gpu exec-check --every 10 --images` | 651 game compute programs on the GPU against the interpreter: 590 equal, 60 within float tolerance (≤16 ulps), 1 different |
| `native-gpu exec-test --every 100` | 50 of 50 equal through the executor's mirror, ring and placing; indirect the same as direct in all 50 |

The one different program (engine `8eb1262f13553856`, 48 instructions) writes records at slots
its lanes take with `atomic_fetch_add`: which lane gets which slot is the GPU's order, not the
interpreter's (lane order), so the records land in other slots. Not a translation fault.

The game under Rosetta (`try_start.sh --headless`) now starts the native renderer on vkmtl: the
walk's compute runs, and the pipeline prebuild stops at the first `vkCreateGraphicsPipelines`
(~6.8 s in), which is step 4.

**Step 4, next:** graphics pipelines (vertex/fragment MSL from `msl`, rect lists with
`DS_MSL_RECT`, the translated pipeline state to MTL4 render pipeline descriptors), dynamic
rendering into MTL4 render passes, the dynamic state, draws (direct, indexed, indirect; indirect
count through an ICB or a compute pre-pass), conditional rendering; then presentation
(CAMetalLayer) and the Cocoa window.

## Work breakdown

- **F2b: shaders.** A `msl` module: SPIR-V → MSL through SPIRV-Cross with our binding model (heap
  slots, push constants, BDA). The rect-list vertex rewrite. A batch check like Bloodborne's
  `--msl-check`: translate and compile every engine shader translated in F1, with 0 failures as
  the gate. The MSL and binary-archive cache.
- **F2c: back end.** A `gpu` abstraction under `crates/native` so the executor's calls go to a
  `metal` implementation (objc2-metal, objc2-quartz-core, objc2-metal-fx) behind
  `cfg(target_os = "macos")`; `ash` stays for Windows. Order:
  1. device, queue, events, residency set, buffers, the mirror;
  2. images, views, samplers, the heap;
  3. compute dispatches (the engine's first submissions are compute);
  4. render passes, draws, dynamic state;
  5. present through `CAMetalLayer` in a Cocoa window, with input;
  6. MetalFX.
  Each step is checked against the run log: the run must get further than "native renderer
  could not start".
