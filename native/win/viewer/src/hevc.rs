// The part of an HEVC decoder that hardware does not do: reading parameter
// sets and slice headers, and keeping track of which decoded pictures are
// still needed as references. The GPU does everything below that.
//
// Field names follow the HEVC specification (ITU-T H.265, section 7.3) so the
// code can be read next to it.

use std::collections::HashMap;

#[derive(Debug)]
pub struct ParseError(pub &'static str);
type Res<T> = Result<T, ParseError>;

// ---------------------------------------------------------------------------
// Bit reader over a NAL unit payload with emulation prevention removed.

struct Bits<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Bits<'a> {
    fn new(data: &'a [u8]) -> Self { Bits { data, pos: 0 } }

    fn bit(&mut self) -> Res<u32> {
        let byte = *self.data.get(self.pos >> 3).ok_or(ParseError("ran out of bits"))?;
        let v = (byte >> (7 - (self.pos & 7))) & 1;
        self.pos += 1;
        Ok(v as u32)
    }

    fn flag(&mut self) -> Res<bool> { Ok(self.bit()? != 0) }

    fn u(&mut self, n: u32) -> Res<u32> {
        let mut v = 0u32;
        for _ in 0..n { v = (v << 1) | self.bit()?; }
        Ok(v)
    }

    fn skip(&mut self, n: usize) -> Res<()> {
        if self.pos + n > self.data.len() * 8 { return Err(ParseError("ran out of bits")); }
        self.pos += n;
        Ok(())
    }

    fn ue(&mut self) -> Res<u32> {
        let mut zeros = 0;
        while self.bit()? == 0 {
            zeros += 1;
            if zeros > 31 { return Err(ParseError("bad exp-golomb code")); }
        }
        Ok(((1u64 << zeros) - 1 + self.u(zeros)? as u64) as u32)
    }

    fn se(&mut self) -> Res<i32> {
        let k = self.ue()? as i64;
        Ok(if k & 1 == 1 { (k + 1) / 2 } else { -(k / 2) } as i32)
    }
}

/// Removes the emulation prevention bytes (00 00 03 -> 00 00).
fn unescape(data: &[u8], limit: usize) -> Vec<u8> {
    let data = &data[..data.len().min(limit)];
    let mut out = Vec::with_capacity(data.len());
    let mut zeros = 0;
    for &b in data {
        if zeros >= 2 && b == 3 { zeros = 0; continue; }
        zeros = if b == 0 { zeros + 1 } else { 0 };
        out.push(b);
    }
    out
}

/// Splits an Annex-B access unit into NAL units (without start codes).
pub fn split_nals(data: &[u8]) -> Vec<&[u8]> {
    let mut out = Vec::with_capacity(8);
    let mut i = 0;
    let mut start: Option<usize> = None;
    let n = data.len();
    while i + 3 <= n {
        if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            if let Some(s) = start {
                let mut end = i;
                while end > s && data[end - 1] == 0 { end -= 1; }
                if end > s { out.push(&data[s..end]); }
            }
            start = Some(i + 3);
            i += 3;
        } else {
            i += 1;
        }
    }
    if let Some(s) = start {
        let mut end = n;
        while end > s && data[end - 1] == 0 { end -= 1; }
        if end > s { out.push(&data[s..end]); }
    }
    out
}

pub const NAL_BLA_W_LP: u8 = 16;
pub const NAL_IDR_W_RADL: u8 = 19;
pub const NAL_IDR_N_LP: u8 = 20;
pub const NAL_CRA: u8 = 21;
pub const NAL_SPS: u8 = 33;
pub const NAL_PPS: u8 = 34;

pub const WAITING_FOR_KEY: &str = "waiting for a key frame";

pub fn nal_type(nal: &[u8]) -> u8 { (nal[0] >> 1) & 0x3f }
fn temporal_id(nal: &[u8]) -> u8 { (nal[1] & 7).saturating_sub(1) }

// ---------------------------------------------------------------------------
// Parameter sets

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ShortTermRps {
    /// Negative deltas first (closest first), then positive ones.
    pub delta_poc: Vec<i32>,
    pub used: Vec<bool>,
    pub num_negative: usize,
}

impl ShortTermRps {
    fn num_delta_pocs(&self) -> usize { self.delta_poc.len() }
}

/// Quantisation matrices in the order they are coded (up-right diagonal
/// scan), which is also the order DXVA wants them in.
#[derive(Clone, Debug, PartialEq)]
pub struct ScalingList {
    pub list4: [[u8; 16]; 6],
    pub list8: [[u8; 64]; 6],
    pub list16: [[u8; 64]; 6],
    pub list32: [[u8; 64]; 2],
    pub dc16: [u8; 6],
    pub dc32: [u8; 2],
}

const DEFAULT_INTRA: [u8; 64] = [
    16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 17, 16, 17, 16, 17, 18, 17, 18, 18, 17, 18, 21, 19, 20, 21, 20, 19, 21, 24, 22, 22,
    24, 24, 22, 22, 24, 25, 25, 27, 30, 27, 25, 25, 29, 31, 35, 35, 31, 29, 36, 41, 44, 41, 36, 47, 54, 54, 47, 65, 70, 65, 88,
    88, 115,
];
const DEFAULT_INTER: [u8; 64] = [
    16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 17, 17, 17, 17, 17, 18, 18, 18, 18, 18, 18, 20, 20, 20, 20, 20, 20, 20, 24, 24, 24,
    24, 24, 24, 24, 24, 25, 25, 25, 25, 25, 25, 25, 28, 28, 28, 28, 28, 28, 33, 33, 33, 33, 33, 41, 41, 41, 41, 54, 54, 54, 71,
    71, 91,
];

