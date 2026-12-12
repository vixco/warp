// Decode and show. The GPU's own HEVC decoder (D3D11 video decoding, the same
// one the browser uses) writes each picture into a texture; a pixel shader
// turns it into RGB straight onto the swap chain's back buffer, and Present
// puts it on the monitor without waiting for a refresh or for the desktop
// compositor.
//
// Designed to grow: the decoder picks its profile and texture format from the
// stream (8-bit NV12 and 10-bit P010 today), so 4:4:4 is another profile and
// another sampling shader, and HDR is another swap-chain format and colour
// space, without touching the rest.

use crate::dxva;
use crate::hevc::{self, PictureOwned, Sps, Step};
use crate::session::{log, Capabilities, Shared};
use std::ffi::c_void;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::Arc;
use windows::core::{s, Interface, GUID, HRESULT, PCSTR};
use windows::Win32::Foundation::{BOOL, HMODULE, HWND, RECT};
use windows::Win32::Graphics::Direct3D::Fxc::D3DCompile;
use windows::Win32::Graphics::Direct3D::*;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::*;
use windows::Win32::Graphics::Dxgi::*;

/// The decoder is still busy with the previous picture.
const E_PENDING: HRESULT = HRESULT(0x8000000A_u32 as i32);

const SHADERS: &str = r#"
cbuffer Constants : register(b0) {
    float4 uvScale;   // xy: visible part of the texture, zw: its origin
    float4 chroma;    // xy: offset of the chroma samples, zw: last chroma coordinate inside the picture
    float4 range;     // luma scale, luma offset, chroma scale, chroma offset
    float4 matrix_;   // Cr to R, Cb to G, Cr to G, Cb to B
    float4 solid;
};
Texture2DArray<float4> lumaTexture : register(t0);
Texture2DArray<float4> chromaTexture : register(t1);
SamplerState lumaSampler : register(s0);
SamplerState chromaSampler : register(s1);

struct Vertex { float4 position : SV_Position; float2 uv : TEXCOORD0; };

Vertex vs(uint id : SV_VertexID) {
    Vertex o;
    float2 p = float2((id << 1) & 2, id & 2);
    o.uv = p;
    o.position = float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
    return o;
}

float4 ps(Vertex i) : SV_Target {
    float2 uv = i.uv * uvScale.xy + uvScale.zw;
    float y = lumaTexture.Sample(lumaSampler, float3(uv, 0.0)).r * range.x + range.y;
    float2 c = chromaTexture.Sample(chromaSampler, float3(min(uv + chroma.xy, chroma.zw), 0.0)).rg * range.z + range.w;
    float3 rgb = float3(y + matrix_.x * c.y, y + matrix_.y * c.x + matrix_.z * c.y, y + matrix_.w * c.x);
    return float4(saturate(rgb), 1.0);
}

float4 ps_solid(Vertex i) : SV_Target { return solid; }
"#;

// HEVC 4:4:4 decoder profiles (DXVA HEVC range extensions); only used to tell
// the host what this computer could take.
const PROFILE_HEVC_MAIN_444: GUID = GUID::from_u128(0x4008018f_f537_4b36_98cf_61af8a2c1a33);
const PROFILE_HEVC_MAIN10_444: GUID = GUID::from_u128(0x0dabeffa_4458_4602_bc03_0795659d617c);

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Constants {
    uv_scale: [f32; 4],
    chroma: [f32; 4],
    range: [f32; 4],
    matrix: [f32; 4],
    solid: [f32; 4],
}

struct Decoder {
    key: (u32, u32, u32, u32),
    decoder: ID3D11VideoDecoder,
    texture: ID3D11Texture2D,
    views: Vec<ID3D11VideoDecoderOutputView>,
    /// One pair per surface, or a single pair on `copy` when the driver will
    /// not let a decoder texture be sampled.
    luma: Vec<ID3D11ShaderResourceView>,
    chroma: Vec<ID3D11ShaderResourceView>,
    copy: Option<ID3D11Texture2D>,
    constants: Constants,
    visible: (u32, u32),
}

