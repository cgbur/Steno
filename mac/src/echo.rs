//! WebRTC AEC3 via Sonora. One instance per pair of capture streams.
//! Both signals arrive as mono 16 kHz normalized Float32. The mic's serial
//! worker owns this processor and supplies both frames in render-first order.
use sonora::{config::EchoCanceller, AudioProcessing, Config, StreamConfig};
use std::panic::{catch_unwind, AssertUnwindSafe};

const FRAME: usize = 160;

fn processor() -> AudioProcessing {
    let stream = StreamConfig::new(16000, 1);
    AudioProcessing::builder()
        .config(Config {
            echo_canceller: Some(EchoCanceller::default()),
            ..Config::default()
        })
        .render_config(stream)
        .capture_config(stream)
        .build()
}

fn process(apm: &mut AudioProcessing, playback: &[f32], mic: &[f32], output: &mut [f32]) -> bool {
    if !playback.iter().chain(mic).all(|v| v.is_finite()) {
        return false;
    }
    let mut unused = [0f32; FRAME];
    apm.process_render_f32(&[playback], &mut [&mut unused])
        .is_ok()
        && apm.process_capture_f32(&[mic], &mut [output]).is_ok()
        && output.iter().all(|v| v.is_finite())
}

#[no_mangle]
pub extern "C" fn st_echo_new() -> *mut AudioProcessing {
    catch_unwind(|| Box::into_raw(Box::new(processor()))).unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// The caller owns the handle exclusively. Inputs and output are disjoint
/// 160-sample buffers. Discard the processor if this returns false.
#[no_mangle]
pub unsafe extern "C" fn st_echo_process(
    state: *mut AudioProcessing,
    playback: *const f32,
    mic: *const f32,
    output: *mut f32,
) -> bool {
    if state.is_null() || playback.is_null() || mic.is_null() || output.is_null() {
        return false;
    }
    catch_unwind(AssertUnwindSafe(|| unsafe {
        process(
            &mut *state,
            std::slice::from_raw_parts(playback, FRAME),
            std::slice::from_raw_parts(mic, FRAME),
            std::slice::from_raw_parts_mut(output, FRAME),
        )
    }))
    .unwrap_or(false)
}

/// # Safety
/// Supply a live instance from st_echo_new once, on its owning thread.
#[no_mangle]
pub unsafe extern "C" fn st_echo_free(state: *mut AudioProcessing) {
    if !state.is_null() {
        drop(unsafe { Box::from_raw(state) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cancels_room_reflections_while_preserving_overlap() {
        let mut seed = 17u32;
        let mut noise = || {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            (seed as i32 as f32) * (0.10 / i32::MAX as f32)
        };
        let render: Vec<_> = (0..FRAME * 1000).map(|_| noise()).collect();
        let mut apm = processor();
        let mut out = [0.0; FRAME];
        let mut mic = [0.0; FRAME];
        let (mut before, mut after, mut overlap, mut near) = (0., 0., 0., 0.);
        let (frames, tail) = render.as_chunks::<FRAME>();
        assert!(tail.is_empty());
        for (index, chunk) in frames.iter().enumerate() {
            for (offset, value) in mic.iter_mut().enumerate() {
                let i = index * FRAME + offset;
                let direct = if i >= 1120 {
                    render[i - 1120] * 0.42 + render[i - 1096] * 0.16
                } else {
                    0.
                };
                let local = if index >= 700 { noise() } else { 0. };
                *value = direct + local;
                if (350..700).contains(&index) {
                    before += direct * direct;
                }
                near += local * local;
            }
            assert!(process(&mut apm, chunk, &mic, &mut out));
            let power = out.iter().map(|v| v * v).sum::<f32>();
            if (350..700).contains(&index) {
                after += power;
            }
            if index >= 700 {
                overlap += power;
            }
        }
        println!(
            "Echo reduction {:.1} dB, overlap energy ratio {:.2}",
            10. * (before / after).log10(),
            overlap / near
        );
        assert!(after < before * 0.05);
        assert!(overlap > near * 0.20);
    }
}