impl Default for ScalingList {
    fn default() -> Self {
        let mut s = ScalingList {
            list4: [[16; 16]; 6],
            list8: [[0; 64]; 6],
            list16: [[0; 64]; 6],
            list32: [[0; 64]; 2],
            dc16: [16; 6],
            dc32: [16; 2],
        };
        for m in 0..6 {
            let table = if m < 3 { DEFAULT_INTRA } else { DEFAULT_INTER };
            s.list8[m] = table;
            s.list16[m] = table;
        }
        s.list32[0] = DEFAULT_INTRA;
        s.list32[1] = DEFAULT_INTER;
        s
    }
}

impl ScalingList {
    fn get(&self, size: usize, matrix: usize) -> ([u8; 64], u8) {
        match size {
            0 => { let mut l = [0u8; 64]; l[..16].copy_from_slice(&self.list4[matrix]); (l, 16) }
            1 => (self.list8[matrix], 16),
            2 => (self.list16[matrix], self.dc16[matrix]),
            _ => (self.list32[matrix / 3], self.dc32[matrix / 3]),
        }
    }

    fn set(&mut self, size: usize, matrix: usize, list: &[u8; 64], dc: u8) {
        match size {
            0 => self.list4[matrix].copy_from_slice(&list[..16]),
            1 => self.list8[matrix] = *list,
            2 => { self.list16[matrix] = *list; self.dc16[matrix] = dc; }
            _ => { self.list32[matrix / 3] = *list; self.dc32[matrix / 3] = dc; }
        }
    }

