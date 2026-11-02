// Reply bodies from the session's apps, checked against the signature asked for, decoded and checked again (ADR-0146).
// atspi-common's types are not used here, since its object reference asserts on an empty name.

use std::collections::HashMap;

use serde::de::DeserializeOwned;
// zbus's zvariant in Linux; elsewhere the dev-dependency, or the fuzz crate's `fuzz` feature.
#[cfg(not(target_os = "linux"))]
use ::zvariant as variant;
use variant::{OwnedObjectPath, OwnedValue, Type, Value};
#[cfg(target_os = "linux")]
use zbus::zvariant as variant;

use super::super::walk::{self, Rect};
pub use super::super::walk::{ID_CHARS, NAME_CHARS};

pub const REGISTRY: &str = "org.a11y.atspi.Registry";
pub const NULL_PATH: &str = "/org/a11y/atspi/null";

// What a reply's other strings are cut at: a text one character past its value, an action name.
pub const TEXT_CHARS: usize = 1025;
pub const ACTION_CHARS: usize = 64;
const INTERFACE_CHARS: usize = 128;
// The D-Bus specification's longest bus name; a path past this many bytes names nothing the walk keeps.
const BUS_NAME_BYTES: usize = 255;
const PATH_BYTES: usize = 4096;

// The signatures asked for, without the parentheses of a body's single structure.
pub mod signature {
    pub const CHILDREN: &str = "a(so)";
    pub const CHILD: &str = "so";
    pub const ROLE: &str = "u";
    pub const STATES: &str = "au";
    pub const INTERFACES: &str = "as";
    pub const PROPERTIES: &str = "a{sv}";
    pub const PROPERTY: &str = "v";
    pub const EXTENTS: &str = "iiii";
    pub const TEXT: &str = "s";
    pub const INT: &str = "i";
    pub const UINT: &str = "u";
}

// A reply's body as the bus gave it.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Body {
    pub signature: String,
    pub bytes: Vec<u8>,
    pub big_endian: bool,
}

// An object on the accessibility bus: its connection's unique name, or the registry's, and its path.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Ref {
    pub to: String,
    pub path: String,
}

fn decode<T: DeserializeOwned + Type>(body: &Body, signature: &str) -> Result<T, String> {
    if body.signature != signature {
        return Err(format!(
            "a reply of signature {:?}, not {signature:?}",
            body.signature
        ));
    }
    let endian = if body.big_endian {
        variant::Endian::Big
    } else {
        variant::Endian::Little
    };
    let data = variant::serialized::Data::new(
        &body.bytes[..],
        variant::serialized::Context::new_dbus(endian, 0),
    );
    let (value, size) = data
        .deserialize::<T>()
        .map_err(|error| format!("a reply that does not decode: {error}"))?;
    if size != body.bytes.len() {
        return Err(format!(
            "a reply with {} bytes past its value",
            body.bytes.len() - size
        ));
    }
    Ok(value)
}

pub fn cut(text: &str, chars: usize) -> String {
    walk::cut(text.to_string(), chars).0
}

// A unique name or the registry's with a path; None for the null reference. An empty name with another path is a
// fault of that element.
pub fn reference(to: &str, path: &str) -> Result<Option<Ref>, String> {
    if path == NULL_PATH {
        return Ok(None);
    }
    if to.is_empty() {
        return Err(format!("a reference to {path:?} without a bus name"));
    }
    if !(to.starts_with(':') || to == REGISTRY) || to.len() > BUS_NAME_BYTES {
        return Err(format!(
            "a reference to {:?}, not a unique name",
            cut(to, 64)
        ));
    }
    if path.len() > PATH_BYTES {
        return Err("a reference with a path past 4096 bytes".to_string());
    }
    Ok(Some(Ref {
        to: to.to_string(),
        path: path.to_string(),
    }))
}

// GetChildren: the references kept, and how many were faults.
pub fn children(body: &Body) -> Result<(Vec<Ref>, usize), String> {
    let list: Vec<(String, OwnedObjectPath)> = decode(body, signature::CHILDREN)?;
    let mut kept = Vec::with_capacity(list.len());
    let mut faults = 0;
    for (to, path) in &list {
        match reference(to, path.as_str()) {
            Ok(Some(found)) => kept.push(found),
            Ok(None) => {}
            Err(_) => faults += 1,
        }
    }
    Ok((kept, faults))
}

// GetChildAtIndex.
pub fn child(body: &Body) -> Result<Option<Ref>, String> {
    let (to, path): (String, OwnedObjectPath) = decode(body, signature::CHILD)?;
    reference(&to, path.as_str())
}

pub fn role(body: &Body) -> Result<u32, String> {
    decode(body, signature::ROLE)
}

