use std::collections::{BTreeMap, VecDeque};
use std::ptr::NonNull;
use std::sync::Mutex;

use rav1d::include::dav1d::data::Dav1dData;
use rav1d::include::dav1d::dav1d::{Dav1dContext, Dav1dSettings};
use rav1d::include::dav1d::headers::DAV1D_PIXEL_LAYOUT_I420;
use rav1d::include::dav1d::picture::Dav1dPicture;
use rav1d::src::lib::{dav1d_close, dav1d_data_create, dav1d_data_unref, dav1d_default_settings, dav1d_flush, dav1d_get_picture, dav1d_open, dav1d_picture_unref, dav1d_send_data};
use windows::Win32::Foundation::{CLASS_E_NOAGGREGATION, E_FAIL, E_NOTIMPL, E_POINTER, HANDLE};
use windows::Win32::Graphics::Direct3D11::{D3D11_CPU_ACCESS_WRITE, D3D11_MAP_WRITE, D3D11_MAPPED_SUBRESOURCE, D3D11_TEXTURE2D_DESC, D3D11_USAGE_DEFAULT, D3D11_USAGE_STAGING, ID3D11Device, ID3D11Texture2D};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_NV12, DXGI_SAMPLE_DESC};
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::{IClassFactory, IClassFactory_Impl};
use windows::core::{BOOL, Error, GUID, IUnknown, Interface, Ref, Result, w};
use windows_core::implement;

const AGAIN: i32 = -11;
const POOL_INITIAL: u32 = 4;
const POOL_MAXIMUM: u32 = 32;

#[implement(IClassFactory)]
struct Factory;

impl IClassFactory_Impl for Factory_Impl {
    fn CreateInstance(&self, outer: Ref<'_, IUnknown>, iid: *const GUID, object: *mut *mut core::ffi::c_void) -> Result<()> {
        if outer.is_some() {
            return Err(CLASS_E_NOAGGREGATION.into());
        }

        let decoder: IMFTransform = Decoder::new()?.into();

        unsafe { decoder.query(iid, object).ok() }
    }

    fn LockServer(&self, _lock: BOOL) -> Result<()> {
        Ok(())
    }
}

pub fn register() -> Result<()> {
    let factory: IClassFactory = Factory.into();
    let input = [MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: MFVideoFormat_AV1 }];
    let output = [MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: MFVideoFormat_NV12 }];

    unsafe { MFTRegisterLocal(&factory, &MFT_CATEGORY_VIDEO_DECODER, w!("MiniRec AV1 Decoder"), MFT_ENUM_FLAG_SYNCMFT.0 as u32, Some(&input), Some(&output)) }
}

struct Context(Dav1dContext);

unsafe impl Send for Context {}

impl Context {
    fn open() -> Result<Self> {
        unsafe {
            let mut settings: Dav1dSettings = std::mem::zeroed();
            let mut context = None;

            dav1d_default_settings(NonNull::from(&mut settings));
            check(dav1d_open(Some(NonNull::from(&mut context)), Some(NonNull::from(&settings))).0, "open the AV1 decoder")?;

            context.map(Self).ok_or_else(|| Error::new(E_FAIL, "The AV1 decoder did not start"))
        }
    }

    fn next_picture(&self) -> Result<Option<Picture>> {
        let mut picture = Picture(unsafe { std::mem::zeroed() });

        match unsafe { dav1d_get_picture(Some(self.0), Some(NonNull::from(&mut picture.0))) }.0 {
            0 => Ok(Some(picture)),
            AGAIN => Ok(None),
            code => Err(decode_error(code, "read a decoded AV1 frame")),
        }
    }
}

impl Drop for Context {
    fn drop(&mut self) {
        let mut context = Some(self.0);

        unsafe { dav1d_close(Some(NonNull::from(&mut context))) };
    }
}

struct Picture(Dav1dPicture);

impl Drop for Picture {
    fn drop(&mut self) {
        unsafe { dav1d_picture_unref(Some(NonNull::from(&mut self.0))) };
    }
}

struct Data(Dav1dData);

