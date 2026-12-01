use std::collections::VecDeque;
use std::sync::Mutex;

/// Bounded 48 kHz PCM16 feeder mirroring WebRTC's `SyntheticAudioSource::DeliverPCM16`.
pub struct SyntheticAudioFeeder {
    sample_rate_hz: u32,
    channels: u16,
    max_samples: usize,
    queue: Mutex<VecDeque<i16>>,
}

impl SyntheticAudioFeeder {
    pub fn new(sample_rate_hz: u32, channels: u16, max_duration_ms: usize) -> Self {
        let max_samples =
            (sample_rate_hz as usize * usize::from(channels) * max_duration_ms) / 1000;
        Self {
            sample_rate_hz,
            channels,
            max_samples: max_samples.max(960),
            queue: Mutex::new(VecDeque::new()),
        }
    }

    pub fn sample_rate_hz(&self) -> u32 {
        self.sample_rate_hz
    }

    pub fn channels(&self) -> u16 {
        self.channels
    }

    pub fn deliver_pcm16(&self, samples: &[i16]) {
        let mut q = self.queue.lock().unwrap();
        for &s in samples {
            if q.len() >= self.max_samples {
                q.pop_front();
            }
            q.push_back(s);
        }
    }

    pub fn drain_frame(&self, frame_samples: usize, out: &mut Vec<i16>) -> usize {
        out.clear();
        let mut q = self.queue.lock().unwrap();
        let take = frame_samples.min(q.len());
        for _ in 0..take {
            if let Some(s) = q.pop_front() {
                out.push(s);
            }
        }
        take
    }

    pub fn clear(&self) {
        self.queue.lock().unwrap().clear();
    }
}
