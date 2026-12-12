// The media connection: the same conversation the web viewer has with the
// host (src/viewer.ts), message for message. Frames come in, each one shown is
// acknowledged, input goes out.

use crate::ws;
use serde_json::{json, Value};
use std::io::Write;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Clone, Debug, Default)]
pub struct Config {
    pub host: String,
    pub port: u16,
    pub token: String,
    pub display: u32,
    /// The monitor to cover, in physical pixels: x, y, width, height.
    pub rect: (i32, i32, i32, i32),
    pub primary: bool,
    pub name: String,
    pub input: bool,
    pub tearing: bool,
    pub focus: bool,
}

/// A `cur` message. The shape always travels, also while the Mac says the
/// pointer is hidden.
pub struct CursorUpdate {
    pub hidden: bool,
    pub image: Option<CursorShape>,
}

/// PNG (base64) with its size in Mac points and its hot spot.
pub struct CursorShape {
    pub png: String,
    pub width: f64,
    pub height: f64,
    pub hot_x: f64,
    pub hot_y: f64,
}

/// What the viewer can take, sent along with `start`. The host does not read
/// it yet; it is there so 4:4:4 and HDR can be switched on from the host side
/// without another change here.
#[derive(Clone, Copy, Default)]
pub struct Capabilities {
    pub main10: bool,
    pub chroma444: bool,
    pub hdr: bool,
}

/// Where decoded pictures go.
pub trait Sink {
    /// Decodes and shows one access unit. `Ok(false)` asks for a key frame;
    /// an error means this viewer cannot show the stream at all.
    fn frame(&mut self, data: &[u8]) -> Result<bool, String>;
    /// A new connection: the next frame is a key frame.
    fn reset(&mut self);
    fn cursor(&mut self, update: CursorUpdate);
    /// The cursor moved into or out of the video.
    fn cursor_mode(&mut self) {}
    fn capabilities(&self) -> Capabilities { Capabilities::default() }
}

#[derive(Default)]
pub struct Stats {
    pub frames: u32,
    pub bytes: u64,
    pub delay_sum: f64,
    pub delay_count: u32,
    pub fresh_delay_sum: f64,
    pub fresh_delay_count: u32,
    pub decode_sum: f64,
    pub rtt: f64,
    pub host_fps: f64,
    pub key_requests: u32,
}

pub struct Shared {
    pub config: Config,
    writer: Mutex<Option<Arc<ws::Writer>>>,
    pub closed: AtomicBool,
    restart: AtomicBool,
    pub responsive: AtomicBool,
    pub swap_ctrl_cmd: AtomicBool,
    pub bar_open: AtomicBool,
    pub cursor_in_video: AtomicBool,
    pub first_frame: AtomicBool,
    /// Milliseconds since start at which the pointer came to rest against
    /// the top edge (0: it is not there).
    pub dwell_since: AtomicU64,
    /// How many monitor pixels one pixel of the picture covers (an f32's
    /// bits; 1.0 when shown pixel for pixel). The cursor is scaled by it.
    pub picture_scale: AtomicU32,
    failure: Mutex<Option<String>>,
    pub stats: Mutex<Stats>,
    started: Instant,
}

impl Shared {
    pub fn new(config: Config, responsive: bool, swap_ctrl_cmd: bool) -> Arc<Shared> {
        Arc::new(Shared {
            config,
            writer: Mutex::new(None),
            closed: AtomicBool::new(false),
            restart: AtomicBool::new(false),
            responsive: AtomicBool::new(responsive),
            swap_ctrl_cmd: AtomicBool::new(swap_ctrl_cmd),
            bar_open: AtomicBool::new(false),
            cursor_in_video: AtomicBool::new(false),
            first_frame: AtomicBool::new(false),
            dwell_since: AtomicU64::new(0),
            picture_scale: AtomicU32::new(1f32.to_bits()),
            failure: Mutex::new(None),
            stats: Mutex::new(Stats::default()),
            started: Instant::now(),
        })
    }

    /// Milliseconds on this computer's clock, as the web viewer's performance.now().
    pub fn now_ms(&self) -> f64 { self.started.elapsed().as_secs_f64() * 1000.0 }

    pub fn send(&self, message: &str) {
        let writer = self.writer.lock().unwrap().clone();
        if let Some(writer) = writer { let _ = writer.text(message); }
    }

    pub fn ping(&self) { self.send(&format!("{{\"t\":\"ping\",\"c\":{:.3}}}", self.now_ms())); }

    fn drop_connection(&self) {
        let writer = self.writer.lock().unwrap().take();
        if let Some(writer) = writer { writer.close(); }
    }

    /// Ends the session (the user disconnected, or the app is closing).
    pub fn close(&self) {
        if self.closed.swap(true, Relaxed) { return; }
        self.send("{\"t\":\"reset\"}");
        self.drop_connection();
    }

    /// Starts the stream again with the current settings.
    pub fn restart(&self) {
        self.restart.store(true, Relaxed);
        self.drop_connection();
    }