impl Drop for Data {
    fn drop(&mut self) {
        unsafe { dav1d_data_unref(Some(NonNull::from(&mut self.0))) };
    }
}

struct Gpu {
    manager:   IMFDXGIDeviceManager,
    handle:    HANDLE,
    allocator: Option<IMFVideoSampleAllocatorEx>,
    staging:   Option<ID3D11Texture2D>,
}

impl Gpu {
    fn new(manager: IMFDXGIDeviceManager) -> Result<Self> {
        let handle = unsafe { manager.OpenDeviceHandle()? };

        Ok(Self { manager, handle, allocator: None, staging: None })
    }

    fn reset(&mut self) -> Result<()> {
        if let Some(allocator) = self.allocator.take() {
            unsafe { allocator.UninitializeSampleAllocator()? };
        }

        self.staging = None;
        Ok(())
    }

    fn upload(&mut self, media: &IMFMediaType, bind_flags: u32, width: u32, height: u32, fill: impl FnOnce(&mut [u8], usize)) -> Result<IMFSample> {
        if self.allocator.is_none() {
            self.allocator = Some(allocator(&self.manager, media, bind_flags)?);
        }

        let device: ID3D11Device = unsafe {
            let mut raw = std::ptr::null_mut();

            self.manager.LockDevice(self.handle, &ID3D11Device::IID, &mut raw, true)?;
            ID3D11Device::from_raw(raw)
        };
        let uploaded = self.copy_to_texture(&device, width, height, fill);
        let unlocked = unsafe { self.manager.UnlockDevice(self.handle, false) };

        uploaded.and_then(|sample| unlocked.map(|()| sample))
    }

    fn copy_to_texture(&mut self, device: &ID3D11Device, width: u32, height: u32, fill: impl FnOnce(&mut [u8], usize)) -> Result<IMFSample> {
        let allocator = self.allocator.as_ref().ok_or_else(|| Error::new(E_FAIL, "The AV1 frame pool is missing"))?;

        unsafe {
            if self.staging.is_none() {
                let desc = D3D11_TEXTURE2D_DESC {
                    Width:          width,
                    Height:         height,
                    MipLevels:      1,
                    ArraySize:      1,
                    Format:         DXGI_FORMAT_NV12,
                    SampleDesc:     DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                    Usage:          D3D11_USAGE_STAGING,
                    BindFlags:      0,
                    CPUAccessFlags: D3D11_CPU_ACCESS_WRITE.0 as u32,
                    MiscFlags:      0,
                };
                let mut staging = None;

                device.CreateTexture2D(&desc, None, Some(&mut staging))?;
                self.staging = Some(staging.ok_or_else(|| Error::new(E_FAIL, "CreateTexture2D returned no texture"))?);
            }

            let staging = self.staging.as_ref().ok_or_else(|| Error::new(E_FAIL, "The AV1 upload texture is missing"))?;
            let context = device.GetImmediateContext()?;
            let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();

            context.Map(staging, 0, D3D11_MAP_WRITE, 0, Some(&mut mapped))?;

            let pitch = mapped.RowPitch as usize;

            fill(std::slice::from_raw_parts_mut(mapped.pData.cast::<u8>(), pitch * height as usize * 3 / 2), pitch);
            context.Unmap(staging, 0);

            let sample = allocator.AllocateSample()?;
            let buffer = sample.GetBufferByIndex(0)?;
            let surface: IMFDXGIBuffer = buffer.cast()?;
            let texture: ID3D11Texture2D = {
                let mut raw = std::ptr::null_mut();

                surface.GetResource(&ID3D11Texture2D::IID, &mut raw)?;
                ID3D11Texture2D::from_raw(raw)
            };

            context.CopySubresourceRegion(&texture, surface.GetSubresourceIndex()?, 0, 0, 0, staging, 0, None);
            buffer.SetCurrentLength(width * height * 3 / 2)?;
            Ok(sample)
        }
    }
}

impl Drop for Gpu {
    fn drop(&mut self) {
        _ = self.reset();
        _ = unsafe { self.manager.CloseDeviceHandle(self.handle) };
    }
}

