// A WebSocket client just big enough for the media connection: one reader
// thread, any number of writers, no extensions. Written out here so a video
// frame is read straight into one reused buffer and a mouse move is on the
// wire in a single write.

use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpStream, ToSocketAddrs};
use std::sync::Mutex;
use std::time::Duration;

pub enum Message {
    Text,
    Binary,
}

pub struct Reader {
    stream: BufReader<TcpStream>,
}

/// The sending half; shared between the threads that have something to say.
pub struct Writer {
    stream: Mutex<TcpStream>,
    mask: Mutex<u32>,
}

fn other(text: &'static str) -> io::Error { io::Error::new(io::ErrorKind::Other, text) }

fn xorshift(state: &mut u32) -> u32 {
    let mut x = *state;
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    *state = x;
    x
}

fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let n = (chunk[0] as u32) << 16 | (*chunk.get(1).unwrap_or(&0) as u32) << 8 | *chunk.get(2).unwrap_or(&0) as u32;
        out.push(ALPHABET[(n >> 18) as usize & 63] as char);
        out.push(ALPHABET[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 { ALPHABET[(n >> 6) as usize & 63] as char } else { '=' });
        out.push(if chunk.len() > 2 { ALPHABET[n as usize & 63] as char } else { '=' });
    }
    out
}

pub fn connect(host: &str, port: u16) -> io::Result<(Reader, Writer)> {
    let address = (host, port).to_socket_addrs()?.next().ok_or(other("address not found"))?;
    let stream = TcpStream::connect_timeout(&address, Duration::from_secs(4))?;
    stream.set_nodelay(true)?;
    acknowledge_at_once(&stream);
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    stream.set_write_timeout(Some(Duration::from_secs(5)))?;

    let mut out = stream.try_clone()?;
    let mut seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.subsec_nanos() ^ d.as_secs() as u32).unwrap_or(0x9e37_79b9) | 1;
    // The key is 16 arbitrary bytes; the host only echoes a hash of it.
    let mut key = [0u8; 16];
    for byte in key.iter_mut() { *byte = (xorshift(&mut seed) >> 16) as u8; }
    let request = format!(
        "GET / HTTP/1.1\r\nHost: {host}:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
         Sec-WebSocket-Key: {}\r\nSec-WebSocket-Version: 13\r\n\r\n", base64(&key));
    out.write_all(request.as_bytes())?;

    let mut reader = BufReader::with_capacity(256 * 1024, stream);
    let mut line = String::new();
    reader.read_line(&mut line)?;
    if !line.starts_with("HTTP/1.1 101") { return Err(other("the host refused the connection")); }
    loop {
        line.clear();
        if reader.read_line(&mut line)? == 0 { return Err(other("connection closed during the handshake")); }
        if line == "\r\n" || line == "\n" { break; }
    }
    // From here the reader waits as long as it takes; `Writer::close` ends it.
    reader.get_ref().set_read_timeout(None)?;

    Ok((Reader { stream: reader }, Writer { stream: Mutex::new(out), mask: Mutex::new(seed) }))
}

impl Reader {
    /// Reads the next whole message into `buffer`. Pings are answered through
    /// `writer`. An error means the connection is over.
    pub fn read(&mut self, buffer: &mut Vec<u8>, writer: &Writer) -> io::Result<Message> {
        buffer.clear();
        let mut kind: Option<Message> = None;
        loop {
            let mut head = [0u8; 2];
            self.stream.read_exact(&mut head)?;
            let fin = head[0] & 0x80 != 0;
            let opcode = head[0] & 0x0f;
            let masked = head[1] & 0x80 != 0;
            let mut length = (head[1] & 0x7f) as u64;
            if length == 126 {
                let mut b = [0u8; 2];
                self.stream.read_exact(&mut b)?;
                length = u16::from_be_bytes(b) as u64;
            } else if length == 127 {
                let mut b = [0u8; 8];
                self.stream.read_exact(&mut b)?;
                length = u64::from_be_bytes(b);
            }
            if length > 256 * 1024 * 1024 { return Err(other("message too large")); }
            let mut mask = [0u8; 4];
            if masked { self.stream.read_exact(&mut mask)?; }

            let start = buffer.len();
            let control = opcode >= 8;
            let mut scratch = Vec::new();
            let target: &mut Vec<u8> = if control { &mut scratch } else { buffer };
            let at = if control { 0 } else { start };
            target.resize(at + length as usize, 0);
            self.stream.read_exact(&mut target[at..])?;
            if masked {
                for (i, b) in target[at..].iter_mut().enumerate() { *b ^= mask[i & 3]; }
            }

            match opcode {
                0 => {}
                1 => kind = Some(Message::Text),
                2 => kind = Some(Message::Binary),
                8 => return Err(other("closed by the host")),
                9 => { let _ = writer.send(10, &scratch); continue; }
                _ => continue,
            }
            if fin {
                return kind.ok_or(other("continuation without a start"));
            }
        }
    }
}

impl Writer {
    fn send(&self, opcode: u8, payload: &[u8]) -> io::Result<()> {
        let mask = {
            let mut state = self.mask.lock().unwrap();
            // The mask only has to differ from frame to frame.
            xorshift(&mut state).to_le_bytes()
        };
        let mut frame = Vec::with_capacity(payload.len() + 14);
        frame.push(0x80 | opcode);
        if payload.len() < 126 {
            frame.push(0x80 | payload.len() as u8);
        } else if payload.len() <= 0xffff {
            frame.push(0x80 | 126);
            frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
        } else {
            frame.push(0x80 | 127);
            frame.extend_from_slice(&(payload.len() as u64).to_be_bytes());
        }
        frame.extend_from_slice(&mask);
        frame.extend(payload.iter().enumerate().map(|(i, b)| b ^ mask[i & 3]));
        self.stream.lock().unwrap().write_all(&frame)
    }

    pub fn text(&self, text: &str) -> io::Result<()> { self.send(1, text.as_bytes()) }

    /// Ends the connection; the reader's pending `read` returns an error.
    pub fn close(&self) {
        let _ = self.send(8, &[]);
        if let Ok(stream) = self.stream.lock() { let _ = stream.shutdown(Shutdown::Both); }
    }
}

/// Windows normally waits up to 200 ms before acknowledging a lone packet.
/// The Mac's sender waits for those acknowledgements whenever it is building
/// up speed, so here every packet is acknowledged at once.
#[cfg(windows)]
fn acknowledge_at_once(stream: &TcpStream) {
    use std::os::windows::io::AsRawSocket;
    #[link(name = "ws2_32")]
    extern "system" {
        fn WSAIoctl(socket: usize, code: u32, input: *const core::ffi::c_void, input_len: u32,
                    output: *mut core::ffi::c_void, output_len: u32, returned: *mut u32,
                    overlapped: *mut core::ffi::c_void, completion: *const core::ffi::c_void) -> i32;
    }
    const SIO_TCP_SET_ACK_FREQUENCY: u32 = 0x9800_0017;
    let frequency: u32 = 1;
    let mut returned: u32 = 0;
    // Best effort: a system that refuses simply keeps its default.
    unsafe {
        WSAIoctl(stream.as_raw_socket() as usize, SIO_TCP_SET_ACK_FREQUENCY,
                 &frequency as *const u32 as *const core::ffi::c_void, 4,
                 std::ptr::null_mut(), 0, &mut returned, std::ptr::null_mut(), std::ptr::null());
    }
}

#[cfg(not(windows))]
fn acknowledge_at_once(_stream: &TcpStream) {}
