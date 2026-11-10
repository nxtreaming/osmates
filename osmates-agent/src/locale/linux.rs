// A Linux guest's zone, LANG and keyboard layouts as systemd-timedated and systemd-localed give them on the system
// bus (ADR-0165). cloud-init sets them when the machine is made; the agent only reads them.

#[cfg(target_os = "linux")]
use std::collections::HashMap;

use serde::Serialize;

#[cfg(target_os = "linux")]
use crate::protocol::RpcError;

// The host closes the connection on longer values; one this long is dropped instead.
const MAX_ZONE: usize = 64;
const MAX_LOCALE: usize = 64;
const MAX_LAYOUT: usize = 128;

// What locale/get answers on Linux. The layouts are xkeyboard-config's, `us,fr(azerty)`, else the console's keymap.
#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Reading {
    pub time_zone: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locale: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub layout: Option<String>,
}

// The properties of org.freedesktop.locale1 and org.freedesktop.timedate1 the answer takes.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Properties {
    // Such as LANG=de_DE.UTF-8.
    pub locale: Vec<String>,
    pub x11_layout: String,
    pub x11_variant: String,
    pub vconsole_keymap: String,
    pub timezone: String,
}

pub fn reading(properties: &Properties) -> Reading {
    let bounded = |text: &str, maximum: usize| {
        (!text.is_empty() && text.len() <= maximum).then(|| text.to_string())
    };
    let locale = properties
        .locale
        .iter()
        .find_map(|setting| setting.strip_prefix("LANG="))
        .and_then(|lang| bounded(lang, MAX_LOCALE));
    let layout = if properties.x11_layout.is_empty() {
        bounded(&properties.vconsole_keymap, MAX_LAYOUT)
    } else {
        bounded(
            &layouts(&properties.x11_layout, &properties.x11_variant),
            MAX_LAYOUT,
        )
    };
    Reading {
        time_zone: bounded(&properties.timezone, MAX_ZONE).unwrap_or_default(),
        locale,
        layout,
    }
}

// Each layout with its variant, in xkeyboard-config's `layout(variant)` form.
fn layouts(layout: &str, variant: &str) -> String {
    let mut variants = variant.split(',');
    layout
        .split(',')
        .map(|name| match variants.next().map(str::trim) {
            Some(variant) if !variant.is_empty() => format!("{}({variant})", name.trim()),
            _ => name.trim().to_string(),
        })
        .collect::<Vec<_>>()
        .join(",")
}

#[cfg(target_os = "linux")]
pub fn read() -> Result<Reading, RpcError> {
    use std::time::Duration;
    const WAIT: Duration = Duration::from_secs(2);
    let asking = async {
        let connection = zbus::connection::Builder::system()
            .map_err(|error| unreachable("find the system bus", error))?
            .build()
            .await
            .map_err(|error| unreachable("connect to the system bus", error))?;
        let locale = all(
            &connection,
            "org.freedesktop.locale1",
            "/org/freedesktop/locale1",
        )
        .await?;
        let time = all(
            &connection,
            "org.freedesktop.timedate1",
            "/org/freedesktop/timedate1",
        )
        .await?;
        Ok(Properties {
            locale: take(&locale, "Locale"),
            x11_layout: take(&locale, "X11Layout"),
            x11_variant: take(&locale, "X11Variant"),
            vconsole_keymap: take(&locale, "VConsoleKeymap"),
            timezone: take(&time, "Timezone"),
        })
    };
    let properties = async_io::block_on(futures_lite::future::or(asking, async {
        async_io::Timer::after(WAIT).await;
        Err(unreachable(
            "read systemd-localed and systemd-timedated",
            "no answer in 2 seconds",
        ))
    }))?;
    Ok(reading(&properties))
}

#[cfg(target_os = "linux")]
fn unreachable(step: &str, error: impl std::fmt::Display) -> RpcError {
    RpcError::new(RpcError::SYSTEM_ERROR, format!("cannot {step}: {error}"))
}

#[cfg(target_os = "linux")]
async fn all(
    connection: &zbus::Connection,
    service: &str,
    path: &str,
) -> Result<HashMap<String, zbus::zvariant::OwnedValue>, RpcError> {
    let reply = connection
        .call_method(
            Some(service),
            path,
            Some("org.freedesktop.DBus.Properties"),
            "GetAll",
            &(service,),
        )
        .await
        .map_err(|error| unreachable(&format!("ask {service}"), error))?;
    reply
        .body()
        .deserialize()
        .map_err(|error| unreachable(&format!("read {service}'s answer"), error))
}

// A string or a list of strings; anything else counts as none.
#[cfg(target_os = "linux")]
fn take<T: TryFrom<zbus::zvariant::OwnedValue> + Default>(
    properties: &HashMap<String, zbus::zvariant::OwnedValue>,
    name: &str,
) -> T {
    properties
        .get(name)
        .and_then(|value| value.try_clone().ok())
        .and_then(|value| T::try_from(value).ok())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn debian() -> Properties {
        Properties {
            locale: vec!["LANG=de_DE.UTF-8".into(), "LC_TIME=en_GB.UTF-8".into()],
            x11_layout: "de".into(),
            timezone: "Europe/Berlin".into(),
            ..Properties::default()
        }
    }

    #[test]
    fn reads_lang_the_layouts_and_the_zone() {
        assert_eq!(
            reading(&debian()),
            Reading {
                time_zone: "Europe/Berlin".into(),
                locale: Some("de_DE.UTF-8".into()),
                layout: Some("de".into()),
            }
        );
    }

    #[test]
    fn joins_each_layout_with_its_variant() {
        assert_eq!(layouts("us,fr", ",azerty"), "us,fr(azerty)");
        assert_eq!(layouts("us", "dvorak"), "us(dvorak)");
        assert_eq!(layouts("us,tr", ""), "us,tr");
        assert_eq!(layouts("us, ru", " , phonetic"), "us,ru(phonetic)");
    }

    #[test]
    fn takes_the_consoles_keymap_without_an_x11_layout() {
        let properties = Properties {
            x11_layout: String::new(),
            vconsole_keymap: "de-latin1".into(),
            ..debian()
        };
        assert_eq!(reading(&properties).layout.as_deref(), Some("de-latin1"));
        let neither = Properties {
            x11_layout: String::new(),
            ..debian()
        };
        assert_eq!(reading(&neither).layout, None);
    }

    #[test]
    fn leaves_out_what_the_host_would_refuse() {
        let properties = Properties {
            locale: vec![format!("LANG={}", "x".repeat(MAX_LOCALE + 1))],
            x11_layout: "us,".repeat(50),
            timezone: "Z".repeat(MAX_ZONE + 1),
            ..Properties::default()
        };
        let read = reading(&properties);
        assert_eq!(read.locale, None);
        assert_eq!(read.layout, None);
        assert_eq!(read.time_zone, "");
        assert_eq!(
            serde_json::to_value(&read).unwrap(),
            serde_json::json!({ "timeZone": "" })
        );
    }
}
