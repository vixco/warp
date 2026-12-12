// The structures a DXVA HEVC decoder takes for each picture (Microsoft's
// "DXVA 2.0 HEVC" specification), and how they are filled from the parsed
// stream. Laid out by hand, byte for byte as in dxva.h (packed, 232 bytes for
// the picture parameters); the sizes are checked when compiling.

use crate::hevc::{PictureOwned, ScalingList};

#[repr(C, packed)]
#[derive(Clone, Copy)]
pub struct PicParams {
    pub pic_width_in_min_cbs_y: u16,
    pub pic_height_in_min_cbs_y: u16,
    pub format_and_sequence_info_flags: u16,
    pub curr_pic: u8,
    pub sps_max_dec_pic_buffering_minus1: u8,
    pub log2_min_luma_coding_block_size_minus3: u8,
    pub log2_diff_max_min_luma_coding_block_size: u8,
    pub log2_min_transform_block_size_minus2: u8,
    pub log2_diff_max_min_transform_block_size: u8,
    pub max_transform_hierarchy_depth_inter: u8,
    pub max_transform_hierarchy_depth_intra: u8,
    pub num_short_term_ref_pic_sets: u8,
    pub num_long_term_ref_pics_sps: u8,
    pub num_ref_idx_l0_default_active_minus1: u8,
    pub num_ref_idx_l1_default_active_minus1: u8,
    pub init_qp_minus26: i8,
    pub num_delta_pocs_of_ref_rps_idx: u8,
    pub num_bits_for_short_term_rps_in_slice: u16,
    pub reserved2: u16,
    pub coding_param_tool_flags: u32,
    pub coding_setting_picture_property_flags: u32,
    pub pps_cb_qp_offset: i8,
    pub pps_cr_qp_offset: i8,
    pub num_tile_columns_minus1: u8,
    pub num_tile_rows_minus1: u8,
    pub column_width_minus1: [u16; 19],
    pub row_height_minus1: [u16; 21],
    pub diff_cu_qp_delta_depth: u8,
    pub pps_beta_offset_div2: i8,
    pub pps_tc_offset_div2: i8,
    pub log2_parallel_merge_level_minus2: u8,
    pub curr_pic_order_cnt_val: i32,
    pub ref_pic_list: [u8; 15],
    pub reserved5: u8,
    pub pic_order_cnt_val_list: [i32; 15],
    pub ref_pic_set_st_curr_before: [u8; 8],
    pub ref_pic_set_st_curr_after: [u8; 8],
    pub ref_pic_set_lt_curr: [u8; 8],
    pub reserved6: u16,
    pub reserved7: u16,
    pub status_report_feedback_number: u32,
}

#[repr(C, packed)]
#[derive(Clone, Copy)]
pub struct Qmatrix {
    pub lists0: [[u8; 16]; 6],
    pub lists1: [[u8; 64]; 6],
    pub lists2: [[u8; 64]; 6],
    pub lists3: [[u8; 64]; 2],
    pub dc2: [u8; 6],
    pub dc3: [u8; 2],
}

#[repr(C, packed)]
#[derive(Clone, Copy, Default)]
pub struct SliceShort {
    pub bs_nal_unit_data_location: u32,
    pub slice_bytes_in_buffer: u32,
    pub bad_slice_chopping: u16,
}

const _: () = assert!(std::mem::size_of::<PicParams>() == 232);
const _: () = assert!(std::mem::size_of::<Qmatrix>() == 1000);
const _: () = assert!(std::mem::size_of::<SliceShort>() == 10);