    fn parse(r: &mut Bits) -> Res<ScalingList> {
        let mut s = ScalingList::default();
        let defaults = ScalingList::default();
        for size in 0..4usize {
            let step = if size == 3 { 3 } else { 1 };
            let mut matrix = 0usize;
            while matrix < 6 {
                if !r.flag()? {
                    // scaling_list_pred_matrix_id_delta
                    let delta = r.ue()? as usize * step;
                    if delta == 0 {
                        let (list, dc) = defaults.get(size, matrix);
                        s.set(size, matrix, &list, dc);
                    } else {
                        if delta > matrix { return Err(ParseError("bad scaling list reference")); }
                        let (list, dc) = s.get(size, matrix - delta);
                        s.set(size, matrix, &list, dc);
                    }
                } else {
                    let count = if size == 0 { 16 } else { 64 };
                    let mut next = 8i32;
                    let mut dc = 16u8;
                    if size > 1 {
                        next = r.se()? + 8;
                        dc = next as u8;
                    }
                    let mut list = [0u8; 64];
                    for item in list.iter_mut().take(count) {
                        next = (next + r.se()? + 256) % 256;
                        *item = next as u8;
                    }
                    s.set(size, matrix, &list, dc);
                }
                matrix += step;
            }
        }
        Ok(s)
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Sps {
    pub id: u32,
    pub chroma_format_idc: u32,
    pub separate_colour_plane_flag: bool,
    pub width: u32,
    pub height: u32,
    /// Visible size after the conformance window.
    pub crop_width: u32,
    pub crop_height: u32,
    pub crop_left: u32,
    pub crop_top: u32,
    pub bit_depth_luma: u32,
    pub bit_depth_chroma: u32,
    pub log2_max_poc_lsb: u32,
    pub max_dec_pic_buffering_minus1: u32,
    pub max_num_reorder_pics: u32,
    pub log2_min_cb_size: u32,
    pub log2_diff_max_min_cb_size: u32,
    pub log2_min_tb_size: u32,
    pub log2_diff_max_min_tb_size: u32,
    pub max_transform_hierarchy_depth_inter: u32,
    pub max_transform_hierarchy_depth_intra: u32,
    pub scaling_list_enabled_flag: bool,
    pub scaling_list: Option<ScalingList>,
    pub amp_enabled_flag: bool,
    pub sample_adaptive_offset_enabled_flag: bool,
    pub pcm_enabled_flag: bool,
    pub pcm_bit_depth_luma: u32,
    pub pcm_bit_depth_chroma: u32,
    pub log2_min_pcm_cb_size: u32,
    pub log2_diff_max_min_pcm_cb_size: u32,
    pub pcm_loop_filter_disabled_flag: bool,
    pub st_rps: Vec<ShortTermRps>,
    pub long_term_ref_pics_present_flag: bool,
    pub lt_ref_pic_poc_lsb_sps: Vec<u32>,
    pub used_by_curr_pic_lt_sps_flag: Vec<bool>,
    pub sps_temporal_mvp_enabled_flag: bool,
    pub strong_intra_smoothing_enabled_flag: bool,
    pub video_full_range_flag: bool,
    pub colour_primaries: u32,
    pub transfer_characteristics: u32,
    pub matrix_coeffs: u32,
}

impl Sps {
    pub fn pic_width_in_ctbs(&self) -> u32 {
        let ctb = 1 << (self.log2_min_cb_size + self.log2_diff_max_min_cb_size);
        (self.width + ctb - 1) / ctb
    }
    pub fn pic_height_in_ctbs(&self) -> u32 {
        let ctb = 1 << (self.log2_min_cb_size + self.log2_diff_max_min_cb_size);
        (self.height + ctb - 1) / ctb
    }
}

fn profile_tier_level(r: &mut Bits, max_sub_layers_minus1: u32) -> Res<()> {
    r.skip(88)?; // general profile, tier, compatibility and constraint flags
    r.skip(8)?; // general_level_idc
    let mut profile = [false; 8];
    let mut level = [false; 8];
    for i in 0..max_sub_layers_minus1 as usize {
        profile[i] = r.flag()?;
        level[i] = r.flag()?;
    }
    if max_sub_layers_minus1 > 0 {
        for _ in max_sub_layers_minus1..8 { r.skip(2)?; }
    }
    for i in 0..max_sub_layers_minus1 as usize {
        if profile[i] { r.skip(88)?; }
        if level[i] { r.skip(8)?; }
    }
    Ok(())
}

/// st_ref_pic_set(idx). `in_slice` is true for the set coded in a slice
/// header (idx == num_short_term_ref_pic_sets). Returns the set and
/// NumDeltaPocs of the set it was predicted from (0 if not predicted).
fn st_ref_pic_set(r: &mut Bits, idx: usize, sets: &[ShortTermRps], in_slice: bool) -> Res<(ShortTermRps, u32)> {
    let predicted = idx != 0 && r.flag()?;
    if !predicted {
        let negative = r.ue()? as usize;
        let positive = r.ue()? as usize;
        if negative > 16 || positive > 16 { return Err(ParseError("too many reference pictures")); }
        let mut rps = ShortTermRps { num_negative: negative, ..Default::default() };
        let mut poc = 0i32;
        for _ in 0..negative {
            poc -= r.ue()? as i32 + 1;
            rps.delta_poc.push(poc);
            rps.used.push(r.flag()?);
        }
        poc = 0;
        for _ in 0..positive {
            poc += r.ue()? as i32 + 1;
            rps.delta_poc.push(poc);
            rps.used.push(r.flag()?);
        }
        return Ok((rps, 0));
    }

    let delta_idx = if in_slice { r.ue()? as usize + 1 } else { 1 };
    if delta_idx > idx { return Err(ParseError("bad reference picture set index")); }
    let reference = &sets[idx - delta_idx];
    let sign = r.bit()? as i32;
    let abs = r.ue()? as i32 + 1;
    let delta_rps = (1 - 2 * sign) * abs;
    let n = reference.num_delta_pocs();
    let mut used_flag = vec![false; n + 1];
    let mut use_delta = vec![true; n + 1];
    for j in 0..=n {
        used_flag[j] = r.flag()?;
        if !used_flag[j] { use_delta[j] = r.flag()?; }
    }
    let ref_neg = reference.num_negative;
    let ref_pos = n - ref_neg;
    let mut rps = ShortTermRps::default();
    // Negative deltas (equation 7-61).
    for j in (0..ref_pos).rev() {
        let d = reference.delta_poc[ref_neg + j] + delta_rps;
        if d < 0 && use_delta[ref_neg + j] { rps.delta_poc.push(d); rps.used.push(used_flag[ref_neg + j]); }
    }
    if delta_rps < 0 && use_delta[n] { rps.delta_poc.push(delta_rps); rps.used.push(used_flag[n]); }
    for j in 0..ref_neg {
        let d = reference.delta_poc[j] + delta_rps;
        if d < 0 && use_delta[j] { rps.delta_poc.push(d); rps.used.push(used_flag[j]); }
    }
    rps.num_negative = rps.delta_poc.len();
    // Positive deltas (equation 7-62).
    for j in (0..ref_neg).rev() {
        let d = reference.delta_poc[j] + delta_rps;
        if d > 0 && use_delta[j] { rps.delta_poc.push(d); rps.used.push(used_flag[j]); }
    }
    if delta_rps > 0 && use_delta[n] { rps.delta_poc.push(delta_rps); rps.used.push(used_flag[n]); }
    for j in 0..ref_pos {
        let d = reference.delta_poc[ref_neg + j] + delta_rps;
        if d > 0 && use_delta[ref_neg + j] { rps.delta_poc.push(d); rps.used.push(used_flag[ref_neg + j]); }
    }
    if rps.delta_poc.len() > 16 { return Err(ParseError("too many reference pictures")); }
    Ok((rps, n as u32))
}

pub fn parse_sps(nal: &[u8]) -> Res<Sps> {
    if nal.len() < 4 { return Err(ParseError("short SPS")); }
    let rbsp = unescape(&nal[2..], usize::MAX);
    let r = &mut Bits::new(&rbsp);
    let mut s = Sps::default();
    r.skip(4)?; // sps_video_parameter_set_id
    let max_sub_layers_minus1 = r.u(3)?;
    r.skip(1)?; // sps_temporal_id_nesting_flag
    profile_tier_level(r, max_sub_layers_minus1)?;
    s.id = r.ue()?;
    s.chroma_format_idc = r.ue()?;
    if s.chroma_format_idc == 3 { s.separate_colour_plane_flag = r.flag()?; }
    s.width = r.ue()?;
    s.height = r.ue()?;
    if s.width == 0 || s.height == 0 || s.width > 16384 || s.height > 16384 {
        return Err(ParseError("bad picture size"));
    }
    let (mut left, mut right, mut top, mut bottom) = (0, 0, 0, 0);
    if r.flag()? {
        left = r.ue()?; right = r.ue()?; top = r.ue()?; bottom = r.ue()?;
    }
    let (sub_w, sub_h) = match s.chroma_format_idc { 1 => (2, 2), 2 => (2, 1), _ => (1, 1) };
    s.crop_left = left * sub_w;
    s.crop_top = top * sub_h;
    s.crop_width = s.width.saturating_sub((left + right) * sub_w).max(2);
    s.crop_height = s.height.saturating_sub((top + bottom) * sub_h).max(2);
    s.bit_depth_luma = r.ue()? + 8;
    s.bit_depth_chroma = r.ue()? + 8;
    s.log2_max_poc_lsb = r.ue()? + 4;
    if s.log2_max_poc_lsb > 16 { return Err(ParseError("bad POC size")); }
    let ordering_present = r.flag()?;
    let first = if ordering_present { 0 } else { max_sub_layers_minus1 };
    for _ in first..=max_sub_layers_minus1 {
        // The highest sub-layer comes last; its values are the ones that count.
        s.max_dec_pic_buffering_minus1 = r.ue()?;
        s.max_num_reorder_pics = r.ue()?;
        r.ue()?; // sps_max_latency_increase_plus1
    }
    s.log2_min_cb_size = r.ue()? + 3;
    s.log2_diff_max_min_cb_size = r.ue()?;
    s.log2_min_tb_size = r.ue()? + 2;
    s.log2_diff_max_min_tb_size = r.ue()?;
    if s.log2_min_cb_size + s.log2_diff_max_min_cb_size > 6 { return Err(ParseError("bad block size")); }
    s.max_transform_hierarchy_depth_inter = r.ue()?;
    s.max_transform_hierarchy_depth_intra = r.ue()?;
    s.scaling_list_enabled_flag = r.flag()?;
    if s.scaling_list_enabled_flag && r.flag()? {
        s.scaling_list = Some(ScalingList::parse(r)?);
    }
    s.amp_enabled_flag = r.flag()?;
    s.sample_adaptive_offset_enabled_flag = r.flag()?;
    s.pcm_enabled_flag = r.flag()?;
    if s.pcm_enabled_flag {
        s.pcm_bit_depth_luma = r.u(4)? + 1;
        s.pcm_bit_depth_chroma = r.u(4)? + 1;
        s.log2_min_pcm_cb_size = r.ue()? + 3;
        s.log2_diff_max_min_pcm_cb_size = r.ue()?;
        s.pcm_loop_filter_disabled_flag = r.flag()?;
    }
    let sets = r.ue()? as usize;
    if sets > 64 { return Err(ParseError("too many reference picture sets")); }
    for i in 0..sets {
        let (rps, _) = st_ref_pic_set(r, i, &s.st_rps, false)?;
        s.st_rps.push(rps);
    }
    s.long_term_ref_pics_present_flag = r.flag()?;
    if s.long_term_ref_pics_present_flag {
        let n = r.ue()?;
        if n > 32 { return Err(ParseError("too many long-term pictures")); }
        for _ in 0..n {
            s.lt_ref_pic_poc_lsb_sps.push(r.u(s.log2_max_poc_lsb)?);
            s.used_by_curr_pic_lt_sps_flag.push(r.flag()?);
        }
    }
    s.sps_temporal_mvp_enabled_flag = r.flag()?;
    s.strong_intra_smoothing_enabled_flag = r.flag()?;
    // Unspecified colour: assume what the host sends.
    s.colour_primaries = 2;
    s.transfer_characteristics = 2;
    s.matrix_coeffs = 2;
    if r.flag()? {
        // VUI: only the colour description matters here.
        if r.flag()? && r.u(8)? == 255 { r.skip(32)?; }
        if r.flag()? { r.skip(1)?; }
        if r.flag()? {
            r.skip(3)?;
            s.video_full_range_flag = r.flag()?;
            if r.flag()? {
                s.colour_primaries = r.u(8)?;
                s.transfer_characteristics = r.u(8)?;
                s.matrix_coeffs = r.u(8)?;
            }
        }
    }
    Ok(s)
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Pps {
    pub id: u32,
    pub sps_id: u32,
    pub dependent_slice_segments_enabled_flag: bool,
    pub output_flag_present_flag: bool,
    pub num_extra_slice_header_bits: u32,
    pub sign_data_hiding_enabled_flag: bool,
    pub cabac_init_present_flag: bool,
    pub num_ref_idx_l0_default_active_minus1: u32,
    pub num_ref_idx_l1_default_active_minus1: u32,
    pub init_qp_minus26: i32,
    pub constrained_intra_pred_flag: bool,
    pub transform_skip_enabled_flag: bool,
    pub cu_qp_delta_enabled_flag: bool,
    pub diff_cu_qp_delta_depth: u32,
    pub pps_cb_qp_offset: i32,
    pub pps_cr_qp_offset: i32,
    pub pps_slice_chroma_qp_offsets_present_flag: bool,
    pub weighted_pred_flag: bool,
    pub weighted_bipred_flag: bool,
    pub transquant_bypass_enabled_flag: bool,
    pub tiles_enabled_flag: bool,
    pub entropy_coding_sync_enabled_flag: bool,
    pub num_tile_columns: u32,
    pub num_tile_rows: u32,
    pub uniform_spacing_flag: bool,
    /// Explicit sizes when the spacing is not uniform (all but the last).
    pub column_width_minus1: Vec<u32>,
    pub row_height_minus1: Vec<u32>,
    pub loop_filter_across_tiles_enabled_flag: bool,
    pub pps_loop_filter_across_slices_enabled_flag: bool,
    pub deblocking_filter_override_enabled_flag: bool,
    pub pps_deblocking_filter_disabled_flag: bool,
    pub pps_beta_offset_div2: i32,
    pub pps_tc_offset_div2: i32,
    pub scaling_list: Option<ScalingList>,
    pub lists_modification_present_flag: bool,
    pub log2_parallel_merge_level_minus2: u32,
    pub slice_segment_header_extension_present_flag: bool,
}

pub fn parse_pps(nal: &[u8]) -> Res<Pps> {
    if nal.len() < 3 { return Err(ParseError("short PPS")); }
    let rbsp = unescape(&nal[2..], usize::MAX);
    let r = &mut Bits::new(&rbsp);
    let mut p = Pps { num_tile_columns: 1, num_tile_rows: 1, uniform_spacing_flag: true, ..Default::default() };
    p.id = r.ue()?;
    p.sps_id = r.ue()?;
    if p.id > 63 || p.sps_id > 15 { return Err(ParseError("bad parameter set id")); }
    p.dependent_slice_segments_enabled_flag = r.flag()?;
    p.output_flag_present_flag = r.flag()?;
    p.num_extra_slice_header_bits = r.u(3)?;
    p.sign_data_hiding_enabled_flag = r.flag()?;
    p.cabac_init_present_flag = r.flag()?;
    p.num_ref_idx_l0_default_active_minus1 = r.ue()?;
    p.num_ref_idx_l1_default_active_minus1 = r.ue()?;
    p.init_qp_minus26 = r.se()?;
    p.constrained_intra_pred_flag = r.flag()?;
    p.transform_skip_enabled_flag = r.flag()?;
    p.cu_qp_delta_enabled_flag = r.flag()?;
    if p.cu_qp_delta_enabled_flag { p.diff_cu_qp_delta_depth = r.ue()?; }
    p.pps_cb_qp_offset = r.se()?;
    p.pps_cr_qp_offset = r.se()?;
    p.pps_slice_chroma_qp_offsets_present_flag = r.flag()?;
    p.weighted_pred_flag = r.flag()?;
    p.weighted_bipred_flag = r.flag()?;
    p.transquant_bypass_enabled_flag = r.flag()?;
    p.tiles_enabled_flag = r.flag()?;
    p.entropy_coding_sync_enabled_flag = r.flag()?;
    if p.tiles_enabled_flag {
        p.num_tile_columns = r.ue()? + 1;
        p.num_tile_rows = r.ue()? + 1;
        if p.num_tile_columns > 20 || p.num_tile_rows > 22 { return Err(ParseError("too many tiles")); }
        p.uniform_spacing_flag = r.flag()?;
        if !p.uniform_spacing_flag {
            for _ in 0..p.num_tile_columns - 1 { p.column_width_minus1.push(r.ue()?); }
            for _ in 0..p.num_tile_rows - 1 { p.row_height_minus1.push(r.ue()?); }
        }
        p.loop_filter_across_tiles_enabled_flag = r.flag()?;
    }
    p.pps_loop_filter_across_slices_enabled_flag = r.flag()?;
    if r.flag()? {
        p.deblocking_filter_override_enabled_flag = r.flag()?;
        p.pps_deblocking_filter_disabled_flag = r.flag()?;
        if !p.pps_deblocking_filter_disabled_flag {
            p.pps_beta_offset_div2 = r.se()?;
            p.pps_tc_offset_div2 = r.se()?;
        }
    }
    if r.flag()? { p.scaling_list = Some(ScalingList::parse(r)?); }
    p.lists_modification_present_flag = r.flag()?;
    p.log2_parallel_merge_level_minus2 = r.ue()?;
    p.slice_segment_header_extension_present_flag = r.flag()?;
    Ok(p)
}

impl Pps {
    /// Tile column widths and row heights in coding tree blocks.
    pub fn tile_sizes(&self, sps: &Sps) -> (Vec<u32>, Vec<u32>) {
        let split = |count: u32, total: u32, explicit: &[u32]| -> Vec<u32> {
            if self.uniform_spacing_flag {
                (0..count).map(|i| (i + 1) * total / count - i * total / count).collect()
            } else {
                let mut sizes: Vec<u32> = explicit.iter().map(|v| v + 1).collect();
                let used: u32 = sizes.iter().sum();
                sizes.push(total.saturating_sub(used));
                sizes
            }
        };
        (split(self.num_tile_columns, sps.pic_width_in_ctbs(), &self.column_width_minus1),
         split(self.num_tile_rows, sps.pic_height_in_ctbs(), &self.row_height_minus1))
    }
}

// ---------------------------------------------------------------------------
// Slice header (the part before the reference lists) and picture bookkeeping

/// What the first slice of a picture says about the picture as a whole.
#[derive(Clone, Debug, Default)]
pub struct SliceInfo {
    pub pps_id: u32,
    pub first_slice_segment_in_pic_flag: bool,
    pub pic_order_cnt_lsb: u32,
    pub short_term_ref_pic_set_sps_flag: bool,
    /// Bits the reference picture set takes in the slice header (0 if it
    /// comes from the SPS).
    pub st_rps_bits: u32,
    pub rps_idx_num_delta_pocs: u32,
    pub rps: ShortTermRps,
    /// Long-term references: (POC or POC LSB, whole POC given, used by this picture).
    pub long_term: Vec<(i32, bool, bool)>,
}

fn ceil_log2(v: u32) -> u32 {
    if v <= 1 { 0 } else { 32 - (v - 1).leading_zeros() }
}

pub fn parse_slice(nal: &[u8], sps_by_id: &HashMap<u32, Sps>, pps_by_id: &HashMap<u32, Pps>) -> Res<SliceInfo> {
    if nal.len() < 3 { return Err(ParseError("short slice")); }
    let kind = nal_type(nal);
    // The header is short; a few hundred bytes cover any legal one.
    let rbsp = unescape(&nal[2..], 1024);
    let r = &mut Bits::new(&rbsp);
    let mut h = SliceInfo::default();
    h.first_slice_segment_in_pic_flag = r.flag()?;
    if (NAL_BLA_W_LP..=23).contains(&kind) { r.skip(1)?; } // no_output_of_prior_pics_flag
    h.pps_id = r.ue()?;
    let pps = pps_by_id.get(&h.pps_id).ok_or(ParseError("slice refers to an unknown PPS"))?;
    let sps = sps_by_id.get(&pps.sps_id).ok_or(ParseError("slice refers to an unknown SPS"))?;
    let mut dependent = false;
    if !h.first_slice_segment_in_pic_flag {
        if pps.dependent_slice_segments_enabled_flag { dependent = r.flag()?; }
        r.skip(ceil_log2(sps.pic_width_in_ctbs() * sps.pic_height_in_ctbs()) as usize)?;
    }
    if dependent { return Ok(h); }
    r.skip(pps.num_extra_slice_header_bits as usize)?;
    r.ue()?; // slice_type
    if pps.output_flag_present_flag { r.skip(1)?; }
    if sps.separate_colour_plane_flag { r.skip(2)?; }
    if kind == NAL_IDR_W_RADL || kind == NAL_IDR_N_LP { return Ok(h); }

    h.pic_order_cnt_lsb = r.u(sps.log2_max_poc_lsb)?;
    h.short_term_ref_pic_set_sps_flag = r.flag()?;
    if !h.short_term_ref_pic_set_sps_flag {
        let before = r.pos;
        let (rps, ref_deltas) = st_ref_pic_set(r, sps.st_rps.len(), &sps.st_rps, true)?;
        h.st_rps_bits = (r.pos - before) as u32;
        h.rps_idx_num_delta_pocs = ref_deltas;
        h.rps = rps;
    } else {
        let bits = ceil_log2(sps.st_rps.len() as u32);
        let idx = if bits > 0 { r.u(bits)? as usize } else { 0 };
        h.rps = sps.st_rps.get(idx).ok_or(ParseError("bad reference picture set index"))?.clone();
    }
    if sps.long_term_ref_pics_present_flag {
        let in_sps = sps.lt_ref_pic_poc_lsb_sps.len() as u32;
        let from_sps = if in_sps > 0 { r.ue()? } else { 0 };
        let from_slice = r.ue()?;
        if from_sps + from_slice > 32 { return Err(ParseError("too many long-term pictures")); }
        let mut cycle = 0u32;
        for i in 0..from_sps + from_slice {
            let (lsb, used) = if i < from_sps {
                let bits = ceil_log2(in_sps);
                let idx = if bits > 0 { r.u(bits)? as usize } else { 0 };
                (*sps.lt_ref_pic_poc_lsb_sps.get(idx).ok_or(ParseError("bad long-term index"))?,
                 sps.used_by_curr_pic_lt_sps_flag[idx])
            } else {
                (r.u(sps.log2_max_poc_lsb)?, r.flag()?)
            };
            let msb_present = r.flag()?;
            if msb_present {
                let delta = r.ue()?;
                cycle = if i == 0 || i == from_sps { delta } else { cycle + delta };
            }
            // The whole POC is resolved by the caller, which knows this picture's.
            h.long_term.push((if msb_present { (cycle as i32) << 16 | lsb as i32 } else { lsb as i32 }, msb_present, used));
        }
    }
    Ok(h)
}

/// A decoded picture that later pictures may still refer to.
#[derive(Clone, Copy, Debug)]
pub struct RefPic {
    pub poc: i32,
    pub surface: u8,
    pub long_term: bool,
}

#[derive(Debug)]
pub enum Step<'a> {
    /// No picture in this access unit (parameter sets only).
    Nothing,
    /// A picture that cannot be decoded: a reference is missing. Ask for a
    /// key frame.
    Broken(&'static str),
    Picture(Box<PictureOwned<'a>>),
}

/// Everything the hardware decoder needs to know about one picture. The
/// parameter sets are copies, so the tracker is free again at once.
pub struct PictureOwned<'a> {
    pub sps: Sps,
    pub pps: Pps,
    pub slice: SliceInfo,
    pub poc: i32,
    pub surface: u8,
    pub irap: bool,
    pub idr: bool,
    pub refs: Vec<RefPic>,
    pub st_curr_before: Vec<u8>,
    pub st_curr_after: Vec<u8>,
    pub lt_curr: Vec<u8>,
    pub slices: Vec<&'a [u8]>,
}

impl std::fmt::Debug for PictureOwned<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "poc {} surface {} refs {:?}", self.poc, self.surface, self.refs)
    }
}

