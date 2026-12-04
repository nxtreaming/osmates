use std::collections::BTreeMap;
use std::time::Instant;

use serde::Deserialize;

use super::{LINUX_SCALES, LINUX_SIDES, POLL, Params, SETS, Shown};
use crate::desktop::{Screen, command, is_hyprland, require_wayland};
use crate::protocol::RpcError;
use crate::users::Account;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Monitor {
    name: String,
    width: u32,
    height: u32,
    refresh_rate: f64,
    scale: f64,
    #[serde(default)]
    focused: bool,
    #[serde(default)]
    disabled: bool,
}

fn monitors(text: &str) -> Result<Vec<Monitor>, RpcError> {
    let monitors: Vec<Monitor> = serde_json::from_str(text)
        .map_err(|_| RpcError::failed("hyprctl returned invalid monitors"))?;
    Ok(monitors
        .into_iter()
        .filter(|monitor| !monitor.disabled)
        .collect())
}

// The scale the monitor draws at, when it is a whole one Linux takes.
fn whole_scale(monitor: &Monitor) -> Option<u32> {
    LINUX_SCALES
        .clone()
        .find(|&scale| (monitor.scale - f64::from(scale)).abs() < 0.001)
}

fn shown(monitor: &Monitor) -> Result<Shown, RpcError> {
    let scale = whole_scale(monitor)
        .filter(|_| LINUX_SIDES.contains(&monitor.width) && LINUX_SIDES.contains(&monitor.height));
    let Some(scale) = scale else {
        return Err(RpcError::failed(
            "Hyprland did not report a supported mode at scale 1 or 2",
        ));
    };
    Ok(Shown {
        width: monitor.width,
        height: monitor.height,
        dpi: 96 * scale,
        scale,
    })
}

// The focused monitor, or the first, where the host names no output.
#[cfg(test)]
pub(super) fn set(
    screen: &Screen,
    account: &Account,
    environment: &BTreeMap<String, String>,
    params: Params,
    deadline: Instant,
) -> Result<Shown, RpcError> {
    set_on(screen, account, environment, params, None, None, deadline)
}

// The monitor named `target` takes the mode and the scale, at `place` in the layout's logical pixels or else where
// Hyprland puts it.
pub(super) fn set_on(
    screen: &Screen,
    account: &Account,
    environment: &BTreeMap<String, String>,
    params: Params,
    target: Option<&str>,
    place: Option<(i64, i64)>,
    deadline: Instant,
) -> Result<Shown, RpcError> {
    if !is_hyprland(screen, environment) {
        return Err(RpcError::unavailable(SETS));
    }
    require_wayland(environment)?;
    let run = |args: &[&str]| command::text(account, environment, args, deadline);
    let initial = monitors(&run(&["hyprctl", "-j", "monitors"])?)?;
    let monitor = match target {
        Some(target) => initial.iter().find(|monitor| monitor.name == target),
        None => initial
            .iter()
            .find(|monitor| monitor.focused)
            .or(initial.first()),
    }
    .ok_or_else(|| RpcError::failed("hyprctl shows no active monitor for the display"))?;
    if monitor.name.is_empty()
        || monitor.name.chars().any(|c| c == ',' || c.is_control())
        || !monitor.refresh_rate.is_finite()
        || monitor.refresh_rate <= 0.0
    {
        return Err(RpcError::failed(
            "hyprctl returned an invalid monitor name or refresh rate",
        ));
    }
    // JSON string quoting is also valid Lua here because control characters were rejected above.
    let output = serde_json::to_string(&monitor.name)?;
    let position = place.map_or("auto".to_string(), |(x, y)| format!("{x}x{y}"));
    let rule = format!(
        "hl.monitor({{output={output},mode=\"{}x{}@{}\",position=\"{position}\",scale={}}})",
        params.width, params.height, monitor.refresh_rate, params.scale
    );
    let answer = run(&["hyprctl", "eval", &rule])?;
    if answer.trim() != "ok" {
        return Err(RpcError::failed("hyprctl refused the monitor mode"));
    }
    loop {
        let current = monitors(&run(&["hyprctl", "-j", "monitors"])?)?;
        let current = current
            .iter()
            .find(|current| current.name == monitor.name)
            .ok_or_else(|| RpcError::failed("the Hyprland monitor disappeared"))?;
        if (current.width, current.height) == (params.width, params.height)
            && whole_scale(current) == Some(params.scale)
            && (current.refresh_rate - monitor.refresh_rate).abs() < 0.1
            || Instant::now() + POLL >= deadline
        {
            return shown(current);
        }
        std::thread::sleep(POLL);
    }
}

#[cfg(test)]
mod tests;