pub fn pic_params(p: &PictureOwned, report: u32) -> PicParams {
    let (sps, pps, slice) = (&p.sps, &p.pps, &p.slice);
    let b = |flag: bool, shift: u32| (flag as u32) << shift;

    let mut tool_flags = b(sps.scaling_list_enabled_flag, 0)
        | b(sps.amp_enabled_flag, 1)
        | b(sps.sample_adaptive_offset_enabled_flag, 2)
        | b(sps.pcm_enabled_flag, 3)
        | b(sps.long_term_ref_pics_present_flag, 17)
        | b(sps.sps_temporal_mvp_enabled_flag, 18)
        | b(sps.strong_intra_smoothing_enabled_flag, 19)
        | b(pps.dependent_slice_segments_enabled_flag, 20)
        | b(pps.output_flag_present_flag, 21)
        | (pps.num_extra_slice_header_bits << 22)
        | b(pps.sign_data_hiding_enabled_flag, 25)
        | b(pps.cabac_init_present_flag, 26);
    if sps.pcm_enabled_flag {
        tool_flags |= ((sps.pcm_bit_depth_luma - 1) << 4)
            | ((sps.pcm_bit_depth_chroma - 1) << 8)
            | ((sps.log2_min_pcm_cb_size - 3) << 12)
            | (sps.log2_diff_max_min_pcm_cb_size << 14)
            | b(sps.pcm_loop_filter_disabled_flag, 16);
    }

    let picture_flags = b(pps.constrained_intra_pred_flag, 0)
        | b(pps.transform_skip_enabled_flag, 1)
        | b(pps.cu_qp_delta_enabled_flag, 2)
        | b(pps.pps_slice_chroma_qp_offsets_present_flag, 3)
        | b(pps.weighted_pred_flag, 4)
        | b(pps.weighted_bipred_flag, 5)
        | b(pps.transquant_bypass_enabled_flag, 6)
        | b(pps.tiles_enabled_flag, 7)
        | b(pps.entropy_coding_sync_enabled_flag, 8)
        | b(pps.uniform_spacing_flag, 9)
        | b(pps.tiles_enabled_flag && pps.loop_filter_across_tiles_enabled_flag, 10)
        | b(pps.pps_loop_filter_across_slices_enabled_flag, 11)
        | b(pps.deblocking_filter_override_enabled_flag, 12)
        | b(pps.pps_deblocking_filter_disabled_flag, 13)
        | b(pps.lists_modification_present_flag, 14)
        | b(pps.slice_segment_header_extension_present_flag, 15)
        | b(p.irap, 16)
        | b(p.idr, 17)
        | b(p.irap, 18);

    let mut pp = PicParams {
        pic_width_in_min_cbs_y: (sps.width >> sps.log2_min_cb_size) as u16,
        pic_height_in_min_cbs_y: (sps.height >> sps.log2_min_cb_size) as u16,
        format_and_sequence_info_flags: (sps.chroma_format_idc
            | (sps.separate_colour_plane_flag as u32) << 2
            | (sps.bit_depth_luma - 8) << 3
            | (sps.bit_depth_chroma - 8) << 6
            | (sps.log2_max_poc_lsb - 4) << 9) as u16,
        curr_pic: p.surface & 0x7f,
        sps_max_dec_pic_buffering_minus1: sps.max_dec_pic_buffering_minus1 as u8,
        log2_min_luma_coding_block_size_minus3: (sps.log2_min_cb_size - 3) as u8,
        log2_diff_max_min_luma_coding_block_size: sps.log2_diff_max_min_cb_size as u8,
        log2_min_transform_block_size_minus2: (sps.log2_min_tb_size - 2) as u8,
        log2_diff_max_min_transform_block_size: sps.log2_diff_max_min_tb_size as u8,
        max_transform_hierarchy_depth_inter: sps.max_transform_hierarchy_depth_inter as u8,
        max_transform_hierarchy_depth_intra: sps.max_transform_hierarchy_depth_intra as u8,
        num_short_term_ref_pic_sets: sps.st_rps.len() as u8,
        num_long_term_ref_pics_sps: sps.lt_ref_pic_poc_lsb_sps.len() as u8,
        num_ref_idx_l0_default_active_minus1: pps.num_ref_idx_l0_default_active_minus1 as u8,
        num_ref_idx_l1_default_active_minus1: pps.num_ref_idx_l1_default_active_minus1 as u8,
        init_qp_minus26: pps.init_qp_minus26 as i8,
        num_delta_pocs_of_ref_rps_idx: if slice.short_term_ref_pic_set_sps_flag { 0 } else { slice.rps_idx_num_delta_pocs as u8 },
        num_bits_for_short_term_rps_in_slice: if slice.short_term_ref_pic_set_sps_flag { 0 } else { slice.st_rps_bits as u16 },
        reserved2: 0,
        coding_param_tool_flags: tool_flags,
        coding_setting_picture_property_flags: picture_flags,
        pps_cb_qp_offset: pps.pps_cb_qp_offset as i8,
        pps_cr_qp_offset: pps.pps_cr_qp_offset as i8,
        num_tile_columns_minus1: 0,
        num_tile_rows_minus1: 0,
        column_width_minus1: [0; 19],
        row_height_minus1: [0; 21],
        diff_cu_qp_delta_depth: pps.diff_cu_qp_delta_depth as u8,
        pps_beta_offset_div2: pps.pps_beta_offset_div2 as i8,
        pps_tc_offset_div2: pps.pps_tc_offset_div2 as i8,
        log2_parallel_merge_level_minus2: pps.log2_parallel_merge_level_minus2 as u8,
        curr_pic_order_cnt_val: p.poc,
        ref_pic_list: [0xff; 15],
        reserved5: 0,
        pic_order_cnt_val_list: [0; 15],
        ref_pic_set_st_curr_before: [0xff; 8],
        ref_pic_set_st_curr_after: [0xff; 8],
        ref_pic_set_lt_curr: [0xff; 8],
        reserved6: 0,
        reserved7: 0,
        status_report_feedback_number: report,
    };

    if pps.tiles_enabled_flag {
        pp.num_tile_columns_minus1 = (pps.num_tile_columns - 1) as u8;
        pp.num_tile_rows_minus1 = (pps.num_tile_rows - 1) as u8;
        let (columns, rows) = pps.tile_sizes(sps);
        let mut widths = [0u16; 19];
        let mut heights = [0u16; 21];
        for (i, w) in columns.iter().take(19).enumerate() { widths[i] = w.saturating_sub(1) as u16; }
        for (i, h) in rows.iter().take(21).enumerate() { heights[i] = h.saturating_sub(1) as u16; }
        pp.column_width_minus1 = widths;
        pp.row_height_minus1 = heights;
    }

    let mut list = [0xffu8; 15];
    let mut pocs = [0i32; 15];
    for (i, r) in p.refs.iter().take(15).enumerate() {
        list[i] = (r.surface & 0x7f) | (r.long_term as u8) << 7;
        pocs[i] = r.poc;
    }
    pp.ref_pic_list = list;
    pp.pic_order_cnt_val_list = pocs;
    let set = |indices: &[u8]| {
        let mut out = [0xffu8; 8];
        for (i, index) in indices.iter().take(8).enumerate() { out[i] = *index; }
        out
    };
    pp.ref_pic_set_st_curr_before = set(&p.st_curr_before);
    pp.ref_pic_set_st_curr_after = set(&p.st_curr_after);
    pp.ref_pic_set_lt_curr = set(&p.lt_curr);
    pp
}

