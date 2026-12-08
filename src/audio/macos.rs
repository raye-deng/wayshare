//! ScreenCaptureKit system mix -> AAC-ELD -> authenticated HP audio RTP.
use std::{
    ffi::{c_int, c_void},
    net::{SocketAddr, UdpSocket},
    ptr::NonNull,
    sync::{Arc, atomic::{AtomicBool, Ordering}},
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use tracing::{info, warn};

use crate::{
    audio::rtp::{AudioPacketizer, MAX_AU},
    hp::{
        rtcp::{self, RtcpEvent},
        srtp::{MASTER_LEN, SrtpContext, is_rtcp},
    },
};

unsafe extern "C" {
    fn ws_audio_open(display: u32) -> *mut c_void;
    fn ws_audio_read(handle: *mut c_void, buffer: *mut u8, ordinal: *mut u64) -> c_int;
    fn ws_audio_close(handle: *mut c_void);
    #[cfg(test)]
    fn ws_test_eld_encode(pcm: *const i16, output: *mut u8) -> c_int;
}

struct Capture(NonNull<c_void>);
impl Capture {
    fn open(display: u32) -> Result<Self> {
        NonNull::new(unsafe { ws_audio_open(display) })
            .map(Self)
            .context("creating the macOS AAC-ELD system audio capture")
    }
    fn read(&mut self, buffer: &mut [u8; MAX_AU], ordinal: &mut u64) -> Result<usize> {
        let n = unsafe { ws_audio_read(self.0.as_ptr(), buffer.as_mut_ptr(), ordinal) };
        ensure!(
            (0..=MAX_AU as i32).contains(&n),
            "ScreenCaptureKit audio capture or AAC-ELD encoding failed"
        );
        Ok(n as usize)
    }
}
impl Drop for Capture {
    fn drop(&mut self) { unsafe { ws_audio_close(self.0.as_ptr()) }; }
}

pub(crate) struct AudioParams {
    pub display: u32,
    pub local: SocketAddr,
    pub peer: SocketAddr,
    pub ssrc: u32,
    pub remote_ssrc: u32,
    pub payload_type: u8,
    pub send_key: [u8; MASTER_LEN],
    pub receive_key: [u8; MASTER_LEN],
}

impl AudioParams {
    pub fn spawn(self, start: Arc<AtomicBool>, stop: Arc<AtomicBool>) -> Result<JoinHandle<()>> {
        let socket = UdpSocket::bind(self.local).context("binding the macOS HP audio port")?;
        socket.connect(self.peer)?;
        socket.set_nonblocking(true)?;
        Ok(thread::Builder::new().name("macos-system-audio".into()).spawn(move || {
            while !start.load(Ordering::Acquire) {
                if stop.load(Ordering::Relaxed) { return; }
                thread::sleep(Duration::from_millis(5));
            }
            if let Err(error) = self.run(socket, &stop) {
                warn!("macOS system audio stopped; video continues: {error:#}");
            }
        })?)
    }

    fn run(self, socket: UdpSocket, stop: &AtomicBool) -> Result<()> {
        let mut capture = Capture::open(self.display)?;
        let mut tx = SrtpContext::new(&self.send_key);
        let mut rx = SrtpContext::new(&self.receive_key);
        let mut packetizer = AudioPacketizer::new(self.ssrc, self.payload_type, rand::random(), rand::random());
        let mut au = [0; MAX_AU];
        let mut feedback = [0; 1500];
        let mut report_due = Instant::now();
        let mut next_ordinal = None;
        let (mut packets, mut octets) = (0u32, 0u32);
        while !stop.load(Ordering::Relaxed) {
            let mut ordinal = 0;
            let length = capture.read(&mut au, &mut ordinal)?;
            if length != 0 {
                if let Some(expected) = next_ordinal {
                    packetizer.skip_frames(ordinal.saturating_sub(expected) as u32);
                }
                next_ordinal = Some(ordinal + 1);
                if let Some(mut packet) = packetizer.packet(&au[..length]) {
                    tx.protect_rtp(&mut packet)?;
                    if stop.load(Ordering::Relaxed) { break; }
                    if socket.send(&packet).is_ok() {
                        if packets == 0 {
                            info!(ssrc = self.ssrc, udp_port = self.local.port(), "sent first macOS AAC-ELD system audio");
                        }
                        packets = packets.wrapping_add(1);
                        octets = octets.wrapping_add(length as u32);
                    }
                }
            }
            if packets > 0 && Instant::now() >= report_due {
                let mut report = rtcp::sender_report(self.ssrc, self.remote_ssrc, rtcp::ntp_now(),
                    packetizer.timestamp(), packets, octets);
                tx.protect_rtcp(&mut report)?;
                if !stop.load(Ordering::Relaxed) { let _ = socket.send(&report); }
                report_due = Instant::now() + Duration::from_secs(1);
            }
            for _ in 0..8 {
                let Ok(n) = socket.recv(&mut feedback) else { break };
                let mut report = feedback[..n].to_vec();
                if is_rtcp(&report) && rx.unprotect_rtcp(&mut report).is_ok()
                    && rtcp::parse(&report).is_ok_and(|events| events.iter().any(|e| matches!(e, RtcpEvent::Bye { .. })))
                {
                    return Ok(());
                }
            }
            if length == 0 { thread::sleep(Duration::from_millis(5)); }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::audio::rtp::{CLOCK_RATE, CHANNELS, SAMPLES_PER_FRAME};

    #[test]
    fn apple_converter_encodes_a_480_sample_aac_eld_packet() {
        let mut pcm = [0i16; (SAMPLES_PER_FRAME * CHANNELS) as usize];
        for (i, pair) in pcm.chunks_exact_mut(2).enumerate() {
            let t = i as f32 * 440.0 * std::f32::consts::TAU / CLOCK_RATE as f32;
            pair.fill((t.sin() * 6000.0) as i16);
        }
        let mut packet = [0u8; MAX_AU];
        let n = unsafe { ws_test_eld_encode(pcm.as_ptr(), packet.as_mut_ptr()) };
        assert!((1..=MAX_AU as i32).contains(&n), "AudioConverter output: {n}");
        assert!(packet[..n as usize].iter().any(|&b| b != 0));
    }
}