pub struct Video {
    shared: Arc<Shared>,
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    video_device: ID3D11VideoDevice,
    video_context: ID3D11VideoContext,
    swap: IDXGISwapChain1,
    target: ID3D11RenderTargetView,
    tearing: bool,
    size: (u32, u32),
    vertex_shader: ID3D11VertexShader,
    pixel_shader: ID3D11PixelShader,
    solid_shader: ID3D11PixelShader,
    point: ID3D11SamplerState,
    linear: ID3D11SamplerState,
    raster: ID3D11RasterizerState,
    constant_buffer: ID3D11Buffer,
    profiles: Vec<GUID>,
    hdr_output: bool,
    decoder: Option<Decoder>,
    tracker: hevc::Tracker,
    shown: Option<u8>,
    reports: u32,
    logged_errors: u32,
}

// The device context is only ever used with the `Mutex<Video>` held.
unsafe impl Send for Video {}

fn text(error: windows::core::Error, what: &str) -> String {
    format!("{what}: {} (0x{:08x})", error.message(), error.code().0 as u32)
}

fn compile(entry: PCSTR, target: PCSTR) -> Result<Vec<u8>, String> {
    unsafe {
        let mut code: Option<ID3DBlob> = None;
        let mut errors: Option<ID3DBlob> = None;
        let result = D3DCompile(
            SHADERS.as_ptr() as *const c_void, SHADERS.len(), PCSTR::null(), None, None,
            entry, target, 0, 0, &mut code, Some(&mut errors));
        if let Err(error) = result {
            let detail = errors.map(|blob| {
                let bytes = std::slice::from_raw_parts(blob.GetBufferPointer() as *const u8, blob.GetBufferSize());
                String::from_utf8_lossy(bytes).into_owned()
            }).unwrap_or_default();
            return Err(format!("{} {detail}", text(error, "shader")));
        }
        let blob = code.ok_or("shader: no code")?;
        Ok(std::slice::from_raw_parts(blob.GetBufferPointer() as *const u8, blob.GetBufferSize()).to_vec())
    }
}

