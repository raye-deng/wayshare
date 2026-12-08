//! Single-display macOS host for the Apple RFB and High Performance media layers.

use std::{
    collections::{BTreeSet, HashMap},
    ffi::{c_int, c_void},
    net::{IpAddr, SocketAddr, UdpSocket},
    ptr::NonNull,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use tracing::{info, warn};

use crate::{
    audio::macos::AudioParams,
    display::apple::{DisplayRequest, RequestedMode},
    hp::{
        negotiation::{self, Answer, AnswerParams, Offer},
        packetizer::{Packetizer, PacketizerConfig, rtp_timestamp},
        rtcp::{self, RtcpEvent},
        srtp::{self, SrtpContext},
    },
    input::{InputFactory, InputSink, ScrollEvent},
    rfb::{
        AppliedDisplay, DisplayControl, SessionId,
        media::{HpBackend, KEY_LEN, MediaAnswer, MediaPorts, MediaStreamConfig},
        session::canonical_ip,
    },
    source::{CursorImage, CursorSource, CursorSourceFactory, Frame, FrameSource, FrameSourceFactory},
};

unsafe extern "C" {
    fn ws_macos_arrow(pixels: *mut u32, count: usize, geometry: *mut u16) -> c_int;
    fn ws_screen_allowed() -> c_int;
    fn ws_input_allowed() -> c_int;
    fn ws_virtual_create(serial: u32, id: *mut u32) -> *mut c_void;
    fn ws_virtual_mode(handle: *mut c_void, width: u32, height: u32, scale: u32, old_width: u32, old_height: u32) -> c_int;
    fn ws_virtual_destroy(handle: *mut c_void);
    fn ws_virtual_visible_surfaces(display: u32, counts: *mut u32);
    fn ws_virtual_make_primary(display: u32) -> *mut c_void;
    fn ws_virtual_restore_primary(layout: *mut c_void);
    fn ws_virtual_audio_display(layout: *mut c_void) -> u32;
    fn ws_virtual_resize_primary(handle: *mut c_void, layout: *mut c_void, width: u32, height: u32,
                                 scale: u32, old_width: u32, old_height: u32) -> c_int;
    fn ws_virtual_current(handle: *mut c_void, geometry: *mut u32) -> c_int;
    fn ws_display() -> u32;
    fn ws_display_size(display: u32, width: *mut u32, height: *mut u32);
    fn ws_capture(display: u32, pixels: *mut u32, width: usize, height: usize, exact: c_int) -> c_int;
    fn ws_encoder_new(w: c_int, h: c_int, bitrate: c_int) -> *mut c_void;
    fn ws_encoder_free(encoder: *mut c_void);
    fn ws_encode(
        encoder: *mut c_void,
        display: u32,
        refresh: c_int,
        output: unsafe extern "C" fn(*mut c_void, *const u8, usize),
        ctx: *mut c_void,
    ) -> c_int;
    fn ws_video_start(display: u32, width: usize, height: usize) -> *mut c_void;
    fn ws_video_stop(capture: *mut c_void);
    fn ws_encode_video(
        encoder: *mut c_void,
        capture: *mut c_void,
        refresh: c_int,
        output: unsafe extern "C" fn(*mut c_void, *const u8, usize),
        ctx: *mut c_void,
    ) -> c_int;
    fn ws_key(code: u16, down: c_int);
    fn ws_pointer(display: u32, x: f64, y: f64, old: u8, buttons: u8, click_count: u8);
    fn ws_scroll(x: i32, y: i32);
}

type Extent = (u16, u16);
const PERIOD: Duration = Duration::from_millis(33);

#[derive(Clone, Copy)]
pub struct Display {
    id: u32,
    extent: Extent,
}

impl Display {
    pub fn primary() -> Result<Self> {
        // Core Graphics returns scalar IDs and writes the two caller-owned dimensions.
        ensure!(unsafe { ws_screen_allowed() } != 0, "grant Screen Recording access to wayshare");
        let id = unsafe { ws_display() };
        let (mut w, mut h) = (0, 0);
        unsafe { ws_display_size(id, &mut w, &mut h) };
        ensure!(w >= 2 && h >= 2, "no usable primary display");
        let scale = (1280.0 / f64::from(w)).min(720.0 / f64::from(h)).min(1.0);
        let dim = |v: u32| ((f64::from(v) * scale) as u16).max(2) & !1;
        Ok(Self { id, extent: (dim(w), dim(h)) })
    }

    pub fn capture_factory(self) -> FrameSourceFactory {
        Arc::new(move || {
            let (width, height) = self.extent;
            // Capture begins in the authenticated session's frame loop.
            Ok(Box::new(Capture {
                display: self,
                exact: false,
                frame: Frame { width, height, pixels: vec![0; usize::from(width) * usize::from(height)] },
                scratch: Vec::new(),
                damage: Vec::new(),
                last: Instant::now() - PERIOD,
            }))
        })
    }

    pub fn input_factory(self) -> Result<InputFactory> {
        ensure!(unsafe { ws_input_allowed() } != 0, "grant Accessibility access to wayshare");
        Ok(Arc::new(move |w, h| Ok(Box::new(Input {
            display: self,
            width: w,
            height: h,
            position: (0, 0),
            buttons: 0,
            keys: BTreeSet::new(),
        }))))
    }
}

pub fn cursor_factory() -> CursorSourceFactory {
    // Run AppKit once on the service's main thread, before serving clients.
    let mut pixels = vec![0u32; 64 * 64];
    let mut geometry = [0u16; 4];
    let ok = unsafe { ws_macos_arrow(pixels.as_mut_ptr(), pixels.len(), geometry.as_mut_ptr()) };
    let [width, height, x, y] = geometry;
    let cursor = if ok != 0 {
        pixels.truncate(usize::from(width) * usize::from(height));
        Some(Arc::new(CursorImage { serial: 1, width, height, hotspot: (x, y), pixels }))
    } else {
        warn!("system arrow unavailable");
        None
    };
    Arc::new(move || Box::new(MacArrow(cursor.clone())))
}

struct MacArrow(Option<Arc<CursorImage>>);
impl CursorSource for MacArrow {
    fn image(&self) -> Option<&CursorImage> { self.0.as_deref() }
    fn position(&self) -> Option<(u16, u16)> { None }
}

struct Capture {
    display: Display,
    exact: bool,
    frame: Frame,
    scratch: Vec<u32>,
    damage: Vec<(u16, u16, u16, u16)>,
    last: Instant,
}

impl Capture {
    fn capture(&mut self) -> bool {
        if self.display.id == 0 { return false; }
        // C only writes the caller-owned scratch buffer synchronously.
        let (w, h) = self.size();
        self.scratch.resize(usize::from(w) * usize::from(h), 0);
        if unsafe {
            ws_capture(self.display.id, self.scratch.as_mut_ptr(), w.into(), h.into(), self.exact.into())
        } == 0 {
            return false;
        }
        self.damage.clear();
        if let Some(rect) = bitmap_damage(&self.frame.pixels, &self.scratch, w) {
            self.damage.push(rect);
            std::mem::swap(&mut self.frame.pixels, &mut self.scratch);
            return true;
        }
        false
    }
}

fn bitmap_damage(old: &[u32], new: &[u32], width: u16) -> Option<(u16, u16, u16, u16)> {
    let w = usize::from(width);
    let (mut left, mut top) = (w, new.len() / w);
    let (mut right, mut bottom) = (0, 0);
    for (y, (a, b)) in old.chunks_exact(w).zip(new.chunks_exact(w)).enumerate() {
        if a == b { continue; }
        let changed = a.iter().zip(b);
        left = left.min(changed.clone().position(|(a, b)| a != b).unwrap());
        right = right.max(w - changed.rev().position(|(a, b)| a != b).unwrap());
        top = top.min(y);
        bottom = y + 1;
    }
    (left < right).then(|| (left as u16, top as u16, (right-left) as u16, (bottom-top) as u16))
}

impl FrameSource for Capture {
    fn size(&self) -> Extent { (self.frame.width, self.frame.height) }
    fn advance(&mut self) -> bool {
        if self.last.elapsed() < PERIOD { return false; }
        self.last = Instant::now();
        self.capture()
    }
    fn frame(&self) -> &Frame { &self.frame }
    fn damage(&self) -> Vec<(u16, u16, u16, u16)> { self.damage.clone() }

    fn set_capture_target(&mut self, id: u32) {
        if !self.exact || self.display.id != id {
            self.frame.pixels.fill(0);
            self.display.id = id;
            self.exact = true;
            self.last = Instant::now() - PERIOD;
        }
    }

    fn set_capture_extent(&mut self, width: u16, height: u16) -> bool {
        if self.size() != (width, height) {
            self.frame = Frame { width, height, pixels: vec![0; usize::from(width) * usize::from(height)] };
            self.last = Instant::now() - PERIOD;
        }
        true
    }
}

struct VirtualDisplay {
    handle: NonNull<c_void>,
    id: u32,
    mode: AppliedDisplay,
    layout: Option<NonNull<c_void>>,
}

// CoreGraphics operations use the display's dispatch queue. Rust serializes
// mode changes and destruction through VirtualModes' mutex.
unsafe impl Send for VirtualDisplay {}

impl VirtualDisplay {
    fn new(mode: AppliedDisplay) -> Result<Self> {
        match Self::create(mode) {
            Ok(display) => Ok(display),
            Err(error) => {
                warn!(?mode, "retrying virtual display creation after WindowServer failure: {error:#}");
                Self::create(mode).context("WindowServer could not activate a new virtual display after retry")
            }
        }
    }

    fn create(mode: AppliedDisplay) -> Result<Self> {
        let start = Instant::now();
        let mut id = 0;
        // CoreGraphics gives this wrapper one retained reference.
        let handle = NonNull::new(unsafe { ws_virtual_create(rand::random::<u32>() | 1, &mut id) })
            .context("CoreGraphics could not create a virtual display")?;
        let created = Instant::now();
        let mut display = Self { handle, id, mode, layout: None };
        display.apply_or_read_back(mode, (0, 0))?;
        let activated = Instant::now();
        display.layout = Some(NonNull::new(unsafe { ws_virtual_make_primary(id) })
            .context("could not make the virtual display primary")?);
        let actual = display.mode;
        info!(display_id = id, mode = ?actual,
            create_ms = (created - start).as_millis(),
            mode_ms = (activated - created).as_millis(),
            primary_ms = activated.elapsed().as_millis(), "created macOS virtual primary display");
        Ok(display)
    }

    fn apply_or_read_back(&mut self, requested: AppliedDisplay, previous: Extent) -> Result<()> {
        let (w, h, scale) = (requested.points.0.into(), requested.points.1.into(), requested.scale as u32);
        let (old_w, old_h) = (previous.0.into(), previous.1.into());
        let result = unsafe {
            if let Some(layout) = self.layout {
                ws_virtual_resize_primary(self.handle.as_ptr(), layout.as_ptr(), w, h, scale, old_w, old_h)
            } else {
                ws_virtual_mode(self.handle.as_ptr(), w, h, scale, old_w, old_h)
            }
        };
        ensure!(result >= 0, "could not restore the virtual display as primary after resize");
        let mode = if result == 1 { requested } else { self.read_back()? };
        if mode != requested {
            warn!(display_id = self.id, ?requested, actual = ?mode, "keeping the active virtual display mode");
        }
        self.mode = mode;
        Ok(())
    }

    fn read_back(&self) -> Result<AppliedDisplay> {
        let mut geometry = [0u32; 4];
        ensure!(unsafe { ws_virtual_current(self.handle.as_ptr(), geometry.as_mut_ptr()) } != 0,
            "WindowServer reported no active virtual display mode");
        let [w, h, pw, ph] = geometry;
        validated_geometry(w, h, pw, ph)
    }
}

impl Drop for VirtualDisplay {
    fn drop(&mut self) {
        if let Some(layout) = self.layout.take() {
            unsafe { ws_virtual_restore_primary(layout.as_ptr()) };
        }
        unsafe { ws_virtual_destroy(self.handle.as_ptr()) };
        info!(display_id = self.id, "released macOS virtual display");
    }
}

pub struct VirtualModes {
    initial: AppliedDisplay,
    sessions: Mutex<HashMap<SessionId, VirtualDisplay>>,
}

impl VirtualModes {
    pub fn new(primary: Display) -> Self {
        Self {
            initial: AppliedDisplay { pixels: primary.extent, points: primary.extent, scale: 1.0 },
            sessions: Mutex::default(),
        }
    }

    fn target(&self, session: SessionId) -> Option<(u32, AppliedDisplay)> {
        self.sessions.lock().unwrap().get(&session).map(|d| (d.id, d.mode))
    }
}

fn requested_geometry(mode: &RequestedMode) -> Result<AppliedDisplay> {
    let (w, h) = (mode.pixel_width, mode.pixel_height);
    let (pw, ph) = (mode.point_width, mode.point_height);
    ensure!((2..=16384).contains(&w) && (2..=16384).contains(&h)
        && pw > 0 && ph > 0 && w.is_multiple_of(2) && h.is_multiple_of(2),
        "invalid requested display dimensions");
    ensure!((w == pw && h == ph) || (w == pw.saturating_mul(2) && h == ph.saturating_mul(2)),
        "virtual display requires a 1x or 2x backing scale");
    let density = w / pw;
    let limit = (4096.0 / f64::from(w)).min(4096.0 / f64::from(h))
        .min(((4096.0 * 2160.0) / (f64::from(w) * f64::from(h))).sqrt()).min(1.0);
    let align = |v: u32| {
        let points = (f64::from(v) * limit).floor() as u32;
        if density == 1 { points & !1 } else { points }
    };
    let (pw, ph) = (align(pw), align(ph));
    if limit < 1.0 {
        info!(requested = ?(w, h), fitted = ?(pw * density, ph * density),
            "fitted MOOR resolution to the Mac HEVC bounds");
    }
    validated_geometry(pw * density, ph * density, pw, ph)
}

fn validated_geometry(w: u32, h: u32, pw: u32, ph: u32) -> Result<AppliedDisplay> {
    // Bound allocation/encoder dimensions before converting to signed wire rectangles.
    ensure!((2..=4096).contains(&w) && (2..=4096).contains(&h)
        && w * h <= 4096 * 2160 && w.is_multiple_of(2) && h.is_multiple_of(2),
        "virtual display dimensions are outside the supported HEVC range");
    ensure!((1..=w).contains(&pw) && (1..=h).contains(&ph)
        && ((w == pw && h == ph) || (w == 2 * pw && h == 2 * ph)),
        "virtual display requires an exact 1x or 2x mode");
    Ok(AppliedDisplay { pixels: (w as u16, h as u16), points: (pw as u16, ph as u16), scale: f64::from(w) / f64::from(pw) })
}

impl DisplayControl for VirtualModes {
    fn unchanged_configuration(&self, session: SessionId, request: &DisplayRequest) -> Option<AppliedDisplay> {
        let wanted = requested_geometry(request.displays.first()?.preferred()?).ok()?;
        let (_, actual) = self.target(session)?;
        (wanted == actual).then_some(actual)
    }

    fn capture_target(&self, session: SessionId) -> Option<u32> {
        self.target(session).map(|(id, _)| id)
    }

    fn configure(&self, session: SessionId, request: &DisplayRequest) -> Result<Option<AppliedDisplay>> {
        let mode = request.displays.first().and_then(|display| display.preferred())
            .context("no preferred virtual display mode")?;
        let applied = requested_geometry(mode)?;
        let mut sessions = self.sessions.lock().unwrap();
        if let Some(display) = sessions.get_mut(&session) {
            if display.mode != applied {
                let result = if display.mode.scale == applied.scale {
                    display.apply_or_read_back(applied, display.mode.points)
                } else {
                    // Keep the existing output across a backing-scale change
                    // on WindowServer versions that cannot switch it safely.
                    display.read_back().map(|mode| { display.mode = mode; })
                };
                if let Err(error) = result {
                    drop(sessions.remove(&session));
                    return Err(error);
                }
            }
            return Ok(Some(display.mode));
        }
        ensure!(sessions.is_empty(), "another session owns the primary virtual display");
        let display = VirtualDisplay::new(applied)?;
        let actual = display.mode;
        sessions.insert(session, display);
        Ok(Some(actual))
    }

    fn restore(&self, session: SessionId) -> Result<()> {
        self.sessions.lock().unwrap().remove(&session);
        Ok(())
    }
}

struct Input {
    display: Display,
    width: u32,
    height: u32,
    position: (i32, i32),
    buttons: u8,
    keys: BTreeSet<u16>,
}

// With an unscaled Apple DisplayInfo reply, MOOR sends framebuffer pixels,
// even when the native display has a Retina backing scale. Quartz applies the
// relative position to its own logical bounds.
fn pointer_fraction(pixel: i32, extent: u32) -> f64 {
    f64::from(pixel).clamp(0.0, f64::from(extent.saturating_sub(1))) / f64::from(extent.max(1))
}

impl Input {
    fn post_pointer(&self, buttons: u8, click_count: u8) {
        let (x, y) = self.position;
        unsafe {
            ws_pointer(self.display.id, pointer_fraction(x, self.width),
                pointer_fraction(y, self.height), self.buttons, buttons, click_count)
        };
    }
}

impl InputSink for Input {
    fn key(&mut self, down: bool, keysym: u32, mac_keycode: Option<u16>) -> Result<()> {
        if self.display.id == 0 { return Ok(()); }
        // Apple input normally includes the hardware code. Some clients send only
        // a keysym for navigation and unmodified US keyboard input.
        let code = mac_keycode.filter(|c| *c <= 127).or_else(|| {
            use crate::input::{keysym, kvk};
            let evdev = keysym::fixed(keysym).or_else(|| keysym::us(keysym).map(|(code, _)| code));
            (0..128).find(|code| match (keysym::modifier(keysym), evdev) {
                (Some(m), _) => kvk::modifier(*code).is_some_and(|candidate| {
                    candidate.key == m.key && candidate.right == m.right
                }),
                (_, Some(evdev)) => kvk::to_evdev(*code) == Some(evdev),
                _ => false,
            })
        });
        if let Some(code) = code {
            if down { self.keys.insert(code); } else { self.keys.remove(&code); }
            unsafe { ws_key(code, down.into()) };
        }
        Ok(())
    }
    fn pointer(&mut self, x: i32, y: i32, buttons: u8) -> Result<()> {
        self.pointer_click(x, y, buttons, 0)
    }
    fn pointer_click(&mut self, x: i32, y: i32, buttons: u8, click_count: u8) -> Result<()> {
        if self.display.id == 0 { return Ok(()); }
        self.position = (x, y);
        self.post_pointer(buttons & 7, click_count);
        self.buttons = buttons & 7;
        let bit = |n: u32| i32::from(buttons & (1u8 << n) != 0u8);
        unsafe { ws_scroll(bit(5) - bit(6), bit(3) - bit(4)) };
        Ok(())
    }
    fn scroll(&mut self, ev: &ScrollEvent) -> Result<()> {
        if self.display.id == 0 { return Ok(()); }
        unsafe { ws_scroll(ev.lines_x.into(), ev.lines_y.into()) };
        Ok(())
    }
    fn set_extent(&mut self, width: u32, height: u32) { self.width = width; self.height = height; }
    fn set_capture_target(&mut self, id: u32) { self.display.id = id; }
    fn set_input_source(&mut self, _id: &str) -> Result<()> { Ok(()) }
    fn release_all(&mut self) -> Result<()> {
        for code in std::mem::take(&mut self.keys) {
            unsafe { ws_key(code, 0) };
        }
        if self.buttons != 0 {
            self.post_pointer(0, 0);
            self.buttons = 0;
        }
        Ok(())
    }
}

impl Drop for Input {
    fn drop(&mut self) { let _ = self.release_all(); }
}

struct Encoder(NonNull<c_void>);

impl Encoder {
    fn new((width, height): Extent, bitrate: i32) -> Result<Self> {
        NonNull::new(unsafe { ws_encoder_new(width.into(), height.into(), bitrate) })
            .map(Self).context("VideoToolbox hardware HEVC encoder is unavailable")
    }
    fn frame(&mut self, display: u32, capture: Option<&VideoCapture>, refresh: bool, frame: &mut Vec<u8>) -> Result<bool> {
        // VideoToolbox completes the callback before ws_encode returns. Only that callback
        // writes the vector, and it copies each borrowed NAL before the callback returns.
        unsafe extern "C" fn output(ctx: *mut c_void, nal: *const u8, len: usize) {
            let frame = unsafe { &mut *ctx.cast::<Vec<u8>>() };
            frame.extend_from_slice(unsafe { std::slice::from_raw_parts(nal, len) });
        }
        frame.clear();
        let ctx = (frame as *mut Vec<u8>).cast();
        let result = unsafe {
            if let Some(capture) = capture {
                ws_encode_video(self.0.as_ptr(), capture.0.as_ptr(), refresh.into(), output, ctx)
            } else {
                ws_encode(self.0.as_ptr(), display, refresh.into(), output, ctx)
            }
        };
        ensure!(result >= 0, "macOS video capture stream or HEVC encoding failed");
        Ok(result == 1 && !frame.is_empty())
    }
}

impl Drop for Encoder {
    fn drop(&mut self) { unsafe { ws_encoder_free(self.0.as_ptr()) }; }
}

struct VideoCapture(NonNull<c_void>);

impl VideoCapture {
    fn new(display: Display) -> Result<Self> {
        NonNull::new(unsafe { ws_video_start(display.id, display.extent.0.into(), display.extent.1.into()) })
            .map(Self).context("could not start ScreenCaptureKit for the virtual display")
    }
}

impl Drop for VideoCapture {
    fn drop(&mut self) { unsafe { ws_video_stop(self.0.as_ptr()) }; }
}

pub struct MacHp {
    modes: Arc<VirtualModes>,
    audio: bool,
    bind: SocketAddr,
    bitrate: i32,
    slot: Mutex<Option<Media>>,
}

struct Media {
    owner: SessionId,
    stop: Arc<AtomicBool>,
    start: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
    audio_worker: Option<JoinHandle<()>>,
}

impl Media {
    fn running(&self) -> bool { self.handle.as_ref().is_some_and(|h| !h.is_finished()) }
}

impl Drop for Media {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(handle) = self.handle.take() { let _ = handle.join(); }
        if let Some(handle) = self.audio_worker.take() { let _ = handle.join(); }
    }
}