fn allocator(manager: &IMFDXGIDeviceManager, media: &IMFMediaType, bind_flags: u32) -> Result<IMFVideoSampleAllocatorEx> {
    unsafe {
        let allocator: IMFVideoSampleAllocatorEx = {
            let mut raw = std::ptr::null_mut();

            MFCreateVideoSampleAllocatorEx(&IMFVideoSampleAllocatorEx::IID, &mut raw)?;
            IMFVideoSampleAllocatorEx::from_raw(raw)
        };
        let settings = attributes()?;

        settings.SetUINT32(&MF_SA_D3D11_BINDFLAGS, bind_flags)?;
        settings.SetUINT32(&MF_SA_D3D11_USAGE, D3D11_USAGE_DEFAULT.0 as u32)?;
        allocator.SetDirectXManager(manager)?;
        allocator.InitializeSampleAllocatorEx(POOL_INITIAL, POOL_MAXIMUM, &settings, media)?;
        Ok(allocator)
    }
}

fn attributes() -> Result<IMFAttributes> {
    let mut attributes = None;

    unsafe { MFCreateAttributes(&mut attributes, 2)? };
    attributes.ok_or_else(|| Error::new(E_FAIL, "MFCreateAttributes returned no attributes"))
}

struct State {
    context:        Option<Context>,
    input:          Option<IMFMediaType>,
    output:         Option<IMFMediaType>,
    width:          u32,
    height:         u32,
    ready:          VecDeque<IMFSample>,
    sources:        BTreeMap<i64, IMFAttributes>,
    primed:         bool,
    gpu:            Option<Gpu>,
    out_attributes: IMFAttributes,
}

unsafe impl Send for State {}

#[implement(IMFTransform)]
struct Decoder {
    state:      Mutex<State>,
    attributes: IMFAttributes,
}

impl Decoder {
    fn new() -> Result<Self> {
        let transform = attributes()?;
        let state = State { context: None, input: None, output: None, width: 0, height: 0, ready: VecDeque::new(), sources: BTreeMap::new(), primed: false, gpu: None, out_attributes: attributes()? };

        unsafe { transform.SetUINT32(&MF_SA_D3D11_AWARE, 1)? };
        Ok(Self { state: Mutex::new(state), attributes: transform })
    }

    fn with<R>(&self, f: impl FnOnce(&mut State) -> Result<R>) -> Result<R> {
        let mut state = self.state.lock().map_err(|_| Error::new(E_FAIL, "The AV1 decoder state was poisoned"))?;

        f(&mut state)
    }
}

impl State {
    fn frame_bytes(&self) -> u32 {
        self.width * self.height * 3 / 2
    }

    fn decode(&mut self, sample: &IMFSample) -> Result<()> {
        let context = self.context.as_ref().ok_or(MF_E_TRANSFORM_TYPE_NOT_SET)?.0;
        let mut data = Data(unsafe { std::mem::zeroed() });

        unsafe {
            let buffer = sample.ConvertToContiguousBuffer()?;
            let (mut bytes, mut length) = (std::ptr::null_mut(), 0u32);

            buffer.Lock(&mut bytes, None, Some(&mut length))?;

            let target = dav1d_data_create(Some(NonNull::from(&mut data.0)), length as usize);
            let copied = match target.is_null() {
                true => Err(Error::new(E_FAIL, "The AV1 decoder could not allocate input memory")),
                false => {
                    std::ptr::copy_nonoverlapping(bytes, target, length as usize);
                    Ok(())
                }
            };

            buffer.Unlock()?;
            copied?;
            data.0.m.timestamp = sample.GetSampleTime()?;

            let source = attributes()?;

            sample.CopyAllItems(&source)?;
            self.sources.insert(data.0.m.timestamp, source);

            if let Ok(duration) = sample.GetSampleDuration() {
                data.0.m.duration = duration;
            }
        }

        while data.0.sz > 0 {
            let sent = unsafe { dav1d_send_data(Some(context), Some(NonNull::from(&mut data.0))) }.0;

            if sent != 0 && sent != AGAIN {
                return Err(decode_error(sent, "decode AV1 data"));
            }

            self.take_picture()?;
        }

        if !self.primed {
            self.drain()?;
            self.primed = true;
        }

        Ok(())
    }