/// Follows a stream picture by picture.
pub struct Tracker {
    sps: HashMap<u32, Sps>,
    pps: HashMap<u32, Pps>,
    dpb: Vec<RefPic>,
    prev_poc_tid0: i32,
    /// True until the first key frame after a start or a reset.
    need_irap: bool,
    surfaces: u8,
}

impl Tracker {
    pub fn new() -> Self {
        Tracker { sps: HashMap::new(), pps: HashMap::new(), dpb: Vec::new(), prev_poc_tid0: 0, need_irap: true, surfaces: 0 }
    }

    /// Forget every decoded picture: the next one must be a key frame.
    pub fn reset(&mut self) {
        self.dpb.clear();
        self.need_irap = true;
    }

    /// How many surfaces the decoder has; set when it is (re)created.
    pub fn set_surfaces(&mut self, count: u8) {
        self.surfaces = count;
        self.reset();
    }

    /// The SPS the next picture in `data` uses, to size the decoder before
    /// calling `step`.
    pub fn peek_sps(&mut self, data: &[u8]) -> Option<Sps> {
        let mut found = None;
        for nal in split_nals(data) {
            if nal.len() < 3 { continue; }
            match nal_type(nal) {
                NAL_SPS => if let Ok(s) = parse_sps(nal) { found = Some(s.clone()); self.sps.insert(s.id, s); },
                NAL_PPS => if let Ok(p) = parse_pps(nal) { self.pps.insert(p.id, p); },
                0..=31 => {
                    if let Ok(h) = parse_slice(nal, &self.sps, &self.pps) {
                        return self.pps.get(&h.pps_id).and_then(|p| self.sps.get(&p.sps_id)).cloned();
                    }
                    return found;
                }
                _ => {}
            }
        }
        found
    }