/// The graphics adapter driving the monitor the window is on, so presenting
/// never has to cross from one GPU to another.
unsafe fn adapter_for(rect: &RECT) -> Option<(IDXGIAdapter1, bool)> {
    let factory: IDXGIFactory1 = CreateDXGIFactory1().ok()?;
    let (cx, cy) = ((rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2);
    let mut a = 0;
    while let Ok(adapter) = factory.EnumAdapters1(a) {
        a += 1;
        let mut o = 0;
        while let Ok(output) = adapter.EnumOutputs(o) {
            o += 1;
            let Ok(desc) = output.GetDesc() else { continue };
            let r = desc.DesktopCoordinates;
            if cx >= r.left && cx < r.right && cy >= r.top && cy < r.bottom {
                let hdr = output.cast::<IDXGIOutput6>().ok()
                    .and_then(|o6| o6.GetDesc1().ok())
                    .map(|d| d.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020)
                    .unwrap_or(false);
                return Some((adapter, hdr));
            }
        }
    }
    None
}

impl Video {
    pub fn new(shared: Arc<Shared>, hwnd: HWND, rect: RECT) -> Result<Video, String> {
        unsafe {
            let found = adapter_for(&rect);
            let hdr_output = found.as_ref().map(|f| f.1).unwrap_or(false);
            let adapter = found.map(|f| f.0);
            let levels = [D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0];
            let flags = D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT;
            let mut device: Option<ID3D11Device> = None;
            let mut context: Option<ID3D11DeviceContext> = None;
            let created = match &adapter {
                Some(adapter) => D3D11CreateDevice(
                    adapter, D3D_DRIVER_TYPE_UNKNOWN, HMODULE::default(), flags, Some(&levels),
                    D3D11_SDK_VERSION, Some(&mut device), None, Some(&mut context)),
                None => D3D11CreateDevice(
                    None, D3D_DRIVER_TYPE_HARDWARE, HMODULE::default(), flags, Some(&levels),
                    D3D11_SDK_VERSION, Some(&mut device), None, Some(&mut context)),
            };
            created.map_err(|e| text(e, "Direct3D device"))?;
            let device = device.ok_or("Direct3D device missing")?;
            let context = context.ok_or("Direct3D context missing")?;
            if let Ok(multithread) = context.cast::<ID3D11Multithread>() {
                let _ = multithread.SetMultithreadProtected(true);
            }
            let video_device: ID3D11VideoDevice = device.cast().map_err(|e| text(e, "video device"))?;
            let video_context: ID3D11VideoContext = context.cast().map_err(|e| text(e, "video context"))?;

            let mut profiles = Vec::new();
            for i in 0..video_device.GetVideoDecoderProfileCount() {
                if let Ok(profile) = video_device.GetVideoDecoderProfile(i) { profiles.push(profile); }
            }
            if !profiles.contains(&D3D11_DECODER_PROFILE_HEVC_VLD_MAIN) {
                return Err("this graphics card has no HEVC hardware decoder".into());
            }

            let dxgi_device: IDXGIDevice1 = device.cast().map_err(|e| text(e, "DXGI device"))?;
            let _ = dxgi_device.SetMaximumFrameLatency(1);
            let factory: IDXGIFactory2 = dxgi_device.GetAdapter().and_then(|a| a.GetParent())
                .map_err(|e| text(e, "DXGI factory"))?;
            let mut tearing = false;
            if shared.config.tearing {
                if let Ok(factory5) = factory.cast::<IDXGIFactory5>() {
                    let mut allowed = BOOL(0);
                    let checked = factory5.CheckFeatureSupport(
                        DXGI_FEATURE_PRESENT_ALLOW_TEARING,
                        &mut allowed as *mut BOOL as *mut c_void, std::mem::size_of::<BOOL>() as u32);
                    tearing = checked.is_ok() && allowed.as_bool();
                }
            }

            let size = ((rect.right - rect.left).max(2) as u32, (rect.bottom - rect.top).max(2) as u32);
            let desc = DXGI_SWAP_CHAIN_DESC1 {
                Width: size.0,
                Height: size.1,
                Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                BufferUsage: DXGI_USAGE_RENDER_TARGET_OUTPUT,
                BufferCount: 2,
                Scaling: DXGI_SCALING_NONE,
                SwapEffect: DXGI_SWAP_EFFECT_FLIP_DISCARD,
                AlphaMode: DXGI_ALPHA_MODE_IGNORE,
                Flags: if tearing { DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING.0 as u32 } else { 0 },
                ..Default::default()
            };
            let swap = factory.CreateSwapChainForHwnd(&device, hwnd, &desc, None, None)
                .map_err(|e| text(e, "swap chain"))?;
            let _ = factory.MakeWindowAssociation(hwnd, DXGI_MWA_NO_ALT_ENTER | DXGI_MWA_NO_WINDOW_CHANGES);
            let back: ID3D11Texture2D = swap.GetBuffer(0).map_err(|e| text(e, "back buffer"))?;
            let mut target: Option<ID3D11RenderTargetView> = None;
            device.CreateRenderTargetView(&back, None, Some(&mut target)).map_err(|e| text(e, "render target"))?;

            let vs_code = compile(s!("vs"), s!("vs_5_0"))?;
            let ps_code = compile(s!("ps"), s!("ps_5_0"))?;
            let solid_code = compile(s!("ps_solid"), s!("ps_5_0"))?;
            let mut vertex_shader = None;
            let mut pixel_shader = None;
            let mut solid_shader = None;
            device.CreateVertexShader(&vs_code, None, Some(&mut vertex_shader)).map_err(|e| text(e, "vertex shader"))?;
            device.CreatePixelShader(&ps_code, None, Some(&mut pixel_shader)).map_err(|e| text(e, "pixel shader"))?;
            device.CreatePixelShader(&solid_code, None, Some(&mut solid_shader)).map_err(|e| text(e, "pixel shader"))?;

            let sampler = |filter| -> Result<ID3D11SamplerState, String> {
                let desc = D3D11_SAMPLER_DESC {
                    Filter: filter,
                    AddressU: D3D11_TEXTURE_ADDRESS_CLAMP,
                    AddressV: D3D11_TEXTURE_ADDRESS_CLAMP,
                    AddressW: D3D11_TEXTURE_ADDRESS_CLAMP,
                    MaxLOD: f32::MAX,
                    ..Default::default()
                };
                let mut state = None;
                device.CreateSamplerState(&desc, Some(&mut state)).map_err(|e| text(e, "sampler"))?;
                state.ok_or("sampler missing".into())
            };
            let point = sampler(D3D11_FILTER_MIN_MAG_MIP_POINT)?;
            let linear = sampler(D3D11_FILTER_MIN_MAG_LINEAR_MIP_POINT)?;

            let raster_desc = D3D11_RASTERIZER_DESC {
                FillMode: D3D11_FILL_SOLID,
                CullMode: D3D11_CULL_NONE,
                DepthClipEnable: true.into(),
                ..Default::default()
            };
            let mut raster = None;
            device.CreateRasterizerState(&raster_desc, Some(&mut raster)).map_err(|e| text(e, "rasterizer"))?;

            let buffer_desc = D3D11_BUFFER_DESC {
                ByteWidth: std::mem::size_of::<Constants>() as u32,
                Usage: D3D11_USAGE_DEFAULT,
                BindFlags: D3D11_BIND_CONSTANT_BUFFER.0 as u32,
                ..Default::default()
            };
            let mut constant_buffer = None;
            device.CreateBuffer(&buffer_desc, None, Some(&mut constant_buffer)).map_err(|e| text(e, "constants"))?;

            log(format!("video: {}x{}, tearing {}, hdr monitor {}, {} decoder profiles",
                size.0, size.1, tearing, hdr_output, profiles.len()));
            let mut video = Video {
                shared, device, context, video_device, video_context, swap,
                target: target.ok_or("render target missing")?,
                tearing, size,
                vertex_shader: vertex_shader.ok_or("vertex shader missing")?,
                pixel_shader: pixel_shader.ok_or("pixel shader missing")?,
                solid_shader: solid_shader.ok_or("pixel shader missing")?,
                point, linear,
                raster: raster.ok_or("rasterizer missing")?,
                constant_buffer: constant_buffer.ok_or("constants missing")?,
                profiles, hdr_output,
                decoder: None,
                tracker: hevc::Tracker::new(),
                shown: None,
                reports: 0,
                logged_errors: 0,
            };
            let _ = video.draw();
            Ok(video)
        }
    }

    pub fn capabilities(&self) -> Capabilities {
        Capabilities {
            main10: self.profiles.contains(&D3D11_DECODER_PROFILE_HEVC_VLD_MAIN10),
            chroma444: self.profiles.contains(&PROFILE_HEVC_MAIN_444) || self.profiles.contains(&PROFILE_HEVC_MAIN10_444),
            hdr: self.hdr_output,
        }
    }

    /// A new connection: the next frame is a key frame.
    pub fn reset(&mut self) { self.tracker.reset(); }

    fn note(&mut self, message: String) {
        // Errors can repeat every frame; the log only needs the first few.
        if self.logged_errors < 20 {
            self.logged_errors += 1;
            log(message);
        }
    }

    unsafe fn create_decoder(&mut self, sps: &Sps) -> Result<Decoder, String> {
        let (profile, format, luma_format, chroma_format) = if sps.bit_depth_luma == 8 {
            (D3D11_DECODER_PROFILE_HEVC_VLD_MAIN, DXGI_FORMAT_NV12, DXGI_FORMAT_R8_UNORM, DXGI_FORMAT_R8G8_UNORM)
        } else {
            (D3D11_DECODER_PROFILE_HEVC_VLD_MAIN10, DXGI_FORMAT_P010, DXGI_FORMAT_R16_UNORM, DXGI_FORMAT_R16G16_UNORM)
        };
        if sps.chroma_format_idc != 1 || sps.bit_depth_luma > 10 || !self.profiles.contains(&profile) {
            return Err(format!("no hardware decoder for this stream (chroma format {}, {} bit)",
                sps.chroma_format_idc, sps.bit_depth_luma));
        }
        let supported = self.video_device.CheckVideoDecoderFormat(&profile, format).map(|b| b.as_bool()).unwrap_or(false);
        if !supported { return Err("the hardware decoder does not output the needed format".into()); }

        let desc = D3D11_VIDEO_DECODER_DESC { Guid: profile, SampleWidth: sps.width, SampleHeight: sps.height, OutputFormat: format };
        let count = self.video_device.GetVideoDecoderConfigCount(&desc).map_err(|e| text(e, "decoder configurations"))?;
        let mut chosen: Option<D3D11_VIDEO_DECODER_CONFIG> = None;
        for i in 0..count {
            let mut config = D3D11_VIDEO_DECODER_CONFIG::default();
            if self.video_device.GetVideoDecoderConfig(&desc, i, &mut config).is_ok() && config.ConfigBitstreamRaw == 1 {
                chosen = Some(config);
                break;
            }
        }
        let config = chosen.ok_or("the hardware decoder has no short-slice configuration")?;
        let decoder = self.video_device.CreateVideoDecoder(&desc, &config).map_err(|e| text(e, "video decoder"))?;

        // The pictures the stream may refer back to, the one being decoded,
        // and one spare.
        let surfaces = (sps.max_dec_pic_buffering_minus1 + 3).clamp(4, 18);
        let mut texture_desc = D3D11_TEXTURE2D_DESC {
            Width: sps.width,
            Height: sps.height,
            MipLevels: 1,
            ArraySize: surfaces,
            Format: format,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            Usage: D3D11_USAGE_DEFAULT,
            BindFlags: (D3D11_BIND_DECODER.0 | D3D11_BIND_SHADER_RESOURCE.0) as u32,
            ..Default::default()
        };
        let mut texture: Option<ID3D11Texture2D> = None;
        let mut copy: Option<ID3D11Texture2D> = None;
        if self.device.CreateTexture2D(&texture_desc, None, Some(&mut texture)).is_err() || texture.is_none() {
            // This driver keeps decoder textures to itself: decode into those
            // and copy each picture to one that can be sampled.
            texture_desc.BindFlags = D3D11_BIND_DECODER.0 as u32;
            self.device.CreateTexture2D(&texture_desc, None, Some(&mut texture)).map_err(|e| text(e, "decoder textures"))?;
            let copy_desc = D3D11_TEXTURE2D_DESC {
                ArraySize: 1, BindFlags: D3D11_BIND_SHADER_RESOURCE.0 as u32, ..texture_desc
            };
            self.device.CreateTexture2D(&copy_desc, None, Some(&mut copy)).map_err(|e| text(e, "picture texture"))?;
            log("video: decoder textures cannot be sampled; copying each picture");
        }
        let texture = texture.ok_or("decoder textures missing")?;

        let mut views = Vec::new();
        for slice in 0..surfaces {
            let view_desc = D3D11_VIDEO_DECODER_OUTPUT_VIEW_DESC {
                DecodeProfile: profile,
                ViewDimension: D3D11_VDOV_DIMENSION_TEXTURE2D,
                Anonymous: D3D11_VIDEO_DECODER_OUTPUT_VIEW_DESC_0 { Texture2D: D3D11_TEX2D_VDOV { ArraySlice: slice } },
            };
            let mut view = None;
            self.video_device.CreateVideoDecoderOutputView(&texture, &view_desc, Some(&mut view))
                .map_err(|e| text(e, "decoder output view"))?;
            views.push(view.ok_or("decoder output view missing")?);
        }

        let (mut luma, mut chroma) = (Vec::new(), Vec::new());
        let (sampled, sampled_slices) = match &copy { Some(c) => (c, 1), None => (&texture, surfaces) };
        for slice in 0..sampled_slices {
            for (plane_format, list) in [(luma_format, &mut luma), (chroma_format, &mut chroma)] {
                let srv_desc = D3D11_SHADER_RESOURCE_VIEW_DESC {
                    Format: plane_format,
                    ViewDimension: D3D11_SRV_DIMENSION_TEXTURE2DARRAY,
                    Anonymous: D3D11_SHADER_RESOURCE_VIEW_DESC_0 {
                        Texture2DArray: D3D11_TEX2D_ARRAY_SRV { MostDetailedMip: 0, MipLevels: 1, FirstArraySlice: slice, ArraySize: 1 },
                    },
                };
                let mut srv = None;
                self.device.CreateShaderResourceView(sampled, Some(&srv_desc), Some(&mut srv))
                    .map_err(|e| text(e, "picture view"))?;
                list.push(srv.ok_or("picture view missing")?);
            }
        }

        let (range, matrix) = dxva::colour_constants(sps.bit_depth_luma, sps.video_full_range_flag, sps.matrix_coeffs);
        let (w, h) = (sps.width as f32, sps.height as f32);
        let constants = Constants {
            uv_scale: [sps.crop_width as f32 / w, sps.crop_height as f32 / h, sps.crop_left as f32 / w, sps.crop_top as f32 / h],
            // Chroma samples sit on the even luma columns (the HEVC default),
            // half a luma pixel left of where a texture puts them.
            chroma: [0.5 / w,
                     0.0,
                     ((sps.crop_left + sps.crop_width) as f32 - 1.0) / w,
                     ((sps.crop_top + sps.crop_height) as f32 - 1.0) / h],
            range,
            matrix,
            solid: [0.486, 0.549, 1.0, 1.0],
        };
        let scale = (self.size.0 as f32 / sps.crop_width as f32).min(self.size.1 as f32 / sps.crop_height as f32);
        self.shared.picture_scale.store(scale.to_bits(), Relaxed);
        log(format!("decoder: {}x{} (visible {}x{}), {} bit, {} surfaces, matrix {}, {} range",
            sps.width, sps.height, sps.crop_width, sps.crop_height, sps.bit_depth_luma, surfaces,
            sps.matrix_coeffs, if sps.video_full_range_flag { "full" } else { "video" }));
        Ok(Decoder {
            key: (sps.width, sps.height, sps.bit_depth_luma, sps.max_dec_pic_buffering_minus1),
            decoder, texture, views, luma, chroma, copy, constants,
            visible: (sps.crop_width, sps.crop_height),
        })
    }

    /// Hands one picture to the hardware decoder.
    unsafe fn decode(&mut self, picture: &PictureOwned) -> Result<(), String> {
        let Some(d) = &self.decoder else { return Err("no decoder".into()) };
        let view = d.views.get(picture.surface as usize).ok_or("surface out of range")?;
        self.reports = self.reports.wrapping_add(1).max(1);
        let params = dxva::pic_params(picture, self.reports);
        let matrices = dxva::qmatrix(picture);
        let context = &self.video_context;

        let mut tries = 0;
        loop {
            match context.DecoderBeginFrame(&d.decoder, view, 0, None) {
                Ok(()) => break,
                Err(e) if e.code() == E_PENDING && tries < 50 => {
                    tries += 1;
                    std::thread::sleep(std::time::Duration::from_millis(1));
                }
                Err(e) => return Err(text(e, "begin frame")),
            }
        }

        let submitted = (|| -> Result<(), String> {
            let mut descs: Vec<D3D11_VIDEO_DECODER_BUFFER_DESC> = Vec::with_capacity(4);
            let mut fill = |kind: D3D11_VIDEO_DECODER_BUFFER_TYPE, bytes: &[u8]| -> Result<(), String> {
                let mut size = 0u32;
                let mut pointer: *mut c_void = std::ptr::null_mut();
                context.GetDecoderBuffer(&d.decoder, kind, &mut size, &mut pointer).map_err(|e| text(e, "decoder buffer"))?;
                let fits = !pointer.is_null() && bytes.len() <= size as usize;
                if fits { std::ptr::copy_nonoverlapping(bytes.as_ptr(), pointer as *mut u8, bytes.len()); }
                context.ReleaseDecoderBuffer(&d.decoder, kind).map_err(|e| text(e, "decoder buffer"))?;
                if !fits { return Err("decoder buffer too small".into()); }
                descs.push(D3D11_VIDEO_DECODER_BUFFER_DESC { BufferType: kind, DataSize: bytes.len() as u32, ..Default::default() });
                Ok(())
            };
            fill(D3D11_VIDEO_DECODER_BUFFER_PICTURE_PARAMETERS,
                 std::slice::from_raw_parts(&params as *const _ as *const u8, std::mem::size_of::<dxva::PicParams>()))?;
            if let Some(matrices) = &matrices {
                fill(D3D11_VIDEO_DECODER_BUFFER_INVERSE_QUANTIZATION_MATRIX,
                     std::slice::from_raw_parts(matrices as *const _ as *const u8, std::mem::size_of::<dxva::Qmatrix>()))?;
            }

            // The compressed picture goes straight into the driver's buffer.
            let mut size = 0u32;
            let mut pointer: *mut c_void = std::ptr::null_mut();
            context.GetDecoderBuffer(&d.decoder, D3D11_VIDEO_DECODER_BUFFER_BITSTREAM, &mut size, &mut pointer)
                .map_err(|e| text(e, "bitstream buffer"))?;
            let packed = if pointer.is_null() { None } else {
                dxva::pack_slices(&picture.slices, std::slice::from_raw_parts_mut(pointer as *mut u8, size as usize))
            };
            context.ReleaseDecoderBuffer(&d.decoder, D3D11_VIDEO_DECODER_BUFFER_BITSTREAM).map_err(|e| text(e, "bitstream buffer"))?;
            let (table, used) = packed.ok_or_else(|| format!("picture larger than the decoder's buffer ({size} bytes)"))?;
            descs.push(D3D11_VIDEO_DECODER_BUFFER_DESC {
                BufferType: D3D11_VIDEO_DECODER_BUFFER_BITSTREAM, DataSize: used as u32, ..Default::default()
            });
            let mut fill = |kind: D3D11_VIDEO_DECODER_BUFFER_TYPE, bytes: &[u8]| -> Result<(), String> {
                let mut size = 0u32;
                let mut pointer: *mut c_void = std::ptr::null_mut();
                context.GetDecoderBuffer(&d.decoder, kind, &mut size, &mut pointer).map_err(|e| text(e, "slice buffer"))?;
                let fits = !pointer.is_null() && bytes.len() <= size as usize;
                if fits { std::ptr::copy_nonoverlapping(bytes.as_ptr(), pointer as *mut u8, bytes.len()); }
                context.ReleaseDecoderBuffer(&d.decoder, kind).map_err(|e| text(e, "slice buffer"))?;
                if !fits { return Err("slice buffer too small".into()); }
                descs.push(D3D11_VIDEO_DECODER_BUFFER_DESC { BufferType: kind, DataSize: bytes.len() as u32, ..Default::default() });
                Ok(())
            };
            fill(D3D11_VIDEO_DECODER_BUFFER_SLICE_CONTROL,
                 std::slice::from_raw_parts(table.as_ptr() as *const u8, table.len() * std::mem::size_of::<dxva::SliceShort>()))?;
            context.SubmitDecoderBuffers(&d.decoder, &descs).map_err(|e| text(e, "submit"))
        })();

        let ended = context.DecoderEndFrame(&d.decoder).map_err(|e| text(e, "end frame"));
        submitted.and(ended)
    }

    /// Decodes and shows one access unit. `Ok(false)`: a key frame is needed.
    pub fn frame(&mut self, data: &[u8]) -> Result<bool, String> {
        unsafe {
            if let Some(sps) = self.tracker.peek_sps(data) {
                let key = (sps.width, sps.height, sps.bit_depth_luma, sps.max_dec_pic_buffering_minus1);
                if self.decoder.as_ref().map(|d| d.key) != Some(key) {
                    self.decoder = None;
                    self.shown = None;
                    let decoder = self.create_decoder(&sps)?;
                    self.tracker.set_surfaces(decoder.views.len() as u8);
                    self.decoder = Some(decoder);
                }
            }
            if self.decoder.is_none() { return Ok(false); }
            let picture = match self.tracker.step(data) {
                Ok(Step::Picture(picture)) => picture,
                Ok(Step::Broken(why)) => {
                    if why != hevc::WAITING_FOR_KEY { self.note(format!("stream: {why}")); }
                    return Ok(false);
                }
                Ok(Step::Nothing) => return Ok(false),
                Err(error) => {
                    self.note(format!("stream: {}", error.0));
                    self.tracker.reset();
                    return Ok(false);
                }
            };
            if let Err(error) = self.decode(&picture) {
                self.note(format!("decode: {error}"));
                self.tracker.reset();
                self.device.GetDeviceRemovedReason().map_err(|e| text(e, "graphics device lost"))?;
                return Ok(false);
            }
            self.shown = Some(picture.surface);
            self.draw()?;
            Ok(true)
        }
    }

    /// Draws the newest picture (or black) and puts it on the monitor now.
    pub fn draw(&mut self) -> Result<(), String> {
        unsafe {
            let context = &self.context;
            let (width, height) = (self.size.0 as f32, self.size.1 as f32);
            context.OMSetRenderTargets(Some(&[Some(self.target.clone())]), None);
            context.RSSetState(&self.raster);
            context.IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            context.IASetInputLayout(None);
            context.VSSetShader(&self.vertex_shader, None);
            context.PSSetConstantBuffers(0, Some(&[Some(self.constant_buffer.clone())]));

            let mut constants = Constants::default();
            let mut drawn = false;
            if let (Some(d), Some(surface)) = (&self.decoder, self.shown) {
                constants = d.constants;
                let index = match &d.copy {
                    Some(copy) => {
                        context.CopySubresourceRegion(copy, 0, 0, 0, 0, &d.texture, surface as u32, None);
                        0
                    }
                    None => surface as usize,
                };
                // Fit the picture in the window, keeping its shape.
                let scale = (width / d.visible.0 as f32).min(height / d.visible.1 as f32);
                let (w, h) = ((d.visible.0 as f32 * scale).round(), (d.visible.1 as f32 * scale).round());
                let exact = w == d.visible.0 as f32 && h == d.visible.1 as f32;
                if w < width || h < height {
                    context.ClearRenderTargetView(&self.target, &[0.0, 0.0, 0.0, 1.0]);
                }
                context.RSSetViewports(Some(&[D3D11_VIEWPORT {
                    TopLeftX: ((width - w) / 2.0).floor(), TopLeftY: ((height - h) / 2.0).floor(),
                    Width: w, Height: h, MinDepth: 0.0, MaxDepth: 1.0,
                }]));
                context.UpdateSubresource(&self.constant_buffer, 0, None, &constants as *const _ as *const c_void, 0, 0);
                context.PSSetShader(&self.pixel_shader, None);
                context.PSSetShaderResources(0, Some(&[Some(d.luma[index].clone()), Some(d.chroma[index].clone())]));
                let luma_sampler = if exact { &self.point } else { &self.linear };
                context.PSSetSamplers(0, Some(&[Some(luma_sampler.clone()), Some(self.linear.clone())]));
                context.Draw(3, 0);
                // Let go of the picture so the decoder may write to it again.
                context.PSSetShaderResources(0, Some(&[None, None]));
                drawn = true;
            }
            if !drawn { context.ClearRenderTargetView(&self.target, &[0.0, 0.0, 0.0, 1.0]); }

            // The line that fills while the pointer rests against the top edge.
            let since = self.shared.dwell_since.load(Relaxed);
            if since != 0 && self.shared.config.primary {
                let progress = ((self.shared.now_ms() - since as f64) / crate::DWELL_MS).clamp(0.0, 1.0) as f32;
                let full = (132.0 * (height / 1080.0).max(1.0)).round();
                let line = (full * progress).round();
                if line >= 1.0 {
                    constants.solid = [0.486, 0.549, 1.0, 1.0];
                    context.UpdateSubresource(&self.constant_buffer, 0, None, &constants as *const _ as *const c_void, 0, 0);
                    context.RSSetViewports(Some(&[D3D11_VIEWPORT {
                        TopLeftX: ((width - line) / 2.0).floor(), TopLeftY: 0.0,
                        Width: line, Height: (2.0 * (height / 1080.0).max(1.0)).round(), MinDepth: 0.0, MaxDepth: 1.0,
                    }]));
                    context.PSSetShader(&self.solid_shader, None);
                    context.Draw(3, 0);
                }
            }

            let flags = if self.tearing { DXGI_PRESENT_ALLOW_TEARING } else { DXGI_PRESENT(0) };
            let result = self.swap.Present(0, flags);
            if result == DXGI_ERROR_DEVICE_REMOVED || result == DXGI_ERROR_DEVICE_RESET {
                return Err("the graphics device was lost".into());
            }
            Ok(())
        }
    }
}