impl MacHp {
    pub fn new(modes: Arc<VirtualModes>, ip: IpAddr, port: u16, bitrate: Option<u64>, audio: bool) -> Result<Self> {
        ensure!(port != 0 && port < 65534, "invalid HP port");
        let bitrate = bitrate.unwrap_or(4_000_000).clamp(200_000, 25_000_000) as i32;
        Encoder::new(modes.initial.pixels, bitrate)?;
        Ok(Self { modes, audio, bind: SocketAddr::new(ip, port), bitrate, slot: Mutex::new(None) })
    }
}

impl HpBackend for MacHp {
    fn ports(&self) -> MediaPorts {
        MediaPorts {
            flags: 0,
            audio_port: if self.audio { self.bind.port() + 2 } else { 0 },
            audio_flags: u32::from(self.audio),
            video1_port: self.bind.port(), video1_flags: 1, video2_port: 0, video2_flags: 0,
        }
    }
    fn available(&self, _peer: IpAddr) -> bool {
        !self.slot.lock().unwrap().as_ref().is_some_and(Media::running)
    }
    fn configure(&self, owner: SessionId, peer: SocketAddr, config: MediaStreamConfig) -> Result<Option<MediaAnswer>> {
        let mut slot = self.slot.lock().unwrap();
        ensure!(!slot.as_ref().is_some_and(|s| s.owner != owner && s.running()), "media is in use");
        let video_offer = Offer::parse(&config.video1.offer).context("video media offer")?;
        let audio_offer = Offer::parse(&config.audio.offer).context("audio media offer")?;
        let (id, applied, audio_display) = {
            let mut sessions = self.modes.sessions.lock().unwrap();
            if !sessions.contains_key(&owner) {
                ensure!(sessions.is_empty(), "another session owns the primary virtual display");
                sessions.insert(owner, VirtualDisplay::new(self.modes.initial)?);
            }
            let display = &sessions[&owner];
            let audio_display = display.layout.map_or(display.id, |layout| unsafe {
                ws_virtual_audio_display(layout.as_ptr())
            });
            (display.id, display.mode, audio_display)
        };
        let (w, h) = applied.pixels;
        let params = |ssrc| AnswerParams { ssrc, local: None, stream_size: (w.into(), h.into()) };
        let video = negotiation::answer_macos_video(&video_offer, &params(rand::random()))?;
        let audio = negotiation::answer_macos_audio(&audio_offer, &params(rand::random()))?;
        slot.take();
        let socket = UdpSocket::bind(self.bind).context("binding High Performance UDP port")?;
        socket.connect(SocketAddr::new(canonical_ip(peer.ip()), self.bind.port()))?;
        socket.set_nonblocking(true)?;
        info!(display_id = id, video_mode = video_offer.mode, audio_mode = audio_offer.mode,
            udp_port = self.bind.port(), "negotiated macOS High Performance video");
        let (start, stop) = (Arc::new(AtomicBool::new(false)), Arc::new(AtomicBool::new(false)));
        let (start_worker, stop_worker) = (start.clone(), stop.clone());
        let tx_key = config.video1.key_server_to_viewer;
        let rx_key = config.video1.key_viewer_to_server;
        let display = Display { id, extent: applied.pixels };
        let (bitrate, answer) = (self.bitrate, video.clone());
        let handle = thread::Builder::new().name("macos-hp".into()).spawn(move || {
            while !start_worker.load(Ordering::Relaxed) {
                if stop_worker.load(Ordering::Relaxed) { return; }
                thread::sleep(Duration::from_millis(5));
            }
            if let Err(e) = (Stream { display, bitrate, socket, answer, tx_key, rx_key }).run(&stop_worker) {
                warn!("macOS High Performance media stopped: {e:#}");
            }
        })?;
        let audio_worker = if self.audio && audio_offer.mode == negotiation::MODE_AUDIO {
            let port = self.bind.port() + 2;
            let audio_params = AudioParams {
                display: audio_display,
                local: SocketAddr::new(self.bind.ip(), port),
                peer: SocketAddr::new(canonical_ip(peer.ip()), port),
                ssrc: audio.ssrc,
                remote_ssrc: audio.remote_ssrc,
                payload_type: audio.payload_type,
                send_key: config.audio.key_server_to_viewer,
                receive_key: config.audio.key_viewer_to_server,
            };
            match audio_params.spawn(start.clone(), stop.clone()) {
                Ok(worker) => Some(worker),
                Err(error) => {
                    warn!("macOS system audio unavailable; video continues: {error:#}");
                    None
                }
            }
        } else {
            None
        };
        *slot = Some(Media { owner, start, stop, handle: Some(handle), audio_worker });
        Ok(Some(MediaAnswer {
            display: Some(applied),
            flags: 1, audio: audio.bytes, video1: video.bytes, video2: vec![],
        }))
    }
    fn answer_sent(&self, owner: SessionId) {
        if let Some(m) = self.slot.lock().unwrap().as_ref().filter(|m| m.owner == owner) {
            m.start.store(true, Ordering::Release);
        }
    }
    fn active(&self, owner: SessionId) -> bool {
        self.slot.lock().unwrap().as_ref().is_some_and(|m| m.owner == owner && m.running())
    }
    fn stop(&self, owner: SessionId) {
        let mut slot = self.slot.lock().unwrap();
        if slot.as_ref().is_some_and(|m| m.owner == owner) { slot.take(); }
    }
}