/// The quantisation matrices, when the stream uses them: the picture's own,
/// else the sequence's, else the standard's defaults.
pub fn qmatrix(p: &PictureOwned) -> Option<Qmatrix> {
    if !p.sps.scaling_list_enabled_flag { return None; }
    let defaults;
    let list: &ScalingList = match (&p.pps.scaling_list, &p.sps.scaling_list) {
        (Some(list), _) => list,
        (None, Some(list)) => list,
        (None, None) => { defaults = ScalingList::default(); &defaults }
    };
    Some(Qmatrix {
        lists0: list.list4,
        lists1: list.list8,
        lists2: list.list16,
        lists3: list.list32,
        dc2: list.dc16,
        dc3: list.dc32,
    })
}

/// Lays the slices of one picture out the way the decoder's bitstream buffer
/// wants them: each behind a three-byte start code, the whole padded to a
/// multiple of 128 bytes. Returns the slice table, or None if `out` is too
/// small.
pub fn pack_slices(slices: &[&[u8]], out: &mut [u8]) -> Option<(Vec<SliceShort>, usize)> {
    let mut table = Vec::with_capacity(slices.len());
    let mut at = 0usize;
    for nal in slices {
        let size = 3 + nal.len();
        if at + size > out.len() { return None; }
        out[at..at + 3].copy_from_slice(&[0, 0, 1]);
        out[at + 3..at + size].copy_from_slice(nal);
        table.push(SliceShort { bs_nal_unit_data_location: at as u32, slice_bytes_in_buffer: size as u32, bad_slice_chopping: 0 });
        at += size;
    }
    let padding = ((128 - (at & 127)) & 127).min(out.len() - at);
    out[at..at + padding].fill(0);
    if let Some(last) = table.last_mut() { last.slice_bytes_in_buffer += padding as u32; }
    Some((table, at + padding))
}

