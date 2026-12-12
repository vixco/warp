// The Mac's cursor image arrives as a PNG at twice its size on screen. It is
// decoded and scaled here to the exact pixels this computer's own (hardware)
// cursor will wear.

pub struct CursorImage {
    pub width: u32,
    pub height: u32,
    /// BGRA, straight alpha, top row first: what a Windows cursor bitmap takes.
    pub bgra: Vec<u8>,
    pub hot_x: u32,
    pub hot_y: u32,
}

pub fn decode_base64(text: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(text.len() * 3 / 4);
    let (mut acc, mut bits) = (0u32, 0u32);
    for c in text.bytes() {
        let v = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' | b'-' => 62,
            b'/' | b'_' => 63,
            b'=' | b'\r' | b'\n' => continue,
            _ => return None,
        };
        acc = (acc << 6) | v as u32;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
        }
    }
    Some(out)
}

/// `width` and `height` are the cursor's size in Mac points, `scale` how many
/// of this monitor's pixels one point covers (1 when the picture is shown
/// pixel for pixel).
pub fn build(png_base64: &str, width: f64, height: f64, hot_x: f64, hot_y: f64, scale: f64) -> Option<CursorImage> {
    let bytes = decode_base64(png_base64)?;
    let mut decoder = png::Decoder::new(bytes.as_slice());
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = decoder.read_info().ok()?;
    let mut pixels = vec![0u8; reader.output_buffer_size()];
    let info = reader.next_frame(&mut pixels).ok()?;
    let (sw, sh) = (info.width as usize, info.height as usize);
    if sw == 0 || sh == 0 { return None; }
    let channels = match info.color_type {
        png::ColorType::Rgba => 4,
        png::ColorType::Rgb => 3,
        png::ColorType::GrayscaleAlpha => 2,
        png::ColorType::Grayscale => 1,
        _ => return None,
    };
    // Premultiplied RGBA in floats, so transparent pixels do not bleed colour
    // into their neighbours when averaged.
    let source: Vec<[f32; 4]> = pixels[..sw * sh * channels].chunks_exact(channels).map(|p| {
        let (r, g, b, a) = match channels {
            4 => (p[0], p[1], p[2], p[3]),
            3 => (p[0], p[1], p[2], 255),
            2 => (p[0], p[0], p[0], p[1]),
            _ => (p[0], p[0], p[0], 255),
        };
        let alpha = a as f32 / 255.0;
        [r as f32 * alpha, g as f32 * alpha, b as f32 * alpha, a as f32]
    }).collect();

    let dw = ((width * scale).round() as usize).clamp(1, 128);
    let dh = ((height * scale).round() as usize).clamp(1, 128);
    let mut bgra = vec![0u8; dw * dh * 4];
    let (fx, fy) = (sw as f32 / dw as f32, sh as f32 / dh as f32);
    for y in 0..dh {
        let (y0, y1) = (y as f32 * fy, (y + 1) as f32 * fy);
        for x in 0..dw {
            let (x0, x1) = (x as f32 * fx, (x + 1) as f32 * fx);
            // Area average of the source pixels this destination pixel covers.
            let mut sum = [0f32; 4];
            let mut area = 0f32;
            let mut sy = y0.floor() as usize;
            while (sy as f32) < y1 && sy < sh {
                let hy = (y1.min(sy as f32 + 1.0) - y0.max(sy as f32)).max(0.0);
                let mut sx = x0.floor() as usize;
                while (sx as f32) < x1 && sx < sw {
                    let wx = (x1.min(sx as f32 + 1.0) - x0.max(sx as f32)).max(0.0);
                    let weight = wx * hy;
                    let p = source[sy * sw + sx];
                    for c in 0..4 { sum[c] += p[c] * weight; }
                    area += weight;
                    sx += 1;
                }
                sy += 1;
            }
            if area <= 0.0 { continue; }
            let alpha = sum[3] / area;
            let o = (y * dw + x) * 4;
            if alpha > 0.0 {
                let un = 255.0 / alpha;
                bgra[o] = (sum[2] / area * un).round().clamp(0.0, 255.0) as u8;
                bgra[o + 1] = (sum[1] / area * un).round().clamp(0.0, 255.0) as u8;
                bgra[o + 2] = (sum[0] / area * un).round().clamp(0.0, 255.0) as u8;
                bgra[o + 3] = alpha.round().clamp(0.0, 255.0) as u8;
            }
        }
    }
    Some(CursorImage {
        width: dw as u32,
        height: dh as u32,
        bgra,
        hot_x: ((hot_x * scale).round().max(0.0) as u32).min(dw as u32 - 1),
        hot_y: ((hot_y * scale).round().max(0.0) as u32).min(dh as u32 - 1),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64() {
        assert_eq!(decode_base64("d2FycA==").unwrap(), b"warp");
        assert_eq!(decode_base64("AAEC").unwrap(), vec![0, 1, 2]);
    }

    #[test]
    fn halves_a_cursor() {
        // 2x2 PNG: opaque red, transparent, transparent, opaque red -> one
        // half-transparent red pixel.
        let mut png_bytes = Vec::new();
        {
            let mut encoder = png::Encoder::new(&mut png_bytes, 2, 2);
            encoder.set_color(png::ColorType::Rgba);
            encoder.set_depth(png::BitDepth::Eight);
            let mut writer = encoder.write_header().unwrap();
            writer.write_image_data(&[255, 0, 0, 255, 0, 255, 0, 0, 0, 255, 0, 0, 255, 0, 0, 255]).unwrap();
        }
        let alphabet = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut text = String::new();
        for chunk in png_bytes.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
            text.push(alphabet[(n >> 18) as usize & 63] as char);
            text.push(alphabet[(n >> 12) as usize & 63] as char);
            text.push(if chunk.len() > 1 { alphabet[(n >> 6) as usize & 63] as char } else { '=' });
            text.push(if chunk.len() > 2 { alphabet[n as usize & 63] as char } else { '=' });
        }
        let image = build(&text, 1.0, 1.0, 0.0, 0.0, 1.0).unwrap();
        assert_eq!((image.width, image.height), (1, 1));
        assert_eq!(image.bgra, vec![0, 0, 255, 128]);
    }
}
