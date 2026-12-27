//! Session-local diagnostics only. Keep the untrusted payload out of the event.
use super::{Action, Frame, LIMIT, STANDARD};
use base64::Engine;
use serde_json::{json, Value};
use std::{
    io::{self, Write},
    time::{Duration, Instant},
};

pub(super) struct Telemetry {
    queued: Instant,
    seen_screen: bool,
    previous: Option<(&'static str, &'static str)>,
    consecutive: u32,
}

impl Telemetry {
    pub(super) fn since(queued: Instant) -> Self {
        Self {
            queued,
            seen_screen: false,
            previous: None,
            consecutive: 0,
        }
    }

    pub(super) fn record(
        &mut self,
        index: u32,
        action: &Action,
        elapsed: Duration,
        result: &io::Result<Vec<u8>>,
    ) {
        let event = self.event(index, action, elapsed, result);
        let _ = writeln!(io::stderr().lock(), "VM QA interaction {event}");
    }

    fn event(
        &mut self,
        index: u32,
        action: &Action,
        elapsed: Duration,
        result: &io::Result<Vec<u8>>,
    ) -> Value {
        let operation = match action {
            Action::Inspect {} => "inspect",
            Action::Reset {} => "reset",
            Action::Tap { .. } => "tap",
            Action::TapAt { .. } => "tap_at",
            Action::TapId { .. } => "tap_id",
            Action::Type { .. } => "type",
            Action::TypeFocused { .. } => "type_focused",
            Action::Swipe { .. } => "swipe",
            Action::Stop {} => "stop",
        };
        let outcome = match result {
            Err(_) if index == 0 => "unavailable",
            Err(_) if matches!(action, Action::Reset {}) => "reset_unconfirmed",
            Err(_) => "lost_response",
            Ok(_) if matches!(action, Action::Stop {}) => "closed",
            Ok(bytes) => frame_outcome(bytes),
        };
        // Count consecutive action kinds with the same outcome, never compare
        // targets or typed text. Repeated inspections can share index zero.
        let pair = (operation, outcome);
        self.consecutive = if self.previous.replace(pair) == Some(pair) {
            self.consecutive.saturating_add(1)
        } else {
            1
        };
        let first = (!self.seen_screen && outcome == "frame").then(|| {
            self.seen_screen = true;
            self.queued.elapsed().as_millis()
        });
        json!({"sequence":index, "action":operation, "elapsed_ms":elapsed.as_millis(),
               "consecutive":self.consecutive, "outcome":outcome, "first_screen_ms":first})
    }
}

fn frame_outcome(bytes: &[u8]) -> &'static str {
    let Ok(frame) = serde_json::from_slice::<Frame>(bytes) else {
        return "invalid_frame";
    };
    if frame.hierarchy.is_empty()
        || frame.hierarchy.len() > 65536
        || !STANDARD
            .decode(frame.image)
            .is_ok_and(|image| image.len() <= LIMIT && image.starts_with(b"\x89PNG\r\n\x1a\n"))
    {
        "invalid_frame"
    } else {
        frame_status(&frame.hierarchy)
    }
}

pub(super) fn frame_status(hierarchy: &str) -> &'static str {
    if hierarchy.starts_with("Action failed.") {
        "action_failed"
    } else if hierarchy.starts_with("Action unconfirmed.") {
        "action_unconfirmed"
    } else {
        "frame"
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::vm::explore::{Direction, Element};

    fn screen(hierarchy: &str) -> io::Result<Vec<u8>> {
        Ok(serde_json::to_vec(&Frame {
            image: STANDARD.encode(b"\x89PNG\r\n\x1a\nprivate-image"),
            hierarchy: hierarchy.into(),
        })?)
    }

    #[test]
    fn first_screen_includes_queue_and_polling_but_only_once() {
        let mut stats = Telemetry::since(Instant::now() - Duration::from_secs(3));
        let inspect = Action::Inspect {};
        let latency = Duration::from_millis(47);
        let error = Err(io::Error::other("private diagnostic"));
        for count in [1, 2] {
            let event = stats.event(0, &inspect, latency, &error);
            assert_eq!(
                event,
                json!({
                    "sequence": 0, "action": "inspect", "outcome": "unavailable",
                    "elapsed_ms": 47, "consecutive": count, "first_screen_ms": null
                })
            );
        }
        let ready = screen("private hierarchy");
        let first = stats.event(0, &inspect, latency, &ready);
        assert!(first["first_screen_ms"].as_u64().unwrap() >= 3000);
        assert_eq!(first["consecutive"], 1);
        let next = stats.event(1, &inspect, latency, &ready);
        assert_eq!(next["consecutive"], 2);
        assert!(next["first_screen_ms"].is_null());
        assert_eq!(
            stats.event(2, &inspect, latency, &error)["outcome"],
            "lost_response"
        );
        let reset = stats.event(3, &Action::Reset {}, latency, &error);
        assert_eq!(reset["action"], "reset");
        assert_eq!(reset["outcome"], "reset_unconfirmed");
        stats.record(2, &Action::Stop {}, latency, &Ok(b"closed".to_vec()));
    }

    #[test]
    fn unconfirmed_tap_stays_distinct_from_action_failure_or_a_frame() {
        let mut stats = Telemetry::since(Instant::now());
        let action = Action::TapId {
            frame: 0,
            label: "f0-1".into(),
        };
        let time = Duration::ZERO;
        let unknown =
            screen("Action unconfirmed. Tap dispatched with no observed accessibility change.");
        let event = stats.event(1, &action, time, &unknown);
        assert_eq!(event["outcome"], "action_unconfirmed");
        assert!(event["first_screen_ms"].is_null());
        assert_eq!(
            frame_outcome(&screen("Action failed. target changed").unwrap()),
            "action_failed"
        );
        assert_eq!(
            frame_outcome(&screen("ordinary observation").unwrap()),
            "frame"
        );
    }

    #[test]
    fn only_fixed_action_names_and_outcomes_leave_the_controller() {
        let mut stats = Telemetry::since(Instant::now());
        let failed = screen("Action failed. Inspect visible controls before retrying.\nprivate");
        for (name, command) in [
            (
                "tap",
                Action::Tap {
                    element: Element::Cell,
                    label: "private".into(),
                },
            ),
            (
                "tap_at",
                Action::TapAt {
                    frame: 752,
                    x: 0.12,
                    y: 0.49,
                },
            ),
            (
                "type",
                Action::Type {
                    label: "private".into(),
                    text: "private".into(),
                },
            ),
            (
                "type_focused",
                Action::TypeFocused {
                    frame: 837,
                    text: "private".into(),
                },
            ),
            (
                "swipe",
                Action::Swipe {
                    direction: Direction::Left,
                },
            ),
        ] {
            assert_eq!(
                stats.event(8, &command, Duration::ZERO, &failed),
                json!({"sequence":8, "action":name, "elapsed_ms":0, "consecutive":1,
                       "outcome":"action_failed", "first_screen_ms":null})
            );
        }
        for bad in [
            Ok(b"private".to_vec()),
            screen(""),
            Ok(br#"{"image":"not base64","hierarchy":"private"}"#.to_vec()),
            Ok(br#"{"image":"eA==","hierarchy":"private"}"#.to_vec()),
        ] {
            let event = stats.event(0, &Action::Inspect {}, Duration::ZERO, &bad);
            assert_eq!(event["outcome"], "invalid_frame");
            assert!(event["first_screen_ms"].is_null());
        }
    }
}
