// warp-viewer: shows one of the host's displays on one of this computer's
// monitors. The Warp app starts one per monitor:
//
//   warp-viewer --host 192.168.1.20 --port 9752 --display 7 --rect 0,0,2560,1440
//               --primary --focus --input --swap --name "MacBook Air"
//
// The session token comes in the WARP_TOKEN environment variable (or --token
// when run by hand). While it runs it talks to the app in JSON lines: events
// on stdout ({"ev":"first-frame"}, {"ev":"stats",...}, {"ev":"bar"},
// {"ev":"disconnect"}, {"ev":"end","message":...}, {"ev":"failed","reason":...})
// and commands on stdin ({"cmd":"set","responsive":true,"swap":false},
// {"cmd":"bar","open":false}, {"cmd":"quit"}).
//
// Exit code 0: the session is over. Anything else: this viewer could not show
// the stream, and the app opens its built-in viewer instead.

#![cfg_attr(windows, windows_subsystem = "windows")]
// Without Windows only the stream-following half is used.
#![cfg_attr(not(windows), allow(dead_code))]

mod cursor;
mod dxva;
mod hevc;
mod keymap;
mod session;
mod ws;
#[cfg(windows)]
mod win;

use serde_json::json;
use session::{Config, Outcome};

/// How long the pointer rests against the top edge before the session bar opens.
pub const DWELL_MS: f64 = 2000.0;

struct Options {
    config: Config,
    responsive: bool,
    swap: bool,
    listen: bool,
}

fn parse(args: &[String]) -> Result<Options, String> {
    let mut o = Options {
        config: Config { port: 9752, name: "Mac".into(), tearing: true, rect: (0, 0, 1920, 1080), ..Default::default() },
        responsive: false,
        swap: false,
        listen: true,
    };
    o.config.token = std::env::var("WARP_TOKEN").unwrap_or_default();
    let mut i = 0;
    let value = |i: &mut usize| -> Result<String, String> {
        *i += 1;
        args.get(*i).cloned().ok_or_else(|| format!("{} needs a value", args[*i - 1]))
    };
    while i < args.len() {
        match args[i].as_str() {
            "--host" => o.config.host = value(&mut i)?,
            "--port" => o.config.port = value(&mut i)?.parse().map_err(|_| "bad --port")?,
            "--token" => o.config.token = value(&mut i)?,
            "--display" => o.config.display = value(&mut i)?.parse().map_err(|_| "bad --display")?,
            "--name" => o.config.name = value(&mut i)?,
            "--rect" => {
                let parts: Vec<i32> = value(&mut i)?.split(',').filter_map(|p| p.trim().parse().ok()).collect();
                if parts.len() != 4 || parts[2] < 2 || parts[3] < 2 { return Err("bad --rect, want x,y,width,height".into()); }
                o.config.rect = (parts[0], parts[1], parts[2], parts[3]);
            }
            "--primary" => o.config.primary = true,
            "--focus" => o.config.focus = true,
            "--input" => o.config.input = true,
            "--responsive" => o.responsive = true,
            "--swap" => o.swap = true,
            "--no-tearing" => o.config.tearing = false,
            "--no-stdin" => o.listen = false,
            other => return Err(format!("unknown option {other}")),
        }
        i += 1;
    }
    if o.config.host.is_empty() { return Err("--host is required".into()); }
    if o.config.display == 0 { return Err("--display is required".into()); }
    Ok(o)
}

#[cfg(windows)]
fn show(options: Options) -> Outcome {
    win::run(options.config, options.responsive, options.swap, options.listen)
}

/// On anything but Windows there is no picture: follow the stream, check it,
/// acknowledge it and report. Used to test the conversation with a real host.
#[cfg(not(windows))]
fn show(options: Options) -> Outcome {
    struct Headless { tracker: hevc::Tracker, sized: bool }
    impl session::Sink for Headless {
        fn frame(&mut self, data: &[u8]) -> Result<bool, String> {
            if let Some(sps) = self.tracker.peek_sps(data) {
                if !self.sized {
                    self.sized = true;
                    self.tracker.set_surfaces((sps.max_dec_pic_buffering_minus1 + 3) as u8);
                    session::log(format!("stream: {}x{} ({}x{} visible), {} bit", sps.width, sps.height,
                        sps.crop_width, sps.crop_height, sps.bit_depth_luma));
                }
            }
            match self.tracker.step(data) {
                Ok(hevc::Step::Picture(picture)) => {
                    let _ = dxva::pic_params(&picture, 1);
                    Ok(true)
                }
                Ok(_) => Ok(false),
                Err(error) => { session::log(format!("stream: {}", error.0)); self.tracker.reset(); Ok(false) }
            }
        }
        fn reset(&mut self) { self.tracker.reset(); }
        fn cursor(&mut self, update: session::CursorUpdate) {
            if let Some(shape) = update.image {
                let image = cursor::build(&shape.png, shape.width, shape.height, shape.hot_x, shape.hot_y, 1.0);
                session::log(format!("cursor: hidden {} {:?}", update.hidden, image.map(|c| (c.width, c.height, c.hot_x, c.hot_y))));
            }
        }
    }
    let shared = session::Shared::new(options.config, options.responsive, options.swap);
    { let shared = shared.clone(); std::thread::spawn(move || session::housekeeping(shared)); }
    session::run(&shared, &mut Headless { tracker: hevc::Tracker::new(), sized: false })
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let options = match parse(&args) {
        Ok(options) => options,
        Err(reason) => {
            session::emit(json!({ "ev": "failed", "reason": reason }));
            std::process::exit(64);
        }
    };
    let code = match show(options) {
        Outcome::Ended(message) => {
            if let Some(message) = message { session::emit(json!({ "ev": "end", "message": message })); }
            0
        }
        Outcome::Failed(reason) => {
            session::emit(json!({ "ev": "failed", "reason": reason }));
            2
        }
    };
    std::process::exit(code);
}