    /// This viewer cannot do its job; the app falls back to the web viewer.
    pub fn fail(&self, reason: String) {
        self.failure.lock().unwrap().get_or_insert(reason);
        self.closed.store(true, Relaxed);
        self.drop_connection();
    }
}

/// One line of JSON to the app that started this viewer.
pub fn emit(value: Value) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{value}");
    let _ = out.flush();
}

pub fn log(text: impl AsRef<str>) { emit(json!({ "ev": "log", "msg": text.as_ref() })); }

pub enum Outcome {
    /// The session is over, with what to tell the user if anything.
    Ended(Option<String>),
    /// The native viewer cannot show this stream.
    Failed(String),
}

fn number(m: &Value, key: &str) -> f64 {
    match &m[key] {
        Value::Number(n) => n.as_f64().unwrap_or(0.0),
        Value::String(s) => s.parse().unwrap_or(0.0),
        _ => 0.0,
    }
}

pub fn run(shared: &Arc<Shared>, sink: &mut dyn Sink) -> Outcome {
    let config = &shared.config;
    let mut reconnects = 0u32;
    let mut clock_offset: Option<f64> = None; // host clock minus ours, in ms
    let mut buffer: Vec<u8> = Vec::with_capacity(2 * 1024 * 1024);
    let mut failed_frames = 0u32;

    let outcome = 'session: loop {
        if shared.closed.load(Relaxed) { break Outcome::Ended(None); }
        shared.restart.store(false, Relaxed);
        sink.reset();
        let mut waiting_for_key = true;
        let mut last_key_request = f64::MIN;

        if let Ok((mut reader, writer)) = ws::connect(&config.host, config.port) {
            let writer = Arc::new(writer);
            *shared.writer.lock().unwrap() = Some(writer.clone());
            let caps = sink.capabilities();
            shared.send(&json!({
                "t": "start", "token": config.token, "display": config.display, "codec": "hevc",
                "responsive": shared.responsive.load(Relaxed),
                "viewer": "native",
                "caps": { "main10": caps.main10, "c444": caps.chroma444, "hdr": caps.hdr },
            }).to_string());
            shared.ping();

            let mut request_key = |now: f64| {
                if now - last_key_request < 250.0 { return; }
                last_key_request = now;
                shared.stats.lock().unwrap().key_requests += 1;
                shared.send("{\"t\":\"key\"}");
            };

            loop {
                let kind = match reader.read(&mut buffer, &writer) {
                    Ok(kind) => kind,
                    Err(_) => break,
                };
                match kind {
                    ws::Message::Binary => {
                        if buffer.len() <= 24 || buffer[0] != 1 { continue; }
                        let is_key = buffer[1] & 1 != 0;
                        let resent = buffer[1] & 2 != 0;
                        let sequence = u32::from_le_bytes(buffer[4..8].try_into().unwrap());
                        let captured = u64::from_le_bytes(buffer[8..16].try_into().unwrap());
                        let arrived = shared.now_ms();
                        if waiting_for_key {
                            if !is_key { request_key(arrived); continue; }
                            waiting_for_key = false;
                        }
                        match sink.frame(&buffer[24..]) {
                            Ok(true) => {
                                let now = shared.now_ms();
                                failed_frames = 0;
                                {
                                    let mut stats = shared.stats.lock().unwrap();
                                    stats.frames += 1;
                                    stats.bytes += buffer.len() as u64;
                                    stats.decode_sum += now - arrived;
                                    if let Some(offset) = clock_offset {
                                        let delay = now + offset - captured as f64 / 1000.0;
                                        if delay > -5.0 && delay < 2000.0 {
                                            stats.delay_sum += delay;
                                            stats.delay_count += 1;
                                            if !resent { stats.fresh_delay_sum += delay; stats.fresh_delay_count += 1; }
                                        }
                                    }
                                }
                                shared.send(&format!("{{\"t\":\"a\",\"s\":{sequence},\"q\":0}}"));
                                if !shared.first_frame.swap(true, Relaxed) { emit(json!({ "ev": "first-frame" })); }
                                reconnects = 0;
                            }
                            Ok(false) => {
                                shared.stats.lock().unwrap().bytes += buffer.len() as u64;
                                failed_frames += 1;
                                // Asking for a key frame fixes a stream; a decoder that
                                // keeps refusing is not going to show anything.
                                if failed_frames > if shared.first_frame.load(Relaxed) { 300 } else { 40 } {
                                    shared.drop_connection();
                                    break 'session Outcome::Failed("the decoder shows no picture".into());
                                }
                                waiting_for_key = true;
                                request_key(arrived);
                            }
                            Err(reason) => {
                                shared.drop_connection();
                                break 'session Outcome::Failed(reason);
                            }
                        }
                    }
                    ws::Message::Text => {
                        let Ok(m) = serde_json::from_slice::<Value>(&buffer) else { continue };
                        match m["t"].as_str().unwrap_or("") {
                            "ready" => {
                                shared.cursor_in_video.store(m["cursor"] == "video", Relaxed);
                                sink.cursor_mode();
                                log(format!("ready: {}x{} at {} fps, {}", m["w"], m["h"], m["fps"], m["mode"]));
                            }
                            "cursor-mode" => {
                                shared.cursor_in_video.store(m["mode"] == "video", Relaxed);
                                sink.cursor_mode();
                            }
                            "cur" => sink.cursor(CursorUpdate {
                                hidden: number(&m, "hidden") != 0.0,
                                image: m["png"].as_str().map(|png| CursorShape {
                                    png: png.to_string(),
                                    width: number(&m, "sw"), height: number(&m, "sh"),
                                    hot_x: number(&m, "hx"), hot_y: number(&m, "hy"),
                                }),
                            }),
                            "pong" => {
                                let sent = number(&m, "c");
                                let rtt = shared.now_ms() - sent;
                                if (0.0..1000.0).contains(&rtt) {
                                    shared.stats.lock().unwrap().rtt = rtt;
                                    let offset = number(&m, "h") - (sent + rtt / 2.0);
                                    clock_offset = Some(match clock_offset { None => offset, Some(o) => o * 0.8 + offset * 0.2 });
                                }
                            }
                            "st" => shared.stats.lock().unwrap().host_fps = number(&m, "cap"),
                            "error" => {
                                let reason = m["error"].as_str().unwrap_or("The host stopped the stream");
                                let text = if reason == "unauthorized" { "The session has ended" } else { reason };
                                shared.closed.store(true, Relaxed);
                                shared.drop_connection();
                                break 'session Outcome::Ended(Some(text.to_string()));
                            }
                            "gone" => {
                                shared.closed.store(true, Relaxed);
                                shared.drop_connection();
                                break 'session Outcome::Ended(Some("That display is no longer available".into()));
                            }
                            _ => {}
                        }
                    }
                }
            }
        }

        shared.drop_connection();
        if shared.closed.load(Relaxed) { break Outcome::Ended(None); }
        if shared.restart.load(Relaxed) { continue; }
        if reconnects >= 4 {
            break Outcome::Ended(Some(format!("Lost the connection to {}", config.name)));
        }
        reconnects += 1;
        log(format!("connection lost; reconnecting ({reconnects})"));
        std::thread::sleep(Duration::from_millis(400 * reconnects as u64));
    };

    match shared.failure.lock().unwrap().take() {
        Some(reason) => Outcome::Failed(reason),
        None => outcome,
    }
}