    fn take_picture(&mut self) -> Result<bool> {
        let Some(picture) = self.context.as_ref().ok_or(MF_E_TRANSFORM_TYPE_NOT_SET)?.next_picture()? else {
            return Ok(false);
        };
        let timestamp = picture.0.m.timestamp;
        let source = self.sources.remove(&timestamp).ok_or_else(|| Error::new(E_FAIL, format!("The AV1 decoder returned a frame at {timestamp} that was never sent")))?;
        let sample = self.to_sample(&picture)?;

        self.sources = self.sources.split_off(&timestamp);

        unsafe {
            source.CopyAllItems(&sample)?;
            sample.SetUINT32(&MFSampleExtension_CleanPoint, 1)?;
        }

        self.ready.push_back(sample);
        Ok(true)
    }

    fn drain(&mut self) -> Result<()> {
        while self.take_picture()? {}

        Ok(())
    }

    fn to_sample(&mut self, picture: &Picture) -> Result<IMFSample> {
        let p = &picture.0;

        if (p.p.w as u32, p.p.h as u32) != (self.width, self.height) {
            return Err(Error::new(MF_E_UNSUPPORTED_FORMAT, format!("The AV1 video changes size from {}x{} to {}x{}", self.width, self.height, p.p.w, p.p.h)));
        }

        if p.p.layout != DAV1D_PIXEL_LAYOUT_I420 {
            return Err(Error::new(MF_E_UNSUPPORTED_FORMAT, "Only AV1 videos with 4:2:0 color are supported"));
        }

        let [Some(luma), Some(blue), Some(red)] = p.data else {
            return Err(Error::new(E_POINTER, "The AV1 decoder returned a frame without pixels"));
        };
        let (width, height) = (self.width, self.height);
        let fill = |frame: &mut [u8], pitch: usize| unsafe { fill_nv12(p, [luma, blue, red], frame, pitch) };
        let sample = match &mut self.gpu {
            Some(gpu) => {
                let media = self.output.as_ref().ok_or(MF_E_TRANSFORM_TYPE_NOT_SET)?;
                let bind_flags = unsafe { self.out_attributes.GetUINT32(&MF_SA_D3D11_BINDFLAGS) }.unwrap_or(0);

                gpu.upload(media, bind_flags, width, height, fill)?
            }
            None => unsafe {
                let size = width * height * 3 / 2;
                let buffer = MFCreateMemoryBuffer(size)?;
                let mut target = std::ptr::null_mut();

                buffer.Lock(&mut target, None, None)?;
                fill(std::slice::from_raw_parts_mut(target, size as usize), width as usize);
                buffer.Unlock()?;
                buffer.SetCurrentLength(size)?;

                let sample = MFCreateSample()?;

                sample.AddBuffer(&buffer)?;
                sample
            },
        };

        unsafe {
            sample.SetSampleTime(p.m.timestamp)?;

            if p.m.duration > 0 {
                sample.SetSampleDuration(p.m.duration)?;
            }
        }

        Ok(sample)
    }

    fn restart(&mut self, context: Option<Context>, input: Option<IMFMediaType>, width: u32, height: u32) -> Result<()> {
        if let Some(gpu) = &mut self.gpu {
            gpu.reset()?;
        }

        self.context = context;
        self.input = input;
        self.output = None;
        self.width = width;
        self.height = height;
        self.ready.clear();
        self.sources.clear();
        self.primed = false;
        Ok(())
    }