struct Stream {
    display: Display,
    bitrate: i32,
    socket: UdpSocket,
    answer: Answer,
    tx_key: [u8; KEY_LEN],
    rx_key: [u8; KEY_LEN],
}

impl Stream {
    fn run(self, stop: &AtomicBool) -> Result<()> {
        let mut encoder = Encoder::new(self.display.extent, self.bitrate)?;
        let mut config = PacketizerConfig::new(
            self.answer.ssrc, self.answer.payload_type, 1, self.display.extent,
        );
        // MOOR parses decode-order fields only when more than one band was negotiated.
        config.include_donl = false;
        let mut packetizer = Packetizer::new(config);
        let (mut tx, mut rx) = (SrtpContext::new(&self.tx_key), SrtpContext::new(&self.rx_key));
        let start = Instant::now();
        let mut last_report = start;
        let mut feedback = None::<Instant>;
        let mut last_refresh = None::<Instant>;
        let mut video_capture = None;
        let mut no_frame_since = None::<Instant>;
        let mut frame = Vec::new();
        let offset = rand::random();
        let (mut packets, mut octets) = (0u32, 0u32);
        let mut reported_reception = false;
        let mut reported_keyframe = false;
        let mut reported_keyframe_request = false;
        while !stop.load(Ordering::Relaxed) {
            let tick = Instant::now();
            let mut refresh = packets == 0;
            let mut buffer = [0u8; 2048];
            for _ in 0..32 {
                let size = match self.socket.recv(&mut buffer) {
                    Ok(size) => size,
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(e) if e.kind() == std::io::ErrorKind::ConnectionRefused => break,
                    Err(e) => return Err(e.into()),
                };
                if !srtp::is_rtcp(&buffer[..size]) { continue; }
                let mut packet = buffer[..size].to_vec();
                if rx.unprotect_rtcp(&mut packet).is_err() { continue; }
                if let Ok(events) = rtcp::parse(&packet) {
                    if feedback.is_none() { info!("first authenticated RTCP feedback for macOS video"); }
                    feedback = Some(tick);
                    let requested = events.iter().any(|e| matches!(e, RtcpEvent::KeyframeRequest { .. }));
                    if requested && !reported_keyframe_request {
                        info!(ssrc = self.answer.ssrc, "viewer requested a macOS video refresh");
                        reported_keyframe_request = true;
                    }
                    if !reported_reception {
                        let report = events.iter().filter_map(|event| match event {
                            RtcpEvent::ReceiverReport { blocks, .. } | RtcpEvent::SenderReport { blocks, .. } => Some(blocks),
                            _ => None,
                        }).flatten().find(|block| block.ssrc == self.answer.ssrc);
                        if let Some(block) = report {
                            info!(ssrc = block.ssrc, highest_sequence = block.highest_seq,
                                fraction_lost = block.fraction_lost, "viewer acknowledged macOS video RTP");
                            reported_reception = true;
                        }
                    }
                    refresh |= requested
                        && last_refresh.is_none_or(|last| last.elapsed() >= Duration::from_millis(500));
                }
            }
            let timeout = if feedback.is_some() { 10 } else { 15 };
            ensure!(feedback.unwrap_or(start).elapsed() < Duration::from_secs(timeout), "no valid viewer RTCP");
            if !encoder.frame(self.display.id, video_capture.as_ref(), refresh, &mut frame)? {
                if video_capture.is_none() {
                    info!(display_id = self.display.id, "waiting for native-size virtual display frames from ScreenCaptureKit");
                    video_capture = Some(VideoCapture::new(self.display)?);
                }
                let since = no_frame_since.get_or_insert(tick);
                ensure!(since.elapsed() < Duration::from_secs(5), "virtual display produced no native-size frame");
                thread::sleep(PERIOD.saturating_sub(tick.elapsed()));
                continue;
            }
            no_frame_since = None;
            if refresh { last_refresh = Some(tick); }
            let timestamp = rtp_timestamp(start.elapsed(), offset);
            let before = packets;
            packetizer.packetize_each(&[Some(&frame)], timestamp, |mut packet| {
                if tx.protect_rtp(&mut packet).is_ok() && self.socket.send(&packet).is_ok() {
                    packets = packets.wrapping_add(1);
                    octets = octets.wrapping_add(packet.len() as u32);
                }
            });
            if !reported_keyframe && before != packets {
                let types: Vec<_> = crate::hp::packetizer::split_annexb(&frame).into_iter()
                    .map(|nal| (nal[0] >> 1) & 0x3f).collect();
                if types.iter().any(|kind| (16..=23).contains(kind)) {
                    info!(ssrc = self.answer.ssrc, nal_types = ?types, packets = packets - before,
                        "sent first macOS HEVC random-access picture");
                    let mut counts = [0u32; 4];
                    unsafe { ws_virtual_visible_surfaces(self.display.id, counts.as_mut_ptr()) };
                    let [windows_on_output, windows_elsewhere, dock_on_output, dock_elsewhere] = counts;
                    info!(display_id = self.display.id, windows_on_output, windows_elsewhere,
                        dock_on_output, dock_elsewhere, "virtual desktop surface placement");
                    reported_keyframe = true;
                }
            }
            if last_report.elapsed() >= Duration::from_secs(1) {
                let mut report = rtcp::sender_report(
                    self.answer.ssrc, self.answer.remote_ssrc, rtcp::ntp_now(), timestamp, packets, octets,
                );
                if tx.protect_rtcp(&mut report).is_ok() { let _ = self.socket.send(&report); }
                last_report = tick;
            }
            thread::sleep(PERIOD.saturating_sub(tick.elapsed()));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn standard_bitmap_damage_ignores_identical_frames() {
        let old = [0; 16];
        let mut changed = old;
        assert_eq!(bitmap_damage(&old, &changed, 4), None);
        changed[9] = 1;
        changed[10] = 1;
        assert_eq!(bitmap_damage(&old, &changed, 4), Some((1, 2, 2, 1)));
    }

    #[test]
    fn fits_percent_resolution_without_changing_retina_density() {
        let mode = RequestedMode {
            pixel_width: 5120, pixel_height: 2880, point_width: 2560, point_height: 1440,
            refresh_hz: 60.0, flags: 0,
        };
        let mode = requested_geometry(&mode).unwrap();
        assert_eq!(mode.scale, 2.0);
        assert!(mode.pixels.0 <= 4096);
        assert!((f64::from(mode.pixels.0) / f64::from(mode.pixels.1) - 16.0 / 9.0).abs() < 0.003);
    }

    #[test]
    fn retina_wire_pixels_reach_bottom_right_without_clamping_to_dock() {
        let (width, height) = (2064, 1904);
        assert_eq!(pointer_fraction(1032, width) * 1032.0, 516.0);
        assert_eq!(pointer_fraction(1428, height) * 952.0, 714.0);
        assert_eq!(pointer_fraction(1903, height) * 952.0, 951.5);
    }

    #[test]
    fn mirror_replies_with_the_exact_moor_retina_geometry() {
        let mut mode = RequestedMode {
            pixel_width: 2560, pixel_height: 1640, point_width: 1280, point_height: 820,
            refresh_hz: 30.0, flags: 0,
        };
        let applied = requested_geometry(&mode).unwrap();
        assert_eq!(applied.pixels, (2560, 1640));
        assert_eq!(applied.points, (1280, 820));
        assert_eq!(applied.scale, 2.0);
        mode.pixel_width = 2561;
        assert!(requested_geometry(&mode).is_err());
        mode.pixel_width = u32::MAX;
        assert!(requested_geometry(&mode).is_err());
    }
}
