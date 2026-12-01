/// Port of `Experiments/WebRTCM157/screen-detail-budget.patch` (`0.5` bpp/s threshold
/// with 25% recovery hysteresis to prevent oscillation around high-DPI screen shares).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScreenDetailBudget {
    pub high_qp_threshold: i32,
}

impl Default for ScreenDetailBudget {
    fn default() -> Self {
        Self {
            high_qp_threshold: 39,
        }
    }
}

impl ScreenDetailBudget {
    pub fn qp_for_bitrate(
        &self,
        width: u32,
        height: u32,
        bitrate_bps: u32,
        requested_max_qp: Option<i32>,
        previously_applied_qp: i32,
    ) -> i32 {
        let Some(requested) = requested_max_qp else {
            return self.high_qp_threshold;
        };
        let mut threshold = u64::from(width) * u64::from(height) / 2;
        if previously_applied_qp > requested {
            threshold += threshold / 4;
        }
        if u64::from(bitrate_bps) < threshold {
            requested.max(self.high_qp_threshold)
        } else {
            requested
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn applies_half_bpp_threshold_and_hysteresis() {
        let budget = ScreenDetailBudget::default();
        // 1920x1080 / 2 = 1_036_800 bps
        assert_eq!(budget.qp_for_bitrate(1920, 1080, 900_000, Some(30), 30), 39);
        // Hysteresis keeps 39 until bitrate exceeds 1_036_800 * 1.25 = 1_296_000
        assert_eq!(budget.qp_for_bitrate(1920, 1080, 1_100_000, Some(30), 39), 39);
        assert_eq!(budget.qp_for_bitrate(1920, 1080, 1_300_000, Some(30), 39), 30);
    }
}