    fn output_type(&self) -> Result<IMFMediaType> {
        let input = self.input.as_ref().ok_or(MF_E_TRANSFORM_TYPE_NOT_SET)?;

        unsafe {
            let output = MFCreateMediaType()?;

            output.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            output.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12)?;
            output.SetUINT64(&MF_MT_FRAME_SIZE, (u64::from(self.width) << 32) | u64::from(self.height))?;

            for key in [&MF_MT_FRAME_RATE, &MF_MT_PIXEL_ASPECT_RATIO] {
                if let Ok(value) = input.GetUINT64(key) {
                    output.SetUINT64(key, value)?;
                }
            }

            output.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            output.SetUINT32(&MF_MT_ALL_SAMPLES_INDEPENDENT, 1)?;
            output.SetUINT32(&MF_MT_FIXED_SIZE_SAMPLES, 1)?;
            output.SetUINT32(&MF_MT_SAMPLE_SIZE, self.frame_bytes())?;
            output.SetUINT32(&MF_MT_DEFAULT_STRIDE, self.width)?;
            Ok(output)
        }
    }
}

impl IMFTransform_Impl for Decoder_Impl {
    fn GetStreamLimits(&self, input_minimum: *mut u32, input_maximum: *mut u32, output_minimum: *mut u32, output_maximum: *mut u32) -> Result<()> {
        unsafe {
            *input_minimum = 1;
            *input_maximum = 1;
            *output_minimum = 1;
            *output_maximum = 1;
        }

        Ok(())
    }

    fn GetStreamCount(&self, inputs: *mut u32, outputs: *mut u32) -> Result<()> {
        unsafe {
            *inputs = 1;
            *outputs = 1;
        }

        Ok(())
    }

    fn GetStreamIDs(&self, _input_size: u32, _input_ids: *mut u32, _output_size: u32, _output_ids: *mut u32) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn GetInputStreamInfo(&self, stream: u32, info: *mut MFT_INPUT_STREAM_INFO) -> Result<()> {
        check_stream(stream)?;
        unsafe { *info = MFT_INPUT_STREAM_INFO { dwFlags: MFT_INPUT_STREAM_WHOLE_SAMPLES.0 as u32, ..Default::default() } };
        Ok(())
    }

    fn GetOutputStreamInfo(&self, stream: u32) -> Result<MFT_OUTPUT_STREAM_INFO> {
        check_stream(stream)?;

        let flags = MFT_OUTPUT_STREAM_WHOLE_SAMPLES.0 | MFT_OUTPUT_STREAM_SINGLE_SAMPLE_PER_BUFFER.0 | MFT_OUTPUT_STREAM_FIXED_SAMPLE_SIZE.0 | MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0;

        self.with(|state| Ok(MFT_OUTPUT_STREAM_INFO { dwFlags: flags as u32, cbSize: state.frame_bytes(), cbAlignment: 0 }))
    }

    fn GetAttributes(&self) -> Result<IMFAttributes> {
        Ok(self.attributes.clone())
    }

    fn GetInputStreamAttributes(&self, _stream: u32) -> Result<IMFAttributes> {
        Err(E_NOTIMPL.into())
    }

    fn GetOutputStreamAttributes(&self, stream: u32) -> Result<IMFAttributes> {
        check_stream(stream)?;
        self.with(|state| Ok(state.out_attributes.clone()))
    }