/// Constants for turning the decoded Y'CbCr into R'G'B' in the pixel shader:
/// (luma scale, luma offset, chroma scale, chroma offset) and the matrix
/// (Cr to R, Cb to G, Cr to G, Cb to B).
pub fn colour_constants(bit_depth: u32, full_range: bool, matrix_coeffs: u32) -> ([f32; 4], [f32; 4]) {
    // What a texture sample of 1.0 is in code values: 8-bit planes hold the
    // code itself, 16-bit planes (P010) hold it shifted to the top.
    let top = if bit_depth == 8 { 255.0 } else { 65535.0 / (1u32 << (16 - bit_depth)) as f64 };
    let unit = (1u32 << (bit_depth - 8)) as f64;
    let yc = if full_range {
        let max = ((1u32 << bit_depth) - 1) as f64;
        [top / max, 0.0, top / max, -(128.0 * unit) / max]
    } else {
        [top / (219.0 * unit), -16.0 / 219.0, top / (224.0 * unit), -128.0 / 224.0]
    };
    let (kr, kb) = match matrix_coeffs {
        5 | 6 => (0.299, 0.114),
        9 | 10 => (0.2627, 0.0593),
        _ => (0.2126, 0.0722),
    };
    let kg = 1.0 - kr - kb;
    let matrix = [2.0 * (1.0 - kr), -2.0 * kb * (1.0 - kb) / kg, -2.0 * kr * (1.0 - kr) / kg, 2.0 * (1.0 - kb)];
    (yc.map(|v| v as f32), matrix.map(|v| v as f32))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pads_to_128() {
        let a = [0x26u8, 1, 9, 9];
        let b = [0x02u8, 1, 7];
        let mut out = [0xaau8; 512];
        let (table, used) = pack_slices(&[&a, &b], &mut out).unwrap();
        assert_eq!(used, 128);
        assert_eq!(table.len(), 2);
        assert_eq!({ table[0].slice_bytes_in_buffer }, 7);
        assert_eq!({ table[1].bs_nal_unit_data_location }, 7);
        assert_eq!({ table[1].slice_bytes_in_buffer }, 121);
        assert_eq!(&out[..8], &[0, 0, 1, 0x26, 1, 9, 9, 0]);
        assert_eq!(out[127], 0);
        assert_eq!(out[128], 0xaa);
        assert!(pack_slices(&[&a], &mut [0u8; 4]).is_none());
    }

    #[test]
    fn colour() {
        // BT.709 video range, 8 bit: white (235, 128, 128) is 1.0, black (16) is 0.
        let (yc, m) = colour_constants(8, false, 1);
        let y = |code: f32| code / 255.0 * yc[0] + yc[1];
        let c = |code: f32| code / 255.0 * yc[2] + yc[3];
        assert!((y(235.0) - 1.0).abs() < 1e-5 && y(16.0).abs() < 1e-5 && c(128.0).abs() < 1e-5);
        assert!((m[0] - 1.5748).abs() < 1e-4 && (m[3] - 1.8556).abs() < 1e-4);
        assert!((m[1] + 0.1873).abs() < 1e-4 && (m[2] + 0.4681).abs() < 1e-4);
        // 10 bit in a 16-bit plane: code 940 is white.
        let (yc10, _) = colour_constants(10, false, 1);
        let s = (940u32 << 6) as f32 / 65535.0;
        assert!((s * yc10[0] + yc10[1] - 1.0).abs() < 1e-4);
    }
}