// GetState's words; a missing second word reads as zero and words past it are ignored.
pub fn states(body: &Body) -> Result<[u32; 2], String> {
    let words: Vec<u32> = decode(body, signature::STATES)?;
    Ok([
        words.first().copied().unwrap_or(0),
        words.get(1).copied().unwrap_or(0),
    ])
}

pub fn interfaces(body: &Body) -> Result<Vec<String>, String> {
    let names: Vec<String> = decode(body, signature::INTERFACES)?;
    Ok(names
        .into_iter()
        .map(|name| walk::cut(name, INTERFACE_CHARS).0)
        .collect())
}

fn inner<'a>(value: &'a Value<'a>) -> &'a Value<'a> {
    match value {
        Value::Value(inner) => inner,
        value => value,
    }
}

fn text_of(value: &Value<'_>, chars: usize) -> Option<String> {
    match inner(value) {
        Value::Str(text) => Some(cut(text.as_str(), chars)),
        _ => None,
    }
}

fn integer_of(value: &Value<'_>) -> Option<i64> {
    Some(match inner(value) {
        Value::U8(number) => i64::from(*number),
        Value::I16(number) => i64::from(*number),
        Value::U16(number) => i64::from(*number),
        Value::I32(number) => i64::from(*number),
        Value::U32(number) => i64::from(*number),
        Value::I64(number) => *number,
        Value::U64(number) => i64::try_from(*number).unwrap_or(i64::MAX),
        _ => return None,
    })
}

fn number_of(value: &Value<'_>) -> Option<f64> {
    match inner(value) {
        Value::F64(number) => Some(*number),
        value => integer_of(value).map(|number| number as f64),
    }
    .filter(|number| number.is_finite())
}

// The Accessible properties the walk reads.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Accessible {
    pub name: String,
    pub description: String,
    pub child_count: i32,
    pub id: String,
}

pub const ACCESSIBLE: [&str; 4] = ["Name", "Description", "ChildCount", "AccessibleId"];

fn child_count(value: Option<&Value<'_>>) -> i32 {
    value
        .and_then(integer_of)
        .map_or(0, |count| count.clamp(0, i64::from(i32::MAX)) as i32)
}

// Properties.GetAll of org.a11y.atspi.Accessible.
pub fn accessible(body: &Body) -> Result<Accessible, String> {
    let all: HashMap<String, OwnedValue> = decode(body, signature::PROPERTIES)?;
    let text = |name: &str, chars: usize| {
        all.get(name)
            .and_then(|value| text_of(value, chars))
            .unwrap_or_default()
    };
    Ok(Accessible {
        name: text("Name", NAME_CHARS),
        description: text("Description", NAME_CHARS),
        child_count: child_count(all.get("ChildCount").map(|value| &**value)),
        id: text("AccessibleId", ID_CHARS),
    })
}

fn property(body: &Body) -> Result<OwnedValue, String> {
    decode(body, signature::PROPERTY)
}

// Properties.Get of a string, cut at `chars`.
pub fn text_property(body: &Body, chars: usize) -> Result<String, String> {
    let value = property(body)?;
    text_of(&value, chars).ok_or_else(|| "a property that is not a string".to_string())
}

// Properties.Get of a count, at least zero.
pub fn count_property(body: &Body) -> Result<i32, String> {
    let value = property(body)?;
    if integer_of(&value).is_none() {
        return Err("a property that is not a number".to_string());
    }
    Ok(child_count(Some(&value)))
}

// Properties.Get of a finite number.
pub fn number_property(body: &Body) -> Result<f64, String> {
    let value = property(body)?;
    number_of(&value).ok_or_else(|| "a property that is not a finite number".to_string())
}

pub const VALUE: [&str; 3] = ["CurrentValue", "MinimumValue", "MaximumValue"];

// Properties.GetAll of org.a11y.atspi.Value: its current, minimum and maximum, each finite or none.
pub fn numbers(body: &Body) -> Result<[Option<f64>; 3], String> {
    let all: HashMap<String, OwnedValue> = decode(body, signature::PROPERTIES)?;
    Ok(VALUE.map(|name| all.get(name).and_then(|value| number_of(value))))
}

// Component.GetExtents in screen coordinates.
pub fn extents(body: &Body) -> Result<Option<Rect>, String> {
    let (x, y, width, height): (i32, i32, i32, i32) = decode(body, signature::EXTENTS)?;
    Ok(super::extents(x, y, width, height))
}

// Text.GetText, or Action.GetName, cut at `chars`.
pub fn text(body: &Body, chars: usize) -> Result<String, String> {
    let text: String = decode(body, signature::TEXT)?;
    Ok(walk::cut(text, chars).0)
}

pub fn int(body: &Body) -> Result<i32, String> {
    decode(body, signature::INT)
}

pub fn uint(body: &Body) -> Result<u32, String> {
    decode(body, signature::UINT)
}