    fn DeleteInputStream(&self, _stream: u32) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn AddInputStreams(&self, _count: u32, _ids: *const u32) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn GetInputAvailableType(&self, stream: u32, index: u32) -> Result<IMFMediaType> {
        check_stream(stream)?;

        if index > 0 {
            return Err(MF_E_NO_MORE_TYPES.into());
        }

        unsafe {
            let input = MFCreateMediaType()?;

            input.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            input.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_AV1)?;
            Ok(input)
        }
    }

    fn GetOutputAvailableType(&self, stream: u32, index: u32) -> Result<IMFMediaType> {
        check_stream(stream)?;

        if index > 0 {
            return Err(MF_E_NO_MORE_TYPES.into());
        }

        self.with(|state| state.output_type())
    }

    fn SetInputType(&self, stream: u32, media: Ref<'_, IMFMediaType>, flags: u32) -> Result<()> {
        check_stream(stream)?;

        let test_only = flags & MFT_SET_TYPE_TEST_ONLY.0 as u32 != 0;
        let Some(media) = media.as_ref() else {
            return match test_only {
                true => Ok(()),
                false => self.with(|state| state.restart(None, None, 0, 0)),
            };
        };
        let (width, height) = unsafe {
            if media.GetGUID(&MF_MT_MAJOR_TYPE)? != MFMediaType_Video || media.GetGUID(&MF_MT_SUBTYPE)? != MFVideoFormat_AV1 {
                return Err(MF_E_INVALIDMEDIATYPE.into());
            }

            let size = media.GetUINT64(&MF_MT_FRAME_SIZE).map_err(|_| Error::from(MF_E_INVALIDMEDIATYPE))?;

            ((size >> 32) as u32, size as u32)
        };

        if width == 0 || height == 0 || width % 2 != 0 || height % 2 != 0 {
            return Err(MF_E_INVALIDMEDIATYPE.into());
        }

        if test_only {
            return Ok(());
        }

        let context = Context::open()?;

        self.with(|state| state.restart(Some(context), Some(media.clone()), width, height))
    }

    fn SetOutputType(&self, stream: u32, media: Ref<'_, IMFMediaType>, flags: u32) -> Result<()> {
        check_stream(stream)?;

        self.with(|state| {
            let Some(media) = media.as_ref() else {
                state.output = None;
                return match &mut state.gpu {
                    Some(gpu) => gpu.reset(),
                    None => Ok(()),
                };
            };

            state.input.as_ref().ok_or(MF_E_TRANSFORM_TYPE_NOT_SET)?;

            let matches = unsafe { media.GetGUID(&MF_MT_SUBTYPE)? == MFVideoFormat_NV12 && media.GetUINT64(&MF_MT_FRAME_SIZE)? == (u64::from(state.width) << 32) | u64::from(state.height) };

            if !matches {
                return Err(MF_E_INVALIDMEDIATYPE.into());
            }

            if flags & MFT_SET_TYPE_TEST_ONLY.0 as u32 == 0 {
                state.output = Some(media.clone());

                if let Some(gpu) = &mut state.gpu {
                    gpu.reset()?;
                }
            }

            Ok(())
        })
    }

    fn GetInputCurrentType(&self, stream: u32) -> Result<IMFMediaType> {
        check_stream(stream)?;
        self.with(|state| state.input.clone().ok_or(MF_E_TRANSFORM_TYPE_NOT_SET.into()))
    }

    fn GetOutputCurrentType(&self, stream: u32) -> Result<IMFMediaType> {
        check_stream(stream)?;
        self.with(|state| state.output.clone().ok_or(MF_E_TRANSFORM_TYPE_NOT_SET.into()))
    }

    fn GetInputStatus(&self, stream: u32) -> Result<u32> {
        check_stream(stream)?;
        self.with(|state| Ok(if state.ready.is_empty() { MFT_INPUT_STATUS_ACCEPT_DATA.0 as u32 } else { 0 }))
    }

    fn GetOutputStatus(&self) -> Result<u32> {
        self.with(|state| Ok(if state.ready.is_empty() { 0 } else { MFT_OUTPUT_STATUS_SAMPLE_READY.0 as u32 }))
    }

    fn SetOutputBounds(&self, _lower: i64, _upper: i64) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn ProcessEvent(&self, _stream: u32, _event: Ref<'_, IMFMediaEvent>) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn ProcessMessage(&self, message: MFT_MESSAGE_TYPE, param: usize) -> Result<()> {
        match message {
            MFT_MESSAGE_COMMAND_FLUSH => self.with(|state| {
                state.ready.clear();
                state.primed = false;
                state.sources.clear();

                if let Some(context) = &state.context {
                    unsafe { dav1d_flush(context.0) };
                }

                Ok(())
            }),
            MFT_MESSAGE_COMMAND_DRAIN => self.with(State::drain),
            MFT_MESSAGE_SET_D3D_MANAGER => {
                let pointer = param as *mut core::ffi::c_void;
                let manager = match pointer.is_null() {
                    true => None,
                    false => Some(unsafe { IUnknown::from_raw_borrowed(&pointer) }.ok_or(E_POINTER)?.cast::<IMFDXGIDeviceManager>()?),
                };
                let gpu = manager.map(Gpu::new).transpose()?;

                self.with(|state| {
                    state.gpu = gpu;
                    Ok(())
                })
            }
            _ => Ok(()),
        }
    }

    fn ProcessInput(&self, stream: u32, sample: Ref<'_, IMFSample>, _flags: u32) -> Result<()> {
        check_stream(stream)?;

        let sample = sample.as_ref().ok_or(E_POINTER)?;

        self.with(|state| {
            if !state.ready.is_empty() {
                return Err(MF_E_NOTACCEPTING.into());
            }

            state.decode(sample)
        })
    }

    fn ProcessOutput(&self, _flags: u32, count: u32, buffers: *mut MFT_OUTPUT_DATA_BUFFER, status: *mut u32) -> Result<()> {
        if count != 1 || buffers.is_null() || status.is_null() {
            return Err(E_POINTER.into());
        }

        self.with(|state| {
            let sample = state.ready.pop_front().ok_or(MF_E_TRANSFORM_NEED_MORE_INPUT)?;

            unsafe {
                let buffer = &mut *buffers;

                buffer.pSample = std::mem::ManuallyDrop::new(Some(sample));
                buffer.dwStatus = if state.ready.is_empty() { 0 } else { MFT_OUTPUT_DATA_BUFFER_INCOMPLETE.0 as u32 };
                *status = 0;
            }

            Ok(())
        })
    }
}