/// Once a second: keep the clocks compared, report, and give up if no picture
/// ever arrives. Runs on its own thread until the session closes.
pub fn housekeeping(shared: Arc<Shared>) {
    let mut seconds = 0u32;
    while !shared.closed.load(Relaxed) {
        // Twenty times a second a few bytes go to the Mac, so the connection
        // never counts as idle there. After an idle moment a sender starts
        // slowly again: a frame of some tens of kilobytes then goes out in
        // steps, each waiting for an acknowledgement, and a picture that
        // changed after a pause arrived up to a quarter of a second late
        // (seen in the Mac's log on every screen the pointer was not on).
        for _ in 0..20 {
            std::thread::sleep(Duration::from_millis(50));
            if shared.closed.load(Relaxed) { return; }
            shared.send("{\"t\":\"k\"}");
        }
        seconds += 1;
        shared.ping();
        let report = {
            let mut s = shared.stats.lock().unwrap();
            let frames = s.frames.max(1) as f64;
            let report = json!({
                "ev": "stats",
                "fps": s.frames,
                "mbps": (s.bytes as f64 * 8.0 / 100_000.0).round() / 10.0,
                "delay": if s.delay_count > 0 { (s.delay_sum / s.delay_count as f64 * 10.0).round() / 10.0 } else { 0.0 },
                "fresh": if s.fresh_delay_count > 0 { (s.fresh_delay_sum / s.fresh_delay_count as f64 * 10.0).round() / 10.0 } else { 0.0 },
                "decode": (s.decode_sum / frames * 100.0).round() / 100.0,
                "rtt": (s.rtt * 10.0).round() / 10.0,
                "host": s.host_fps,
                "keys": s.key_requests,
            });
            // The same figures for the Mac's log of the session.
            if s.frames > 0 {
                shared.send(&format!("{{\"t\":\"vs\",\"d\":{},\"r\":{},\"dec\":{}}}", if s.fresh_delay_count > 0 { &report["fresh"] } else { &report["delay"] }, report["rtt"], report["decode"]));
            }
            s.frames = 0; s.bytes = 0; s.delay_sum = 0.0; s.delay_count = 0;
            s.fresh_delay_sum = 0.0; s.fresh_delay_count = 0; s.decode_sum = 0.0;
            report
        };
        emit(report);
        if seconds == 12 && !shared.first_frame.load(Relaxed) {
            shared.fail("no picture within 12 seconds".into());
        }
    }
}
