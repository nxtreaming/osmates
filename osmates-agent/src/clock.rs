use serde::Deserialize;

use crate::protocol::RpcError;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Params {
    pub seconds: i64,
    pub nanoseconds: u32,
}

pub fn set(params: Params) -> Result<(), RpcError> {
    if params.nanoseconds >= 1_000_000_000 {
        return Err(RpcError::invalid_params(
            "nanoseconds must be below 1000000000",
        ));
    }
    let time = libc::timespec {
        tv_sec: params.seconds,
        tv_nsec: params.nanoseconds as _,
    };
    // SAFETY: `time` is a valid timespec for the duration of the call.
    if unsafe { libc::clock_settime(libc::CLOCK_REALTIME, &time) } != 0 {
        return Err(RpcError::system(
            "cannot set the clock",
            &std::io::Error::last_os_error(),
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refuses_nanoseconds_beyond_a_second() {
        let error = set(Params {
            seconds: 0,
            nanoseconds: 1_000_000_000,
        })
        .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
    }
}