fn check_stream(stream: u32) -> Result<()> {
    match stream {
        0 => Ok(()),
        _ => Err(MF_E_INVALIDSTREAMNUMBER.into()),
    }
}

fn check(code: i32, action: &str) -> Result<()> {
    match code {
        0 => Ok(()),
        code => Err(decode_error(code, action)),
    }
}

fn decode_error(code: i32, action: &str) -> Error {
    Error::new(E_FAIL, format!("Could not {action} (error {code})"))
}

unsafe fn fill_nv12(p: &Dav1dPicture, [luma, blue, red]: [NonNull<core::ffi::c_void>; 3], frame: &mut [u8], pitch: usize) {
    let (width, height) = (p.p.w as usize, p.p.h as usize);
    let (luma_stride, chroma_stride) = (p.stride[0] as usize, p.stride[1] as usize);
    let shift = (p.p.bpc - 8) as u32;
    let wide = p.p.bpc > 8;
    let (luma_plane, chroma_plane) = frame.split_at_mut(pitch * height);
    let pixel = |plane: NonNull<core::ffi::c_void>, stride: usize, row: usize, column: usize| -> u8 {
        match wide {
            true => unsafe { (*plane.as_ptr().cast::<u8>().add(row * stride).cast::<u16>().add(column) >> shift) as u8 },
            false => unsafe { *plane.as_ptr().cast::<u8>().add(row * stride + column) },
        }
    };

    for row in 0..height {
        let line = &mut luma_plane[row * pitch..][..width];

        match wide {
            true => line.iter_mut().enumerate().for_each(|(column, value)| *value = pixel(luma, luma_stride, row, column)),
            false => line.copy_from_slice(unsafe { std::slice::from_raw_parts(luma.as_ptr().cast::<u8>().add(row * luma_stride), width) }),
        }
    }

    for row in 0..height / 2 {
        let line = &mut chroma_plane[row * pitch..][..width];

        match wide {
            true => line.chunks_exact_mut(2).enumerate().for_each(|(column, pair)| {
                pair[0] = pixel(blue, chroma_stride, row, column);
                pair[1] = pixel(red, chroma_stride, row, column);
            }),
            false => {
                let blue_row = unsafe { std::slice::from_raw_parts(blue.as_ptr().cast::<u8>().add(row * chroma_stride), width / 2) };
                let red_row = unsafe { std::slice::from_raw_parts(red.as_ptr().cast::<u8>().add(row * chroma_stride), width / 2) };

                line.chunks_exact_mut(2).zip(blue_row.iter().zip(red_row)).for_each(|(pair, (&b, &r))| {
                    pair[0] = b;
                    pair[1] = r;
                });
            }
        }
    }
}