    pub fn step<'a>(&mut self, data: &'a [u8]) -> Res<Step<'a>> {
        let mut slices: Vec<&[u8]> = Vec::new();
        for nal in split_nals(data) {
            if nal.len() < 3 { continue; }
            match nal_type(nal) {
                NAL_SPS => { let s = parse_sps(nal)?; self.sps.insert(s.id, s); }
                NAL_PPS => { let p = parse_pps(nal)?; self.pps.insert(p.id, p); }
                0..=21 => slices.push(nal),
                _ => {}
            }
        }
        let Some(first) = slices.first().copied() else { return Ok(Step::Nothing) };
        let kind = nal_type(first);
        let irap = (NAL_BLA_W_LP..=23).contains(&kind);
        let idr = kind == NAL_IDR_W_RADL || kind == NAL_IDR_N_LP;
        if self.need_irap && !irap { return Ok(Step::Broken(WAITING_FOR_KEY)); }
        // RASL pictures after the key frame we started on cannot be decoded.
        let slice = parse_slice(first, &self.sps, &self.pps)?;
        let pps = self.pps.get(&slice.pps_id).ok_or(ParseError("unknown PPS"))?.clone();
        let sps = self.sps.get(&pps.sps_id).ok_or(ParseError("unknown SPS"))?.clone();
        if sps.chroma_format_idc != 1 || sps.bit_depth_luma != sps.bit_depth_chroma || sps.bit_depth_luma > 10 {
            return Err(ParseError("unsupported chroma format or bit depth"));
        }

        // Picture order count (8.3.1).
        let max_lsb = 1i32 << sps.log2_max_poc_lsb;
        let no_rasl_output = idr || kind <= 18 && irap || (kind == NAL_CRA && self.need_irap);
        let poc = if idr {
            0
        } else {
            let lsb = slice.pic_order_cnt_lsb as i32;
            let msb = if irap && no_rasl_output {
                0
            } else {
                let prev_lsb = self.prev_poc_tid0 & (max_lsb - 1);
                let prev_msb = self.prev_poc_tid0 - prev_lsb;
                if lsb < prev_lsb && prev_lsb - lsb >= max_lsb / 2 { prev_msb + max_lsb }
                else if lsb > prev_lsb && lsb - prev_lsb > max_lsb / 2 { prev_msb - max_lsb }
                else { prev_msb }
            };
            msb + lsb
        };
        if irap && no_rasl_output { self.dpb.clear(); }

        // Reference picture set (8.3.2): keep what this picture names, drop the rest.
        let mut keep: Vec<RefPic> = Vec::new();
        let (mut before, mut after, mut lt_curr) = (Vec::new(), Vec::new(), Vec::new());
        let mut missing = false;
        if !idr {
            for (i, &delta) in slice.rps.delta_poc.iter().enumerate() {
                let wanted = poc + delta;
                let used = slice.rps.used[i];
                match self.dpb.iter().find(|p| p.poc == wanted && !p.long_term) {
                    Some(p) => {
                        keep.push(RefPic { long_term: false, ..*p });
                        let index = (keep.len() - 1) as u8;
                        if used { if i < slice.rps.num_negative { before.push(index) } else { after.push(index) } }
                    }
                    None => if used { missing = true; },
                }
            }
            for &(value, whole, used) in &slice.long_term {
                let found = if whole {
                    let lsb = value & 0xffff;
                    let cycle = value >> 16;
                    let wanted = poc - cycle * max_lsb - (poc & (max_lsb - 1)) + lsb;
                    self.dpb.iter().find(|p| p.poc == wanted)
                } else {
                    self.dpb.iter().find(|p| p.poc & (max_lsb - 1) == value)
                };
                match found {
                    Some(p) if !keep.iter().any(|k| k.surface == p.surface) => {
                        keep.push(RefPic { long_term: true, ..*p });
                        if used { lt_curr.push((keep.len() - 1) as u8); }
                    }
                    Some(_) => {}
                    None => if used { missing = true; },
                }
            }
        }
        if missing {
            self.reset();
            return Ok(Step::Broken("a reference picture is missing"));
        }
        if keep.len() > 15 || before.len() > 8 || after.len() > 8 || lt_curr.len() > 8 {
            return Err(ParseError("too many reference pictures"));
        }
        let surface = (0..self.surfaces).find(|s| !keep.iter().any(|k| k.surface == *s))
            .ok_or(ParseError("no free decoder surface"))?;

        self.need_irap = false;
        self.dpb = keep.clone();
        self.dpb.push(RefPic { poc, surface, long_term: false });
        // Sub-layer non-reference pictures and RASL/RADL do not anchor the count.
        let anchors = temporal_id(first) == 0 && !(kind <= 14 && kind % 2 == 0) && !(6..=9).contains(&kind);
        if anchors { self.prev_poc_tid0 = poc; }

        Ok(Step::Picture(Box::new(PictureOwned {
            sps, pps, slice, poc, surface, irap, idr, refs: keep,
            st_curr_before: before, st_curr_after: after, lt_curr, slices,
        })))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exp_golomb() {
        // 1, 010, 011, 00100 -> 0, 1, 2, 3
        let data = [0b1010_0110, 0b0100_0000];
        let mut r = Bits::new(&data);
        assert_eq!(r.ue().unwrap(), 0);
        assert_eq!(r.ue().unwrap(), 1);
        assert_eq!(r.ue().unwrap(), 2);
        assert_eq!(r.ue().unwrap(), 3);
    }

    #[test]
    fn splits_on_start_codes() {
        let data = [0, 0, 0, 1, 0x40, 1, 2, 0, 0, 1, 0x42, 1, 3, 0, 0, 0, 1, 0x26, 1, 9];
        let nals = split_nals(&data);
        assert_eq!(nals.len(), 3);
        assert_eq!(nals[0], &[0x40, 1, 2]);
        assert_eq!(nals[1], &[0x42, 1, 3]);
        assert_eq!(nal_type(nals[2]), 19);
    }

    #[test]
    fn unescapes() {
        assert_eq!(unescape(&[1, 0, 0, 3, 1, 0, 0, 3, 0, 0, 3], usize::MAX), vec![1, 0, 0, 1, 0, 0, 0, 0]);
    }

    /// Runs over a recording of the host's own encoder when one is given:
    /// WARP_HEVC_SAMPLE=<file of [u32 length][access unit]> cargo test -- --nocapture
    #[test]
    fn follows_a_real_stream() {
        let Ok(path) = std::env::var("WARP_HEVC_SAMPLE") else { return };
        let data = std::fs::read(path).unwrap();
        let mut tracker = Tracker::new();
        tracker.set_surfaces(8);
        let mut at = 0;
        let mut pictures = 0;
        while at + 4 <= data.len() {
            let n = u32::from_le_bytes(data[at..at + 4].try_into().unwrap()) as usize;
            let unit = &data[at + 4..at + 4 + n];
            at += 4 + n;
            if pictures == 0 {
                let sps = tracker.peek_sps(unit).unwrap();
                println!("sps {:?}", sps);
            }
            match tracker.step(unit).unwrap() {
                Step::Picture(p) => {
                    if pictures == 0 { println!("pps {:?}", p.pps); }
                    println!("pic poc={} surf={} irap={} idr={} lsb={} sps_rps={} bits={} refs={:?} before={:?} slices={}",
                        p.poc, p.surface, p.irap, p.idr, p.slice.pic_order_cnt_lsb, p.slice.short_term_ref_pic_set_sps_flag,
                        p.slice.st_rps_bits, p.refs.iter().map(|r| (r.poc, r.surface)).collect::<Vec<_>>(), p.st_curr_before,
                        p.slices.len());
                    pictures += 1;
                }
                other => panic!("unexpected {:?}", other),
            }
        }
        assert!(pictures > 10);
    }
}
